# Third-Party Notices

This repository includes and adapts configuration and database initialization files
from the Supabase project:

- Project: Supabase
- Source: https://github.com/supabase/supabase
- License: Apache License 2.0

The affected material includes `docker/volumes/db/roles.sql` (earlier releases also carried `_supabase.sql` and `pooler.sql`, now removed;
the pooler's objects come from `scripts/configure-pooler.sql`) and the Supavisor configuration (`docker/volumes/pooler/pooler.exs`). (`docker/volumes/db/00-bootstrap.sql` is original to this repository.) Those files remain subject to their
upstream Apache-2.0 terms and notices. The repository's MIT license applies to
the original warehouse-template code and does not replace third-party licenses.

The complete Apache License 2.0 text is included at
`LICENSES/Apache-2.0.txt`.

The edge functions carry third-party libraries as built files. The first is
`functions/vendor/jose.mjs` (`jose` 6.2.18, MIT, Filip Skokan). supabase-js is
no longer bundled: the functions reach PostgREST and Storage through
`functions/_shared/supabase-rest.ts`, original project code on plain `fetch`.
The licence text of every package `jose.mjs`, `ipp.mjs` and `anthropic.mjs` may
contain is in `functions/vendor/LICENSES.txt`; the exact versions are in
`scripts/edge-vendor/package-lock.json`. `jose` at the same version is also
the locked local development dependency the unit tests use. The printing
functions also carry `ipp` 2.0.1 (MIT, William Kapke) as the built file
`functions/vendor/ipp.mjs`, so a worker downloads nothing when it prints.
`functions/vendor/anthropic.mjs` is the part of `@anthropic-ai/sdk` 1.22.0
(Apache-2.0, Anthropic; earlier contributions MIT) that sends one message to the
Claude API, with `@opentelemetry/api` 1.10.0 (Apache-2.0, OpenTelemetry Authors),
which it uses. Only the function that reads a photographed register page
(`read-grn-page`) loads it.

The Compose files reference pinned upstream container images but do not
redistribute their contents. Operators who redistribute images must review each
image's upstream terms. The reviewed inventory, provenance boundary and maintainer
attestation are in "Ownership review" at the end of this file.

## Sensor bridge (GPL-3.0-or-later)

`docker/sensor-bridge/` is the optional Tapo sensor bridge (Compose profile
`sensors`, see `docs/SENSORS.md`). It uses python-kasa, which is licensed under
the GNU General Public License v3.0, so the bridge's own code in that directory
is licensed **GPL-3.0-or-later** (complete text in
`docker/sensor-bridge/LICENSE`), not MIT. The rest of this repository stays
MIT: the bridge is a separate program that talks to the backend only over HTTP
(the `ingest-sensor-readings` function through the gateway), and no other code
here imports the bridge or python-kasa.

python-kasa and its dependencies are not vendored. `docker/sensor-bridge/requirements.txt`
pins them, and pip installs them from PyPI when the operator builds the
installation's bridge image (`<project>-sensor-bridge`) on their own host. This
repository redistributes no built image. An operator who distributes a built
bridge image distributes python-kasa and the bridge, and must offer their
complete corresponding source under the GPL (GPL-3.0 section 6), together with
the licences of the other packages in the image. Running the bridge on one's
own premises is not distribution.

| Project | Version | Licence | Upstream |
| --- | --- | --- | --- |
| python-kasa | 0.12.0 (`python-kasa==0.12.0` in `docker/sensor-bridge/requirements.txt`) | GPL-3.0 | https://github.com/python-kasa/python-kasa |

The other packages pinned in that file keep their own upstream licences.

## Referenced publisher images

The Compose files and recipes reference these publisher images without
redistributing them. Versions are the ones pinned in
`docker/docker-compose*.yml` and `docker/*/Dockerfile` at the time of writing.

| Project | Version | Licence | Upstream |
| --- | --- | --- | --- |
| nginx (official Docker image, Alpine Linux base) | 1.30.7 (`nginx:1.30.7-alpine-slim`, pinned by tag and index digest in `docker/nginx/Dockerfile`; the image's configuration is replaced by `docker/nginx/`) | BSD-2-Clause (nginx); the Alpine packages under their individual free-software licences | https://nginx.org, https://github.com/nginx/docker-nginx |
| PostgREST | v16.6 (`postgrest/postgrest:v16.6`, pinned by index digest) | MIT | https://github.com/PostgREST/postgrest |
| PostgreSQL (official Docker image) | 18.7 (`postgres:18.7-trixie`, pinned by tag and index digest in `docker/postgres/Dockerfile`; the Supabase PostgreSQL image is no longer used) | PostgreSQL License for PostgreSQL; Debian packages under their individual free-software licences | https://hub.docker.com/_/postgres and https://www.postgresql.org/ |
| Supavisor | 2.10.1 (base of `docker/supavisor/Dockerfile`) | Apache-2.0 | https://github.com/supabase/supavisor |
| Supabase edge-runtime | v1.79.3 (only its `edge-runtime` binary is copied, onto `debian:bookworm-slim`, by `docker/edge-runtime/Dockerfile`) | MIT | https://github.com/supabase/edge-runtime |
| Chrome for Testing (chrome-headless-shell) | 155.0.8059.84 (`ARG CHS_VERSION` in `docker/pdf-renderer/Dockerfile`, downloaded at build time and checked against `ARG CHS_SHA256`) | BSD-3-Clause (Chromium), plus the bundled third-party notices of the archive | https://googlechromelabs.github.io/chrome-for-testing/ and https://www.chromium.org/ |
| puppeteer-core | 25.14.0 (`docker/pdf-renderer/package.json`, pinned exactly) | Apache-2.0 | https://github.com/puppeteer/puppeteer |
| CUPS container base image: Ubuntu | 22.04 (`ubuntu:22.04`, `docker/cups/Dockerfile`) | Ubuntu packages under their individual free-software licences; CUPS itself Apache-2.0 with upstream's stated exceptions | https://hub.docker.com/_/ubuntu and https://github.com/OpenPrinting/cups |
| Sensor bridge base image: Python | 3.15-slim-bookworm (`python:3.15-slim-bookworm`, `docker/sensor-bridge/Dockerfile`) | Python under PSF-2.0; Debian packages under their individual free-software licences | https://hub.docker.com/_/python and https://github.com/python/cpython |

## Maintained container source recipes

The dependency manifest under `docker/storage` is copied from the upstream version listed in
[CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md) and modified to resolve
security updates. `docker/postgres` is the official PostgreSQL 18 image plus one small shell script of this repository
(`docker/postgres/gosu`, MIT, a `setpriv` shim that replaces the base image's `gosu` binary, which the recipe deletes: no
`gosu` source or binary is shipped, so there is no `gosu` licence to carry).
(The Alertmanager, node exporter, Postgres exporter, cAdvisor and Prometheus recipes were removed on 2026-10-19.) Recipe URLs and SHA-256 checksums identify the source archives.
No third-party executable or source archive is committed or published here.

The PostgREST image is the publisher's static v16.6 image. The release-binary
identity check and the unresolved component inventory recorded in
[CONTAINER_SECURITY.md](docs/CONTAINER_SECURITY.md) were made for the earlier
v14.17 image and have not been repeated for v16.6.

Upstream license files were read from the Storage source archive (its license
from the matching release tag). The complete text and available NOTICE file
are retained under `LICENSES/storage/` (and `LICENSES/chrome-headless-shell/`, `LICENSES/puppeteer-core/` for the PDF renderer's downloaded and installed components). Storage uses Apache-2.0.
Each source-built runtime image also retains the corresponding upstream license
and available NOTICE. Dependencies keep their own upstream terms; this inventory
does not authorize redistribution of the resulting images or native binaries.

Pinned versions are required here and only here: `tests/gateway-config.test.mjs` fails when a version in Compose or a
Dockerfile is missing from the table above.

## Ownership review

Reviewed 2026-10-08 for the `v0.3.0` public template (fresh repository history), refreshed 2026-10-20 and 2026-10-21 for
the removal of the Supabase-derived components and the move to the official PostgreSQL image. Review dates before that are
in git history.

**Maintainer attestation.** The repository maintainer, `abhiguru`, confirms that they hold the rights needed to
redistribute the original backend source, SQL migrations, scripts, tests and documentation in this repository under its MIT
license, and the original sensor bridge code under `docker/sensor-bridge/` under GPL-3.0-or-later. This does not claim
ownership of Supabase-derived configuration, external modules, container images, trademarks or any other third-party
material. It is the maintainer's scoped factual confirmation for release review, not a blanket legal certification, and it
does not replace third-party license terms.

**What is no longer shipped.** The database runs the official `postgres:18` image (PostgreSQL licence). The Supabase
PostgreSQL image, its extensions (`pg_cron`, `pg_net`, `pgjwt`, `pg_graphql`, `supabase_vault`, `http`) and the
Supabase-derived Realtime, GoTrue, Studio, postgres-meta, Prometheus stack and wal-g sources and their `LICENSES/`
directories are gone. The baseline migration is a dump of the repository's own schema; the Supabase-shaped roles and
functions it carries are listed in `tests/baseline_roles.sql`. The earlier files are in the git tag `migrations-pre-baseline`.

**Inventory.**

| Material | Provenance | License / permission | Notice location |
| --- | --- | --- | --- |
| Warehouse functions, migrations, scripts, tests and documentation (everything outside `docker/sensor-bridge/`) | Original project work confirmed by the maintainer | MIT | `LICENSE` |
| Sensor bridge (`docker/sensor-bridge/`) | Original project work; installs python-kasa and its pinned dependencies from PyPI at image build time, not vendored | GPL-3.0-or-later (bridge code); GPL-3.0 (python-kasa) | `docker/sensor-bridge/LICENSE`; "Sensor bridge" section above |
| Supabase database initialization scripts (`docker/volumes/db/roles.sql`; `_supabase.sql` and `pooler.sql` no longer exist) and Supavisor configuration | Adapted from `supabase/supabase` self-hosting material; `docker/volumes/db/00-bootstrap.sql` is original | Apache-2.0 | `LICENSES/Apache-2.0.txt`; upstream copyright notices retained in copied files where present |
| `jose` | Vendored as one built file, `functions/vendor/jose.mjs` (esbuild from the locked npm package, checksummed in `functions/vendor/SHA256SUMS`); also the unit tests' locked development dependency | MIT, Filip Skokan | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| `ipp` | Vendored as one built file, `functions/vendor/ipp.mjs` (esbuild from the locked npm package, checksummed in `functions/vendor/SHA256SUMS`); used by the CUPS print path | MIT, William Kapke | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| `@anthropic-ai/sdk`, `@opentelemetry/api` | Vendored as one built file, `functions/vendor/anthropic.mjs` (esbuild from the locked npm packages, the Messages part of the SDK only, checksummed in `functions/vendor/SHA256SUMS`); used by `read-grn-page` | Apache-2.0 (Anthropic; its contributions before 1.0.0 MIT; OpenTelemetry Authors) | `functions/vendor/LICENSES.txt`; `scripts/edge-vendor/package-lock.json` |
| Source-built recipe (`docker/storage`) | Copied upstream manifest plus security patches; archives fetched by checksum at build time | Apache-2.0 | `LICENSES/storage/` and the section above |
| PDF renderer (`docker/pdf-renderer/`) | Original project work; downloads Chrome for Testing (chrome-headless-shell) at image build time (checksum pinned) and installs puppeteer-core with `npm ci`; fonts are Debian packages; nothing third-party is committed | MIT (renderer code); BSD-3-Clause plus bundled notices (Chrome for Testing); Apache-2.0 (puppeteer-core) | `LICENSES/chrome-headless-shell/`, `LICENSES/puppeteer-core/`; the archive's `LICENSE.headless_shell` stays in the image at `/opt/chs` |
| Referenced publisher images | Pulled at setup time; contents are not redistributed in the source archive | Per the table in "Referenced publisher images" | Exact tags and digests in `docker/docker-compose.yml` and `docker/*/Dockerfile`; downstream operators must review image licences before distribution |

No image, font, audio, video or native binary asset is tracked in the backend source tree. Placeholder webhook URLs are
configuration examples, not copied credentials or protected assets. The sensor bridge is a separate program that reaches the
backend over HTTP only; the licences of its other pinned packages were not reviewed one by one.

**Conclusion.** The Apache-2.0 text required for the adapted Supabase configuration is included, every referenced publisher
image has a name, version, licence and upstream entry, and the original repository MIT license remains separate. No
unresolved provenance item blocks this public template release. Future vendored code, container redistribution, assets or
binaries need a new review; this record is not blanket approval.
