FROM supabase/supavisor:2.10.1@sha256:b3bc49a23daa3556084a03bda62cb211cd5f62250f70f0295be12930a65073b6
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*
# The licence texts the packages do not bring themselves, and where the source of everything is (scripts/image-licences.mjs).
COPY licences/ /usr/share/licenses/warehouse/
