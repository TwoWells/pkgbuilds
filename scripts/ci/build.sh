#!/bin/bash
set -e

# build.sh: Builds a single package and runs its smoke test.
# Usage: ./build.sh <package_directory>

PKG="$1"

if [ -z "$PKG" ]; then
    echo "Error: Package directory argument required."
    exit 1
fi

if [ ! -d "$PKG" ]; then
    echo "Error: Directory '$PKG' not found."
    exit 1
fi

echo "==> Building package: $PKG"

# 1. Build
# Run makepkg as the builder user
# -s: install depends/makedepends/checkdepends with pacman (via sudo), --noconfirm: no prompts
#
# Dependencies come from pacman alone: the official repos, this repo's
# published packages, and the local repo built earlier in this run. There is
# no AUR helper (PROVENANCE.md: no AUR reads in CI), so an AUR-only dependency
# fails here — vendor it into pkgs/ instead.
echo "==> Building with makepkg (dependencies via pacman)..."
if ! su builder -c "cd $PKG && makepkg -s --noconfirm"; then
    echo "::error::Failed to build $PKG. If a dependency could not be resolved, it is AUR-only: vendor it into pkgs/ (see PROVENANCE.md)."
    exit 1
fi

# Rename artifact if it contains colons (GitHub Actions compatibility)
for f in "$PKG"/*.pkg.tar.zst; do
    [ -e "$f" ] || continue
    if [[ "$f" == *:* ]]; then
        new_name=$(echo "$f" | tr ':' '.')
        echo "Renaming artifact: $f -> $new_name"
        mv "$f" "$new_name"
    fi
done

# 2. Add to local repo (for inter-package dependencies)
echo "==> Adding package to local repository..."
for pkg_file in "$PKG"/*.pkg.tar.zst; do
    [ -e "$pkg_file" ] || continue
    cp "$pkg_file" /var/local-repo/
    su builder -c "repo-add /var/local-repo/local-repo.db.tar.gz /var/local-repo/$(basename "$pkg_file")"
done
pacman -Sy # Refresh package database

# 3. Smoke Test
# Look for check.sh in the package directory
if [ -f "$PKG/check.sh" ]; then
    echo "==> Running smoke test ($PKG/check.sh)..."
    chmod +x "$PKG/check.sh"
    # We run the check script.
    # It is up to the check script to decide if it needs sudo or specific user.
    # We pass the package file path as an argument to the check script if needed.
    # Find the built package
    PKG_FILE=$(find "$PKG" -name "*.pkg.tar.zst" | head -n 1)

    # Run the check script
    if ! "$PKG/check.sh" "$PKG_FILE"; then
        echo "::error::Smoke test failed for $PKG"
        exit 1
    fi
    echo "==> Smoke test passed."
else
    echo "==> No check.sh found, skipping specific smoke test."
    # Basic verification: Check if package file exists
    if ! ls "$PKG"/*.pkg.tar.zst 1> /dev/null 2>&1; then
        echo "::error::Build seemed to succeed but no .pkg.tar.zst found."
        exit 1
    fi
fi

echo "==> Build and test complete for $PKG"
