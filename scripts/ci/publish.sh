#!/bin/bash
set -e

# publish.sh: Signs packages and updates the repository database.
# Usage: ./publish.sh

# Source common variables
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

echo "==> Finalizing repository..."

# Configure GPG for non-interactive use
GPG_TTY=$(tty 2> /dev/null || echo /dev/tty)
export GPG_TTY
mkdir -p ~/.gnupg
chmod 700 ~/.gnupg
echo "allow-loopback-pinentry" >> ~/.gnupg/gpg-agent.conf
echo "pinentry-mode loopback" >> ~/.gnupg/gpg.conf
gpgconf --kill gpg-agent 2> /dev/null || true

# Ensure GPG key is imported (handled by YAML step usually, but check)
if ! gpg --list-secret-keys > /dev/null 2>&1; then
    echo "Error: GPG key not found. Ensure it was imported."
    exit 1
fi

mkdir -p repo

# 1. Gather Artifacts, remembering which files this run built (step 3 adds
# them to the database last).
NEW_PKGS=()
if [ -d "repo-artifacts" ]; then
    while IFS= read -r -d '' f; do
        mv "$f" repo/
        NEW_PKGS+=("$(basename "$f")")
    done < <(find repo-artifacts -name "*.pkg.tar.zst" -print0)
fi

# 2. Handle Removals
if [ -n "$REMOVED_JSON" ] && [ "$REMOVED_JSON" != "[]" ]; then
    echo "Processing removals: $REMOVED_JSON"
    REMOVED_LIST=$(echo "$REMOVED_JSON" | jq -r '.[]')

    if [ -f "repo/${REPO_NAME}.db.tar.gz" ]; then
        repo-remove "repo/${REPO_NAME}.db.tar.gz" $REMOVED_LIST
    else
        echo "Warning: Database not found, cannot remove packages."
    fi

    # Also drop the removed packages' files: migration and fix_signatures
    # runs download every package on the release into repo/.
    for name in $REMOVED_LIST; do
        rm -f repo/"${name}"-[0-9]*.pkg.tar.zst repo/"${name}"-[0-9]*.pkg.tar.zst.sig
    done
fi

# 3. Sign and Add New Packages
cd repo

# Sign packages
for pkg in *.pkg.tar.zst; do
    [ -f "$pkg" ] || continue
    if [ ! -f "${pkg}.sig" ]; then
        echo "Signing $pkg..."
        if [ -n "$GPG_PASSPHRASE" ]; then
            echo "$GPG_PASSPHRASE" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --detach-sign --no-armor "$pkg"
        else
            gpg --batch --yes --pinentry-mode loopback --detach-sign --no-armor "$pkg"
        fi
    fi
done

# Update Database
if [ -f "${REPO_NAME}.db.tar.gz" ] || ls *.pkg.tar.zst 1> /dev/null 2>&1; then
    echo "Updating database..."

    # What goes in, in order. repo-add replaces an entry with whatever file
    # it takes last, older or not, so order decides the version. First the
    # files already published that the database lists (a fix_signatures
    # run downloads every package on the release); files it does not list are
    # superseded versions and stay out. Then this run's builds, last, so
    # they win: a new build is what its PKGBUILD says now. Adding everything
    # in glob order once put keeper-commander 1:18.1.9-1 over 1:18.1.12-2 in
    # m-wells/pkgbuilds (1.18.1.9 sorts after 1.18.1.12); catenary-bin
    # 2.1.10 would lose to 2.1.2 the same way.
    declare -A LISTED IS_NEW
    if [ -f "${REPO_NAME}.db.tar.gz" ]; then
        while read -r listed; do
            [ -n "$listed" ] && LISTED[$listed]=1
        done < <(tar -xOf "${REPO_NAME}.db.tar.gz" --wildcards '*/desc' 2> /dev/null | sed -n '/^%FILENAME%$/{n;p}')
    fi
    for pkg in "${NEW_PKGS[@]}"; do
        IS_NEW[$pkg]=1
    done
    PKGS_TO_ADD=()
    for pkg in *.pkg.tar.zst; do
        [ -f "$pkg" ] || continue
        if [ -z "${IS_NEW[$pkg]:-}" ] && [ -n "${LISTED[$pkg]:-}" ]; then
            PKGS_TO_ADD+=("$pkg")
        fi
    done
    for pkg in "${NEW_PKGS[@]}"; do
        if [ -f "$pkg" ]; then
            PKGS_TO_ADD+=("$pkg")
        fi
    done

    # Run repo-add without --sign first to ensure it's built
    repo-add "${REPO_NAME}.db.tar.gz" "${PKGS_TO_ADD[@]}"

    # Manually sign the database files because repo-add --sign often fails in CI
    for db_file in "${REPO_NAME}.db.tar.gz" "${REPO_NAME}.files.tar.gz"; do
        [ -f "$db_file" ] || continue
        echo "Manually signing $db_file..."
        rm -f "${db_file}.sig"
        if [ -n "$GPG_PASSPHRASE" ]; then
            echo "$GPG_PASSPHRASE" | gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --detach-sign --no-armor "$db_file"
        else
            gpg --batch --yes --pinentry-mode loopback --detach-sign --no-armor "$db_file"
        fi
    done

    # Ensure files exist for pacman's default expectations (no symlinks for GitHub Releases)
    # Remove first to avoid "same file" errors if they were already copies/links
    rm -f "${REPO_NAME}.db" "${REPO_NAME}.files"
    cp -f "${REPO_NAME}.db.tar.gz" "${REPO_NAME}.db"
    cp -f "${REPO_NAME}.files.tar.gz" "${REPO_NAME}.files"

    # Sync signatures to the copied names
    [ -f "${REPO_NAME}.db.tar.gz.sig" ] && cp -f "${REPO_NAME}.db.tar.gz.sig" "${REPO_NAME}.db.sig"
    [ -f "${REPO_NAME}.files.tar.gz.sig" ] && cp -f "${REPO_NAME}.files.tar.gz.sig" "${REPO_NAME}.files.sig"
fi

# Final check: remove any 0-byte sig files which cause gh upload to fail
find . -name "*.sig" -size 0 -delete

echo "==> Repository updated successfully."
