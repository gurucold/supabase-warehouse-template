#!/usr/bin/env bash
# Sourced by scripts/restore.sh and scripts/restore-host.sh (WH-759): the last step of a restore. The users of the restored database are
# those of the backup, so a person who was switched off, lowered or taken off a customer since then has the old rights again.
# Nothing here changes the restored database, and no failure here fails the restore: it is finished when this runs.
# The nightly proof of a backup (scripts/verify-restore.sh) does not use this file.

# restore_backup_time BACKUP: when the backup was made, in the time of this computer.
restore_backup_time() {
  local raw utc
  raw="$(sed -n 's/^created_at_utc=//p' "$1/metadata.txt" 2>/dev/null | head -n 1)"
  if [[ "$raw" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})[0-9]{2}Z$ ]]; then
    utc="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}"
    date -d "$utc UTC" '+%d-%m-%Y %H:%M %Z' 2>/dev/null || printf '%s UTC\n' "$utc"
  else
    echo 'the time of the backup'
  fi
}

# restore_users_text BACKUP: what the operator has to do.
restore_users_text() {
  printf 'Users are as they were at %s. Check the list of users and again switch off, lower or remove whom you changed since.\n' "$(restore_backup_time "$1")"
  printf 'Everybody was signed out and signs in once more; what waits unsent on a phone is kept and is sent after its owner signs in.\n'
}

RESTORE_USERS_CONTAINER=''
# Takes the container on the replaced database away again; scripts/restore.sh calls it on every way out. The directory stays as it is.
restore_users_cleanup() {
  [[ -n "$RESTORE_USERS_CONTAINER" ]] || return 0
  docker stop -t 60 "$RESTORE_USERS_CONTAINER" >/dev/null 2>&1 || true
  docker rm -f -v "$RESTORE_USERS_CONTAINER" >/dev/null 2>&1 || true
  RESTORE_USERS_CONTAINER=''
}

# restore_users_read_replaced DIRECTORY OUT: the users of the database a restore set aside, read by a server of its own in a container
# without a network. The image is the one the restore has just proved the backup with. The server reads only and is stopped in order, so
# the directory stays good for the way back. It gets no password, and the image refuses to make a new database without one, so an
# empty directory stays empty. Fails when the server does not start on it (a damaged database, or one of another PostgreSQL version).
restore_users_read_replaced() {
  local directory="$1" out="$2" image i ready=false status=0
  image="$(bash "$ROOT/scripts/db-image.sh")" || return 1
  RESTORE_USERS_CONTAINER="warehouse-replaced-db-$(openssl rand -hex 6)"
  docker run -d --pull missing --name "$RESTORE_USERS_CONTAINER" --label purpose=warehouse-replaced-db --network none --memory 512m --cpus 1 \
    --tmpfs /var/lib/postgresql:size=16m -v "$directory:/var/lib/postgresql/data" -e PGDATA=/var/lib/postgresql/data -e POSTGRES_USER=supabase_admin \
    "$image" postgres -c listen_addresses= -c autovacuum=off -c default_transaction_read_only=on -c shared_buffers=32MB -c jit=off >/dev/null 2>&1 \
    || { restore_users_cleanup; return 1; }
  for ((i = 0; i < 60; i++)); do
    if docker exec "$RESTORE_USERS_CONTAINER" pg_isready -q -U supabase_admin -d postgres >/dev/null 2>&1; then ready=true; break; fi
    [[ "$(docker inspect --format '{{.State.Running}}' "$RESTORE_USERS_CONTAINER" 2>/dev/null || true)" == true ]] || break
    sleep 2
  done
  if [[ "$ready" == true ]]; then
    docker exec -i "$RESTORE_USERS_CONTAINER" psql -X -qAt -v ON_ERROR_STOP=1 -v "hidden=$HIDDEN_SIGNS" -U supabase_admin -d postgres \
      < "$ROOT/scripts/restore-users.sql" > "$out" 2>/dev/null || status=1
  else
    status=1
  fi
  restore_users_cleanup
  # A facility has at least one user: no line at all means that nothing was read.
  ((status == 0)) && [[ -s "$out" ]]
}

# restore_users_differences BEFORE NOW: one line for each person who is not the same in the two lists.
restore_users_differences() {
  LC_ALL=C awk -F'\t' '
    FILENAME == ARGV[1] { before[$1] = $0; next }
    {
      seen[$1] = 1
      if (!($1 in before)) { printf "  %s (%s): %s, %s; was not in the replaced database\n", $2, $3, $4, $5; next }
      split(before[$1], b, "\t"); text = ""
      if ($4 != b[4]) text = text "; now " $4 ", before the restore " b[4]
      if ($5 != b[5]) text = text "; role now " $5 ", before the restore " b[5]
      if ($6 != b[6]) text = text "; customers now " $7 ", before the restore " b[7]
      if (text != "") printf "  %s (%s): %s\n", $2, $3, substr(text, 3)
    }
    END { for (id in before) if (!(id in seen)) { split(before[id], b, "\t"); printf "  %s (%s): added after the backup and gone now (%s, %s)\n", b[2], b[3], b[4], b[5] } }
  ' "$1" "$2"
}

# restore_users_compare REPLACED_DIRECTORY SCRATCH: names the people who differ. `db_psql` is the restored database (scripts/restore.sh).
restore_users_compare() {
  local before="$2/users-before.txt" now="$2/users-now.txt" differences
  if db_psql -d postgres -At -v "hidden=$HIDDEN_SIGNS" < "$ROOT/scripts/restore-users.sql" > "$now" 2>/dev/null && [[ -s "$now" ]] \
    && restore_users_read_replaced "$1" "$before" && differences="$(restore_users_differences "$before" "$now")"; then
    if [[ -n "$differences" ]]; then
      printf 'Compared with the replaced database, these users are not as they were before the restore:\n%s\n' "$differences"
    else
      echo 'Compared with the replaced database, every user has the state, role and customers of before the restore.'
    fi
  else
    echo 'The replaced database could not be read for a comparison: go through the whole list of users.'
  fi
}
