#!/usr/bin/env bash
# Rebuild a lost installation on a new host from one of its warehouse-backup-v5 or -v6
# backups: the same instance identity, origin, keys, users and data, as at the
# moment of the backup. It never runs setup (which would mint a new identity):
# it creates a new state directory from the backup's own compose.env and
# instance.json, rewriting only the three state-path lines (and adding the
# per-role database passwords a backup made before them lacks), and then hands
# over to scripts/restore.sh --relocated for the database and storage replay. A
# central sign-in key file (public/central-jwks.json), the letterhead image (public/letterhead.jpg or .png) and a tunnel credential
# in the backup are put back as well.
#
#   npm run db:restore-host -- --state-dir /srv/warehouse/acme --backup-key KEYFILE --yes [--images DIR] BACKUP
#
# --images DIR is a copy of the lost host's <state>/images folder (scripts/build-images.sh writes the images it builds or pulls
# there; it is not part of a backup, but scripts/backup-usb.sh copies it to the drive beside its archives). Without the option, an
# `images` folder next to BACKUP is used, which is where the drive has it. The tarballs that its
# build record (image-recipes.sha256) names are loaded with `docker load` and the record adopted before the restore starts,
# so the db, storage, functions and PDF images are not built again (a build needs Docker Hub, Debian, npm and Chrome for Testing to answer). A tarball
# that does not load is reported and that image is built as usual. Images that are pulled, not built, are pulled as usual.
# A loaded image runs on the rebuilt host with every secret, so the folder must be proven genuine like a backup: its
# SHA256SUMS.hmac, made by build-images.sh with the backup key, is checked with the key passed as --backup-key (backup_authenticate)
# before anything is loaded. A folder named with --images that does not authenticate stops the restore before anything is
# created; one found next to the backup is ignored (with the reason). With --allow-unsigned (no key to check with) saved images
# are not used at all: the images are built as usual. When this checkout is exactly at a release tag, the images the saved ones do not
# cover are pulled by digest from the release (build-images.sh --from-release, as setup.sh does) before restore.sh runs, and only an
# image the release did not publish for this recipe is built; restore.sh itself is unchanged and builds whatever is still missing.
#
# BACKUP is a backup directory, or a `.tar` or encrypted `.tar.enc` archive
# written by backup-usb.sh (its `.sha256` and `.hmac` files must sit next to it;
# an archive without a `.hmac` is unpacked only with --allow-unsigned). The archive is one self-contained tar of the backup
# folder (scripts/backup-archive.sh), encrypted with the backup key unless the operator typed --no-encrypt: this script is all
# that is needed to rebuild a host from a drive alone, key copy in hand. A v6 archive is read as follows: the checksum and
# signature of the archive, the decryption, the safety listing of every member, the unpacking with the stored files' attributes,
# then the signature of the unpacked backup, its file list and its storage.manifest against the tree (backup_authenticate).
# KEYFILE is the operator's copy of the lost installation's config/backup.key:
# the signature is checked with it before anything in the backup is read, and an
# encrypted archive cannot be opened without it. --allow-unsigned is only for a
# lost backup key (then --backup-key is left out and nothing proves the backup
# genuine). Backup formats v5 and v6 are accepted; an older format is refused, and so is a backup made on the earlier
# supabase/postgres image (scripts/backup-image.sh). A backup
# whose signature file is missing is refused while --backup-key is given. Nothing
# outside the new state is changed; the source backup is only read. A v6 backup keeps the object storage as a
# tree with its extended attributes (content type, cache control): the archive is unpacked with tar --xattrs and
# rsync is needed on the host.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# usage [0]: with 0 (an explicit --help) the text goes to standard output and the exit status is 0; otherwise it is an error.
usage_text='Usage: npm run db:restore-host -- --state-dir ABSOLUTE_NEW_STATE --backup-key KEYFILE --yes [--images DIR] BACKUP_DIR_OR_ARCHIVE   (--allow-unsigned instead of --backup-key: only for when the backup key is lost)
   or: npm run db:restore-host -- --state-dir ABSOLUTE_NEW_STATE --backup-key KEYFILE --yes --from-offsite --offsite-endpoint URL --offsite-bucket NAME --offsite-credentials FILE [--offsite-region R] [--backup warehouse-<utc>]'
usage() { if [[ "${1:-}" == 0 ]]; then echo "$usage_text"; exit 0; fi; echo "$usage_text" >&2; exit 1; }
die() { echo "$*" >&2; exit 1; }

state='' confirm=false source='' keyfile='' allow_unsigned=false images=''
from_offsite=false offsite_backup='' offsite_endpoint='' offsite_bucket='' offsite_region='' offsite_cred='' offsite_dir='' offsite_partial=false
while (($#)); do
  case "$1" in
    --state-dir) (($# > 1)) || usage; state="$2"; shift 2 ;;
    --backup-key) (($# > 1)) || usage; keyfile="$2"; shift 2 ;;
    --allow-unsigned) allow_unsigned=true; shift ;;
    --images) (($# > 1)) || usage; images="$2"; shift 2 ;;
    --yes) confirm=true; shift ;;
    --from-offsite) from_offsite=true; shift ;;
    --backup) (($# > 1)) || usage; offsite_backup="$2"; shift 2 ;;
    --offsite-endpoint) (($# > 1)) || usage; offsite_endpoint="$2"; shift 2 ;;
    --offsite-bucket) (($# > 1)) || usage; offsite_bucket="$2"; shift 2 ;;
    --offsite-region) (($# > 1)) || usage; offsite_region="$2"; shift 2 ;;
    --offsite-credentials) (($# > 1)) || usage; offsite_cred="$2"; shift 2 ;;
    -h|--help) usage 0 ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *) [[ -z "$source" ]] || usage; source="$1"; shift ;;
  esac
done
if [[ "$from_offsite" == true ]]; then
  [[ -n "$state" && -z "$source" && -n "$offsite_endpoint" && -n "$offsite_bucket" && -n "$offsite_cred" ]] || usage
  [[ "$allow_unsigned" != true && -n "$keyfile" ]] || die 'Refusing: the off-site copy is encrypted with the backup key, so --from-offsite needs --backup-key FILE (your copy of the lost installation'"'"'s config/backup.key) and cannot be used with --allow-unsigned.'
else
  [[ -n "$state" && -n "$source" && -z "$offsite_backup$offsite_endpoint$offsite_bucket$offsite_region$offsite_cred" ]] || usage
fi
[[ "$confirm" == true ]] || die 'Refusing: restore-host makes this host answer as the backed-up warehouse, with its identity and keys. Make sure the original host is permanently off, then pass --yes.'
((EUID != 0)) || die 'Run restore-host as the installation user (a member of the docker group), not as root.'
# shellcheck source=scripts/backup-key.sh
source "$ROOT/scripts/backup-key.sh"
# shellcheck source=scripts/restore-timing.sh
source "$ROOT/scripts/restore-timing.sh"
# shellcheck source=scripts/restore-users.sh
source "$ROOT/scripts/restore-users.sh"
restore_timing_start "$state" restore-host.sh
unset WAREHOUSE_BACKUP_KEY_FILE WAREHOUSE_STATE_DIR
if [[ -n "$keyfile" ]]; then
  backup_key_load "$keyfile" || exit 1
  export WAREHOUSE_BACKUP_KEY_FILE="$(realpath -e -- "$keyfile")"
elif [[ "$allow_unsigned" != true ]]; then
  die 'Refusing: restore-host needs the backup key of the lost installation (--backup-key FILE, your copy of its config/backup.key) to prove the backup is genuine. --allow-unsigned is only for when the backup key is lost: the backup is then used WITHOUT proof that it is genuine.'
fi

# The saved images: --images, else an `images` folder next to the backup. A saved-images folder is recognised by the build
# record build-images.sh keeps in it (image-recipes.sha256), and only the services that record names are loaded: some other
# folder of tarballs is never fed to docker load. A folder given with --images that is not one is refused; one found next to
# the backup is ignored.
is_saved_images() { [[ -d "$1" && ! -L "$1" && -f "$1/image-recipes.sha256" && ! -L "$1/image-recipes.sha256" ]]; }
images_named=false
if [[ -n "$images" ]]; then
  is_saved_images "$images" || die "--images must be a copy of the lost host's <state>/images folder (a directory with image-recipes.sha256 and one <service>.tar per image): $images"
  images="$(realpath -e -- "$images")"
  images_named=true
elif [[ -n "$source" ]]; then
  candidate="$(dirname -- "$source")/images"
  if is_saved_images "$candidate"; then images="$(realpath -e -- "$candidate")"; fi
fi
# Saved images are used only when the backup key proves them genuine (the signature build-images.sh made over their SHA256SUMS).
if [[ -n "$images" && "$allow_unsigned" == true ]]; then
  echo "Note: --allow-unsigned was given, so the saved images in $images are not used: nothing proves them genuine, and a loaded image runs with every secret of the rebuilt host. The images are built as usual." >&2
  images=''
elif [[ -n "$images" ]]; then
  if ! backup_authenticate "$images" false; then
    if [[ "$images_named" == true ]]; then
      die "Refusing: the saved images in $images do not authenticate with the backup key (message above). Use the images folder as build-images.sh wrote it (every file in it, and its SHA256SUMS and SHA256SUMS.hmac), or leave --images out to build the images."
    fi
    echo "Note: the saved images next to the backup ($images) do not authenticate with the backup key (message above), so they are not used. The images are built as usual." >&2
    images=''
  fi
fi

# 1. The new state: an absolute, symlink-free path outside the checkout that is
#    absent or empty, under a parent that belongs to this user.
[[ "$state" =~ ^/[A-Za-z0-9._/-]+$ && "$state" != */ ]] || die "The state directory must be an absolute path of letters, digits, '.', '_', '-' and '/': $state"
[[ "$(realpath -m -- "$state")" == "$state" && "$(realpath -ms -- "$state")" == "$state" ]] || die "The state directory must be a normalised path without symlinks: $state"
checkout="$(realpath -- "$ROOT")"
[[ "$state" != "$checkout" && "$state" != "$checkout"/* ]] || die 'The state directory must be outside this checkout.'
if [[ -e "$state" || -L "$state" ]]; then
  [[ -d "$state" && ! -L "$state" && -z "$(ls -A -- "$state")" ]] || die "Refusing: $state already exists and is not empty. restore-host only creates a new installation; to restore an existing one use npm run db:restore."
fi
parent="$(dirname -- "$state")"
[[ -d "$parent" && "$(stat -c %u -- "$parent")" == "$(id -u)" ]] || die "The parent directory $parent must exist and belong to you: sudo install -d -m 0755 -o \"\$(id -un)\" -g \"\$(id -gn)\" $parent"
# shellcheck source=scripts/require-node.sh
. "$ROOT/scripts/require-node.sh"
WAREHOUSE_STATE_DIR="$state" node "$ROOT/scripts/doctor.mjs" --host-preflight

# 2. The backup: an archive is checked against its .sha256 and unpacked next to
#    the new state (same filesystem, removed on any failure); a directory is read in place.
scratch=''
# What was fetched from the bucket stays when the run was broken off (the line, a signal, a power cut): the same command then goes on from there.
cleanup() {
  [[ -z "$scratch" ]] || rm -rf -- "$scratch"
  [[ -n "$offsite_dir" ]] || return 0
  if [[ "$offsite_partial" == true && -d "$offsite_dir" && -n "$(ls -A -- "$offsite_dir")" ]]; then
    echo "The part of the backup that was fetched is kept in $offsite_dir. Run the same command again to go on; to give up, delete that folder (it holds the facility's data)." >&2
  else rm -rf -- "$offsite_dir"; fi
}
trap cleanup EXIT
# --from-offsite: the backup is rebuilt from the bucket as an ordinary backup folder next to the new state (scripts/offsite.sh fetch decrypts
# each object with the backup key and checks it against its name), and everything below treats it as a folder given by hand: the
# signature, the list and the storage tree are checked against the backup key before anything is restored. The room needed is checked first:
# fetch reads the backup's size from its list and refuses before any download unless the free space holds the backup twice (the rebuilt folder,
# which is then moved into the new state, and the stored files restore.sh copies out of it) plus 1 GiB and the largest file twice.
if [[ "$from_offsite" == true ]]; then
  free_bytes="$(df -B1 --output=avail -- "$parent" | tail -n 1 | tr -d ' ')"
  echo "Fetching the backup from the bucket into $parent (the space needed is about twice the backup plus 1 GiB, checked before the download; free: $((${free_bytes:-0} / 1048576)) MiB)." >&2
  # One folder per new state, always the same, so that a fetch that was broken off is found again.
  offsite_dest="$parent/.restore-host-offsite.$(basename -- "$state")"
  if [[ -e "$offsite_dest" || -L "$offsite_dest" ]]; then
    [[ -d "$offsite_dest" && ! -L "$offsite_dest" && "$(stat -c %u -- "$offsite_dest")" == "$(id -u)" ]] || die "$offsite_dest is not a folder of this user. Remove it and run this again."
  else mkdir -m 700 -- "$offsite_dest"; fi
  offsite_dir="$offsite_dest"; offsite_partial=true
  trap 'offsite_partial=true; exit 129' HUP; trap 'offsite_partial=true; exit 130' INT; trap 'offsite_partial=true; exit 143' TERM
  # A run that was stopped after the fetch left the whole backup: it is used as it is (everything below checks it like any other folder).
  source=''
  while IFS= read -r whole; do
    if [[ -z "$source" && ( -z "$offsite_backup" || "$(basename -- "$whole")" == "$offsite_backup" ) ]]; then source="$whole"; else rm -rf -- "$whole"; fi
  done < <(find "$offsite_dir" -mindepth 1 -maxdepth 1 -type d -name 'warehouse-????????T??????Z' | LC_ALL=C sort -r)
  if [[ -n "$source" ]]; then
    echo "The backup $(basename -- "$source") is here already, fetched whole by an earlier run; it is not fetched again." >&2
  else
    fetch_args=(fetch --endpoint "$offsite_endpoint" --bucket "$offsite_bucket" --credentials-file "$offsite_cred" --backup-key "$keyfile" --dest "$offsite_dir" --reserve-copies 1)
    [[ -z "$offsite_region" ]] || fetch_args+=(--region "$offsite_region")
    [[ -z "$offsite_backup" ]] || fetch_args+=(--backup "$offsite_backup")
    source="$(bash "$ROOT/scripts/offsite.sh" "${fetch_args[@]}")" || die 'Could not rebuild the backup from the bucket (message above). Nothing was created.'
  fi
  offsite_partial=false   # from here on a refusal removes it (it may be the backup that is at fault), a break keeps it
fi
if [[ -f "$source" && ( "$source" == *.tar || "$source" == *.tar.enc ) ]]; then
  archive="$(realpath -e -- "$source")"
  file="$(basename -- "$archive")"
  name="${file%.enc}"; name="${name%.tar}"
  [[ "$name" =~ ^warehouse-[0-9]{8}T[0-9]{6}Z$ ]] || die "Not a backup archive name (warehouse-<utc>.tar or .tar.enc): $archive"
  [[ -f "$archive.sha256" ]] || die "Missing checksum file $archive.sha256; refusing an unverified archive."
  # The checksum record must be for this very archive: one record, naming the selected file,
  # holding the SHA-256 of the selected bytes. A record copied from another archive is refused.
  records="$(grep -c '' -- "$archive.sha256" || true)"
  record="$(head -n 1 -- "$archive.sha256")"
  [[ "$records" == 1 && -n "${record//[[:space:]]/}" ]] || die 'The checksum file must hold one record'
  # A copy that went through a Windows tool ends the record with CR LF. The signature covers the file
  # byte for byte, so it cannot be "fixed" here: say what is wrong instead of a name mismatch.
  [[ "$record" != *$'\r' ]] || die "The checksum file $file.sha256 has CRLF line endings; copy it again without converting it."
  [[ "$record" =~ ^([0-9a-fA-F]{64})\ [\ \*](.+)$ ]] || die "The checksum file $file.sha256 is not a '<sha256>  <name>' record."
  recorded_hash="${BASH_REMATCH[1]}"; recorded_name="${BASH_REMATCH[2]}"
  [[ "$recorded_name" == "$file" ]] || die "The checksum file names a different archive ($recorded_name)"
  actual_hash="$(sha256sum < "$archive" | cut -d' ' -f1)"
  [[ "${recorded_hash,,}" == "$actual_hash" ]] || die "The archive does not match $file.sha256; choose another backup."
  # The archive signature covers its checksum, so it is checked before the archive is opened.
  # Without one, nothing vouches for the archive until the backup inside it has been unpacked.
  if [[ -n "$BACKUP_KEY" && -e "$archive.hmac" ]]; then
    backup_check_archive "$archive" "$BACKUP_KEY" || die "Refusing: the signature of $file does not match the backup key. The archive was changed, or it belongs to another installation or an earlier key."
  elif [[ -n "$BACKUP_KEY" && "$file" == *.enc ]]; then
    die "Refusing: the encrypted archive $file has no signature file ($file.hmac); it cannot be trusted."
  elif [[ "$allow_unsigned" != true ]]; then
    die "Refusing: the archive $file has no signature file ($file.hmac), so it cannot be checked before it is unpacked. Copy the .hmac file from the drive together with the archive. An archive you packed yourself has none: for that pass --allow-unsigned as well (a signed backup inside it is still checked against the key)."
  fi
  # The unpacked backup is a second copy of the archive next to it (a decrypted .tar.enc is a third while it is being
  # unpacked), and the restore then copies the stored files once more into the new state. Check the room now, before
  # anything is written, and say what is needed.
  need_bytes=$(( $(stat -c %s -- "$archive") * 2 + 1073741824 ))
  free_bytes="$(df -B1 --output=avail -- "$parent" | tail -n 1 | tr -d ' ')"
  if [[ "$free_bytes" =~ ^[0-9]+$ ]] && ((free_bytes < need_bytes)); then
    die "Refusing: unpacking $file and restoring from it needs about $((need_bytes / 1048576)) MiB in $parent (twice the archive plus 1 GiB), but only $((free_bytes / 1048576)) MiB are free. Free space there, or use a larger disk. Nothing was created."
  fi
  scratch="$(mktemp -d -- "$parent/.restore-host.XXXXXX")"
  if [[ "$file" == *.enc ]]; then
    [[ -n "$BACKUP_KEY" ]] || die "An encrypted archive ($file) cannot be opened without --backup-key."
    backup_decrypt "$BACKUP_KEY" < "$archive" > "$scratch/$name.tar" || die "Could not decrypt $file with this backup key."
    archive="$scratch/$name.tar"
  fi
  # Only regular files and directories under <name>/, no absolute paths or '..'.
  # The member name is what follows the size, date and time of the listing, spaces included (a stored file's name may have them).
  bad="$(tar -tvf "$archive" | awk -v n="$name" '{ t = substr($1, 1, 1); p = $0; if (!sub(/^[^ ]+ +[^ ]+ +[0-9]+ +[0-9-]+ +[0-9:]+ /, "", p)) p = $NF } t != "-" && t != "d" { print; next } p != n && p != n "/" && index(p, n "/") != 1 { print; next } p ~ /(^|\/)\.\.(\/|$)/ { print }' | head -n 3)"
  [[ -z "$bad" ]] || die "Refusing an archive with unexpected entries: $bad"
  # --xattrs keeps the extended attributes of a v6 tree (content type and cache control of each stored file); -p keeps the
  # modes against the umask above, as restore.sh copies them on into data/storage.
  tar --no-same-owner -p --xattrs --xattrs-include='user.*' -xf "$archive" -C "$scratch"
  [[ "$file" != *.enc ]] || rm -f -- "$scratch/$name.tar"
  backup="$scratch/$name"
elif [[ -d "$source" && ! -L "$source" ]]; then
  backup="$(realpath -e -- "$source")"
  name="$(basename -- "$backup")"
  # The folder is copied into the new state, and restore.sh then copies the stored files once more into data/storage: twice its
  # size, and a gigabyte to spare. Checked before anything is written, as for an archive. A folder rebuilt from the bucket is ours and
  # is moved, not copied (same filesystem; on a failure it is removed either way), so only the restore's copy needs room.
  folder_bytes="$(du -sb -- "$backup" | cut -f1)"
  need_bytes=$(( ${folder_bytes:-0} * 2 + 1073741824 ))
  how="copying $name into the new state and restoring from it" room='twice the backup plus 1 GiB'
  [[ -z "$offsite_dir" ]] || { need_bytes=$(( ${folder_bytes:-0} + 1073741824 )); how="restoring from $name" room='the backup plus 1 GiB'; }
  free_bytes="$(df -B1 --output=avail -- "$parent" | tail -n 1 | tr -d ' ')"
  if [[ "$free_bytes" =~ ^[0-9]+$ ]] && ((free_bytes < need_bytes)); then
    die "Refusing: $how needs about $((need_bytes / 1048576)) MiB in $parent ($room), but only $((free_bytes / 1048576)) MiB are free. Free space there, or use a larger disk. Nothing was created."
  fi
else
  die "Backup not found (a backup directory, a warehouse-<utc>.tar or a warehouse-<utc>.tar.enc): $source"
fi
for file in metadata.txt compose.env instance.json integrity.txt SHA256SUMS; do
  [[ -f "$backup/$file" && ! -L "$backup/$file" ]] || die "Incomplete backup: missing $file"
done
# Formats v5 and v6 are accepted. A refusal needs no trust in metadata.txt, so this comes before the signature check.
# shellcheck source=scripts/backup-image.sh
source "$ROOT/scripts/backup-image.sh"
backup_check_format "$backup" || exit 1
# A backup made on the earlier supabase/postgres image (or with no image line) is refused: scripts/backup-image.sh.
backup_check_database_image "$backup" || exit 1
# Signature and checksums first: compose.env from the backup becomes this host's configuration.
backup_authenticate "$backup" "$allow_unsigned" || exit 1
backup_check_layout "$backup" || exit 1
env_get() { sed -n "s/^$1=//p" "$backup/compose.env" | head -n 1; }
project="$(env_get WAREHOUSE_PROJECT_NAME)"
[[ "$project" =~ ^warehouse-[a-z0-9-]+$ ]] || die 'The backup configuration has no valid WAREHOUSE_PROJECT_NAME.'
original="$(env_get WAREHOUSE_DB_PATH)"; original="${original%/data/db}"
for key in WAREHOUSE_DB_PATH WAREHOUSE_STORAGE_PATH WAREHOUSE_MANIFEST_PATH; do
  [[ -n "$(env_get "$key")" ]] || die "The backup configuration lacks $key."
done

# 3. This checkout must contain every migration the backup has applied, unchanged.
count="$(sed -n 's/^migration_count=//p' "$backup/integrity.txt")"
fingerprint="$(sed -n 's/^migration_fingerprint=//p' "$backup/integrity.txt")"
[[ "$count" =~ ^[0-9]+$ && "$fingerprint" =~ ^[0-9a-f]{64}$ ]] || die 'The backup integrity report records no migration ledger.'
mapfile -t migrations < <(find "$ROOT/migrations" -maxdepth 1 -type f -name '*.sql' -printf '%f\n' | LC_ALL=C sort)
((count <= ${#migrations[@]})) || die "Refusing: the backup has $count migrations and this checkout only ${#migrations[@]}. Check out a release at least as new as the backup (metadata.txt source_commit=$(sed -n 's/^source_commit=//p' "$backup/metadata.txt"))."
local_fingerprint="$(for m in "${migrations[@]:0:count}"; do printf '%s:%s\n' "$m" "$(sha256sum "$ROOT/migrations/$m" | cut -d' ' -f1)"; done | head -c -1 | sha256sum | cut -d' ' -f1)"
[[ "$local_fingerprint" == "$fingerprint" ]] || die 'Refusing: the migrations this backup applied differ from this checkout. Check out the release the backup was made with (metadata.txt source_commit), or a later one.'
# shellcheck source=scripts/storage-schema.sh
source "$ROOT/scripts/storage-schema.sh"
storage_check_backup_head "$backup" || exit 1
rt_verify=$((SECONDS - RT_MARK))   # written below, once the new state exists

# 4. A new host has no trace of this installation's containers.
[[ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$project")" ]] || die "Refusing: containers of $project already exist on this host. This is not a fresh host for this installation (use npm run db:restore on the original state instead)."
# The restore replaces the database (data/db) and the stored files (data/storage). The project's other
# Docker volumes (the print spool, the sensor data) hold nothing a restore replaces, so they do not stop it.
kept=()
present="$(docker volume ls -q --filter "name=^${project}_")"
while IFS= read -r volume; do
  [[ -n "$volume" ]] && kept+=("$volume")
done <<<"$present"
if ((${#kept[@]})); then
  list="$(printf '%s, ' "${kept[@]}")"
  echo "Kept the Docker volumes ${list%, }: they hold no database or storage state (print spool, sensor data) and are reused as they are."
fi

# 5. Build the state beside its final path and rename it into place, as setup does.
stage="$(mktemp -d -- "$state.restoring-XXXXXX")"
trap 'cleanup; rm -rf -- "$stage"' EXIT
for dir in config public data data/db data/storage backups; do mkdir -m 0700 "$stage/$dir"; done
chmod 0700 "$stage"
if [[ -n "$scratch" || -n "$offsite_dir" ]]; then mv -- "$backup" "$stage/backups/$name"; else cp -a -- "$backup" "$stage/backups/$name"; fi
awk -v s="$state" '
  /^WAREHOUSE_DB_PATH=/ { print "WAREHOUSE_DB_PATH=" s "/data/db"; next }
  /^WAREHOUSE_STORAGE_PATH=/ { print "WAREHOUSE_STORAGE_PATH=" s "/data/storage"; next }
  /^WAREHOUSE_MANIFEST_PATH=/ { print "WAREHOUSE_MANIFEST_PATH=" s "/public/instance.json"; next }
  { print }' "$stage/backups/$name/compose.env" > "$stage/config/compose.env"
chmod 0600 "$stage/config/compose.env"
# The rebuilt installation keeps signing with the same backup key.
if [[ -n "$BACKUP_KEY" ]]; then (umask 077; printf '%s\n' "$BACKUP_KEY" > "$stage/config/backup.key"); chmod 0600 "$stage/config/backup.key"; fi
install -m 0644 -- "$stage/backups/$name/instance.json" "$stage/public/instance.json"
# public/release.json and public/app-compat.json are not in a backup: scripts/restore.sh and the setup.sh that follows write them for this checkout.
# The central sign-in key set (public keys only), when the backup carries one. compose.env names it
# (CENTRAL_JWKS_FILE), so a restore that left it out would offer central sign-in that cannot work.
# A backup written before backups carried the file has none: the next steps then say how to put it back.
central_key=false central_missing=false central_issuer=''
central_src="$stage/backups/$name/central-jwks.json"
staged_env="$stage/backups/$name/compose.env"
if [[ -e "$central_src" || -L "$central_src" ]]; then
  [[ -f "$central_src" && ! -L "$central_src" ]] || die 'The backup entry central-jwks.json is not a regular file.'
  install -m 0644 -- "$central_src" "$stage/public/central-jwks.json"
  central_key=true
elif [[ -n "$(sed -n 's/^CENTRAL_JWKS_FILE=//p' "$staged_env" | head -n 1)" ]]; then
  central_missing=true
  central_issuer="$(sed -n 's/^CENTRAL_ISSUER=//p' "$staged_env" | head -n 1)"
fi
# The letterhead image of the document PDFs, when the backup carries one (setup.sh --letterhead-file). A backup
# written before backups held it has none: the PDFs are then plain, which is not a fault, unless compose.env names one.
letterhead_restored='' letterhead_missing=false
for letterhead in letterhead.jpg letterhead.png; do
  src="$stage/backups/$name/$letterhead"
  if [[ -e "$src" || -L "$src" ]]; then
    [[ -f "$src" && ! -L "$src" ]] || die "The backup entry $letterhead is not a regular file."
    install -m 0644 -- "$src" "$stage/public/$letterhead"
    letterhead_restored="$letterhead"
  fi
done
if [[ -z "$letterhead_restored" && -n "$(sed -n 's/^LETTERHEAD_FILE=//p' "$staged_env" | head -n 1)" ]]; then letterhead_missing=true; fi
# The server key of the encrypted warehouse network, when the backup carries one: the phones know this server by it (scripts/lan-encryption.mjs).
server_key=missing
if [[ -e "$stage/backups/$name/lan-server.key" || -L "$stage/backups/$name/lan-server.key" ]]; then
  node "$ROOT/scripts/lan-encryption.mjs" restore "$stage" "$stage/backups/$name/lan-server.key" || die 'The server key of the backup could not be restored (message above).'
  server_key=restored
fi
# The tunnel credential, when the backup carries one (scripts/tunnel.sh adopt).
tunnel=false
if [[ -d "$stage/backups/$name/tunnel" ]]; then
  mkdir -m 0700 "$stage/config/tunnel"
  for file in config.yml credentials.json token; do
    src="$stage/backups/$name/tunnel/$file"
    [[ -f "$src" && ! -L "$src" ]] || continue
    if [[ "$file" == config.yml ]]; then
      awk -v c="$state/config/tunnel/credentials.json" '/^credentials-file:/ { print "credentials-file: " c; next } { print }' "$src" > "$stage/config/tunnel/config.yml"
      chmod 0600 "$stage/config/tunnel/config.yml"
    else
      install -m 0600 -- "$src" "$stage/config/tunnel/$file"
    fi
    tunnel=true
  done
fi
# What configure.mjs's existing-state branch does: a backup taken before every
# database login had its own password gets them now, before the database starts.
node "$ROOT/scripts/db-roles.mjs" add-missing "$stage/config/compose.env"
[[ ! -d "$state" ]] || rmdir -- "$state"
mv -T -- "$stage" "$state"
trap cleanup EXIT
trap - HUP INT TERM
echo "Created $state from $name (instance $(sed -n 's/.*"instanceId": *"\([^"]*\)".*/\1/p' "$state/public/instance.json"), originally at $original)."
if [[ "$central_key" == true ]]; then echo 'Restored the central sign-in key file public/central-jwks.json from the backup.'; fi
if [[ -n "$letterhead_restored" ]]; then echo "Restored the letterhead image public/$letterhead_restored from the backup."; fi
if [[ "$server_key" == missing ]]; then
  echo 'Note: this backup holds no server key of the encrypted warehouse network, so this host gets a new one. A phone that knew the lost server signs in with a code during an outage only by scanning the QR code, until it has reached this server over the internet once; in a local-only facility, until it is paired again.'
fi
# Built images saved by build-images.sh on the lost host: loaded now, and their build record adopted, so the restore below
# (which builds a missing db image, and compose up the others) does not go to the internet for them.
# Checked again now that the new state exists: the folder is on a drive that could have been changed since the first check.
if [[ -n "$images" ]] && ! backup_authenticate "$images" false; then
  echo "Warning: the saved images in $images no longer authenticate (message above); they are not loaded and the images are built as usual." >&2
  images=''
fi
if [[ -n "$images" ]]; then
  loaded=0
  while read -r _ service _; do
    [[ "$service" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || continue
    tarball="$images/$service.tar"
    [[ -f "$tarball" && ! -L "$tarball" ]] || continue
    if docker load --input "$tarball" >/dev/null; then loaded=$((loaded + 1)); echo "Loaded the saved image $service.tar."
    else echo "Warning: could not load $tarball; that image is built as usual." >&2; fi
  done < "$images/image-recipes.sha256"
  if ((loaded > 0)); then
    node "$ROOT/scripts/image-recipes.mjs" adopt "$state/config/image-recipes.sha256" "$images/image-recipes.sha256" \
      || echo 'Warning: the build record of the saved images could not be adopted; the images are built as usual.' >&2
  fi
  if ((loaded == 0)); then echo "No saved image could be loaded from $images; the images are built as usual."; fi
fi
# At a release tag, the images the saved ones did not supply are pulled by digest from the release, as setup.sh does, so that the restore
# below (restore.sh builds what is missing, and compose up builds the rest) builds only what the release did not publish for this
# recipe. An image that is already recorded (adopted above) is not touched. A checkout that is not at a tag skips this and builds as always.
# A failure here is not the restore's failure: restore.sh runs its own build step and says what is wrong if that fails too.
if [[ -n "$(git -C "$ROOT" tag --points-at HEAD --list 'v[0-9]*' 2>/dev/null || true)" ]]; then
  if ! WAREHOUSE_STATE_DIR="$state" bash "$ROOT/scripts/build-images.sh" --from-release; then
    echo 'Warning: the images of the release could not be pulled or built here (message above); the restore below builds what is missing.' >&2
  fi
fi
# 6. The database and storage replay is the in-place restore, unchanged.
restore_args=(--yes --relocated)
if [[ "$allow_unsigned" == true ]]; then restore_args+=(--allow-unsigned); fi
# restore.sh ends with doctor --local, which fails on a missing central key file. While the file is still
# to be put back (older backup, see the next steps) that is a warning, so the restore itself can finish.
pending=''
if [[ "$central_missing" == true ]]; then pending=yes; fi
if ! WAREHOUSE_CENTRAL_KEY_PENDING="$pending" WAREHOUSE_STATE_DIR="$state" WAREHOUSE_BACKUP_KEY_FILE="${WAREHOUSE_BACKUP_KEY_FILE:-}" bash "$ROOT/scripts/restore.sh" "${restore_args[@]}" "$state/backups/$name"; then
  cat >&2 <<MSG
restore-host failed after creating $state. Nothing else on this host was changed.
Inspect the message above, then to start over:
  WAREHOUSE_STATE_DIR=$state bash stop.sh
  sudo rm -rf $state     # PostgreSQL files belong to the container's user
and run restore-host again.
MSG
  exit 1
fi
restore_timing_append "$state" restore-host.sh verify "$rt_verify"
restore_timing_total
# The directories restore.sh set aside were created empty above.
for kept in "$state"/data/db.pre-restore-* "$state"/data/storage.pre-restore-*; do
  [[ -d "$kept" ]] && rmdir -- "$kept" 2>/dev/null || true
done
if [[ "$tunnel" == true ]]; then
  address="Bring the public address back with the tunnel credential from the backup:
       sudo bash scripts/tunnel.sh install-service --state $state
     then: node scripts/doctor.mjs"
else
  address="Bring the public address back: this backup carries no tunnel credential, so install the
     connector with your private copy (docs/OPERATOR_INSTALL.md, Cloudflare Tunnel ingress), then:
     node scripts/doctor.mjs"
fi
# The numbered steps; the central key file step appears only when the backup could not carry the file.
n=0
step() { n=$((n + 1)); printf '  %d. %s\n' "$n" "$1"; }
printf '\nThis host now serves the warehouse from backup %s.\nNext:\n' "$name"
step 'Keep the original host off for good: both must never run at once.'
step "$address"
if [[ "$central_missing" == true ]]; then
  # Printed from the backup's own configuration, so only a plain https address is shown.
  issuer="$central_issuer"
  [[ "$issuer" =~ ^https://[A-Za-z0-9._:/-]+$ ]] || issuer='https://ISSUER'
  step "Put the central sign-in key file back. This backup carries no central sign-in key file (it was
     written before backups held it), but the configuration still names one, so the app offers association
     sign-in that fails until you do, and node scripts/doctor.mjs fails on the missing file until then.
     Rerun setup with your usual administrator inputs and the key set the association sent you; it keeps
     this identity and its data, and rebuilds the images once:
       bash setup.sh --operator --state-dir $state --admin-phone 91XXXXXXXXXX --admin-name 'ADMIN NAME' \\
         --central-issuer $issuer --central-jwks-file /absolute/path/to/association-jwks.json"
fi
if [[ "$letterhead_missing" == true ]]; then
  step "Put the letterhead image back (optional). This backup carries no letterhead image although its configuration
     names one, so the GRN, dispatch, invoice and customer stock PDFs are plain and node scripts/doctor.mjs warns until
     you rerun setup with your usual administrator inputs and the image, or with --letterhead-file off:
       bash setup.sh --operator --state-dir $state --admin-phone 91XXXXXXXXXX --admin-name 'ADMIN NAME' \\
         --letterhead-file /absolute/path/to/letterhead.png"
fi
step "Compare with the fingerprint taken at backup time, if you have one:
     (A fingerprint recorded before the release that added orders, order lines, order revisions and
     payments lacks those four lines: the diff will show them added and not be empty; compare the rest.)
     (A fingerprint recorded before this release sorted with the database collation; its sha256 values can differ for identical data. Compare the rows= counts, and take a new fingerprint after upgrading.)
       WAREHOUSE_STATE_DIR=$state bash scripts/data-fingerprint.sh | diff FINGERPRINT_FILE -"
step "Set up the USB backup drive again: sudo bash scripts/backup-usb.sh setup --state $state --enroll /dev/sdX1"
step 'If the backup drive may have been exposed: bash rotate-keys.sh --yes, rotate the MSG91 key and the
     tunnel credential, replace the other secrets as described under "Secrets that rotate-keys does not
     change" in docs/OPERATOR_INSTALL.md, then take a new backup.'
step "Keep your copy of the backup key: this installation signs with the same key ($state/config/backup.key)."
alert_step="Alerts are local only until you run setup.sh --operator again with --alert-webhook-file (or answer its Slack
     webhook prompt on a terminal; the URL is not in a backup, skip this if the installation never had one). If sensors are on,
     also give --sensor-webhook-file /absolute/path/to/sensor-webhook-url-file (the separate sensor-alert webhook; not in a backup either).
     Give the external heartbeat again too: its ping URL (config/heartbeat-url) is not in a backup either, so add
     --heartbeat-url-file /absolute/path/to/heartbeat-url-file to the same rerun, or record the decision against it again
     (config/heartbeat-declined; skip this if the installation never had a heartbeat; docs/MONITORING.md, \"External heartbeat\"). On WSL the two Windows scheduled tasks live on Windows, not in a backup: register them
     again on the new machine with scripts/windows/register-tasks.ps1 (docs/OPERATOR_INSTALL.md, \"Keep the distro running and start it at boot\")."
if [[ "$central_missing" == true ]]; then
  alert_step+="
     The central sign-in step above reruns setup as well: add --alert-webhook-file /absolute/path/to/webhook-url-file
     (and, if sensors are on, --sensor-webhook-file /absolute/path/to/sensor-webhook-url-file) to that same command, so it is one rerun and not two."
fi
step "$alert_step"
step "Install the monitoring checker (checks every 5 minutes, Slack alerts, the daily backup and retention; it needs sudo,
     which this script never uses). It also runs without a Slack webhook:
       sudo bash scripts/watch-timer.sh install --state $state"
# The last step (WH-759): scripts/restore.sh signed everybody out; whom the administrator changed since the backup only they know.
step "$(restore_users_text "$state/backups/$name" | sed '2,$s/^/     /')"
echo "Use export WAREHOUSE_STATE_DIR=$state for every operator command on this host."
