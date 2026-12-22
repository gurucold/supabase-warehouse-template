#!/usr/bin/env bash
# The offline bundle of a release (WH-146): everything a facility with no internet needs to install or upgrade, in one file that is carried
# on a USB drive. docs/OPERATOR_INSTALL.md, "Local-only facility".
#
#   bash scripts/offline-bundle.sh make --tag vX.Y.Z --release-images FILE --signing-key KEY --out FILE [--apk FILE]
#       Run on a machine WITH internet, in a checkout that has the release tag and a Docker whose image store keeps digests (Docker 29 or
#       newer, the containerd image store). Pulls the release's images by digest (those of release-images.json, the release asset, the
#       Docker Hub images the compose file names by digest, and the official PostgreSQL image that scripts/verify-restore.sh proves a backup
#       in, scripts/db-image.sh of the tag; bundle.json names it as "proof"), saves them, adds the tagged source (a git bundle), the
#       neutral Android app (--apk, optional), SHA256SUMS of everything and a signature of SHA256SUMS made with the release key
#       (ssh-keygen -Y sign, namespace warehouse-offline-bundle). Prints the file name and its SHA-256.
#   bash scripts/offline-bundle.sh open FILE DIR [--signers FILE]
#       Checks FILE and unpacks it into the new directory DIR: only the expected file names, every checksum, and the signature against the
#       keys of FILE (default .github/allowed_signers: the keys that sign release tags are the keys that sign bundles). With no key listed
#       there, the signature is not checked and it says so; with a key listed, a missing or wrong signature refuses. Prints the release, the
#       commit and the signer's fingerprint.
#   bash scripts/offline-bundle.sh load DIR
#       docker load of the bundle's images, then checks that every image is on this host under its digest. Refuses, naming the cause, when this
#       Docker's image store dropped the digests (a classic store before Docker 29), and when the bundle lacks the image a backup is proved in.
#   bash scripts/offline-bundle.sh covers DIR REF --signers FILE
#       Exit 0 when the bundle's signature vouches for the image REF (repository@sha256:digest), so that the online signature check of that
#       image (scripts/verify-image-signature.sh) is not needed: SHA256SUMS is signed by a key of FILE (checked here again, whatever `open`
#       said), bundle.json and release-images.json in DIR are the ones it lists, and bundle.json lists REF. Exit 1, saying why, when any of
#       it is not so. A FILE that lists no key covers nothing: `open` only warns then, and a warning is not a check.
#   bash scripts/offline-bundle.sh clean PARENT [--dry-run]
#       Removes the opened bundles (PARENT/.warehouse-bundle.<process>) that an earlier upgrade.sh or setup.sh left: only a real directory of
#       this user, with that name, that holds nothing but the files of a bundle, and whose process no longer runs. Anything else stays.
#   bash scripts/offline-bundle.sh field DIR release|commit|apk
#       Prints one field of DIR/bundle.json.
# Nothing here pushes, pulls source from a network, or changes an installation.
set -euo pipefail
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
NAMESPACE=warehouse-offline-bundle
SEMVER='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
say() { printf '%s\n' "$*"; }
refuse() { printf 'Refusing: %s\n' "$*" >&2; exit 1; }
usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | grep -E '^#   bash' | sed 's/^#   //' >&2
  exit 2
}
(($# >= 1)) || usage
command="$1"; shift

# The keys of an allowed_signers file, for this bundle's namespace: every non-comment line, its `namespaces="git"` replaced.
bundle_signers() {
  sed -E '/^[[:space:]]*(#|$)/d; s/namespaces="[^"]*"/namespaces="'"$NAMESPACE"'"/' "$1"
}
have_key() { grep -Eqv '^[[:space:]]*(#|$)' "$1"; }
# signed_by DIR SIGNERS: is DIR/SHA256SUMS signed by a key listed in SIGNERS? Leaves what ssh-keygen said in SIGNED_BY.
SIGNED_BY=''
signed_by() {
  local tmp principal rc=1
  SIGNED_BY=''
  tmp="$(mktemp)"; bundle_signers "$2" > "$tmp"
  principal="$(ssh-keygen -Y find-principals -f "$tmp" -s "$1/SHA256SUMS.sig" 2>/dev/null | head -n 1 || true)"
  if [[ -n "$principal" ]] && SIGNED_BY="$(ssh-keygen -Y verify -f "$tmp" -I "$principal" -n "$NAMESPACE" -s "$1/SHA256SUMS.sig" < "$1/SHA256SUMS" 2>&1)"; then rc=0; fi
  rm -f -- "$tmp"
  return "$rc"
}

case "$command" in
  make)
    TAG='' RELEASE_IMAGES='' KEY='' OUT='' APK=''
    while (($#)); do
      (($# >= 2)) || usage
      case "$1" in
        --tag) TAG="$2" ;; --release-images) RELEASE_IMAGES="$2" ;; --signing-key) KEY="$2" ;; --out) OUT="$2" ;; --apk) APK="$2" ;;
        *) usage ;;
      esac
      shift 2
    done
    [[ "$TAG" =~ $SEMVER ]] || refuse '--tag must be a release tag such as v0.8.0.'
    [[ -f "$RELEASE_IMAGES" && -f "$KEY" && -n "$OUT" ]] || refuse '--release-images and --signing-key must be files, and --out is needed.'
    [[ ! -e "$OUT" ]] || refuse "$OUT exists already."
    [[ -z "$APK" || -f "$APK" ]] || refuse "--apk $APK is not a file."
    for tool in git docker ssh-keygen sha256sum tar node; do command -v "$tool" >/dev/null || refuse "$tool is needed to make a bundle."; done
    commit="$(git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG^{commit}")" || refuse "this checkout has no tag $TAG."
    # The release asset is checked against the tag first (release, commit, recipes hash, references only under the project's registry path).
    node "$HERE/image-recipes.mjs" release-select "$RELEASE_IMAGES" "$TAG" "$commit" >/dev/null || refuse 'release-images.json does not fit this tag (message above).'
    work="$(mktemp -d "$(dirname "$OUT")/.bundle-work.XXXXXX")" || refuse "cannot make a work directory next to $OUT."
    trap 'rm -rf -- "$work"' EXIT
    refs=()
    while IFS= read -r ref; do [[ -z "$ref" ]] || refs+=("$ref"); done < <(node -e '
      const m = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      for (const [, e] of Object.entries(m.images).sort(([a], [b]) => a.localeCompare(b))) console.log(e.ref);' "$RELEASE_IMAGES")
    while IFS= read -r ref; do [[ -z "$ref" ]] || refs+=("$ref"); done < <(git -C "$ROOT" show "$commit:docker/docker-compose.yml" \
      | sed -n 's/^[[:space:]]*image:[[:space:]]*\([^$[:space:]]*@sha256:[0-9a-f]\{64\}\)[[:space:]]*$/\1/p' | LC_ALL=C sort -u)
    ((${#refs[@]})) || refuse 'no image to bundle.'
    # The image a backup is proved in, at night and before an upgrade: a facility with no internet cannot pull it. The tag's own db-image.sh
    # names it (as scripts/pg-major.sh asks it). It is the base of the release's db image, so its layers are in images.tar already.
    mkdir "$work/pin"
    git -C "$ROOT" archive "$commit" scripts/db-image.sh docker/postgres/Dockerfile | tar -x -C "$work/pin" && proof="$(bash "$work/pin/scripts/db-image.sh")" \
      || refuse "could not read from $TAG which image proves a backup (scripts/db-image.sh)."
    rm -rf -- "$work/pin"
    refs+=("$proof")
    for ref in "${refs[@]}"; do
      say "Pulling $ref"
      docker pull --quiet "$ref" >/dev/null || refuse "could not pull $ref."
      # Docker records RepoDigests without a tag (repository@sha256:...).
      name="${ref%@*}"; last="${name##*/}"; want="${name%"$last"}${last%%:*}@${ref##*@}"
      docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" | grep -qxF -- "$want" \
        || refuse "this Docker does not keep the digest of $ref; use Docker 29 or newer (the containerd image store)."
    done
    docker save --output "$work/images.tar" "${refs[@]}" || refuse 'docker save failed.'
    git -C "$ROOT" bundle create "$work/source.bundle" "refs/tags/$TAG" >/dev/null 2>&1 || refuse "git bundle of $TAG failed."
    cp -- "$RELEASE_IMAGES" "$work/release-images.json"
    files=(bundle.json release-images.json images.tar source.bundle)
    if [[ -n "$APK" ]]; then cp -- "$APK" "$work/neutral.apk"; files+=(neutral.apk); fi
    node -e '
      const [release, commit, apk, proof, ...images] = process.argv.slice(1);
      process.stdout.write(JSON.stringify({ format: 1, release, commit, created: new Date().toISOString(), apk: apk || null, proof, images }, null, 2) + "\n");' \
      "$TAG" "$commit" "${APK:+neutral.apk}" "$proof" "${refs[@]}" > "$work/bundle.json"
    (cd "$work" && sha256sum -- "${files[@]}" > SHA256SUMS && ssh-keygen -Y sign -q -f "$KEY" -n "$NAMESPACE" SHA256SUMS) \
      || refuse 'signing failed (is the key readable, and without a passphrase?).'
    out_abs="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
    (cd "$work" && tar -cf "$out_abs" "${files[@]}" SHA256SUMS SHA256SUMS.sig)
    say "Wrote $OUT ($TAG, commit ${commit:0:12}, ${#refs[@]} images)."
    sha256sum -- "$OUT"
    ;;

  open)
    (($# >= 2)) || usage
    FILE="$1" DIR="$2"; shift 2
    SIGNERS=''
    while (($#)); do
      (($# >= 2)) && [[ "$1" == --signers ]] || usage
      SIGNERS="$2"; shift 2
    done
    [[ -f "$FILE" ]] || refuse "$FILE is not a file."
    [[ ! -e "$DIR" ]] || refuse "$DIR exists already; give a new directory."
    [[ -n "$SIGNERS" ]] || SIGNERS="$ROOT/.github/allowed_signers"
    if [[ ! -f "$SIGNERS" ]]; then SIGNERS=/dev/null; fi
    # Room first: the unpacked copy is about as large as the file.
    size="$(stat -c %s -- "$FILE")"
    parent="$(dirname "$DIR")"
    avail="$(df --output=avail -B1 -- "$parent" | tail -n 1 | tr -d ' ')"
    [[ "$avail" =~ ^[0-9]+$ ]] && ((avail > size + 1073741824)) || refuse "$parent has less free space than the bundle needs (${size} bytes and 1 GiB more)."
    # Only the expected names, plain files, no path: checked from the listing before anything is extracted.
    names="$(tar -tf "$FILE")" || refuse "$FILE is not a readable archive."
    while IFS= read -r name; do
      case "$name" in
        bundle.json|release-images.json|images.tar|source.bundle|neutral.apk|SHA256SUMS|SHA256SUMS.sig) ;;
        *) refuse "the bundle holds an unexpected entry (${name:0:60})." ;;
      esac
    done <<< "$names"
    for need in bundle.json release-images.json images.tar source.bundle SHA256SUMS SHA256SUMS.sig; do grep -qxF "$need" <<< "$names" || refuse "the bundle has no $need."; done
    [[ -z "$(sort <<< "$names" | uniq -d)" ]] || refuse 'the bundle lists an entry twice.'
    mkdir -m 0700 -- "$DIR"
    fail_open() { rm -rf -- "$DIR"; refuse "$*"; }
    tar -xf "$FILE" -C "$DIR" --no-same-owner --no-same-permissions || fail_open "$FILE could not be unpacked."
    for entry in "$DIR"/*; do [[ -f "$entry" && ! -L "$entry" ]] || fail_open "the bundle holds something that is not a plain file ($(basename "$entry"))."; done
    # The sums must name exactly the files present (apart from the sums themselves), and every one must match.
    listed="$(awk '{ print $2 }' "$DIR/SHA256SUMS" | LC_ALL=C sort)"
    present="$(cd "$DIR" && ls -1 | grep -vx -e SHA256SUMS -e SHA256SUMS.sig | LC_ALL=C sort)"
    [[ "$listed" == "$present" ]] || fail_open 'SHA256SUMS does not list exactly the files of the bundle.'
    (cd "$DIR" && sha256sum --check --quiet SHA256SUMS) || fail_open 'a checksum of the bundle does not match: the file is damaged or was changed.'
    if have_key "$SIGNERS"; then
      command -v ssh-keygen >/dev/null || fail_open 'ssh-keygen (the OpenSSH client) is needed to check the signature of the bundle.'
      signed_by "$DIR" "$SIGNERS" || fail_open "the signature of the bundle is not by a key listed in $SIGNERS (${SIGNED_BY:-no listed key made it}). Do not use this file."
      say "Signature:    checked ($(tr '\n' ' ' <<< "$SIGNED_BY" | sed 's/ $//'))"
    else
      say "Warning: $SIGNERS lists no release signing key, so the signature of this bundle was NOT checked (only its checksums). Compare the key on the release page with the fingerprint published in the README (Security)." >&2
    fi
    node -e '
      const m = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      if (m.format !== 1 || !/^v\d/.test(m.release) || !/^[0-9a-f]{40}$/.test(m.commit) || !Array.isArray(m.images) || !m.images.length) { console.error("bundle.json is not a version 1 bundle description."); process.exit(1); }
      for (const ref of m.images) if (!/^[a-z0-9][a-z0-9.\/_-]*(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$/.test(ref)) { console.error("bundle.json names an image reference that is not by digest."); process.exit(1); }
      console.log(`Bundle:       release ${m.release}, commit ${m.commit.slice(0, 12)}, ${m.images.length} images${m.apk ? ", neutral app " + m.apk : ""}`);' "$DIR/bundle.json" \
      || fail_open 'bundle.json is not usable.'
    ;;

  load)
    (($# == 1)) || usage
    DIR="$1"
    [[ -f "$DIR/images.tar" && -f "$DIR/bundle.json" ]] || refuse "$DIR is not an opened bundle (bash scripts/offline-bundle.sh open)."
    command -v docker >/dev/null || refuse 'docker is not installed.'
    # Said before anything is loaded: without this image no backup of the facility could be proved, and every later upgrade would close the
    # API, stop at the proof and go back. A bundle made before scripts/offline-bundle.sh added it names none.
    node -e 'const m = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); process.exit(typeof m.proof === "string" && m.images.includes(m.proof) ? 0 : 1)' "$DIR/bundle.json" \
      || refuse 'this bundle lacks the image in which a backup is proved (the official PostgreSQL image, scripts/db-image.sh). With it a facility without internet could prove no backup and finish no later upgrade. Ask the maintainers for a new bundle of this release or of a later one. No image was loaded.'
    say 'Loading the images of the bundle (a few minutes)...'
    docker load --quiet --input "$DIR/images.tar" >/dev/null || refuse 'docker load failed.'
    missing=0
    while IFS= read -r ref; do
      if ! docker image inspect "$ref" >/dev/null 2>&1; then missing=$((missing + 1)); say "Not found after loading: $ref" >&2; fi
    done < <(node -e 'for (const r of JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).images) console.log(r)' "$DIR/bundle.json")
    ((missing == 0)) || refuse "$missing image(s) are not on this host under their digest after loading. This Docker's image store does not keep digests across save and load (the classic store before Docker 29); install Docker 29 or newer (containerd image store), then run the command again."
    say 'The images of the bundle are on this host.'
    ;;

  covers)
    (($# == 4)) && [[ "$3" == --signers ]] || usage
    DIR="$1" REF="$2" SIGNERS="$4"
    not_covered() { printf 'Not covered by the signature of the offline bundle: %s: %s.\n' "$REF" "$*" >&2; exit 1; }
    for need in bundle.json release-images.json SHA256SUMS SHA256SUMS.sig; do
      [[ -f "$DIR/$need" && ! -L "$DIR/$need" ]] || not_covered "$DIR has no $need"
    done
    [[ -f "$SIGNERS" ]] && have_key "$SIGNERS" || not_covered 'no release signing key is listed here, so nobody checked who made the bundle'
    command -v ssh-keygen >/dev/null || not_covered 'ssh-keygen (the OpenSSH client) is not installed'
    signed_by "$DIR" "$SIGNERS" || not_covered "the bundle is not signed by a key listed here (${SIGNED_BY:-no listed key made it})"
    # The signed list names the two files the references are read from; images.tar needs no second look, because an image is used by its digest.
    [[ "$(cd "$DIR" && sha256sum -- bundle.json release-images.json)" == "$(awk '$2 == "bundle.json" || $2 == "release-images.json"' "$DIR/SHA256SUMS" | LC_ALL=C sort -k 2)" ]] \
      || not_covered 'bundle.json or release-images.json is not the file the signed list names'
    node -e 'process.exit(JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).images.includes(process.argv[2]) ? 0 : 1)' "$DIR/bundle.json" "$REF" \
      || not_covered 'the bundle does not list it'
    ;;

  clean)
    (($# == 1)) || { (($# == 2)) && [[ "$2" == --dry-run ]]; } || usage
    PARENT="$1" DRY="${2:-}"
    [[ "$PARENT" == /* && -d "$PARENT" ]] || refuse "$PARENT is not an absolute directory."
    for dir in "$PARENT"/.warehouse-bundle.*; do
      [[ -d "$dir" && ! -L "$dir" && -O "$dir" && "${dir##*/}" =~ ^\.warehouse-bundle\.([0-9]+)$ ]] || continue
      pid="${BASH_REMATCH[1]}"
      # The process that opened it may still run (another installation beside this one); a number that another program has by now does not count.
      if [[ -d "/proc/$pid" ]]; then
        line="$(cat "/proc/$pid/cmdline" 2>/dev/null | tr '\0' ' ')" || line=setup.sh
        [[ ! "$line" =~ (upgrade|setup)\.sh ]] || continue
      fi
      strange="$(find "$dir" -mindepth 1 \( ! -type f -o ! \( -name bundle.json -o -name release-images.json -o -name images.tar -o -name source.bundle -o -name neutral.apk -o -name SHA256SUMS -o -name SHA256SUMS.sig \) \) -printf '%P\n' | head -n 1)"
      if [[ -n "$strange" ]]; then say "Left as it is: $dir holds something that is not part of an offline bundle (${strange:0:60})." >&2; continue; fi
      size="$(du -sm -- "$dir" | cut -f1)"
      if [[ -n "$DRY" ]]; then say "An earlier upgrade left $dir ($size MiB); the real run removes it."; continue; fi
      rm -rf -- "$dir" || { say "Warning: could not remove $dir, which an earlier upgrade left ($size MiB)." >&2; continue; }
      say "Removed $dir ($size MiB), which an earlier upgrade left."
    done
    ;;

  field)
    (($# == 2)) || usage
    node -e '
      const m = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      const v = { release: m.release, commit: m.commit, apk: m.apk ?? "" }[process.argv[2]];
      if (v === undefined) process.exit(2);
      console.log(v);' "$1/bundle.json" "$2"
    ;;
  *) usage ;;
esac
