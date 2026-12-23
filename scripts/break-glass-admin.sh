#!/usr/bin/env bash
# Break-glass sign-in for a facility worker (administrator, supervisor or staff; never a customer) while the association's sign-in and
# the SMS code cannot be used (docs/OPERATOR_INSTALL.md, "Break-glass administrator sign-in"; docs/CENTRAL_LOGIN.md, "When the
# association's sign-in is down"; docs/TROUBLESHOOTING.md, "Sign-in codes").
#
#   bash scripts/break-glass-admin.sh [--to-stdout] <the worker's 10-digit mobile number>
#
# Asks the database (warehouse_security.break_glass_code, supabase_admin only, migrations 126 and 132) for a one-time six-digit code of an
# existing, active, approved administrator, supervisor or staff member and prints it once. The code works for 10 minutes and once; the
# worker types it in the app under "Sign in with a code from your facility", or scans the QR code shown with it where the warehouse network is
# encrypted, and the session it opens lasts 24 hours. Making the code and using it are recorded in public.audit_log. The command takes the
# operator lock like any operator command (setup, backup, restore and checks hold it too: wait for them or stop them).
# The code is printed only to a terminal: through a pipe, `tee`, a redirect, a logged session wrapper or a CI job it would end up in a
# file. --to-stdout is the deliberate exception (the tests use it).
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
compose() { bash "$ROOT/scripts/compose.sh" "$@"; }
# shellcheck source=scripts/operator-lock.sh
. "$ROOT/scripts/operator-lock.sh"
# shellcheck source=scripts/shown-text.sh
. "$ROOT/scripts/shown-text.sh"
usage() {
  echo 'Usage: bash scripts/break-glass-admin.sh [--to-stdout] <the 10-digit mobile number of an active administrator, supervisor or staff member>' >&2
  echo 'Prints a one-time sign-in code for that worker, valid for 10 minutes. Use it only when the association sign-in and the SMS code cannot be used.' >&2
  echo 'It prints to a terminal only; --to-stdout lets it print into a pipe or a file on purpose.' >&2
  exit 2
}
to_stdout=false
if [[ "${1:-}" == --to-stdout ]]; then to_stdout=true; shift; fi
[[ $# -eq 1 ]] || usage
digits="${1//[^0-9]/}"
if [[ "$digits" =~ ^91[0-9]{10}$ ]]; then digits="${digits:2}"; fi
[[ "$digits" =~ ^[0-9]{10}$ ]] || { echo "Not a 10-digit mobile number: the number must have 10 digits (a leading 91 or +91 is allowed)." >&2; exit 2; }
if [[ "$to_stdout" != true && ! -t 1 ]]; then
  echo 'Not making a code: standard output is not a terminal, so the code would be written to a file, a log or a pipe.' >&2
  echo 'Run the command in a terminal session and read the code from the screen. To send it somewhere on purpose, put --to-stdout before the number.' >&2
  exit 2
fi
state="$(operator_state)"
operator_lock "$state"
errors="$(mktemp)"
trap 'rm -f "$errors"' EXIT
# The phone number goes in as a psql variable, quoted by psql; the code is read from the one result line and is written nowhere else.
if ! line="$(compose exec -T db psql -X -qAt -v ON_ERROR_STOP=1 -v "phone=$digits" -v "hidden=$HIDDEN_SIGNS" -U supabase_admin -d postgres 2>"$errors" <<'SQL'
SELECT r->>'code' || E'\t' || COALESCE(NULLIF(btrim(regexp_replace(r->>'name', :'hidden', ' ', 'g')), ''), '(no name)') || E'\t' || (r->>'role')
FROM (SELECT warehouse_security.break_glass_code(:'phone') AS r) q;
SQL
)"; then
  reason="$(sed -n 's/^ERROR:  //p' "$errors" | head -n 1)"
  if [[ -n "$reason" ]]; then
    echo "Refused: $reason." >&2
  else
    echo 'The database did not answer; no code was made:' >&2
    head -n 5 "$errors" >&2
  fi
  exit 1
fi
code="${line%%$'\t'*}"
rest="${line#*$'\t'}"
# The name comes first and the role last (the name holds no tab: the query turns tabs into spaces).
name="${rest%$'\t'*}"
role="${rest##*$'\t'}"
if [[ "$rest" != *$'\t'* ]]; then name="$rest"; role=''; fi
case "$role" in
  admin) role='administrator' ;;
  supervisor|staff) ;;
  *) role='facility worker' ;;
esac
if [[ ! "$code" =~ ^[0-9]{6}$ ]]; then
  echo 'The database answered with something unexpected; no code is shown. Check the database log.' >&2
  exit 1
fi
# The same sign-in as a QR code (WH-701): it names this server by its public key, so a phone that has never heard of that key can sign in on the
# warehouse network while the internet is down. Only where that works: the LAN path is on and the server encrypts it, which scripts/lan.sh states
# in public/network-encryption.json. Anywhere else the words are those of the digits alone.
setting() { sed -n "s/^$1=//p" "$state/config/compose.env" | head -n 1; }
statement="$state/public/network-encryption.json"
payload=''
if [[ "$(setting LAN_ENABLED)" == true && -f "$statement" ]]; then
  # The code goes in on standard input: a command line can be read by every user of this computer.
  payload="$(printf '%s' "$code" | node -e '
    const fs = require("fs");
    const [file, addr, phone] = process.argv.slice(1);
    const { instanceId, publicKey } = JSON.parse(fs.readFileSync(file, "utf8"));
    if (!/^[0-9a-f-]{36}$/.test(instanceId) || !/^[0-9a-f]{64}$/.test(publicKey)) throw new Error();
    console.log(JSON.stringify({ v: 1, kind: "signin", addr, instance_id: instanceId, code: fs.readFileSync(0, "utf8"), phone, key: publicKey }));
  ' "$statement" "http://$(setting LAN_BIND_IP):$(setting LAN_HTTP_PORT)" "$digits" 2>/dev/null)" ||
    { payload=''; echo "Warning: there is no QR code, because $statement cannot be read. Repair: bash scripts/lan.sh start" >&2; }
fi
cat <<EOF

  Break-glass code for $name, $role ($digits):

      $code

This code signs in $name on any phone within 10 minutes; use it only when the association sign-in and SMS cannot be used.
It works once, and the session it opens lasts 24 hours. Give it only to $name, in person or by a call you trust, never in a chat group.

EOF
if [[ -z "$payload" ]]; then
  cat <<EOF
On the phone: open the app and, on the "Sign in" screen, tap "Sign in with a code from your facility". Choose this facility, enter
the number $digits and type the code above. (An older app build: enter the number, ask for the SMS code, and type this one instead;
an administrator's code works there too.)
EOF
else
  cat <<EOF
On the phone: open the app and, on the "Sign in" screen, tap "Sign in with a code from your facility". Then either

  - scan: tap "Scan facility code" and scan the QR code below. Nothing is typed.
  - or type: choose this facility, enter the number $digits and type the code above.

If the phone says "Scan the QR code", a typed code will not work on it while the internet is down: $name must come to this screen.
Anyone who scans this QR code is signed in as $name. Do not photograph it or send it.

(An older app build: enter the number, ask for the SMS code, and type this one instead; an administrator's code works there too.)
EOF
fi
cat <<EOF
If the app answers "Invalid facility code" or "Too many wrong tries", or the code is not used in 10 minutes, run this command again for a new one.
Afterwards the sign-in is in the audit trail: see "Break-glass administrator sign-in" in docs/OPERATOR_INSTALL.md.

EOF
if [[ -n "$payload" ]]; then
  if ! command -v qrencode >/dev/null; then
    echo "No QR code: qrencode is not installed (sudo apt install qrencode). Only a phone that has used this facility over the internet since the server's last upgrade can type the code while the internet is down."
  else
    qr="$(printf '%s' "$payload" | qrencode -t ANSIUTF8)"
    # What the square needs: its width in signs without the colour codes, and its height with the line below it and the prompt.
    read -r columns rows < <(printf '%s' "$qr" | node -e '
      const lines = require("fs").readFileSync(0, "utf8").replace(/\x1b\[[0-9;]*m/g, "").split("\n");
      console.log(Math.max(...lines.map(line => [...line].length)), lines.length + 2);
    ')
    has_rows=0 has_columns=0
    if [[ -t 1 ]]; then read -r has_rows has_columns < <(stty size 2>/dev/null </dev/tty) || true; fi
    # A window that does not say its size (0), or no terminal (--to-stdout), gets the QR code as it is.
    if (( (has_columns > 0 && has_columns < columns) || (has_rows > 0 && has_rows < rows) )); then
      echo "No QR code: this window is too small. Make it at least $columns columns wide and $rows rows high and run this command again. That makes a new code; the one above then stops working."
    else
      printf '%s\n' "$qr"
    fi
  fi
  echo
fi
