# Tapo sensor bridge (README.md). GPL-3.0-or-later, see LICENSE in this folder.
# python:3.15-slim-bookworm (Python 3.15.3), multi-architecture index digest, resolved 2026-12-22.
FROM python:3.15-slim-bookworm@sha256:d774b04182cb28e408cc2857045ca7de23fcd4e813e901ea7c7038c0f43c8017

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_ROOT_USER_ACTION=ignore

USER root
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Wheels only: nothing is compiled, so the image needs no compiler. pip is only
# a build tool here and is removed once the requirements are installed: the
# base image's pip 26.2.1 vendors msgpack 1.1.2, urllib3 2.7.0 and setuptools
# 70.3.0, each behind a fixed HIGH advisory (3.14 image, scan of 2026-10-18).
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --only-binary=:all: --require-hashes --requirement /app/requirements.txt \
    && python -m pip uninstall --yes --no-cache-dir pip \
    && ! python -c 'import pip' 2>/dev/null \
    && groupadd --system --gid 10001 bridge \
    && useradd --system --uid 10001 --gid 10001 --home-dir /nonexistent --no-create-home \
       --shell /usr/sbin/nologin bridge \
    && mkdir -p /data \
    && chown 10001:10001 /data \
    && chmod 0700 /data

COPY docker-entrypoint.sh /usr/local/bin/sensor-bridge-entrypoint
COPY LICENSE README.md /app/
COPY sensor_bridge /app/sensor_bridge
COPY tests /app/tests
RUN chmod 0755 /usr/local/bin/sensor-bridge-entrypoint \
    && chmod -R a+rX,go-w /app

# The licence texts the packages do not bring themselves, and where the source of everything is (scripts/image-licences.mjs).
COPY licences/ /usr/share/licenses/warehouse/
# The source of python-kasa that goes with the image is the one of the version that runs.
RUN cd /usr/share/licenses/warehouse/source && sha256sum -c SHA256SUMS \
    && test -f "python_kasa-$(python -c 'from importlib.metadata import version; print(version("python-kasa"))').tar.gz"

WORKDIR /app
USER 10001:10001
VOLUME /data

# The loop rewrites the health file every second; older than 120 s means it is stuck.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD ["python", "-m", "sensor_bridge.health"]

ENTRYPOINT ["sensor-bridge-entrypoint"]
CMD []
