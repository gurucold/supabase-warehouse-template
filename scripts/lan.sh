#!/usr/bin/env bash
# The LAN fallback (Compose profile `lan`, service gateway-lan): a second, plain-http nginx listener on the host's own private
# address, for when the public address fails (an internet outage); an app that uses the warehouse network first uses it while the internet works too.
# It is on by default (WH-700): setup and upgrade
# turn it on (`default` below) unless the operator turned it off with `lan.sh off`, the host is Windows (WSL2), or the host shows itself as
# a rented cloud or VPS machine (scripts/cloud-host.mjs, read from the machine only); a fault only warns.
# The fallback needs no certificate, no DNS record and no port forwarding (a DHCP reservation for the host is advised). Read
# docs/OPERATOR_INSTALL.md, "LAN fallback", first. The listener passes every request through its signer, the lan-signer service, which this
# script starts, recreates and removes with gateway-lan. What an app that supports it sends and gets there is encrypted (WH-701); an older
# app's requests and answers are signed with the session's warehouse network key, so nothing can be changed on the way, but everything can be
# read, tokens included. Of an encrypted phone the Wi-Fi still sees the addresses under /lan/2, sizes, times and the id of its session, and, while
# it is being paired with a local-only facility, the server's public configuration (docs/CONTAINER_SECURITY.md, "The exposure the owner accepted").
# An app that uses the warehouse network first may also show that id, with a random value and nothing else, on another Wi-Fi with the same address range.
# Every start of the listener turns the encryption on when the server key, the database's migration and the signer are there, tells phones only
# after the signer has said that it encrypts, and leaves everything signed as before, with a warning, when anything is missing
# (scripts/lan-encryption.mjs).
#
#   bash scripts/lan.sh on [<address>|auto] [--cidr <range>] [--port <n>]
#                                   Turns the fallback on. <address> is the host's own private address (10.x.x.x, 172.16-31.x.x,
#                                   192.168.x.x; anything else is refused) and must be on an interface of this host; `auto`
#                                   (the default) is the private address of the default-route interface. --cidr is the
#                                   warehouse network that may connect (default: the network of that interface); --port is the
#                                   port (default 8080, or the one already set). Checks the port is free or this
#                                   installation's own, writes LAN_ENABLED, LAN_BIND_IP, LAN_HTTP_PORT, LAN_CIDR and
#                                   COMPOSE_PROFILES (lan added beside what is there) to config/compose.env, starts the
#                                   gateway-lan service, recreates the function runtime (it reads the address to offer to
#                                   phones), runs the LAN checks of doctor and prints the address for the app and a note on the host
#                                   firewall (nothing to add on an ordinary host). Safe to repeat; run it again when the router gives
#                                   the host another address. A rerun that fails puts the earlier settings back and starts the
#                                   service with them again.
#   bash scripts/lan.sh off         Turns it off: removes the service and the variables, and records LAN_OPERATOR_OFF=true in
#                                   compose.env so that setup and upgrade keep it off (only `on` clears it). Phones that saved the
#                                   address stop using it (they keep working over the internet).
#   bash scripts/lan.sh status      Prints the address for the app, whether the host still has it, the container state and whether the
#                                   network is encrypted; while it is off, whether the operator turned it off and why setup could not
#                                   turn it on by default.
#   bash scripts/lan.sh encryption off|on
#                                   Turns the encryption off, or on again. The choice is recorded (LAN_ENCRYPTION_OFF=true in compose.env), so
#                                   setup and upgrade keep it off. It prints what phones do then; a local-only facility pairs them again,
#                                   and, while its server does not encrypt, a phone whose own note of the encryption was damaged.
#   bash scripts/lan.sh start       For start.sh, setup.sh and restore.sh, which start everything else without gateway-lan (the
#                                   fallback must never stop them): starts the service when compose.env turns the fallback on and the
#                                   host has the address; without it, `follow` does that when the address is back
#                                   (config/lan-start-pending). It always exits 0; a fault is a warning. For setup.sh it also makes the
#                                   signer new, without the address too (new_signer below).
#   bash scripts/lan.sh default     For setup.sh (a new install and every upgrade): `start` when the fallback is on; `on auto` when
#                                   nobody chose (scripts/lan-common.mjs, lanChoice, tells "never on" from "turned off" in a
#                                   compose.env of an older version); nothing, with the reason, when the operator turned it off, the
#                                   host is Windows (WSL2) or a rented cloud machine (the reason names the signal and the command to
#                                   turn it on by hand, which works there too). It always exits 0; a fault is a warning. When it could not turn the fallback
#                                   on it writes the reason to config/lan-default-failed, which doctor and the checker report until
#                                   `on` or `off` removes it.
#   bash scripts/lan.sh follow      For the 5-minute checker (scripts/watch.mjs, lanFollow): when the router gave the host another address,
#                                   moves the fallback to the new private address of the same interface (config/lan-interface, written by `on`)
#                                   with `on <address>` (the function runtime is recreated: a pause of seconds); it never guesses and never
#                                   takes an address that is not private (scripts/lan.mjs, followPlan). When the host has the address but
#                                   gateway-lan is not running (the router answered late after a power cut), starts it; also when it runs
#                                   but a `start` since then found no address, so that it runs this version, open. Does nothing while
#                                   the fallback is off, an upgrade is unfinished, the API is in maintenance mode or the operator stopped
#                                   the stack. Its last line on stdout is "LAN follow: <moved|started|none|waiting|skipped>: <text>";
#                                   exit 75 when another operator command holds the lock, 1 when a move or start failed.
# Takes the operator lock (inherited when another operator command runs it). `on` needs the stack running (bash start.sh).
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { echo 'Usage: bash scripts/lan.sh on [<address>|auto] [--cidr <range>] [--port <n>] | off | status | encryption on|off | start | default | follow' >&2; exit 1; }
(($# >= 1)) || usage
command="$1"
shift
case "$command" in
  on) ;;
  off|status|start|default|follow) (($# == 0)) || usage ;;
  encryption) [[ $# -eq 1 && ( "$1" == on || "$1" == off ) ]] || usage ;;
  *) usage ;;
esac
# shellcheck source=scripts/operator-lock.sh
. "$ROOT/scripts/operator-lock.sh"
state="$(operator_state)"
if [[ "$command" == follow ]]; then
  # The checker does not wait for an operator command: it tries again at its next run.
  if ! operator_lock_or_inherited "$state" 2>/dev/null; then echo 'LAN follow: skipped: another operator command holds the lock.'; exit 75; fi
else
  operator_lock_or_inherited "$state"
fi
live="$state/config/compose.env"
# The reason `default` could not turn the fallback on (scripts/lan-common.mjs, LAN_DEFAULT_FAILED_FILE); `on` and `off` remove it.
default_failed="$state/config/lan-default-failed"
# The interface that had the address when `on` last succeeded, read by `follow`; `off` removes it.
lan_interface="$state/config/lan-interface"
# There since a `start` that found the host without its address (scripts/lan-common.mjs, LAN_START_PENDING_FILE), until the listener is started.
start_pending="$state/config/lan-start-pending"
staged="$live.lan"
previous="$live.lan-previous"
compose() { bash "$ROOT/scripts/compose.sh" "$@"; }
errors="$live.lan-errors.$$"   # per process: the `on` that `default` runs removes its own at exit
trap 'rm -f "$staged" "$previous" "$errors"' EXIT
# "running healthy", "exited", ... or nothing when there is no such container.
container_state() { compose --profile lan ps --all --format '{{.State}} {{.Health}}' gateway-lan 2>/dev/null | head -n 1 || true; }
service_running() {
  local id
  id="$(compose ps -q "$1" 2>/dev/null || true)"
  [[ -n "$id" && "$(docker inspect --format '{{.State.Running}}' "$id" 2>/dev/null || true)" == true ]]
}
# The encryption (WH-701). What phones are told, there while the network is encrypted.
encryption_said="$state/public/network-encryption.json"
encryption() { node "$ROOT/scripts/lan-encryption.mjs" "$@"; }
# yes, no or unknown: whether the database has the two functions of migration 323.
encryption_migrated() {
  local answer
  answer="$(compose exec -T db psql -X -qAt -U supabase_admin -d postgres -c "SELECT to_regprocedure('public.lan_session_key(uuid)') IS NOT NULL AND to_regprocedure('public.lan_mark_sealed(uuid)') IS NOT NULL" </dev/null 2>/dev/null || true)"
  case "$answer" in t) echo yes ;; f) echo no ;; *) echo unknown ;; esac
}
# The signer's own health answer, asked inside its container like its health check (docker-compose.yml).
signer_answer() {
  compose --profile lan exec -T lan-signer bash -c 'exec 3<>/dev/tcp/127.0.0.1/9000 && printf "GET /__health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" >&3 && timeout 20 cat <&3' </dev/null 2>/dev/null || true
}
# WAREHOUSE_LAN_NEW_SIGNER=yes (setup.sh alone): the signer's container is made new, once. Its program is docker/lan-signer of this checkout,
# which `up` does not compare, so an upgrade that changed nothing else would leave the old one running (WH-819). Never fails.
new_signer() {
  [[ "${WAREHOUSE_LAN_NEW_SIGNER:-}" == yes ]] || return 0
  compose --profile lan up -d --force-recreate --no-deps lan-signer \
    || echo 'Warning: the LAN signer was not started anew (message above), so it may still run the program of the release before. Once the cause is fixed: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps lan-signer' >&2
}
# The same where `start` leaves without starting the listener. Nothing later would do it: `up`, which `follow` runs when the address is back, keeps
# the container. The signer publishes no port and needs no address of the host, and a gateway-lan that runs finds the new one by its name.
# Only a signer that runs: any other reads its program when it starts. It keeps its key and settings, and phones are told what they were told.
new_signer_alone() {
  [[ "${WAREHOUSE_LAN_NEW_SIGNER:-}" == yes ]] || return 0
  if [[ -n "$(compose --profile lan ps -q lan-signer 2>/dev/null || echo unknown)" ]]; then new_signer; fi
}
# Why compose.sh leaves the listener out now (its guard: the host no longer has the address, or it is not a private one); nothing when it does not.
left_out() { node "$ROOT/scripts/lan.mjs" guard "$live" 2>&1 >/dev/null || true; }
# Starts the listener, encrypted when it can be: lan_up <seconds to wait> <services>. Phones that were told of the encryption send nothing
# readable here any more, so what they were told is only taken back when the signer itself says that it does not encrypt.
# `publish` reads WAREHOUSE_LAN_NEW_KEY (rotate-keys.sh alone) from the environment and then also says that the signer runs with the new server key.
lan_up() {
  local wait="$1" signer_state
  shift
  encryption prepare "$state" "$(encryption_migrated)" || true
  new_signer
  if compose --profile lan up -d --no-deps --wait --wait-timeout "$wait" "$@"; then
    signer_answer | encryption publish "$state" || true
    rm -f "$start_pending"
    return 0
  fi
  # A signer that does not come up with an encryption no phone knows of yet starts again without it: the network goes on as before.
  if [[ ! -e "$encryption_said" && -e "$state/config/lan-encryption/settings.json" ]]; then
    signer_state="$(compose --profile lan ps --all --format '{{.State}} {{.Health}}' lan-signer 2>/dev/null | head -n 1 || true)"
    if [[ "$signer_state" != 'running healthy' ]]; then
      echo 'Warning: the LAN signer did not start with the encryption (message above), so the warehouse network is started without it: signed, readable, as before.' >&2
      node "$ROOT/scripts/service-diagnostics.mjs" lan-signer || true
      encryption withdraw "$state" || true
      compose --profile lan up -d --no-deps --wait --wait-timeout "$wait" "$@" || return 1
      rm -f "$start_pending"
      return 0
    fi
  fi
  return 1
}

case "$command" in
  status)
    node "$ROOT/scripts/lan.mjs" status "$live" "$(container_state)"
    # The signer (WH-133) runs beside gateway-lan; its health is whether it can read the warehouse network keys.
    signer_state="$(compose --profile lan ps --all --format '{{.State}} {{.Health}}' lan-signer 2>/dev/null | head -n 1 || true)"
    if grep -qx 'LAN_ENABLED=true' "$live"; then
      echo "Container lan-signer: ${signer_state:-not found (is the stack started?)}"
      encryption status "$state"
    fi
    ;;
  encryption)
    encryption "$1" "$state"
    # Not started if the stack is stopped: the next start takes the choice up.
    started=''
    if grep -qx 'LAN_ENABLED=true' "$live" && service_running gateway; then
      started=yes
      bash "$ROOT/scripts/lan.sh" start
    else
      echo 'The choice is recorded. The LAN fallback is not running now; its next start takes it up.'
    fi
    if [[ "$1" == off ]]; then
      echo 'The encryption of the warehouse network is off, and stays off at the next setup or upgrade. A phone that used it stays away from the warehouse network address until it has reached this server over the internet once; then it uses that address signed and readable, like an older app.'
      if grep -qx 'INGRESS=local-only' "$live"; then
        echo 'This facility has no internet address, so a phone that used the encryption cannot learn this: pair each phone again (bash scripts/pairing-code.sh), or turn the encryption on again.' >&2
      fi
    elif [[ -n "$started" && ! -e "$encryption_said" ]]; then
      echo 'The encryption of the warehouse network was not turned on (message above).' >&2
      exit 1
    fi
    ;;
  on)
    service_running gateway || { echo 'The gateway service is not running; start the instance first (bash start.sh).' >&2; exit 1; }
    # The checks of the address, range and port run first and write a staged copy of compose.env; nothing is changed if they refuse.
    node "$ROOT/scripts/lan.mjs" stage "$live" "$staged" on "$@"
    cp -p "$live" "$previous"
    mv -f "$staged" "$live"
    # gateway-lan, and the function runtime, whose environment now carries the address that get-config offers to signed-in phones.
    if ! lan_up 180 lan-signer gateway-lan functions; then
      node "$ROOT/scripts/service-diagnostics.mjs" gateway-lan || true
      node "$ROOT/scripts/service-diagnostics.mjs" lan-signer || true
      mv -f "$previous" "$live"
      if grep -qx 'LAN_ENABLED=true' "$live"; then
        # The fallback was on, with the settings of the file now back in place: a failed rerun (a new port, a new range) must not take a
        # working fallback away. Start it again with them (the function runtime too: the failed run gave it the new address).
        if compose --profile lan up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions >/dev/null 2>&1; then
          echo 'The gateway-lan service did not become healthy with the new settings (see above). The LAN fallback keeps its earlier settings: config/compose.env is as it was and the service runs with them again.' >&2
        else
          echo 'The gateway-lan service did not become healthy with the new settings (see above), and it did not start again with the earlier ones either. config/compose.env is as it was. Check: bash scripts/lan.sh status' >&2
        fi
      else
        compose --profile lan rm -sf gateway-lan lan-signer >/dev/null 2>&1 || true
        compose up -d --no-deps --wait --wait-timeout 180 functions >/dev/null 2>&1 || true
        echo 'The gateway-lan service did not become healthy (see above). The LAN fallback was not turned on and config/compose.env is as it was.' >&2
      fi
      exit 1
    fi
    rm -f "$default_failed"
    # The interface that has the address, for `follow` (scripts/lan-common.mjs, LAN_INTERFACE_FILE).
    iface="$(node "$ROOT/scripts/lan.mjs" interface "$live" 2>/dev/null || true)"
    if [[ -n "$iface" ]]; then printf '%s\n' "$iface" > "$lan_interface.tmp" && mv -f "$lan_interface.tmp" "$lan_interface" || true; else rm -f "$lan_interface"; fi
    node "$ROOT/scripts/lan.mjs" announce "$live"
    # The same LAN checks as `doctor`: the address is on this host, the container publishes only it, and it answers as this installation.
    if ! node "$ROOT/scripts/doctor.mjs" --lan; then
      echo 'The LAN fallback is on, but a check above failed. Fix it, then run: node scripts/doctor.mjs --lan' >&2
      exit 1
    fi
    ;;
  start)
    # Called by start.sh, setup.sh and restore.sh after their `up --wait` of everything else, which leaves gateway-lan out
    # (WAREHOUSE_COMPOSE_WITHOUT_LAN, scripts/compose.sh) so that a fault of the fallback cannot stop them. Never fails.
    grep -qx 'LAN_ENABLED=true' "$live" || exit 0
    # On, but without its profile: compose.env was edited by hand. doctor says so.
    if ! grep -Eq '^COMPOSE_PROFILES=.*\blan\b' "$live"; then new_signer_alone; exit 0; fi
    reason="$(left_out)"
    if [[ -n "$reason" ]]; then
      echo "Warning: ${reason} The public services are not affected." >&2
      : > "$start_pending" || true
      new_signer_alone
      exit 0
    fi
    if ! lan_up 60 lan-signer gateway-lan; then
      node "$ROOT/scripts/service-diagnostics.mjs" gateway-lan || true
      node "$ROOT/scripts/service-diagnostics.mjs" lan-signer || true
      echo 'Warning: the LAN fallback (the gateway-lan service) did not start or did not become healthy (message above). The public services are not affected. Check: bash scripts/lan.sh status, then node scripts/doctor.mjs --lan' >&2
    fi
    exit 0
    ;;
  default)
    # Called by setup.sh after its `up --wait` of everything else (a new install, and every upgrade, which reruns setup). Never fails.
    action="$(node "$ROOT/scripts/lan.mjs" default "$live" || true)"
    case "$action" in
      start) bash "$ROOT/scripts/lan.sh" start ;;
      on)
        # Its messages are kept to take the last one as the reason when the fallback stays off, and printed after it.
        if bash "$ROOT/scripts/lan.sh" on auto 2>"$errors"; then
          cat "$errors" >&2
          origin="$(node "$ROOT/scripts/lan.mjs" status "$live" | sed -n 's/^LAN address for the app: //p' | head -n 1)"
          readable='what they send can be read on the Wi-Fi (signed, not encrypted)'
          if [[ -e "$encryption_said" ]]; then readable='what they send is encrypted, except by an older app, whose requests are signed and can be read on the Wi-Fi'; fi
          echo "The LAN fallback was turned on by default: phones use ${origin:-the address above} on the warehouse Wi-Fi when the internet fails; while they do, ${readable}. To turn it off: bash scripts/lan.sh off"
        else
          cat "$errors" >&2
          echo 'Warning: the LAN fallback could not be turned on by default, or a check after it failed (message above). The public services are not affected; setup tries again at the next upgrade. To try now: bash scripts/lan.sh on auto' >&2
          # Spec step 2: doctor and the checker report it afterwards, while the fallback is off. On but failing a check is theirs already.
          if ! grep -qx 'LAN_ENABLED=true' "$live"; then
            reason="$(grep -v '^[[:space:]]*$' "$errors" | tail -n 1 | sed 's/^LAN: //' | cut -c1-400)"
            printf '%s\n' "${reason:-the reason was not printed}" > "$default_failed.tmp" && mv -f "$default_failed.tmp" "$default_failed" || true
          fi
        fi
        ;;
      keep) rm -f "$default_failed" ;;
      *) echo 'Warning: the LAN fallback was left as it is: its configuration could not be read (message above). The public services are not affected.' >&2 ;;
    esac
    exit 0
    ;;
  off)
    # WH-146: in a local-only facility the warehouse network listener is the only address; turning it off would leave nothing to reach.
    if grep -qx 'INGRESS=local-only' "$live"; then
      echo 'This facility is local-only: the warehouse network listener is its only address and cannot be turned off.' >&2
      exit 1
    fi
    node "$ROOT/scripts/lan.mjs" stage "$live" "$staged" off
    mv -f "$staged" "$live"
    rm -f "$default_failed" "$lan_interface" "$start_pending"
    encryption withdraw "$state"
    compose --profile lan rm -sf gateway-lan lan-signer >/dev/null
    # The function runtime stops offering the address. Not started if the stack is stopped: it picks the change up at the next start.
    if service_running functions; then compose up -d --no-deps --wait --wait-timeout 180 functions; fi
    echo 'The LAN fallback is off: the gateway-lan service is removed and the variables are reset. Phones that saved the address stop using it and keep working over the internet.'
    ;;
  follow)
    # WH-700, spec steps 2b, 4 and 5. A person decides while an upgrade is unfinished, the API is closed or the operator stopped the stack.
    for marker in upgrade-in-progress maintenance stopped-by-operator; do
      if [[ -e "$state/config/$marker" || -L "$state/config/$marker" ]]; then echo "LAN follow: skipped: config/$marker exists."; exit 0; fi
    done
    plan="$(node "$ROOT/scripts/lan.mjs" follow "$live")" || plan=''
    case "$plan" in
      none) echo 'LAN follow: none: the LAN fallback is off.' ;;
      wait) echo 'LAN follow: waiting: the new address is not known (reason above).' ;;
      start)
        current="$(container_state)"
        # One that runs is left alone, unless a start since it was made was put off: `up` then replaces it if its version or settings changed.
        if [[ "$current" == running* && ( ! -e "$start_pending" || -n "$(left_out)" ) ]]; then echo "LAN follow: none: gateway-lan is ${current}."; exit 0; fi
        # The address is back, or came late after a power cut (compose.sh then left the lan profile out of the boot's `up`).
        if ! lan_up 60 lan-signer gateway-lan; then
          node "$ROOT/scripts/service-diagnostics.mjs" gateway-lan || true
          node "$ROOT/scripts/service-diagnostics.mjs" lan-signer || true
          echo 'The gateway-lan service did not start or did not become healthy (message above). The public services are not affected.' >&2
          echo 'LAN follow: failed: gateway-lan did not start.'
          exit 1
        fi
        echo "LAN follow: started: gateway-lan is up on $(sed -n 's/^LAN_BIND_IP=//p' "$live" | head -n 1)."
        ;;
      move\ *)
        read -r _ ip cidr from <<<"$plan"
        # `on` takes the address only if it is private and on this host, keeps the port, and puts the earlier settings back if it fails.
        # It inherits the lock (descriptor 9).
        bash "$ROOT/scripts/lan.sh" on "$ip" --cidr "$cidr" || true
        if grep -qx 'LAN_ENABLED=true' "$live" && grep -qx "LAN_BIND_IP=${ip}" "$live"; then
          echo "LAN follow: moved: from ${from} to ${ip} (allowed clients ${cidr})."
        else
          echo "LAN follow: failed: the fallback could not be moved from ${from} to ${ip} (message above); compose.env is as it was."
          exit 1
        fi
        ;;
      *) echo 'LAN follow: failed: the configuration could not be read (message above).'; exit 1 ;;
    esac
    ;;
esac
