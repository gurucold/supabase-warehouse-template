#!/usr/bin/env bash
# Pre-pull of an upgrade, run by scripts/upgrade-preflight.sh of the release an installation moves to, before the API is closed. The images
# the move needs are fetched while the facility still serves, so that the setup inside the downtime window (and the way back, which runs the
# old images again) does not depend on a registry that may be slow or unreachable at that moment:
#   - the images that release-images.json of the release lists (ghcr.io/gurucold/supabase-warehouse-template/<service>@sha256:<digest>) and that
#     the setup will ask for: not one whose recipe did not change, and not one of an optional service this facility has no container of;
#     fetched the way scripts/build-images.sh --from-release fetches it, checked against the tag and the commit, and pulled by its digest;
#   - every image that docker/docker-compose.yml of the release names by digest (the Docker Hub images, such as PostgREST).
# An image that is on this host already is not pulled again. The checked list and the images whose signature was verified are kept in the state
# (config/prepull-<commit>.json and config/prepull-<commit>.verified, mode 0600) until the setup has used them: scripts/build-images.sh then asks
# neither GitHub nor the signature service while the API is closed.
# Pulling is all it does: it never runs `docker tag`, because the tag <project>-<service> names the images the facility runs now (upgrade.sh
# tags them as pre-<release> next, and the way back puts them back); setup of the new release tags the pulled images itself and finds them
# on this host. Anything that is not a release tag (--ref), a host that is not x86-64 (the images are built for x86-64 only) or without
# curl is skipped with one line. A release with no release-images.json (the download answers 404) is skipped with one warning: setup pulls or builds inside the downtime, as before. A download that fails otherwise (network, 5xx), a file that does not fit the release, a pull that fails or times out, or a pulled
# image of another digest or commit refuses the upgrade: nothing has been changed yet, and the same command can be run again.
#
# With an offline bundle (WAREHOUSE_OFFLINE_BUNDLE, upgrade.sh --from-bundle) nothing is fetched: the list comes from the bundle, which upgrade.sh
# has loaded, and what would stop the upgrade later, with the API closed, refuses it here: an image that neither the bundle's signature (checked
# with the keys of the installed checkout) nor cosign vouches for, and an image that is not on this host, the two in which backups are proved
# (this release's, and the installed release's for the backup of this upgrade) among them.
#
# From the preflight, in the environment: STATE, TO_SHA, TO_LABEL, DRY (yes for --dry-run: the file is fetched and checked, nothing is pulled),
# FROM_SHA, and WAREHOUSE_INSTALLED_CHECKOUT (the installed checkout, empty when it could not be told).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TREE="$(dirname "$HERE")"
say() { printf '%s\n' "$*"; }
refuse() { printf 'Refusing: %s Nothing was changed.\n' "$*" >&2; exit 1; }

: "${STATE:?the preflight sets STATE}"
: "${TO_SHA:?the preflight sets TO_SHA}"
: "${TO_LABEL:?the preflight sets TO_LABEL}"
DRY="${DRY:-no}"
SEMVER='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'
[[ "$STATE" == /* && -d "$STATE/config" ]] || refuse "STATE is not an installed operator state ('$STATE')."

skip() { say "Pre-pull of images: not done: $*"; exit 0; }
BUNDLE="${WAREHOUSE_OFFLINE_BUNDLE:-}"
[[ -z "$BUNDLE" || "$TO_LABEL" =~ $SEMVER ]] || refuse "an offline bundle holds a release, and $TO_LABEL is not a release tag."
[[ "$TO_LABEL" =~ $SEMVER ]] || skip "$TO_LABEL is not a release tag, so its images are built on this host during setup."
[[ "$TO_SHA" =~ ^[0-9a-f]{40}$ ]] || refuse "the commit of $TO_LABEL is not a 40-digit SHA ('$TO_SHA'), so its images cannot be checked."
arch="$(uname -m 2>/dev/null || true)"
[[ -z "$BUNDLE" || "$arch" == x86_64 ]] || refuse "the images of the offline bundle are built for x86-64 and this host is ${arch:-of an unknown architecture}, and with a bundle nothing is built here."
[[ "$arch" == x86_64 ]] || skip "the release images are built for x86-64 and this host is ${arch:-of an unknown architecture}; setup builds them here."
[[ -n "$BUNDLE" ]] || command -v curl >/dev/null || skip 'curl is not installed; setup builds the images here.'
command -v docker >/dev/null || refuse 'docker is not installed, so the images of the release cannot be pulled.'

# The same address and the same curl as scripts/build-images.sh (select_release_images); tests/upgrade-prepull.test.mjs compares the two.
url="https://github.com/gurucold/supabase-warehouse-template/releases/download/${TO_LABEL//+/%2B}/release-images.json"
file="$(mktemp "$STATE/config/.release-images.XXXXXX")" || refuse "a temporary file cannot be made in $STATE/config."
trap 'rm -f -- "$file"' EXIT
err="$(mktemp "$STATE/config/.release-images-err.XXXXXX")" || refuse "a temporary file cannot be made in $STATE/config."
trap 'rm -f -- "$file" "$err"' EXIT
signers=''
if [[ -n "$BUNDLE" ]]; then
  cp -- "$BUNDLE/release-images.json" "$file" || refuse "the offline bundle's release-images.json cannot be read ($BUNDLE)."
  # The keys of the installed checkout, as upgrade.sh used them to open the bundle; never those of this release, which came with the bundle.
  signers="$err"
  { [[ -n "${WAREHOUSE_INSTALLED_CHECKOUT:-}" && "${FROM_SHA:-}" =~ ^[0-9a-f]{40}$ ]] && git -C "$WAREHOUSE_INSTALLED_CHECKOUT" show "$FROM_SHA:.github/allowed_signers" > "$signers" 2>/dev/null; } || : > "$signers"
fi
rc=0
code=''
[[ -n "$BUNDLE" ]] || code="$(curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 60 --max-filesize 1048576 --output "$file" --write-out '%{http_code}' "$url" 2> "$err")" || rc=$?
if ((rc != 0)); then
  why="$(tr '\n' ' ' < "$err")"
  # The release published no such file (an older release, or one whose images were not published): nothing to pull ahead of time, and setup
  # pulls or builds inside the downtime as it always did. Anything else (the network, a 5xx, a timeout) refuses: the registry host is not answering.
  if [[ "$code" == 404 ]]; then
    printf 'Warning: %s answers 404 (%s): release %s has no release-images.json, so its images are not pulled ahead; setup pulls or builds them while the API is closed.\n' "$url" "${why:-not found}" "$TO_LABEL" >&2
    exit 0
  fi
  refuse "$url could not be fetched (${why:-curl failed}${code:+, HTTP $code}), so the images of $TO_LABEL cannot be pulled before the downtime. Run this command again when the network is back."
fi
# Checks the file against the release and the commit (and its recipes hash); with no service named it prints nothing.
if ! selection="$(node "$HERE/image-recipes.mjs" release-select "$file" "$TO_LABEL" "$TO_SHA" 2>&1)"; then
  refuse "$selection."
fi
refs=()
while IFS= read -r ref; do [[ -z "$ref" ]] || refs+=("$ref"); done < <(node -e '
  const manifest = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
  for (const [, entry] of Object.entries(manifest.images).sort(([a], [b]) => a.localeCompare(b))) console.log(entry.ref);' "$file")
((${#refs[@]})) || refuse "release-images.json of $TO_LABEL lists no image."
listed=${#refs[@]}
# Only what the setup will ask for (WH-757). With a bundle nothing is pulled, and all of it is checked. Without a project name all are taken.
project="$(sed -n 's/^WAREHOUSE_PROJECT_NAME=//p' "$STATE/config/compose.env" 2>/dev/null | head -n 1 || true)"
if [[ -z "$BUNDLE" && "$project" =~ ^warehouse-[a-z0-9-]+$ ]]; then
  needed="$(node "$HERE/image-recipes.mjs" release-needed "$file" "$TREE/docker/docker-compose.yml" "$project" "$STATE/config/image-recipes.sha256" 2> "$err")" \
    || refuse "it cannot be told which images of $TO_LABEL this facility needs: $(tr '\n' ' ' < "$err")."
  refs=()
  while IFS= read -r ref; do [[ -z "$ref" ]] || refs+=("$ref"); done <<< "$needed"
fi
hub=()
while IFS= read -r ref; do [[ -z "$ref" ]] || hub+=("$ref"); done < <(sed -n 's/^[[:space:]]*image:[[:space:]]*\([^$[:space:]]*@sha256:[0-9a-f]\{64\}\)[[:space:]]*$/\1/p' "$TREE/docker/docker-compose.yml")

# Signatures first, before anything is pulled, in --dry-run too (scripts/verify-image-signature.sh; a release without docker/images-signed is not
# checked, as before). A signature that does not check refuses the upgrade. So does a host without cosign, unless the operator passed
# --unsigned to upgrade.sh (WAREHOUSE_UNSIGNED=yes): then the images are used unverified, with a warning and a line in upgrades.log.
verified=()
for ref in "${refs[@]}"; do
  if [[ -n "$BUNDLE" ]] && bash "$HERE/offline-bundle.sh" covers "$BUNDLE" "$ref" --signers "$signers"; then continue; fi
  sig_rc=0
  bash "$HERE/verify-image-signature.sh" "$ref" || sig_rc=$?
  case "$sig_rc" in
    0) verified+=("$ref") ;;
    # A tree without docker/images-signed says that its images are not signed. With a bundle that tree came with the bundle: it is no answer there.
    10)
      [[ -z "$BUNDLE" ]] || refuse "no key that the installed checkout lists has signed this offline bundle (the reason is above), so nobody can say who made its images. Use the bundle that the maintainers made, on a checkout whose .github/allowed_signers lists the release key."
      break ;;
    11)
      [[ -z "$BUNDLE" ]] || refuse "no key that the installed checkout lists has signed this offline bundle (the reason is above), and cosign is not installed to check its images online, so nobody can say who made them; --unsigned does not change that for a bundle. Use the bundle that the maintainers made, on a checkout whose .github/allowed_signers lists the release key."
      if [[ "${WAREHOUSE_UNSIGNED:-}" == yes ]]; then
        printf 'Warning: cosign is not installed and --unsigned was given: the images of %s are used WITHOUT checking their signatures.\n' "$TO_LABEL" >&2
        if [[ "$DRY" != yes ]]; then
          (umask 077; printf '%s %s unsigned: images of %s used without a signature check (cosign missing, --unsigned)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${FROM_LABEL:-?}" "$TO_LABEL" >> "$STATE/config/upgrades.log") 2>/dev/null ||
            printf 'Warning: could not write %s/config/upgrades.log.\n' "$STATE" >&2
        fi
        break
      fi
      install_cmd="git show $TO_LABEL:scripts/install-cosign.sh | bash -s -- \"$STATE\""
      if [[ "${WAREHOUSE_UPGRADE_HAS_UNSIGNED:-}" == yes ]]; then
        skip_how="pass --unsigned to upgrade.sh (bash upgrade.sh --unsigned $TO_LABEL)"
      else
        skip_how="put WAREHOUSE_UNSIGNED=yes before the command (WAREHOUSE_UNSIGNED=yes bash upgrade.sh $TO_LABEL; the upgrade.sh that is running is from before the --unsigned option and would reject it)"
      fi
      refuse "cosign is not installed, so the signatures of the images of $TO_LABEL cannot be checked. Install it, from the checkout you run upgrade.sh in: $install_cmd (a pinned, checksummed download, docs/OPERATOR_INSTALL.md, \"Check the image signatures\"), then run the upgrade again; or $skip_how to go on without the check (it is logged in upgrades.log)." ;;
    *) refuse "the signature of the image $ref of $TO_LABEL did not check (see above). Do not upgrade to this release until the maintainer has answered (docs/RELEASE_CHECKLIST.md, \"Image publication\")." ;;
  esac
done

if [[ -n "$BUNDLE" ]]; then
  # A dry run loads nothing, so there an image counts that the bundle lists.
  here() {
    docker image inspect --format '{{.Id}}' "$1" >/dev/null 2>&1 && return 0
    [[ "$DRY" == yes ]] && node -e 'process.exit(JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")).images.includes(process.argv[2]) ? 0 : 1)' "$BUNDLE/bundle.json" "$1"
  }
  for ref in "${refs[@]}" "${hub[@]}"; do
    here "$ref" || refuse "the image $ref of $TO_LABEL is not on this host and cannot be fetched without internet: the offline bundle does not supply it. Ask for a bundle of $TO_LABEL that is made again."
  done
  proof="$(bash "$HERE/db-image.sh")" || refuse "the image in which $TO_LABEL proves a backup cannot be told."
  here "$proof" || refuse "the image in which a backup is proved ($proof) is not on this host, and the offline bundle does not supply it: no backup of this facility could be proved. Ask for a bundle of $TO_LABEL that is made again."
  if [[ -n "${WAREHOUSE_INSTALLED_CHECKOUT:-}" ]]; then
    proof="$(bash "$WAREHOUSE_INSTALLED_CHECKOUT/scripts/db-image.sh")" || refuse 'the image in which the installed release proves a backup cannot be told.'
    here "$proof" || refuse "the image in which the installed release proves the backup of this upgrade ($proof) is not on this host, so the upgrade would stop after the API is closed. Load the offline bundle of the installed release first (bash scripts/offline-bundle.sh open FILE DIR, then load DIR), or let this host reach the internet once: docker pull $proof."
  fi
  say "Pre-pull of images: nothing to pull: the offline bundle supplies ${#refs[@]} image(s) of $TO_LABEL, ${#hub[@]} base image(s) and the image that proves the backups$([[ "$DRY" == yes ]] && echo ' (this dry run loads none)')."
  exit 0
fi
if [[ "$DRY" == yes ]]; then
  say "Pre-pull of images: a real run would pull ${#refs[@]} of the $listed image(s) of $TO_LABEL (the changed ones that are used here) and ${#hub[@]} base image(s), except those already on this host, before the API is closed (this dry run pulls nothing)."
  exit 0
fi

limit="${WAREHOUSE_IMAGE_PULL_TIMEOUT:-1200}"
[[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=1200
pull() {
  local ref="$1" rc=0 out
  # On this host already: not asked for again. Its digest is checked below all the same.
  if docker image inspect --format '{{.Id}}' "$ref" >/dev/null 2>&1; then :
  elif command -v timeout >/dev/null; then out="$(timeout -k 10 "$limit" docker pull --quiet "$ref" 2>&1)" || rc=$?
  else out="$(docker pull --quiet "$ref" 2>&1)" || rc=$?; fi
  if ((rc == 124 || rc == 137)); then refuse "pulling $ref took longer than $limit seconds and was stopped. Run this command again, or raise WAREHOUSE_IMAGE_PULL_TIMEOUT."; fi
  ((rc == 0)) || refuse "could not pull $ref: ${out##*$'\n'}. Run this command again when the registry answers."
  # Docker records RepoDigests as repository@sha256:..., without the tag and, for Docker Hub, in the short form (no docker.io/, no library/).
  # So the reference is put into that form, and the repository and the digest are compared together. Only a tag after the last "/" is
  # removed, so a registry port (host:5000/y:tag@sha256:...) stays.
  local name="${ref%@*}" last prefix want
  last="${name##*/}"; prefix="${name%"$last"}"
  want="$prefix${last%%:*}"
  want="${want#index.docker.io/}"; want="${want#registry-1.docker.io/}"; want="${want#docker.io/}"; want="${want#library/}@${ref##*@}"
  if ! grep -qxF -- "$want" <<< "$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null || true)"; then
    refuse "the pulled image does not carry the digest ${ref##*@} that was asked for ($ref)."
  fi
}
say "Pre-pull of images: pulling ${#refs[@]} of the $listed image(s) of $TO_LABEL (the others did not change or are not used here) and ${#hub[@]} base image(s) while the facility still serves (nothing is tagged; setup finds them on this host)."
for ref in "${refs[@]}"; do
  pull "$ref"
  revision="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$ref" 2>/dev/null || true)"
  if [[ "$revision" != "$TO_SHA" ]]; then
    docker image rm "$ref" >/dev/null 2>&1 || true
    refuse "the pulled image $ref was built from commit ${revision:-<no revision label>}, not from the commit ${TO_SHA:0:12} of $TO_LABEL."
  fi
done
for ref in "${hub[@]}"; do pull "$ref"; done
# For the setup, with the API closed: the list as it was checked above, and the images whose signature was verified. Named after the commit; what
# an earlier run left goes. Not being able to keep them is a warning: setup then asks the network again, as before.
rm -f -- "$STATE"/config/prepull-*
if ! { : > "$err" && { ((${#verified[@]} == 0)) || printf '%s\n' "${verified[@]}" > "$err"; } && chmod 0600 -- "$file" "$err" \
  && mv -f -- "$err" "$STATE/config/prepull-$TO_SHA.verified" && mv -f -- "$file" "$STATE/config/prepull-$TO_SHA.json"; }; then
  rm -f -- "$STATE"/config/prepull-*
  printf 'Warning: the checked list of images could not be kept in %s/config; setup downloads it again while the API is closed.\n' "$STATE" >&2
fi
say "Pre-pull of images: done (${#refs[@]} image(s) of $TO_LABEL, ${#hub[@]} base image(s))."
