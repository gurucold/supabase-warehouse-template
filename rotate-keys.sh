#!/usr/bin/env bash
# Rotate this instance's JWT secret and the anon/service keys derived from it, and
# the server key of the encrypted warehouse network. Database signing configuration, every session and pending challenge and each
# key consumer are updated together; devices sign in again.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
compose() { bash "$ROOT/scripts/compose.sh" "$@"; }
. "$ROOT/scripts/operator-lock.sh"
if [[ $# -ne 1 || "$1" != --yes ]]; then
  cat >&2 <<'USAGE'
Usage: bash rotate-keys.sh --yes
Generates a new JWT secret with new anon and service keys for this operator
state, updates the database signing configuration, revokes every session and
recreates the key consumers. Every device must sign in again afterwards.
Nothing was changed. Rerun with --yes to confirm.
USAGE
  exit 1
fi
state="$(operator_state)"
operator_lock "$state"
compose config --quiet
# This recreates db: a PostgreSQL 15 database must go through the baseline reload instead.
bash "$ROOT/scripts/db-version-preflight.sh"
db_id=$(compose ps -q db)
[[ -n "$db_id" ]] || { echo 'Database service is not running; start the instance first.' >&2; exit 1; }
if ! docker inspect --format '{{.State.Health.Status}}' "$db_id" | grep -qx healthy; then
  echo 'Database service is not healthy.' >&2
  exit 1
fi

# A collation fault is the database image's, not the rotation's: told here, before anything is changed, so that the check after the
# rotation cannot report a rotation that went well as failed.
node "$ROOT/scripts/doctor.mjs" --collation || { echo 'Refusing: nothing was changed. Fix what the collation check above reports first (docs/OPERATOR_INSTALL.md, "Collation changes").' >&2; exit 1; }

live="$state/config/compose.env"
staged="$state/config/compose.env.rotating"
cleanup() {
  status=$?
  trap - EXIT
  rm -f "$staged"
  exit "$status"
}
trap cleanup EXIT

# Before the first change: the recreate below starts containers with empty logs, so the last 48 hours of each service are kept now, redacted
# with the secrets still in compose.env and with the stack whole (best effort; <state>/diagnostics/pre-rotate-keys-*, docs/MONITORING.md, "Finding one request").
node "$ROOT/scripts/service-diagnostics.mjs" save rotate-keys || true

node "$ROOT/scripts/rotate-keys.mjs" "$live" "$staged"
secret="$(sed -n 's/^JWT_SECRET=//p' "$staged")"
[[ "$secret" =~ ^[0-9a-f]{96}$ ]] || { echo 'Staged configuration has no valid JWT_SECRET.' >&2; exit 1; }

# The secret reaches psql only through standard input, never through arguments.
# A failure here leaves compose.env and the database unchanged.
{ printf '\\set new_secret %s\n' "$secret"; cat "$ROOT/scripts/rotate-auth.sql"; } \
  | compose exec -T db psql -X -q -U supabase_admin -d postgres -v ON_ERROR_STOP=1
# The database now signs with the new secret. If this process dies before the
# rename below, rerunning the command stages and applies a newer secret again.
mv -f "$staged" "$live"

# The server key of the encrypted warehouse network (scripts/lan-encryption.mjs) is made new as well: whoever could read the old secrets could
# read this one beside them. Every phone signs in again anyway, over the internet or by pairing, and learns the new key there. So phones that were
# told a key are told the new one directly after it is made, before the public services start again below, and not only when the signer runs with it
# (WH-824): that can take minutes, or not happen at all, and a phone that signed in meanwhile would keep the old key, which opens nothing here any more.
renewed=yes
told=yes
node "$ROOT/scripts/lan-encryption.mjs" renew "$state" || { renewed=no; echo 'Warning: the server key of the encrypted warehouse network was not replaced (message above). The signing keys are rotated.' >&2; }
node "$ROOT/scripts/lan-encryption.mjs" correct "$state" || { told=no; echo 'Warning: phones may still be told the old server key of the encrypted warehouse network (message above). Repair: bash scripts/lan.sh start' >&2; }

# Recreate only the running key consumers so an intentionally stopped optional
# service is not started. db is included so its environment matches on reruns.
recreate=()
for service in db gateway rest storage functions supavisor; do
  id=$(compose ps -q "$service")
  if [[ -n "$id" && "$(docker inspect --format '{{.State.Running}}' "$id")" == true ]]; then recreate+=("$service"); fi
done
if ((${#recreate[@]})); then
  compose --profile '*' up -d --force-recreate --wait --wait-timeout 180 "${recreate[@]}"
fi
# The LAN fallback (gateway-lan) holds the keys in its configuration, like the gateway (the map of the `apikey` header), and has to be
# recreated with them. It is a profile service, so the loop above does not name it, and it is recreated whenever a container of it
# exists, running or not (a stopped one would otherwise be started again by self-healing with the old keys, `--no-recreate`). Apart from
# the others: a fault of the fallback must not undo a rotation that has already been applied, so a failure here is a warning with the
# way to repair it. Phones that fall back to the LAN with a container that still has the old keys get the gateway's 401 on every REST
# request (the app must not end a session on a 401 from the LAN path), and doctor now sees that (scripts/lan.mjs, probeLanKeys).
# Its signer (lan-signer, WH-133) holds the service key, which it uses to read the warehouse network keys; it is recreated with it, and
# whenever gateway-lan is (the two always run together). The keys themselves went with the sessions above.
# In the end the operator reads one sentence on the new server key: that the signer runs with it, which `lan.sh start` says after the signer itself
# has said so (WAREHOUSE_LAN_NEW_KEY), or else its warning, the one below for a missing container, or the last one of this script.
lan_stale=false
if [[ -n "$(compose --profile lan ps -a -q gateway-lan 2>/dev/null || true)" || -n "$(compose --profile lan ps -a -q lan-signer 2>/dev/null || true)" ]]; then
  if compose --profile lan up -d --force-recreate --no-deps --wait --wait-timeout 180 lan-signer gateway-lan; then
    WAREHOUSE_LAN_NEW_KEY="$renewed" bash "$ROOT/scripts/lan.sh" start
  else
    node "$ROOT/scripts/service-diagnostics.mjs" gateway-lan || true
    node "$ROOT/scripts/service-diagnostics.mjs" lan-signer || true
    lan_stale=true
  fi
elif [[ "$renewed$told" == yesyes && -e "$state/public/network-encryption.json" ]]; then
  echo 'Warning: phones are told the new server key of the encrypted warehouse network, but there is no container of the LAN signer that could use it. Start it: bash scripts/lan.sh start' >&2
fi
node "$ROOT/scripts/doctor.mjs" --local
if [[ "$lan_stale" == true ]]; then
  echo 'Warning: the LAN fallback (gateway-lan and lan-signer) was not recreated and still holds the OLD keys: every request over the LAN path is refused until it is. The rotation itself is complete. Repair: bash scripts/lan.sh on auto (or: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps lan-signer gateway-lan), then node scripts/doctor.mjs --lan.' >&2
fi
echo 'Signing keys rotated: new JWT secret, anon key and service key are active.'
echo 'Every session was revoked; every device must sign in again. Update any copied anon key.'
