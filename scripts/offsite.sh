#!/usr/bin/env bash
# Optional encrypted off-site copy of the backups to an S3-compatible bucket the facility owns (WH-145). Off by default.
#
#   offsite.sh on  --endpoint URL --bucket NAME --credentials-file FILE [--region R] [--max-rate MB/S]
#                          check the bucket (write, read, delete a test object; refuse one that anyone can read), store the
#                          settings in <state>/config/offsite.conf and the credentials in <state>/config/offsite.credentials
#                          (mode 0600), and turn the nightly upload on. After `off`, `on` with no options turns it on again.
#   offsite.sh off         stop the uploads; the bucket and its contents are left alone, and so is config/offsite.credentials
#                          (for `on` again; delete it by hand if the copy stays off)
#   offsite.sh status      the settings (never the credentials) and the result of the last upload; reads no network
#   offsite.sh run [DIR]   upload one backup (default: the newest backup that authenticates), check it, apply the retention.
#                          Run by scripts/watch-daily.sh after the backup of the night; run by hand for the first upload
#                          (a large first upload may need more than the nightly time limit; an interrupted run continues). Exit 75:
#                          another upload is still running, and this one was not started.
#   offsite.sh list        the backups in the bucket under this installation's backup key
#   offsite.sh verify [--deep] [NAME]
#                          check a backup in the bucket (default: the newest): every object it needs is there with the right size;
#                          --deep also downloads and decrypts every object and checks it against its name
#   offsite.sh keep-list   reads backup names (warehouse-<utc>) on standard input, prints those the retention keeps (no network)
#   offsite.sh fetch --endpoint URL --bucket NAME --credentials-file FILE --backup-key KEYFILE --dest DIR [--region R] [--backup NAME]
#                    [--reserve-copies N]
#                          rebuild one backup (default: the newest) as an ordinary backup directory DEST/<name> from the bucket;
#                          needs no installation. Refused before any download when DEST lacks the room for the backup (plus N more
#                          copies of it the caller makes afterwards, default 0). scripts/restore-host.sh --from-offsite does this
#                          (with N=1, for the stored files the restore copies) and then restores from it. After a break the same
#                          command fetches only what is missing (DEST/.offsite-fetch holds what is done).
#
# How the copy is made. The tool that talks to the bucket is rclone (the S3 backend), which must be installed on the host; it only moves
# bytes. Everything is encrypted here first, with the backup key and the cipher the USB archives use (scripts/backup-key.sh): the provider
# holds nothing readable, and no file name of the backup.
#   - Each file of the backup is packed as a one-file tar (path, mode and extended attributes, no time of access) and stored as an
#     object named by an HMAC of the tar's SHA-256 under the backup key: a file the earlier night already sent has the same name and
#     is not sent again. A night costs the new photos and the database dump.
#   - The backup's own list of its files (the manifest: path, mode, size, object name) is encrypted and signed with the backup key and
#     uploaded last, so an interrupted upload leaves only objects that no manifest names yet.
#   - Names in the bucket (under warehouse-offsite/k-<key fingerprint>/): objects/<64 hex>, backups/<warehouse-utc>.manifest. The
#     backup names (their times) are visible to the provider; nothing else is. A new backup key starts a new set (k-<other>); the old
#     set stays, is never touched by the new key, and needs the old key to be opened.
#   - A restore rebuilds the backup directory and gives it to the usual restore, which checks the signed SHA256SUMS and the
#     storage tree against the backup key: a changed or swapped object in the bucket cannot get through that.
#   - A file that has not changed since the last run is not packed again: config/offsite.index (signed with the backup key) says what it was
#     then, and the signed list of the backup says that it is the same. In any doubt it is packed and checked (see plan_upload).
#   - The upload does not hold the operator lock (only while it chooses the backup), so the night's backup, an upgrade and the checker's
#     repairs go on beside a first upload of many hours. It has a lock of its own; the backup it sends is not pruned meanwhile.
# Checks after an upload: every object the manifest names is listed with the size it should have; the manifest and each object that was sent and
# not read back yet are downloaded, decrypted and checked against their own name. Then the old objects, those read longest ago first: a
# seventh of all a night, for at most 30 minutes (WAREHOUSE_OFFSITE_READ_SECS, in seconds, also in config/compose.env); the next night goes on
# after them. Every object of the newest backup is to be read once in 30 days, and when one was not, offsite_upload_failed says how many. Any
# mismatch is a failed upload, and the damaged object is sent again by the next run.
# Retention in the bucket (this key's set): the last 14 backups and the first backup of each of the last 12 calendar months; the others'
# manifests are removed, then every object no kept manifest names and older than 2 days. Nothing is removed unless every kept manifest
# could be read.
# The credentials: a file of two lines (access_key_id=..., secret_access_key=...), copied to config/offsite.credentials (0600, never
# part of a backup: backup.sh copies named files only), handed to rclone through its environment and not through a command line,
# and removed from every message before it is printed. Plain http is refused except to a loopback address.
# Test seam (the CI drill): WAREHOUSE_OFFSITE_TEST_DIR=/absolute/dir makes a directory stand in for the bucket (<dir>/<bucket>), no network.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "$*" >&2; exit 1; }
# shellcheck source=scripts/backup-key.sh
source "$ROOT/scripts/backup-key.sh"

KEEP_NIGHTLY=14 KEEP_MONTHS=12 GC_MIN_AGE=2d
# Reading old files back: the time a night gives to it (WAREHOUSE_OFFSITE_READ_SECS in the environment or in config/compose.env, else 30 minutes),
# and the days within which every file of the newest backup is read once. READ_BATCH is what is downloaded at once for a check (a larger file goes alone), FETCH_BATCH the same for a restore.
READ_SECS=1800 READ_DAYS=30 READ_BATCH=33554432 FETCH_BATCH=268435456
OFF_ENDPOINT='' OFF_BUCKET='' OFF_REGION='' OFF_RATE='' OFF_AKID='' OFF_SECRET=''
WORK='' RC_ERR='' LISTING='' READ_DONE=0
INDEX_STATE='' MARKER='' PART='' FETCH_DROP=0
# rclone's patience. `on` lowers it for its check, so an endpoint that cannot be reached is said in seconds, not minutes.
RC_RETRIES=3 RC_LL_RETRIES=5 RC_CONTIMEOUT=30s RC_TIMEOUT=5m
# However a run ends (also at its time limit), what it has done so far is written down first, so that the next one goes on from there.
cleanup() {
  local s=$? pid
  trap '' HUP INT TERM   # a second signal (timeout sends one to this process and one to its group) must not cut this short
  trap - EXIT
  # The parallel steps of a check or a fetch end first: nothing may write into the work folder, or go on, once the lock is free.
  for pid in $(jobs -p); do kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; done
  # The record is written anew from whole lines only: a file counts as sent or as read back when that was finished before the stop. One that
  # was half written when the signal came has no signature and another name; it is removed (this run still holds the lock of the uploads).
  if [[ -n "$INDEX_STATE" ]]; then
    index_save "$INDEX_STATE" || true
    rm -f -- "$INDEX_STATE"/config/offsite.index.?????? || true
  fi
  [[ -z "$MARKER" ]] || rm -f -- "$MARKER" || true
  [[ -z "$PART" ]] || fetch_leave || true
  [[ -z "$WORK" ]] || rm -rf -- "$WORK"
  exit "$s"
}
trap cleanup EXIT
# Without these a signal ends bash and the clean-up does not run. The exit code still says which signal it was (128 plus its number).
trap "trap '' HUP INT TERM; exit 129" HUP
trap "trap '' HUP INT TERM; exit 130" INT
trap "trap '' HUP INT TERM; exit 143" TERM

# ---------------------------------------------------------------- retention (pure)
# Names on standard input; the names to keep on standard output, oldest first.
keep_list() {
  LC_ALL=C sort -u | awk -v nightly="$KEEP_NIGHTLY" -v months="$KEEP_MONTHS" '
    /^warehouse-[0-9]{8}T[0-9]{6}Z$/ { name[++n] = $0 }
    END {
      if (!n) exit
      for (i = 1; i <= n; i++) { y = substr(name[i], 11, 4) + 0; m = substr(name[i], 15, 2) + 0; idx[i] = y * 12 + m - 1 }
      newest = idx[n]
      for (i = 1; i <= n; i++) {
        if (i > n - nightly) keep[i] = 1
        if (idx[i] > newest - months && !(idx[i] in first)) { first[idx[i]] = i; keep[i] = 1 }
      }
      for (i = 1; i <= n; i++) if (i in keep) print name[i]
    }'
}

# ---------------------------------------------------------------- settings
valid_endpoint() { [[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ || "$1" =~ ^http://(localhost|127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\])(:[0-9]+)?$ ]]; }
valid_bucket() { [[ "$1" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ && "$1" != *..* ]]; }
valid_region() { [[ -z "$1" || "$1" =~ ^[A-Za-z0-9-]{1,40}$ ]]; }
valid_rate() { [[ -z "$1" || "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }

# Reads FILE (access_key_id= and secret_access_key= lines) into OFF_AKID and OFF_SECRET. The file must be a regular file of this
# user with mode 0600: credentials left readable to others are refused, not tolerated.
read_credentials() {
  local file="$1" key value line
  [[ -f "$file" && ! -L "$file" ]] || { echo "The credentials file $file is not a regular file." >&2; return 1; }
  [[ "$(stat -c %u -- "$file")" == "$(id -u)" && "$(stat -c %a -- "$file")" == 600 ]] || { echo "The credentials file $file must belong to this user with mode 0600 (chmod 600 it)." >&2; return 1; }
  OFF_AKID='' OFF_SECRET=''
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -n "$line" && "$line" != '#'* ]] || continue
    key="${line%%=*}" value="${line#*=}"
    [[ "$line" == *=* && "$value" =~ ^[A-Za-z0-9/+=._-]{8,200}$ ]] || { echo "The credentials file has a line that is not access_key_id=... or secret_access_key=... (values are not printed)." >&2; return 1; }
    case "$key" in access_key_id) OFF_AKID="$value" ;; secret_access_key) OFF_SECRET="$value" ;; *) echo "The credentials file has an unknown key '$key'." >&2; return 1 ;; esac
  done < "$file"
  [[ -n "$OFF_AKID" && -n "$OFF_SECRET" ]] || { echo 'The credentials file needs both access_key_id= and secret_access_key=.' >&2; return 1; }
}

conf_get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }
load_conf() {
  local state="$1" conf="$1/config/offsite.conf"
  [[ -f "$conf" && ! -L "$conf" ]] || { echo 'The off-site copy is not set up: bash scripts/offsite.sh on --endpoint ... (docs/OPERATOR_INSTALL.md, "Off-site copy").' >&2; return 1; }
  OFF_ENDPOINT="$(conf_get "$conf" ENDPOINT)" OFF_BUCKET="$(conf_get "$conf" BUCKET)" OFF_REGION="$(conf_get "$conf" REGION)" OFF_RATE="$(conf_get "$conf" MAX_RATE)"
  valid_endpoint "$OFF_ENDPOINT" && valid_bucket "$OFF_BUCKET" && valid_region "$OFF_REGION" && valid_rate "$OFF_RATE" || { echo "$conf is not valid; run offsite.sh on again." >&2; return 1; }
  read_credentials "$state/config/offsite.credentials"
}

# ---------------------------------------------------------------- the bucket (rclone)
need_rclone() {
  command -v rclone >/dev/null 2>&1 || { echo 'rclone is not installed. Install it (apt install rclone, or https://rclone.org/install/) and run this again.' >&2; return 1; }
  local v; v="$(rclone version 2>/dev/null | sed -n '1s/^rclone v\([0-9]*\)\.\([0-9]*\).*/\1 \2/p')"
  [[ -n "$v" ]] || { echo 'rclone version could not be read.' >&2; return 1; }
  set -- $v
  (($1 > 1 || $2 >= 60)) || { echo "rclone $1.$2 is too old (1.60 or newer is needed)." >&2; return 1; }
}
make_work() {
  [[ -z "$WORK" ]] || return 0
  local base="${1:-${TMPDIR:-/tmp}}"
  WORK="$(mktemp -d "$base/.offsite-work.XXXXXX")"
}
# Runs rclone against the remote called offsite. The credentials reach it through the environment of a subshell, so they are on no
# command line and not in the environment of any other command. Its error text goes to $RC_ERR with the credentials taken out.
rc() {
  local status=0 errf="$WORK/rclone.err" text
  (
    export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=true
    if [[ -n "${WAREHOUSE_OFFSITE_TEST_DIR:-}" ]]; then
      export RCLONE_CONFIG_OFFSITE_TYPE=local
    else
      export RCLONE_CONFIG_OFFSITE_TYPE=s3 RCLONE_CONFIG_OFFSITE_PROVIDER=Other RCLONE_CONFIG_OFFSITE_ENDPOINT="$OFF_ENDPOINT" \
        RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID="$OFF_AKID" RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="$OFF_SECRET" RCLONE_CONFIG_OFFSITE_ENV_AUTH=false
      [[ -z "$OFF_REGION" ]] || export RCLONE_CONFIG_OFFSITE_REGION="$OFF_REGION"
    fi
    exec rclone "$@" ${OFF_RATE:+--bwlimit "${OFF_RATE}M"} --retries "$RC_RETRIES" --low-level-retries "$RC_LL_RETRIES" --contimeout "$RC_CONTIMEOUT" --timeout "$RC_TIMEOUT" -q 8>&- 9>&-
  ) 2>"$errf" || status=$?
  text="$(grep -v '^[[:space:]]*$' "$errf" 2>/dev/null | tail -n 1 | cut -c1-300 || true)"
  [[ -z "$OFF_SECRET" ]] || text="${text//"$OFF_SECRET"/***}"
  [[ -z "$OFF_AKID" ]] || text="${text//"$OFF_AKID"/***}"
  RC_ERR="$text"
  return "$status"
}
remote_root() {
  if [[ -n "${WAREHOUSE_OFFSITE_TEST_DIR:-}" ]]; then
    [[ "$WAREHOUSE_OFFSITE_TEST_DIR" == /* ]] || die 'WAREHOUSE_OFFSITE_TEST_DIR must be an absolute path.'
    printf 'offsite:%s/%s\n' "${WAREHOUSE_OFFSITE_TEST_DIR%/}" "$OFF_BUCKET"
  else
    printf 'offsite:%s\n' "$OFF_BUCKET"
  fi
}
# BASE: this key's set in the bucket.
set_base() { BASE="$(remote_root)/warehouse-offsite/k-$(backup_key_fingerprint "$BACKUP_KEY")"; }
# LISTING: the "size path" lines of a remote folder (empty when it does not exist yet). Not called inside $(...), so that RC_ERR, the
# reason of a failure, reaches the caller's message.
remote_list() {
  LISTING=''
  if rc lsf -R --files-only --format sp --separator ' ' "$@" > "$WORK/list.out"; then LISTING="$(cat -- "$WORK/list.out")"; rm -f -- "$WORK/list.out"; return 0; fi
  rm -f -- "$WORK/list.out"
  [[ "${RC_ERR,,}" == *"not found"* || "${RC_ERR,,}" == *"directory"*"found"* ]] && return 0
  return 1
}

# ---------------------------------------------------------------- status file
status_file() { printf '%s/config/offsite.last\n' "$1"; }
# write_status STATE ok|failed MESSAGE [key=value ...]: last_success_epoch moves only on ok (a verified upload).
write_status() {
  local state="$1" result="$2" message="$3" file now prev success deep tmp; shift 3
  file="$(status_file "$state")"; now="$(date +%s)"
  prev="$(cat -- "$file" 2>/dev/null || true)"
  success="$(sed -n 's/^last_success_epoch=//p' <<<"$prev" | head -n 1)"; success="${success:-0}"
  [[ "$result" != ok ]] || success="$now"
  tmp="$(mktemp "$file.XXXXXX")"
  {
    printf 'result=%s\nfinished_utc=%s\nfinished_epoch=%s\nlast_success_epoch=%s\n' "$result" "$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ)" "$now" "$success"
    printf 'message=%s\n' "$(printf '%s' "$message" | tr '\r\n' '  ' | cut -c1-400)"
    (($#)) && printf '%s\n' "$@"
  } > "$tmp"
  chmod 600 "$tmp"; mv -f -- "$tmp" "$file"
}

# ---------------------------------------------------------------- manifest
MANIFEST_HEADER=warehouse-offsite-manifest-v1
manifest_mac() { backup_hmac "$BACKUP_KEY" warehouse-offsite-manifest-v1 < "$1"; }
# The object name of a one-file tar (given by its SHA-256): an HMAC, so the provider cannot test a guess about a file's content.
object_id() { backup_hmac "$BACKUP_KEY" warehouse-offsite-object-v1 <<<"$1"; }
# read_manifest FILE_ENCRYPTED NAME OUT: decrypt, check the signature and the header, leave the plain manifest in OUT.
read_manifest() {
  local enc="$1" name="$2" out="$3" body="$3.body" last mac
  backup_decrypt "$BACKUP_KEY" < "$enc" > "$out" 2>/dev/null || { echo "The manifest of $name does not decrypt with this backup key." >&2; return 1; }
  last="$(tail -n 1 -- "$out")"
  [[ "$last" =~ ^mac\ ([0-9a-f]{64})$ ]] || { echo "The manifest of $name is not valid (no signature)." >&2; return 1; }
  mac="${BASH_REMATCH[1]}"
  head -n -1 -- "$out" > "$body"
  [[ "$(manifest_mac "$body")" == "$mac" ]] || { echo "The manifest of $name does not match the backup key (changed in the bucket, or made with another key)." >&2; return 1; }
  [[ "$(sed -n 1p "$body")" == "$MANIFEST_HEADER" && "$(sed -n 2p "$body")" == "backup $name" ]] || { echo "The manifest of $name is for another backup or format." >&2; return 1; }
  mv -f -- "$body" "$out"
}
# Calls CMD MODE SIZE ID PATH for each file line of a plain manifest.
valid_relpath() { [[ -n "$1" && "$1" != /* && "$1" != */ && "$1" != *$'\n'* && "$1" != ".." && "$1" != ../* && "$1" != */../* && "$1" != */.. && "$1" != . && "$1" != ./* && "$1" != */./* ]]; }

# object_ok FILE ID [TAR]: the downloaded FILE is what its name says (decrypt, hash the tar, HMAC); the tar is left in TAR when given.
object_ok() {
  local file="$1" id="$2" tar="${3:-}" sum
  if [[ -n "$tar" ]]; then
    backup_decrypt "$BACKUP_KEY" < "$file" > "$tar" 2>/dev/null || { echo "Object ${id:0:12}... does not decrypt." >&2; return 1; }
    sum="$(sha256sum < "$tar" | cut -d' ' -f1)" || return 1
  else
    sum="$(backup_decrypt "$BACKUP_KEY" < "$file" 2>/dev/null | sha256sum | cut -d' ' -f1)" || { echo "Object ${id:0:12}... does not decrypt." >&2; return 1; }
  fi
  [[ "$(object_id "$sum")" == "$id" ]] || { echo "Object ${id:0:12}... in the bucket is not what its name says (changed or damaged)." >&2; return 1; }
}
# At most N at the same time, and never more than the host has processors.
jobs_for() { local n; n="$(nproc 2>/dev/null || echo 1)"; [[ "$n" =~ ^[1-9][0-9]*$ ]] || n=1; ((n < $1)) || n="$1"; printf '%s\n' "$n"; }
# make_batches LIST BYTES FILES: splits LIST ("<id> <size> ..." lines) into $WORK/batch/0000001 and so on, each with at most BYTES (a larger
# file goes alone) and at most FILES lines.
make_batches() {
  rm -rf -- "$WORK/batch" && mkdir -- "$WORK/batch" || return 1
  OUT_DIR="$WORK/batch" LC_ALL=C awk -v bytes="$2" -v files="$3" '
    out != "" && (n >= files || sum + $2 > bytes) { close(out); out = "" }
    out == "" { out = sprintf("%s/%07d", ENVIRON["OUT_DIR"], ++k); n = 0; sum = 0 }
    { print > out; n++; sum += $2 }' "$1"
}
# get_objects BATCH DIR N: downloads the objects of a batch into DIR, N at the same time. A file already whole in DIR is not fetched again.
# rclone says nothing about an object that is not there, so the caller looks whether each file has arrived, whatever this returns.
get_objects() {
  awk '{ print $1 }' "$1" > "$WORK/get.list" || return 1
  rc copy "$BASE/objects" "$2" --files-from-raw "$WORK/get.list" --no-traverse --transfers "$3" --checkers "$3"
}

# check_listed MANIFEST: every object a plain manifest names is in the bucket with the size it should have. One listing, no download.
check_listed() {
  remote_list "$BASE/objects" || { echo "Could not list the bucket: ${RC_ERR:-no detail}" >&2; return 1; }
  printf '%s\n' "$LISTING" > "$WORK/objects.list" || return 1
  LC_ALL=C awk '
    stage == 1 { have[$2] = $1 ""; next }
    $1 == "F" {
      path = $0; for (i = 0; i < 4; i++) path = substr(path, index(path, " ") + 1)
      if (!($4 in have)) { print "Missing in the bucket: " path > "/dev/stderr"; bad++ }
      else if (have[$4] != sprintf("%.0f", $3 + 16)) { print "Wrong size in the bucket: " path > "/dev/stderr"; bad++ }
    }
    END { if (bad) { print bad " problem(s) in the copy in the bucket." > "/dev/stderr"; exit 1 } }' stage=1 "$WORK/objects.list" stage=2 "$1"
}

# read_back LIST [STOP_AT]: downloads the objects of LIST ("<id> <size>" lines) in batches and checks each against its own name. The good ids go
# to $WORK/read.ok and the damaged ones to $WORK/read.bad, each problem to standard error; READ_DONE counts the good ones. No new batch is
# started once this process is STOP_AT seconds old (0: no limit). Returns non-zero when there was a problem.
read_back() {
  local list="$1" stop_at="${2:-0}" jobs batch why w n id size pid bad=0
  local -a pids
  [[ -s "$list" ]] || return 0
  jobs="$(jobs_for 4)"
  make_batches "$list" "$READ_BATCH" 200 || { echo 'The check could not be prepared.' >&2; return 1; }
  for batch in "$WORK/batch"/*; do
    ((stop_at == 0 || SECONDS < stop_at)) || break
    rm -rf -- "$WORK/in" "$WORK"/ok.? "$WORK"/bad.? && mkdir -- "$WORK/in" || return 1
    why='it is not there'
    get_objects "$batch" "$WORK/in" 8 || why="${RC_ERR:-no detail}"
    pids=()
    for ((w = 0; w < jobs; w++)); do
      (
        n=0; bad=0; : > "$WORK/ok.$w"; : > "$WORK/bad.$w"
        while read -r id size; do
          ((n++ % jobs == w)) || continue
          if [[ ! -f "$WORK/in/$id" ]]; then echo "Could not download object ${id:0:12}...: $why" >&2; bad=1
          elif object_ok "$WORK/in/$id" "$id"; then printf '%s\n' "$id" >> "$WORK/ok.$w"
          else printf '%s\n' "$id" >> "$WORK/bad.$w"; bad=1; fi
        done < "$batch"
        exit "$bad"
      ) 8>&- 9>&- &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" || bad=1; done
    READ_DONE=$((READ_DONE + $(cat -- "$WORK"/ok.? | wc -l)))
    cat -- "$WORK"/ok.? >> "$WORK/read.ok"; cat -- "$WORK"/bad.? >> "$WORK/read.bad"
    index_checkpoint
  done
  rm -rf -- "$WORK/in" "$WORK/batch" "$WORK"/ok.? "$WORK"/bad.?
  return "$bad"
}

# ---------------------------------------------------------------- the record of what is in the bucket (config/offsite.index)
# One line per file of the backup last sent: "<sha256 in the signed list> <size>:<time>:<inode>:<birth> <mode> <size of the tar> <object> <state>
# <first seen> <last read back> <path>", signed with the backup key. State: S sent and not read back yet, F found in the bucket and not read back
# yet, K read back and good, X read back and damaged (sent again by the next run). It saves the packing of files that have not changed and is
# never needed for a restore: without it, or when its signature, the key or the bucket is another, every file is packed and checked again.
INDEX_HEADER=warehouse-offsite-index-v1
INDEX_SAVED=0
index_where() { printf '%s %s\n' "$OFF_ENDPOINT" "$BASE" | sha256sum | cut -d' ' -f1; }
# index_load STATE OUT: the lines of a record that is ours and belongs to this bucket; nothing otherwise.
index_load() {
  local file="$1/config/offsite.index" out="$2" last
  : > "$out" || return 1
  [[ -f "$file" && ! -L "$file" ]] || return 0
  last="$(tail -n 1 -- "$file" | tr -d '\0')"
  [[ "$last" =~ ^mac\ [0-9a-f]{64}$ ]] || return 0
  head -n -1 -- "$file" > "$out.body" || return 1
  if [[ "$last" == "mac $(backup_hmac "$BACKUP_KEY" "$INDEX_HEADER" < "$out.body")" && "$(sed -n 1p "$out.body")" == "$INDEX_HEADER" \
     && "$(sed -n 2p "$out.body")" == "at $(index_where)" ]]; then tail -n +3 -- "$out.body" > "$out" || return 1; fi
  rm -f -- "$out.body"
}
# index_save STATE: writes the record from what this run knows: the unchanged files, those packed so far, and for those it has not come to yet
# the line of the last record; with the result of every read-back so far. $WORK/index.body is the same without the signature.
index_save() {
  local state="$1" tmp
  LC_ALL=C awk -v now="$(date +%s)" -v header="$INDEX_HEADER" -v at="$(index_where)" '
    BEGIN { print header; print "at " at }
    stage == 1 { ok[$1] = 1; next }
    stage == 2 { bad[$1] = 1; next }
    {
      path = $0; for (i = 0; i < 8; i++) path = substr(path, index(path, " ") + 1)
      if (path in written) next
      written[path] = 1; state = $6; last = $8 ""
      if ($5 in bad) state = "X"; else if ($5 in ok) { state = "K"; last = now "" }
      print $1, $2, $3, $4, $5, state, $7, last, path
    }' stage=1 "$WORK/read.ok" stage=2 "$WORK/read.bad" stage=3 "$WORK/index.known" "$WORK/index.new" "$WORK/index.old" > "$WORK/index.next" || return 1
  mv -f -- "$WORK/index.next" "$WORK/index.body" || return 1
  tmp="$(mktemp "$state/config/offsite.index.XXXXXX")" || return 1
  { cat -- "$WORK/index.body" && printf 'mac %s\n' "$(backup_hmac "$BACKUP_KEY" "$INDEX_HEADER" < "$WORK/index.body")"; } > "$tmp" \
    && chmod 600 "$tmp" && mv -f -- "$tmp" "$state/config/offsite.index" || { rm -f -- "$tmp"; return 1; }
}
# Once a minute during a run: a run that is killed loses no more than that.
index_checkpoint() {
  [[ -n "$INDEX_STATE" ]] && ((SECONDS - INDEX_SAVED >= 60)) || return 0
  INDEX_SAVED=$SECONDS
  index_save "$INDEX_STATE" || echo 'Warning: config/offsite.index could not be written; files already sent are packed again by the next run.' >&2
}

# ---------------------------------------------------------------- upload
# The newest backup directory that authenticates (signature and list; not the whole tree, which backup.sh and the verify did).
newest_backup() {
  local state="$1" d
  while IFS= read -r d; do
    if BACKUP_TREE=skip WAREHOUSE_BACKUP_KEY_FILE="$state/config/backup.key" backup_authenticate "$d" false >/dev/null 2>&1; then printf '%s\n' "$d"; return 0; fi
  done < <(find "$state/backups" -mindepth 1 -maxdepth 1 -type d -name 'warehouse-????????T??????Z' -print | LC_ALL=C sort -r)
  return 1
}

# plan_upload STATE DIR: which files of the backup are known to be in the bucket, and which have to be packed. A file is known only when
# everything agrees with the last record: the signed list of this backup gives the same SHA-256; size, time, mode, inode and birth of the file are
# the same (a night links an unchanged file, and copies a file anew when its content or its attributes changed); and the bucket lists its object
# with the size it should have. Anything else, a file system that keeps no birth time included, is packed and checked. The change time cannot
# stand in for the birth time: every night's link to a file, and every old backup that is removed, changes it. And without either, the number
# of an inode that was freed and given out again could hide a file of which only the attributes changed.
# Leaves $WORK/body (the manifest lines of folders and known files), index.known, pack.list ("<sha256|-> <stamp> <mode> <path>" lines) and
# index.old (the last record's lines of the files to pack).
plan_upload() {
  local state="$1" dir="$2" list f kind
  index_load "$state" "$WORK/index.all" || return 1
  for f in body index.known index.new index.old pack.list read.ok read.bad; do : > "$WORK/$f" || return 1; done
  # The time of birth comes from stat: find's %B@ is no real one where find does not ask statx for it (findutils 4.9, Ubuntu 24.04).
  ( cd -- "$dir" || exit 1
    for kind in f d; do
      find . -mindepth 1 -type "$kind" -printf '%P\0' | LC_ALL=C xargs -0 -r stat --printf "$kind %a %s:%.9Y:%i:%.9W %n\n" -- || exit 1
    done ) | LC_ALL=C sort -t ' ' -k 4 > "$WORK/found" || return 1
  list="$dir/storage.manifest"; [[ -f "$list" ]] || list=/dev/null
  OUT_DIR="$WORK" LC_ALL=C awk '
    function rest(n,  i, s) { s = $0; for (i = 0; i < n; i++) s = substr(s, index(s, " ") + 1); return s }
    BEGIN { d = ENVIRON["OUT_DIR"]; body = d "/body"; known = d "/index.known"; pack = d "/pack.list"; old = d "/index.old" }
    stage == 1 { record[rest(8)] = $0; next }
    stage == 2 { have[$2] = $1 ""; next }
    stage == 3 { signed[substr($0, 67)] = substr($0, 1, 64); next }
    stage == 4 { signed["storage/" substr($0, 67)] = substr($0, 1, 64); next }
    {
      path = rest(3)
      if (length($2) < 3 || length($2) > 4) { print "The mode of " path " cannot be recorded." > "/dev/stderr"; failed = 1; exit }
      if ($1 == "d") { print "D " $2 " " path > body; next }
      sum = (path in signed) ? signed[path] : "-"
      if (path in record) {
        split(record[path], r, " "); split($3, stamp, ":")
        if (sum != "-" && r[1] == sum && r[2] == $3 && r[3] == $2 && stamp[4] ~ /^[1-9][0-9.]*$/ && r[6] ~ /^[SFK]$/ &&
            (r[5] in have) && have[r[5]] == sprintf("%.0f", r[4] + 16)) {
          print "F " $2 " " r[4] " " r[5] " " path > body; print record[path] > known; next
        }
        print record[path] > old
      }
      print sum " " $3 " " $2 " " path > pack
    }
    END { if (failed) exit 1 }' stage=1 "$WORK/index.all" stage=2 "$WORK/objects.list" stage=3 "$dir/SHA256SUMS" stage=4 "$list" stage=5 "$WORK/found"
}

cmd_run() {
  local state dir name plain size id sum path mode line stamp signed state_ seen last_read rest
  local count sent=0 sent_bytes=0 largest need free started daily=no budget left behind oldest note=''
  state="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1
  . "$ROOT/scripts/operator-lock.sh"
  [[ "$(conf_get "$state/config/offsite.conf" ENABLED)" == yes ]] || { echo 'The off-site copy is off.' >&2; exit 0; }
  fail() { write_status "$state" failed "$1" "${@:2}" || true; echo "Off-site copy failed: $1" >&2; exit 1; }
  # One upload at a time, under a lock of its own (config/offsite.lock, descriptor 8). A second one is not a failure: it leaves the first alone.
  exec 8>"$state/config/offsite.lock"
  if ! flock -w 5 8; then
    echo "An upload ($(sed -n 1p "$state/config/offsite.uploading" 2>/dev/null || true)) is still running; this one was not started." >&2; exit 75
  fi
  load_conf "$state" || fail "settings or credentials are not usable (see the message above)"
  need_rclone || fail 'rclone is not usable on this host'
  backup_key_load "$state/config/backup.key" || fail 'the backup key is not usable'
  backup_escrow_ok "$state" || fail "the backup key copy is not confirmed (${BACKUP_ESCROW_PROBLEM}); without the key the off-site copy cannot be opened: bash scripts/backup-key-escrow.sh show"
  [[ ! -e "/proc/$$/fd/9" || ! "/proc/$$/fd/9" -ef "$state/config/operator.lock" ]] || daily=yes
  operator_lock_or_inherited "$state" 2>/dev/null || fail 'another operator command holds the lock'
  dir="${1:-}"
  if [[ -z "$dir" ]]; then dir="$(newest_backup "$state")" || fail 'there is no backup that authenticates'; fi
  dir="${dir%/}"; name="$(basename -- "$dir")"
  [[ "$name" =~ ^warehouse-[0-9]{8}T[0-9]{6}Z$ && -d "$dir" && ! -L "$dir" ]] || fail "not a backup directory: $dir"
  BACKUP_TREE=skip WAREHOUSE_BACKUP_KEY_FILE="$state/config/backup.key" backup_authenticate "$dir" false >/dev/null 2>&1 || fail "$name does not authenticate; it was not uploaded"
  # The operator lock is needed only to choose the backup. A first upload runs for many hours, and the night's backup, an upgrade and the
  # checker's repairs must not wait for it: from here on the run holds its own lock only. The mark names the backup, and while the lock is
  # held the pruning keeps that one (scripts/watch.mjs, offsiteUpload). `flock -u` frees the daily pass's lock as well (one open file, inherited
  # as descriptor 9): the off-site copy is the last step of the pass, which does nothing afterwards that needs it.
  MARKER="$state/config/offsite.uploading"
  { printf '%s\n' "$name" && { [[ "$daily" == no ]] || printf 'daily\n'; }; } > "$MARKER" || fail "could not write $MARKER"
  flock -u 9; exec 9>&-
  # A run that was killed (SIGKILL, power loss) left its staging folder: a packed file and the plain manifest. Under this run's lock
  # no other run uses one, so this script's own leftovers are removed: folders only (find does not follow a link), owned by this user.
  find "$state/backups" -mindepth 1 -maxdepth 1 -type d -name '.offsite-work.??????' -user "$(id -u)" -exec rm -rf -- {} + \
    || fail "could not remove an earlier run's staging folder in $state/backups"
  find "$state/config" -mindepth 1 -maxdepth 1 -type f -name 'offsite.index.??????' -user "$(id -u)" -exec rm -f -- {} + || true
  # Room for the staging: the largest file is packed and encrypted there at once (twice its size), with the manifest and 64 MiB to spare.
  largest="$(find "$dir" -type f -printf '%s\n' | LC_ALL=C sort -n | tail -n 1)"
  need=$(( ${largest:-0} * 2 + 67108864 ))
  free="$(df -B1 --output=avail -- "$state/backups" | tail -n 1 | tr -d ' ')"
  if [[ "$free" =~ ^[0-9]+$ ]] && ((free < need)); then
    fail "not enough free space in $state/backups to prepare the upload: about $((need / 1048576)) MiB are needed (twice the largest file of $name plus 64 MiB), $((free / 1048576)) MiB are free"
  fi
  make_work "$state/backups"
  set_base
  started="$(date +%s)"

  remote_list "$BASE/objects" || fail "could not list the bucket: ${RC_ERR:-no detail} (check the credentials and the network)"
  printf '%s\n' "$LISTING" > "$WORK/objects.list" || fail 'could not write the list of the bucket'
  [[ -z "$(LC_ALL=C find "$dir" -mindepth 1 -name $'*\n*' -print -quit)" ]] || fail "a file name with a line break in $name cannot be sent"
  plan_upload "$state" "$dir" || fail "could not work out which files of $name are new"
  INDEX_STATE="$state"; INDEX_SAVED=$SECONDS
  local -A have=() was=()
  while read -r size id; do [[ -z "$id" ]] || have[$id]="$size"; done < "$WORK/objects.list"
  while read -r _ _ _ _ id state_ seen last_read _; do
    # A damaged object is sent again: as if it were not there.
    if [[ "$state_" == X ]]; then unset "have[$id]"; else was[$id]="$state_ $seen $last_read"; fi
  done < "$WORK/index.old"

  while IFS= read -r line <&4; do
    signed="${line%% *}"; rest="${line#* }"; stamp="${rest%% *}"; rest="${rest#* }"; mode="${rest%% *}"; path="${rest#* }"
    valid_relpath "$path" || fail "an unusable file name in $name"
    [[ -f "$dir/$path" && ! -L "$dir/$path" ]] || fail "$path in $name is not a plain file"
    # --no-unquote: the name is taken as it is (GNU tar would otherwise read a backslash in it as an escape and miss the file).
    tar --xattrs --xattrs-include='user.*' --format=posix --pax-option=delete=atime,delete=ctime --numeric-owner --owner=0 --group=0 \
      --no-recursion --no-unquote -C "$dir" -cf "$WORK/file.tar" -- "$path" || fail "could not pack $path"
    sum="$(sha256sum < "$WORK/file.tar" | cut -d' ' -f1)"; size="$(stat -c %s -- "$WORK/file.tar")"
    id="$(object_id "$sum")"
    # The record says "unchanged" by the signed list, so a file that is not what that list says is sent as it is and never becomes known.
    [[ "$signed" == - || "$(sha256sum < "$dir/$path" | cut -d' ' -f1)" == "$signed" ]] || signed=-
    if [[ -z "${have[$id]:-}" || "${have[$id]}" != "$((size + 16))" ]]; then
      backup_encrypt "$BACKUP_KEY" < "$WORK/file.tar" > "$WORK/file.enc" || fail "could not encrypt $path"
      rc copyto "$WORK/file.enc" "$BASE/objects/$id" || fail "the bucket refused the upload of a file: ${RC_ERR:-no detail} (credentials, quota or network)"
      have[$id]="$((size + 16))"; sent=$((sent + 1)); sent_bytes=$((sent_bytes + size + 16))
      rm -f -- "$WORK/file.enc"
      was[$id]="S ${EPOCHSECONDS:-$(date +%s)} 0"
    fi
    printf 'F %s %s %s %s\n' "$mode" "$size" "$id" "$path" >> "$WORK/body"
    printf '%s %s %s %s %s %s %s\n' "$signed" "$stamp" "$mode" "$size" "$id" "${was[$id]:-F ${EPOCHSECONDS:-$(date +%s)} 0}" "$path" >> "$WORK/index.new"
    index_checkpoint
  done 4< "$WORK/pack.list"
  rm -f -- "$WORK/file.tar"
  count="$(LC_ALL=C grep -ac '^F ' "$WORK/body" || true)"
  ((count > 0)) || fail "$name holds no file"
  # Every file and folder of the backup has its line: nothing was passed over.
  [[ "$(wc -l < "$WORK/body")" == "$(wc -l < "$WORK/found")" && "$count" == "$(LC_ALL=C grep -ac '^f ' "$WORK/found" || true)" ]] || fail "the list of $name is not complete; nothing was recorded in the bucket"
  # The key can be replaced while a long upload runs; its set in the bucket belongs to the old one then.
  line=''; IFS= read -r line < "$state/config/backup.key" || true
  [[ "${line%$'\r'}" == "$BACKUP_KEY" ]] || fail 'the backup key was replaced during the upload; the next run sends everything under the new key'
  plain="$WORK/manifest.plain"
  { printf '%s\nbackup %s\nkey %s\n' "$MANIFEST_HEADER" "$name" "$(backup_key_fingerprint "$BACKUP_KEY")"; cat -- "$WORK/body"; } > "$plain.body" || fail 'could not write the manifest'
  { cat -- "$plain.body" && printf 'mac %s\n' "$(manifest_mac "$plain.body")"; } > "$plain" || fail 'could not write the manifest'
  # The manifest goes up last: it is what makes the backup exist in the bucket.
  backup_encrypt "$BACKUP_KEY" < "$plain" > "$WORK/manifest.enc" || fail 'could not encrypt the manifest'
  rc copyto "$WORK/manifest.enc" "$BASE/backups/$name.manifest" || fail "the bucket refused the manifest: ${RC_ERR:-no detail}"

  # Check what is in the bucket against what was sent.
  rc cat "$BASE/backups/$name.manifest" > "$WORK/manifest.back" || fail "the manifest could not be read back: ${RC_ERR:-no detail}"
  cmp -s -- "$WORK/manifest.back" "$WORK/manifest.enc" || fail 'the manifest in the bucket is not the one that was sent'
  unchecked() { fail "the copy in the bucket did not check: $(head -n 2 "$WORK/verify.err" | tr '\n' ' ')"; }
  check_listed "$plain.body" 2> "$WORK/verify.err" || unchecked
  # Every file sent and not read back yet (by this run or by one that was stopped), whatever time it takes.
  index_save "$state" || fail 'config/offsite.index could not be written'
  LC_ALL=C awk 'NR > 2 && $6 == "S" { print $5, $4 }' "$WORK/index.body" > "$WORK/read.list"
  read_back "$WORK/read.list" 2> "$WORK/verify.err" || unchecked
  # Then the old files, those not read for the longest time first: a seventh of all, and any that comes within a week of the 30 days, as far as
  # the night's share of time goes (and no closer than 10 minutes to the end of the time the daily pass gives this run). The next night goes
  # on with the ones after them.
  budget="${WAREHOUSE_OFFSITE_READ_SECS:-$(conf_get "$state/config/compose.env" WAREHOUSE_OFFSITE_READ_SECS || true)}"
  [[ "$budget" =~ ^(0|[1-9][0-9]{0,4})$ ]] || budget="$READ_SECS"
  if [[ "${WAREHOUSE_OFFSITE_LIMIT_SECS:-}" =~ ^[1-9][0-9]{0,5}$ ]]; then
    left=$((WAREHOUSE_OFFSITE_LIMIT_SECS - SECONDS - 600)); ((left >= budget)) || budget="$left"
  fi
  if ((budget > 0)); then
    index_save "$state" || fail 'config/offsite.index could not be written'
    LC_ALL=C awk -v started="$started" 'NR > 2 && ($6 == "F" || ($6 == "K" && $8 + 0 < started + 0)) { print $8, $7, $5, $4 }' "$WORK/index.body" \
      | LC_ALL=C sort -n -k 1,1 -k 2,2 | awk -v most="$(((count + 6) / 7))" -v late="$(($(date +%s) - (READ_DAYS - 7) * 86400))" \
        'NR <= most || ($1 > 0 ? $1 : $2) + 0 < late + 0 { print $3, $4 }' > "$WORK/read.list"
    read_back "$WORK/read.list" "$((SECONDS + budget))" 2> "$WORK/verify.err" || unchecked
  fi
  index_save "$state" || fail 'config/offsite.index could not be written'
  read -r behind oldest < <(LC_ALL=C awk -v now="$(date +%s)" -v days="$READ_DAYS" '
    NR > 2 { age = now - ($8 > 0 ? $8 : $7); if (age > days * 86400) late++; if (age > most) most = age }
    END { printf "%d %d\n", late, most / 86400 }' "$WORK/index.body") || fail 'config/offsite.index could not be read'
  ((behind == 0)) || note="; $behind files were not read back in the last $READ_DAYS days"

  # Retention, then the objects nothing keeps.
  local problem=''
  problem="$(apply_retention "$state" "$name" 2>&1)" || true
  local -a facts=("backup=$name" "files=$count" "files_sent=$sent" "bytes_sent=$sent_bytes" "files_read=$READ_DONE" "read_behind=$behind" "read_oldest_days=$oldest")
  write_status "$state" ok "uploaded $name ($count files, $sent new, $((sent_bytes / 1048576)) MiB sent, $READ_DONE read back)$note${problem:+; WARNING: $problem}" "${facts[@]}"
  if [[ -n "$problem" ]]; then
    write_status "$state" failed "uploaded $name and checked it, but the clean-up of old backups in the bucket failed: $problem" "${facts[@]}"
    # The upload stands (last_success_epoch moved by the first write); the alert is for the clean-up.
    echo "Off-site copy: $problem" >&2
    exit 1
  fi
  echo "Off-site copy of $name done: $count files, $sent new."
}

# Removes the manifests the retention does not keep, then the old objects no kept manifest names. Prints the problem and returns
# non-zero when it could not do that safely; it deletes nothing unless every kept manifest was read.
apply_retention() {
  local state="$1" current="$2" listing names kept n id line size drop count=0
  local -A used=()
  remote_list "$BASE/backups" || { echo "could not list the backups in the bucket: ${RC_ERR:-no detail}"; return 1; }
  listing="$LISTING"
  names="$(sed -n 's/^[0-9]* \(warehouse-[0-9]\{8\}T[0-9]\{6\}Z\)\.manifest$/\1/p' <<<"$listing")"
  kept="$(keep_list <<<"$names")"
  grep -qx "$current" <<<"$kept" || { echo "the retention would not keep the backup just made ($current); nothing removed"; return 1; }
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    rc cat "$BASE/backups/$n.manifest" > "$WORK/k.enc" || { echo "could not read the kept backup $n: $RC_ERR; nothing removed"; return 1; }
    read_manifest "$WORK/k.enc" "$n" "$WORK/k.plain" 2>"$WORK/k.err" || { echo "$(head -n 1 "$WORK/k.err"); nothing removed"; return 1; }
    while IFS= read -r line; do
      [[ "$line" =~ ^F\ [0-7]{3,4}\ [0-9]+\ ([0-9a-f]{64})\  ]] && used[${BASH_REMATCH[1]}]=1
    done < "$WORK/k.plain"
    count=$((count + 1))
  done <<<"$kept"
  ((count > 0 && ${#used[@]} > 0)) || { echo 'no kept backup names any object; nothing removed'; return 1; }
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    grep -qx "$n" <<<"$kept" || rc deletefile "$BASE/backups/$n.manifest" || { echo "could not remove the old backup $n: $RC_ERR"; return 1; }
  done <<<"$names"
  : > "$WORK/drop.list"
  while read -r size id; do :; done < /dev/null
  rc lsf --files-only --min-age "$GC_MIN_AGE" "$BASE/objects" > "$WORK/old.list" 2>/dev/null || { echo "could not list the old objects: $RC_ERR"; return 1; }
  while IFS= read -r id; do
    [[ "$id" =~ ^[0-9a-f]{64}$ && -z "${used[$id]:-}" ]] && printf '%s\n' "$id" >> "$WORK/drop.list"
  done < "$WORK/old.list"
  if [[ -s "$WORK/drop.list" ]]; then
    rc delete "$BASE/objects" --files-from "$WORK/drop.list" || { echo "could not remove old files: $RC_ERR"; return 1; }
  fi
}

# ---------------------------------------------------------------- fetch (restore side)
# object_holds_only TAR PATH: the one-file tar holds exactly one member, a plain file named PATH (PATH is a checked relative path with
# no line break, valid_relpath), so unpacking it writes nothing else. The names are listed literally (not with GNU tar's default
# escapes, which depend on the locale: a backslash or a Gujarati name would not compare), and the "x" after the listing keeps a
# trailing line break of a member name from being dropped by $(...); a second member or a name with a line break gives more lines.
object_holds_only() {
  local tar="$1" path="$2" names verbose
  names="$(tar --quoting-style=literal -tf "$tar"; printf x)" || return 1
  [[ "$names" == "$path"$'\n'x ]] || return 1
  verbose="$(tar --quoting-style=literal -tvf "$tar")" || return 1
  [[ "${verbose:0:1}" == - && "$verbose" != *$'\n'* ]]
}
# A fetch builds the backup in DEST/.offsite-fetch: tree/ (the files that are done), done.list (their "<id> <size>:<time> <path>" lines, written once
# the files are on the disk), in/ (objects downloaded and not opened yet) and work/. What a break leaves there is used by the next fetch into the
# same folder, also when that one asks for another backup: a file whose object the new list names is not fetched again.
# stamps DIR: "<size>:<time> <path>" of the files whose paths below DIR are on standard input, each ended by a NUL.
stamps() { (cd -- "$1" && LC_ALL=C xargs -0 -r stat --printf '%s:%.9Y %n\n' --); }
# At the end of a fetch that did not finish. Nothing done and nothing downloaded, or a damaged object before anything was done: nothing to keep.
fetch_leave() {
  if [[ ! -s "$PART/done.list" ]] && { ((FETCH_DROP)) || [[ -z "$(find "$PART/in" -type f -print -quit 2>/dev/null)" ]]; }; then
    rm -rf -- "$PART"
  else
    echo "What was fetched so far is kept in $PART ($(wc -l < "$PART/done.list") files). Run the same command again and only what is missing is fetched; to give up, delete that folder." >&2
  fi
}
cmd_fetch() {
  local part batch jobs why w pid all done_now files
  local -a pids
  local endpoint='' bucket='' region='' cred='' keyfile='' dest='' want='' reserve=0 names listing name n line mode size id path total largest missing need free
  while (($#)); do
    case "$1" in
      --endpoint) endpoint="${2:-}"; shift 2 ;; --bucket) bucket="${2:-}"; shift 2 ;; --region) region="${2:-}"; shift 2 ;;
      --credentials-file) cred="${2:-}"; shift 2 ;; --backup-key) keyfile="${2:-}"; shift 2 ;; --dest) dest="${2:-}"; shift 2 ;;
      --backup) want="${2:-}"; shift 2 ;; --reserve-copies) reserve="${2:-}"; shift 2 ;; *) die "Unknown option for fetch: $1" ;;
    esac
  done
  [[ -n "$endpoint" && -n "$bucket" && -n "$cred" && -n "$keyfile" && -n "$dest" ]] || die 'fetch needs --endpoint, --bucket, --credentials-file, --backup-key and --dest.'
  [[ "$reserve" =~ ^[0-9]$ ]] || die '--reserve-copies must be a whole number from 0 to 9.'
  valid_endpoint "$endpoint" && valid_bucket "$bucket" && valid_region "$region" || die 'The endpoint, bucket or region is not valid.'
  [[ "$dest" == /* && -d "$dest" && ! -L "$dest" ]] || die "--dest must be an existing absolute folder: $dest"
  OFF_ENDPOINT="$endpoint" OFF_BUCKET="$bucket" OFF_REGION="$region" OFF_RATE=''
  read_credentials "$cred" || exit 1
  need_rclone || exit 1
  backup_key_load "$keyfile" || exit 1
  part="$dest/.offsite-fetch"
  if [[ -e "$part" || -L "$part" ]]; then
    [[ -d "$part" && ! -L "$part" && "$(stat -c %u -- "$part")" == "$(id -u)" ]] || die "$part is not a folder of this user. Remove it and run this again."
  else mkdir -- "$part"; fi
  exec 8>"$part/lock"
  flock -n 8 || die "Another fetch into $dest is running."
  PART="$part"; WORK="$part/work"
  rm -rf -- "$WORK"; mkdir -- "$WORK"
  mkdir -p -- "$PART/in" "$PART/tree"; : >> "$PART/done.list"
  set_base
  remote_list "$BASE/backups" || die "Could not list the bucket: ${RC_ERR:-no detail}"
  listing="$LISTING"
  names="$(sed -n 's/^[0-9]* \(warehouse-[0-9]\{8\}T[0-9]\{6\}Z\)\.manifest$/\1/p' <<<"$listing" | LC_ALL=C sort)"
  [[ -n "$names" ]] || die 'The bucket holds no backup made with this backup key.'
  if [[ -n "$want" ]]; then
    grep -qx -- "$want" <<<"$names" || die "No backup $want in the bucket. Available: $(tr '\n' ' ' <<<"$names")"
    name="$want"
  else
    name="$(tail -n 1 <<<"$names")"
  fi
  rc cat "$BASE/backups/$name.manifest" > "$WORK/m.enc" || die "Could not download the manifest of $name: $RC_ERR"
  read_manifest "$WORK/m.enc" "$name" "$WORK/m.plain" || exit 1
  [[ ! -e "$dest/$name" ]] || die "$dest/$name already exists."
  # The list, line by line, before anything is written: folders and files, each with a path that stays inside the folder.
  while IFS= read -r line <&4; do
    case "$line" in
      D\ *)
        [[ "$line" =~ ^D\ ([0-7]{3,4})\ (.+)$ ]] || die 'The manifest has a folder line that is not valid.'
        valid_relpath "${BASH_REMATCH[2]}" || die 'The manifest names an unusable path.'
        printf '%s\0' "${BASH_REMATCH[2]}" >&5; printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" >&6 ;;
      F\ *)
        [[ "$line" =~ ^F\ ([0-7]{3,4})\ ([0-9]+)\ ([0-9a-f]{64})\ (.+)$ ]] || die 'The manifest has a file line that is not valid.'
        size="${BASH_REMATCH[2]}" id="${BASH_REMATCH[3]}" path="${BASH_REMATCH[4]}"
        valid_relpath "$path" || die 'The manifest names an unusable path.'
        printf '%s %s %s\n' "$id" "$size" "$path" >&7 ;;
    esac
  done 4< "$WORK/m.plain" 5> "$WORK/dirs.z" 6> "$WORK/dirs.mode" 7> "$WORK/want.list"
  all="$(wc -l < "$WORK/want.list")"
  # What an earlier fetch left: a file counts when it was recorded for this very object and is still as it was then. Everything else goes.
  find "$PART/tree" -type d -exec chmod u+rwx {} +
  find "$PART/tree" -mindepth 1 ! -type f ! -type d -exec rm -f -- {} +
  find "$PART/tree" -mindepth 1 -type f -printf '%P\0' | stamps "$PART/tree" > "$WORK/there.list" || die "Could not read what an earlier fetch left in $PART."
  OUT_DIR="$WORK" LC_ALL=C awk '
    function rest(n,  i, s) { s = $0; for (i = 0; i < n; i++) s = substr(s, index(s, " ") + 1); return s }
    BEGIN { d = ENVIRON["OUT_DIR"]; keep = d "/keep.list"; todo = d "/todo.list"; drop = d "/drop.list"; printf "" > keep; printf "" > todo; printf "" > drop }
    stage == 1 { recorded[rest(2)] = $1 " " $2; next }
    stage == 2 { there[rest(1)] = $1 ""; next }
    {
      path = rest(2)
      if ((path in there) && (path in recorded) && recorded[path] == $1 " " there[path]) { print recorded[path] " " path > keep; good[path] = 1 }
      else print > todo
    }
    END { for (path in there) if (!(path in good)) print path > drop }' \
    stage=1 "$PART/done.list" stage=2 "$WORK/there.list" stage=3 "$WORK/want.list" || die "Could not compare what an earlier fetch left in $PART."
  tr '\n' '\0' < "$WORK/drop.list" | (cd -- "$PART/tree" && xargs -0 -r rm -f --)
  find "$PART/tree" -mindepth 1 -type d -empty -delete
  find "$PART/in" -mindepth 1 -maxdepth 1 -printf '%f\n' | awk 'stage == 1 { need[$1] = 1; next } !($1 in need)' stage=1 "$WORK/todo.list" stage=2 - > "$WORK/stale.list"
  while IFS= read -r id; do rm -rf -- "${PART:?}/in/$id"; done < "$WORK/stale.list"
  mv -f -- "$WORK/keep.list" "$PART/done.list"
  # Room, before anything is downloaded: what is missing of the backup (the sizes in the manifest), the largest object twice while it is checked and
  # unpacked, 1 GiB to spare, and the copies of the backup the caller still makes afterwards (--reserve-copies).
  read -r total largest < <(awk '{ t += $2; if ($2 > m) m = $2 } END { printf "%.0f %.0f\n", t, m }' "$WORK/want.list")
  read -r missing < <(awk '{ t += $2 } END { printf "%.0f\n", t }' "$WORK/todo.list")
  need=$(( missing + total * reserve + largest * 2 + 1073741824 ))
  free="$(df -B1 --output=avail -- "$dest" | tail -n 1 | tr -d ' ')"
  if [[ "$free" =~ ^[0-9]+$ ]] && ((free < need)); then
    die "Refusing: rebuilding $name$([[ $reserve == 0 ]] || echo ' and restoring from it') needs about $((need / 1048576)) MiB in $dest, but only $((free / 1048576)) MiB are free. Free space there, or use a larger disk. Nothing was downloaded."
  fi
  done_now="$(wc -l < "$PART/done.list")"
  ((done_now == 0)) || echo "$done_now of the $all files of $name are here from an earlier fetch; the others are fetched now." >&2
  (cd -- "$PART/tree" && xargs -0 -r mkdir -p -- < "$WORK/dirs.z")
  jobs="$(jobs_for 8)"
  if [[ -s "$WORK/todo.list" ]]; then
    make_batches "$WORK/todo.list" "$FETCH_BATCH" 1000 || die "Could not prepare the fetch in $PART."
    for batch in "$WORK/batch"/*; do
      rm -f -- "$WORK"/got.? "$WORK"/bad.? "$WORK"/tar.?
      why='it is not there'
      get_objects "$batch" "$PART/in" 16 || why="${RC_ERR:-no detail}"
      pids=()
      for ((w = 0; w < jobs; w++)); do
        (
          n=0; : > "$WORK/got.$w"; : > "$WORK/bad.$w"; tar="$WORK/tar.$w"
          while IFS= read -r line; do
            ((n++ % jobs == w)) || continue
            id="${line%% *}"; path="${line#* }"; path="${path#* }"
            if [[ ! -f "$PART/in/$id" ]]; then
              echo "Could not download object ${id:0:12}...: $why" >&2; printf 'gone %s\n' "$path" >> "$WORK/bad.$w"; continue
            fi
            if ! object_ok "$PART/in/$id" "$id" "$tar"; then
              # Good after all when nothing is written: then it was the room that ran out, not the copy that is damaged.
              if object_ok "$PART/in/$id" "$id" 2>/dev/null; then printf 'unpack %s\n' "$path" >> "$WORK/bad.$w"; continue; fi
              rm -f -- "$PART/in/$id"; printf 'damaged %s\n' "$path" >> "$WORK/bad.$w"; continue
            fi
            object_holds_only "$tar" "$path" || { rm -f -- "$PART/in/$id"; printf 'other %s\n' "$path" >> "$WORK/bad.$w"; continue; }
            [[ "$path" != */* || -d "$PART/tree/${path%/*}" ]] || mkdir -p -- "$PART/tree/${path%/*}"
            tar --no-same-owner -p --xattrs --xattrs-include='user.*' -C "$PART/tree" -xf "$tar" || { printf 'unpack %s\n' "$path" >> "$WORK/bad.$w"; continue; }
            printf '%s %s\n' "$id" "$path" >> "$WORK/got.$w"
            rm -f -- "$PART/in/$id" "$tar"
          done < "$batch"
        ) 8>&- &
        pids+=("$!")
      done
      for pid in "${pids[@]}"; do wait "$pid" || die "A step of the fetch stopped before its end (no room left in $dest?). Run it again."; done
      line="$(cat -- "$WORK"/bad.? | LC_ALL=C grep -av '^gone ' | sed -n 1p || true)"
      path="${line#* }"
      case "$line" in
        '') ;;
        unpack\ *) die "Could not unpack $path (no room left in $dest?)." ;;
        *) # Not a break but a fault of the copy: this batch is not recorded, and the same list cannot be completed.
          FETCH_DROP=1
          [[ "$line" != other\ * ]] || die "An object in the bucket holds a different path than the manifest says ($path)."
          die "Restore from the bucket stopped at $path: this backup cannot be rebuilt whole. An earlier one may be (--backup warehouse-<utc>; a name that is not there lists those that are)." ;;
      esac
      # On the disk first, then on the list: after a power cut the list never names a file that is not whole.
      sync -f -- "$PART/tree"
      cat -- "$WORK"/got.? > "$WORK/got.list"
      cut -d ' ' -f 2- -- "$WORK/got.list" | tr '\n' '\0' | stamps "$PART/tree" > "$WORK/got.stamps" || die "Could not read back what was unpacked in $PART."
      LC_ALL=C awk '
        stage == 1 { stamp[substr($0, index($0, " ") + 1)] = $1 ""; next }
        { path = substr($0, index($0, " ") + 1); if (path in stamp) print $1 " " stamp[path] " " path }' stage=1 "$WORK/got.stamps" stage=2 "$WORK/got.list" >> "$PART/done.list"
      done_now="$(wc -l < "$PART/done.list")"
      line="$(cat -- "$WORK"/bad.? | sed -n 1p)"
      [[ -z "$line" ]] || die "Restore from the bucket stopped at ${line#* }: it could not be downloaded ($why)."
      ((done_now >= all)) || echo "Fetched $done_now of $all files." >&2
    done
  fi
  # Nothing is missing, and nothing is there that the list does not name.
  files="$(find "$PART/tree" -type f -printf x | wc -c)"
  [[ "$files" == "$all" && "$(wc -l < "$PART/done.list")" == "$all" ]] || die "The rebuilt backup holds $files files where its list names $all. Run it again."
  # Folder modes last (a folder made read-only must not stop the files going into it), the widest first.
  while IFS= read -r mode; do
    LC_ALL=C awk -v mode="$mode" '$1 == mode { print substr($0, index($0, " ") + 1) }' "$WORK/dirs.mode" | tr '\n' '\0' | (cd -- "$PART/tree" && xargs -0 -r chmod "$mode" --) || die "Could not set the folder modes in $PART."
  done < <(cut -d ' ' -f 1 -- "$WORK/dirs.mode" | LC_ALL=C sort -rnu)
  chmod 700 -- "$PART/tree"
  mv -T -- "$PART/tree" "$dest/$name"
  part="$PART"; PART='' WORK=''
  rm -rf -- "$part"
  printf '%s\n' "$dest/$name"
}

# ---------------------------------------------------------------- on / off / status / list / verify
cmd_on() {
  local state endpoint='' bucket='' region='' cred='' rate='' conf probe tmp content got read_err
  state="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1
  conf="$state/config/offsite.conf"
  while (($#)); do
    case "$1" in
      --endpoint) endpoint="${2:-}"; shift 2 ;; --bucket) bucket="${2:-}"; shift 2 ;; --region) region="${2:-}"; shift 2 ;;
      --credentials-file) cred="${2:-}"; shift 2 ;; --max-rate) rate="${2:-}"; shift 2 ;; *) die "Unknown option for on: $1" ;;
    esac
  done
  if [[ -z "$endpoint$bucket$cred" && -f "$conf" ]]; then
    # on again, same bucket and credentials as before.
    load_conf "$state" || exit 1
    endpoint="$OFF_ENDPOINT" bucket="$OFF_BUCKET" region="${region:-$OFF_REGION}" rate="${rate:-$OFF_RATE}"; cred="$state/config/offsite.credentials"
  fi
  [[ -n "$endpoint" && -n "$bucket" && -n "$cred" ]] || die 'Usage: bash scripts/offsite.sh on --endpoint URL --bucket NAME --credentials-file FILE [--region R] [--max-rate MB/S]'
  valid_endpoint "$endpoint" || die 'Check failed (endpoint): it must be an https:// address (plain http is accepted only to this host).'
  valid_bucket "$bucket" || die 'Check failed (bucket): not a valid bucket name.'
  valid_region "$region" || die 'Check failed (region): letters, digits and "-" only.'
  valid_rate "$rate" || die 'Check failed (max rate): a whole number of MB per second.'
  read_credentials "$cred" || die 'Check failed (credentials file).'
  OFF_ENDPOINT="$endpoint" OFF_BUCKET="$bucket" OFF_REGION="$region" OFF_RATE="$rate"
  need_rclone || exit 1
  backup_key_load "$state/config/backup.key" || exit 1
  backup_escrow_ok "$state" || die "Check failed (backup key copy): ${BACKUP_ESCROW_PROBLEM}. The copy in the bucket is encrypted with the backup key and cannot be opened without it: bash scripts/backup-key-escrow.sh show"
  make_work
  # The check gives up on an endpoint it cannot reach after about 10 seconds a request (the nightly run keeps rclone's usual patience).
  RC_RETRIES=1 RC_LL_RETRIES=1 RC_CONTIMEOUT=10s RC_TIMEOUT=60s
  probe="warehouse-offsite/test/$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  content="warehouse-offsite-test $(date -u +%Y-%m-%dT%H:%M:%SZ) $RANDOM$RANDOM"
  printf '%s\n' "$content" > "$WORK/probe"
  rc copyto "$WORK/probe" "$(remote_root)/$probe" || die "Check failed (write): the bucket refused a test object: ${RC_ERR:-no detail}. Check the endpoint, bucket name, region and that the key may write."
  got='' read_err='it differs'
  if rc cat "$(remote_root)/$probe" > "$WORK/probe.back"; then got="$(cat -- "$WORK/probe.back")"; else read_err="${RC_ERR:-no detail}"; fi
  if [[ "$got" != "$content" ]]; then rc deletefile "$(remote_root)/$probe" || true; die "Check failed (read): the test object could not be read back: $read_err."; fi
  if [[ -z "${WAREHOUSE_OFFSITE_TEST_DIR:-}" ]] && command -v curl >/dev/null 2>&1; then
    # Anonymous request for the test object (path style, then the bucket's own host). A public bucket is refused where it can be told.
    for url in "${endpoint%/}/$bucket/$probe" "https://$bucket.${endpoint#https://}/$probe"; do
      code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$url" 2>/dev/null || true)"
      if [[ "$code" == 200 ]]; then rc deletefile "$(remote_root)/$probe" || true; die 'Check failed (public bucket): anyone can read objects in this bucket. The copy is encrypted, but a facility bucket must be private; switch off public access at the provider and run this again.'; fi
    done
  fi
  rc deletefile "$(remote_root)/$probe" || die "Check failed (delete): the test object could not be removed: ${RC_ERR:-no detail}. The key needs permission to delete (the retention removes old backups)."
  # Stored: credentials 0600 first, then the settings (the settings file holds nothing secret).
  tmp="$(mktemp "$state/config/offsite.credentials.XXXXXX")"
  printf 'access_key_id=%s\nsecret_access_key=%s\n' "$OFF_AKID" "$OFF_SECRET" > "$tmp"; chmod 600 "$tmp"; mv -f -- "$tmp" "$state/config/offsite.credentials"
  tmp="$(mktemp "$conf.XXXXXX")"
  printf 'ENABLED=yes\nENDPOINT=%s\nBUCKET=%s\nREGION=%s\nMAX_RATE=%s\nENABLED_EPOCH=%s\n' "$endpoint" "$bucket" "$region" "$rate" "$(date +%s)" > "$tmp"
  chmod 600 "$tmp"; mv -f -- "$tmp" "$conf"
  echo "Off-site copy is on: bucket $bucket at $endpoint. The check wrote, read and removed a test object."
  echo "Keep, with the copy of the backup key, the endpoint, the bucket name and a copy of the credentials: a lost-host restore needs all four."
  echo "The file $cred you gave me can be deleted now (a copy is kept in $state/config/offsite.credentials, mode 0600)."
  echo "The first upload can take long: run bash scripts/offsite.sh run once by hand; the nightly backup then sends only what is new."
}
cmd_off() {
  local state conf tmp
  state="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1
  conf="$state/config/offsite.conf"
  [[ -f "$conf" && ! -L "$conf" ]] || { echo 'The off-site copy is already off (never set up).'; return 0; }
  tmp="$(mktemp "$conf.XXXXXX")"
  sed 's/^ENABLED=.*/ENABLED=no/' "$conf" > "$tmp"; chmod 600 "$tmp"; mv -f -- "$tmp" "$conf"
  echo 'Off-site copy is off. The bucket and what it holds are untouched; bash scripts/offsite.sh on turns it on again.'
  [[ ! -e "$state/config/offsite.credentials" ]] || echo "The bucket credentials stay in $state/config/offsite.credentials (mode 0600, never in a backup) so that on works again; delete that file if you will not turn the copy on again, and keep your own copy away from the host for a lost-host restore."
}
cmd_status() {
  local state conf last
  state="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1
  conf="$state/config/offsite.conf"; last="$(status_file "$state")"
  if [[ ! -f "$conf" ]]; then echo 'Off-site copy: not set up (off by default).'; return 0; fi
  echo "Off-site copy: $([[ "$(conf_get "$conf" ENABLED)" == yes ]] && echo on || echo off)"
  echo "Endpoint: $(conf_get "$conf" ENDPOINT)"; echo "Bucket: $(conf_get "$conf" BUCKET)"
  echo "Region: $(conf_get "$conf" REGION)"; echo "Max rate (MB/s): $(conf_get "$conf" MAX_RATE)"
  if [[ -f "$state/config/offsite.lock" ]] && ! ( flock -n -s 8 ) 8< "$state/config/offsite.lock"; then echo "An upload is running now: $(sed -n 1p "$state/config/offsite.uploading" 2>/dev/null || true)"; fi
  if [[ -f "$last" ]]; then
    sed -n 's/^result=/Last result: /p;s/^finished_utc=/Last run: /p;s/^backup=/Last backup uploaded: /p;s/^files=/Files: /p;s/^files_sent=/Files sent in that run: /p;s/^bytes_sent=/Bytes sent in that run: /p;s/^files_read=/Files read back in that run: /p;s/^read_oldest_days=/Days since the file read back longest ago was read: /p;s/^message=/Message: /p' "$last"
    echo "Last verified upload: $(date -u -d "@$(sed -n 's/^last_success_epoch=//p' "$last" | head -n 1)" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo never)"
  else echo 'No upload has run yet.'; fi
}
open_bucket() {
  STATE_FOR_BUCKET="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1
  load_conf "$STATE_FOR_BUCKET" || exit 1
  need_rclone || exit 1
  backup_key_load "$STATE_FOR_BUCKET/config/backup.key" || exit 1
  make_work
  set_base
}
cmd_list() {
  open_bucket
  remote_list "$BASE/backups" || die "Could not list the bucket: ${RC_ERR:-no detail}"
  sed -n 's/^\([0-9]*\) \(warehouse-[0-9]\{8\}T[0-9]\{6\}Z\)\.manifest$/\2/p' <<<"$LISTING" | LC_ALL=C sort
}
cmd_verify() {
  local deep=no name='' listing
  while (($#)); do case "$1" in --deep) deep=all; shift ;; warehouse-*) name="$1"; shift ;; *) die "Unknown option for verify: $1" ;; esac; done
  open_bucket
  remote_list "$BASE/backups" || die "Could not list the bucket: ${RC_ERR:-no detail}"
  listing="$LISTING"
  if [[ -z "$name" ]]; then name="$(sed -n 's/^[0-9]* \(warehouse-[0-9]\{8\}T[0-9]\{6\}Z\)\.manifest$/\1/p' <<<"$listing" | LC_ALL=C sort | tail -n 1)"; fi
  [[ -n "$name" ]] || die 'The bucket holds no backup made with this backup key.'
  rc cat "$BASE/backups/$name.manifest" > "$WORK/v.enc" || die "Could not download the manifest of $name: $RC_ERR"
  read_manifest "$WORK/v.enc" "$name" "$WORK/v.plain" || exit 1
  check_listed "$WORK/v.plain" || exit 1
  if [[ "$deep" == all ]]; then
    awk '$1 == "F" { print $4, $3 }' "$WORK/v.plain" > "$WORK/read.list"
    read_back "$WORK/read.list" || die 'The copy in the bucket is not whole (messages above).'
  fi
  echo "$name in the bucket checks out ($([[ $deep == all ]] && echo "every object read back and checked" || echo "all objects present with the right size"))."
}

case "${1:-}" in
  on) shift; cmd_on "$@" ;;
  off) cmd_off ;;
  status) cmd_status ;;
  run) shift; cmd_run "$@" ;;
  list) cmd_list ;;
  verify) shift; cmd_verify "$@" ;;
  fetch) shift; cmd_fetch "$@" ;;
  keep-list) keep_list ;;
  mark-failed) # internal: scripts/watch-daily.sh, when it had to stop a run (time limit) that could not record its own end
    shift; state="$(. "$ROOT/scripts/operator-lock.sh"; operator_state)" || exit 1; write_status "$state" failed "${*:-the run was stopped}" ;;
  *) die 'Usage: bash scripts/offsite.sh on|off|status|run [BACKUP_DIR]|list|verify [--deep] [NAME]|keep-list|fetch ...   (see the header of this file)' ;;
esac
