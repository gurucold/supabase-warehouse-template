FROM supabase/supavisor:2.10.6@sha256:add87f574aa2d4b6de482c39b78c335496b6d6966ee1d678724dfa5856b1ad96
RUN apt-get update && apt-get upgrade -y --no-install-recommends && rm -rf /var/lib/apt/lists/*
# The licence texts the packages do not bring themselves, and where the source of everything is (scripts/image-licences.mjs).
COPY licences/ /usr/share/licenses/warehouse/
