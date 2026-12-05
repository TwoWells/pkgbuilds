#!/bin/bash
set -e

# setup.sh: Prepares the Arch Linux environment for CI jobs.

# Source common variables
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

echo "==> Setting up build environment..."

# 1. Update system and install base dependencies
# We check if we are in an Arch environment first
if [ ! -f /etc/arch-release ]; then
    echo "Error: This script must be run on Arch Linux."
    exit 1
fi

# Ensure base-devel is present (though the container should have it)
echo "==> Updating keyring..."
pacman-key --init
pacman-key --populate archlinux

# The key that signs [twowells], packages and database alike. Trusting it
# lets pacman check what this repo published before a build installs it as a
# dependency (SigLevel = Required, below). It comes from this checkout, not a
# keyserver; lsign-key names the full fingerprint, so a keys/ file holding any
# other key fails here.
pacman-key --add "${REPO_ROOT}/keys/twowells.asc"
pacman-key --lsign-key 80C3DD9FF6294102C0A5FB5CED9FEE0BB96D6A5E
pacman -Sy --noconfirm archlinux-keyring

pacman -Syu --noconfirm
pacman -S --noconfirm --needed npm fuse2 zlib github-cli sudo git base-devel jq openssh

# 2. Setup non-root builder user
if ! id -u builder > /dev/null 2>&1; then
    echo "==> Creating builder user..."
    useradd -m builder
    echo "builder ALL=(ALL) NOPASSWD: ALL" >> /etc/sudoers
fi

# 2.5 makepkg settings for CI, as a drop-in makepkg reads after makepkg.conf.
# PACKAGER: stamped into every package's metadata (pacman -Qi "Packager");
# unset, it reads "Unknown Packager". Matches the UID of the key that signs
# the repo.
# !debug: no -debug split packages. Nothing installs them, and debug costs a
# -g compile and link plus an extra package for every compiled build.
# makepkg reads OPTIONS from the end, so this entry wins over makepkg.conf's.
mkdir -p /etc/makepkg.conf.d
cat > /etc/makepkg.conf.d/ci.conf << 'EOF'
PACKAGER="Mark Wells <contact@markwells.dev>"
OPTIONS+=(!debug)
EOF

# No AUR helper, by design: CI never reads from the AUR (PROVENANCE.md).
# build.sh resolves dependencies with pacman alone, from the official repos,
# this repo's published packages and the local repo built earlier in the run.

# 3. Fix permissions for the workspace
# GitHub Actions checkouts are owned by root in containers
chown -R builder:builder .
# Allow builder to access the GITHUB_OUTPUT file (owned by root usually)
if [ -n "$GITHUB_OUTPUT" ]; then
    chmod 666 "$GITHUB_OUTPUT"
fi

# Mark workspace as safe for git: the checkout is owned by builder (above), and
# release.sh, run as root, tags and pushes each release from it.
git config --global --add safe.directory "$(pwd)"

# 4. Create local repository for inter-package dependencies
echo "==> Setting up local package repository..."
mkdir -p /var/local-repo
chown builder:builder /var/local-repo

# Add local-repo to pacman.conf
cat >> /etc/pacman.conf << 'EOF'

[local-repo]
SigLevel = Optional TrustAll
Server = file:///var/local-repo
EOF

# Determine which remote repo to use (fallback to old name for migration)
ACTIVE_REPO_NAME="${REPO_NAME}"
REPO_URL="https://github.com/${GITHUB_ORG}/${GITHUB_REPO}/releases/latest/download/${REPO_NAME}.db.tar.gz"

if ! curl -sL --output /dev/null --silent --fail "$REPO_URL"; then
    OLD_REPO_URL="https://github.com/${GITHUB_ORG}/${GITHUB_REPO}/releases/latest/download/${OLD_REPO_NAME}.db.tar.gz"
    if curl -sL --output /dev/null --silent --fail "$OLD_REPO_URL"; then
        echo "==> ${REPO_NAME} not found, falling back to ${OLD_REPO_NAME} for migration"
        ACTIVE_REPO_NAME="${OLD_REPO_NAME}"
    else
        ACTIVE_REPO_NAME=""
    fi
fi

if [ -n "$ACTIVE_REPO_NAME" ]; then
    echo "==> Adding ${ACTIVE_REPO_NAME} repository to pacman.conf"
    cat >> /etc/pacman.conf << EOF

[${ACTIVE_REPO_NAME}]
SigLevel = Required
Server = https://github.com/${GITHUB_ORG}/${GITHUB_REPO}/releases/latest/download
EOF
fi

# Initialize empty repo database with proper symlinks
touch /var/local-repo/.empty
tar -czf /var/local-repo/local-repo.db.tar.gz -T /dev/null
tar -czf /var/local-repo/local-repo.files.tar.gz -T /dev/null
ln -sf local-repo.db.tar.gz /var/local-repo/local-repo.db
ln -sf local-repo.files.tar.gz /var/local-repo/local-repo.files
chown -R builder:builder /var/local-repo

# Sync package databases. Strict: this sync checks [twowells]'s database
# signature, and a failure there must stop the run, not warn.
if ! pacman -Sy; then
    echo "::error::Failed to synchronize package databases (a bad [${ACTIVE_REPO_NAME:-${REPO_NAME}}] signature fails here)."
    exit 1
fi

echo "==> Setup complete."
