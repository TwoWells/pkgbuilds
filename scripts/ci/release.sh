#!/bin/bash
set -e

# release.sh: Atomic release publishing
# Creates a fresh GitHub release with all assets, then marks it as latest.
# Uses a draft release during upload to ensure atomicity — the old release
# stays live until the new one is fully uploaded and published.
# Ships exactly this repo's database and the packages it lists (step 3), and
# refuses to publish any database or package whose detached signature is
# missing or does not verify (step 4).

# Source common variables
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

KEEP_RELEASES=3
STAGING_DIR="release-staging"
NEW_TAG="release-$(date -u +%Y%m%d-%H%M%S)"

echo "==> Starting atomic release (tag: $NEW_TAG)..."

# 1. Download all current assets from the latest release
mkdir -p "$STAGING_DIR"
echo "==> Downloading current release assets..."
if ! gh release download --dir "$STAGING_DIR" --pattern '*' --skip-existing 2> /dev/null; then
    echo "No existing release found — this will be the first."
fi

# 2. Overlay newly built packages, DB files, and signatures from repo/
if [ -d repo ] && [ "$(ls -A repo/ 2> /dev/null)" ]; then
    echo "==> Overlaying new artifacts from repo/..."
    cp -f repo/*.pkg.tar.zst "$STAGING_DIR/" 2> /dev/null || true
    cp -f repo/*.sig "$STAGING_DIR/" 2> /dev/null || true
    cp -f repo/*.db.tar.gz "$STAGING_DIR/" 2> /dev/null || true
    cp -f repo/*.files.tar.gz "$STAGING_DIR/" 2> /dev/null || true
    cp -f repo/*.db "$STAGING_DIR/" 2> /dev/null || true
    cp -f repo/*.files "$STAGING_DIR/" 2> /dev/null || true
fi

# 3. Keep exactly this repo's database files and the packages the database
# lists, with their signatures. Staging inherits every file of the previous
# release (step 1): without this, each superseded version stayed for good and
# was re-uploaded at every publish, and a run that downloads every package on
# the release (fix_signatures) had several versions of one package to choose
# from. Packages removed from the repo go the same way: the database no
# longer lists them. So do files of any other name, such as the
# markwells-dev.* database the 2026-08 rename left behind. Older versions
# stay reachable in the previous releases (step 7).
DB_FILE="${STAGING_DIR}/${REPO_NAME}.db.tar.gz"
if [ ! -f "$DB_FILE" ]; then
    echo "::error::No ${REPO_NAME}.db.tar.gz in staging. Aborting release."
    exit 1
fi
declare -A LISTED
while read -r listed; do
    [ -n "$listed" ] && LISTED[$listed]=1
done < <(tar -xOf "$DB_FILE" --wildcards '*/desc' | sed -n '/^%FILENAME%$/{n;p}')
if [ ${#LISTED[@]} -eq 0 ]; then
    echo "::error::${REPO_NAME}.db.tar.gz lists no packages. Aborting release."
    exit 1
fi
for listed in "${!LISTED[@]}"; do
    if [ ! -f "${STAGING_DIR}/${listed}" ]; then
        echo "::error::The database lists ${listed}, which is not in staging. Aborting release."
        exit 1
    fi
done
declare -A KEEP
for listed in "${!LISTED[@]}"; do
    KEEP[$listed]=1
done
for db_file in "${REPO_NAME}.db" "${REPO_NAME}.db.tar.gz" \
    "${REPO_NAME}.files" "${REPO_NAME}.files.tar.gz"; do
    KEEP[$db_file]=1
done
for f in "$STAGING_DIR"/*; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    if [ -z "${KEEP[${name%.sig}]:-}" ]; then
        echo "Dropping $name (not this repo's database or a package it lists)"
        rm -f "$f"
    fi
done

# Verify we have something to upload
ASSET_COUNT=$(find "$STAGING_DIR" -maxdepth 1 -type f | wc -l)
if [ "$ASSET_COUNT" -eq 0 ]; then
    echo "::error::No assets to upload. Aborting release."
    exit 1
fi
echo "==> $ASSET_COUNT assets ready for upload."

# 4. Verify every database and package in staging against its detached
# signature. Staging inherits the previous release's assets (step 1), so a
# run that overlays a new .db without a fresh .db.sig would otherwise ship
# the OLD signature next to the NEW database — and pacman's DatabaseOptional
# treats a present-but-invalid signature as a hard error, worse than no
# signature at all. Inherited package signatures are checked too, so a key
# rotation that leaves old packages signed by a retired key surfaces here
# rather than on a node. gpg holds the public key because the publish step
# imported the signing keypair.
echo "==> Verifying asset signatures..."
for asset in "$STAGING_DIR"/*.db "$STAGING_DIR"/*.files \
    "$STAGING_DIR"/*.db.tar.gz "$STAGING_DIR"/*.files.tar.gz \
    "$STAGING_DIR"/*.pkg.tar.zst; do
    [ -f "$asset" ] || continue
    if [ ! -f "${asset}.sig" ]; then
        echo "::error::Missing signature for $(basename "$asset"). Aborting release."
        exit 1
    fi
    if ! verify_out=$(gpg --batch --verify "${asset}.sig" "$asset" 2>&1); then
        echo "::error::Signature does not verify for $(basename "$asset"). Aborting release."
        echo "$verify_out"
        exit 1
    fi
    echo "Verified $(basename "$asset")"
done

# 5. Create a draft release on the new tag
echo "==> Creating draft release on tag $NEW_TAG..."
git tag "$NEW_TAG"
git push origin "$NEW_TAG"

# Collect asset files
ASSET_FILES=()
for f in "$STAGING_DIR"/*; do
    [ -f "$f" ] && ASSET_FILES+=("$f")
done

gh release create "$NEW_TAG" \
    --draft \
    --title "Packages" \
    --notes "Arch Linux binary packages (built $(date -u +%Y-%m-%d))" \
    "${ASSET_FILES[@]}"

# 6. Publish the draft and mark as latest
echo "==> Publishing release and marking as latest..."
gh release edit "$NEW_TAG" --draft=false --latest

echo "==> Release $NEW_TAG is now live."

# 7. Clean up old releases (keep the last $KEEP_RELEASES non-draft releases)
echo "==> Cleaning up old releases (keeping last $KEEP_RELEASES)..."
OLD_TAGS=$(gh release list --limit 50 --json tagName,isDraft \
    --jq "[.[] | select(.isDraft == false)] | sort_by(.tagName) | reverse | .[${KEEP_RELEASES}:] | .[].tagName")

for old_tag in $OLD_TAGS; do
    echo "Deleting old release: $old_tag"
    gh release delete "$old_tag" --yes --cleanup-tag 2> /dev/null || true
done

echo "==> Atomic release complete."
