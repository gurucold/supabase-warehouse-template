# Stage 1: the publisher's image with its precompiled application and native modules (built with g++, make and
# python3, which this stage keeps and the final image does not). Patch only locked dependency versions; never run
# package lifecycle scripts.
FROM supabase/storage-api:v1.112.18@sha256:b2c6cd7de8f65c5d52db3d47176453046f697f45089766259f417a289b833b99 AS patched
WORKDIR /app
COPY package.json package-lock.json ./
# npm install is kept (the base image's tree is patched in place), but the lockfile is
# the contract: the build fails if npm rewrote package-lock.json, so a version nobody
# reviewed cannot slip in. The production tree is checked with npm ls;
# an invalid, missing or extraneous package fails the build (problems go to stderr).
RUN before="$(sha256sum package-lock.json | cut -d' ' -f1)" \
    && npm install --omit=dev --ignore-scripts --no-audit --no-fund \
    && after="$(sha256sum package-lock.json | cut -d' ' -f1)" \
    && if [ "$before" != "$after" ]; then echo "package-lock.json changed during npm install ($before -> $after); regenerate it with: npx -y npm@12.2.1 install --package-lock-only --ignore-scripts --lockfile-version 2 (docker/storage/README.md; npm@11.12.1 writes the same lock)" >&2; exit 1; fi \
    && npm ls --omit=dev --all > /dev/null

# Stage 2 (the image that runs): a clean Node image of the publisher's major and Alpine (26, 3.24), without the
# compilers and Python of stage 1, with only the patched /app copied over. The Node that runs is this stage's: stage 1's
# own (an older 26) only runs npm during the build, and its binary is not in /app, so it does not reach this image. Never
# older than stage 1's; newer when Node has a security fix the publisher's lacks (docker/storage/README.md).
# 26.15.1 fixes CVE-2026-143945 (JSON.parse).
FROM node:26.15.1-alpine3.24@sha256:dd6f241b9c59c6b93629e3b597f4581a834bce342b9834a68cd6cb264abe113f
# Alpine base: take the distribution's security updates first. No package manager at run time.
RUN apk upgrade --no-cache \
    && rm -rf /root/.npm /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
      /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-*
WORKDIR /app
COPY --from=patched /app /app
# The licence texts the packages do not bring themselves, and where the source of everything is (scripts/image-licences.mjs).
COPY licences/ /usr/share/licenses/warehouse/
# The publisher sets VERSION (the Storage version it reports); keep it equal to stage 1's tag.
ENV VERSION=1.98.5
EXPOSE 5000
# The base image's ENTRYPOINT (docker-entrypoint.sh) is kept, as in the publisher's image.
CMD ["node", "dist/start/server.js"]
