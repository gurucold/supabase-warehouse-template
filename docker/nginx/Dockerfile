# The gateway: plain nginx from the official image, replacing Kong (docs/CONTAINER_SECURITY.md, "Gateway limits and routes").
#
# nginx 1.30 is the stable branch. The alpine-slim variant is used because it has the smallest package inventory of the
# official variants (21 Alpine packages, about 13 MB; Trivy reported no HIGH or CRITICAL row on 1.30.6, against 60 on the
# Debian-based 1.30.6-trixie) and it still holds everything the configuration uses: the realip, gzip and limit_req
# modules, HTTP/2 and the envsubst of the image's /docker-entrypoint.d/20-envsubst-on-templates.sh. Move to the next
# stable branch (1.32) once a year; read the index digest with `docker buildx imagetools inspect nginx:<tag>`.
FROM nginx:1.30.7-alpine-slim@sha256:8c950211a641ec5b23f265450517001f6bcca533666120ebe36cb4cff3d00a55

# Alpine security updates for the whole image, as the other recipes do for their packages. The image's own default
# server is removed: nothing listens on port 80.
RUN apk upgrade --no-cache \
    && rm -f /etc/nginx/conf.d/default.conf

# nginx.conf replaces the image's: one worker, no `user` directive (the master runs as the nginx user already), the pid
# file and every temporary path under /tmp, so the root file system can be read-only, and the logs on stdout/stderr.
COPY nginx.conf api-http.conf api-locations.conf cors-headers.conf /etc/nginx/
# Only these variables are put into the templates (see the filter below). A template is rendered into
# /etc/nginx/conf.d at start by the image's entrypoint; Compose mounts a tmpfs there. templates/ holds the public server and is the
# directory the entrypoint reads by default. The LAN server (lan/gateway-lan.conf.template) is in templates-lan/, together with a copy
# of the http-level template, and only the gateway-lan service reads that directory (NGINX_ENVSUBST_TEMPLATE_DIR in
# docker-compose.yml): the gateway-lan container is this same image, so a rebuild for an upgrade covers both, nothing is mounted from
# the checkout, and the public container has no LAN listener at all.
COPY templates/ /etc/nginx/templates/
COPY lan/ /etc/nginx/templates-lan/
# The trusted-proxy variant of the public server (WH-146); only a gateway told INGRESS=trusted-proxy reads it (19-ingress.envsh).
COPY templates-proxy/ /etc/nginx/templates-proxy/
COPY templates/http.conf.template /etc/nginx/templates-proxy/http.conf.template
COPY templates/http.conf.template /etc/nginx/templates-lan/http.conf.template
# 17-maintenance-default.envsh gives WAREHOUSE_MAINTENANCE its default `off`; 18-require-env.sh runs before the image's own scripts: it
# refuses to start on a missing or odd value.
COPY --chmod=0755 docker-entrypoint.d/ /docker-entrypoint.d/

# The licence texts the packages do not bring themselves, and where the source of everything is (scripts/image-licences.mjs).
COPY licences/ /usr/share/licenses/warehouse/
# A regular expression on the NAMES of the environment variables; only a name that matches in full is replaced, so
# $remote_addr, $uri and the other nginx variables in the templates stay as they are. LAN_CIDR, LAN_BIND_IP and LAN_HTTP_PORT are set in
# the gateway-lan container only (the allow list and the Host pin of the LAN server); the public container has none, so nothing is
# replaced there. WAREHOUSE_MAINTENANCE (off or upgrading) is in both containers and in the http-level template they share.
ENV NGINX_ENVSUBST_FILTER="^(CORS_ALLOWED_ORIGIN|ANON_KEY|SERVICE_ROLE_KEY|WAREHOUSE_MAINTENANCE|LAN_CIDR|LAN_BIND_IP|LAN_HTTP_PORT|TRUSTED_PROXY_ADDRESS|TRUSTED_PROXY_HEADER)$"
# The user `nginx` (101) of the image. Ports 8000 (the public server) and 8080 (the LAN server of gateway-lan) need no capability.
USER 101:101
EXPOSE 8000 8080
