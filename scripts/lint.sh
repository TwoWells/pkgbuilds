#!/bin/bash
set -e

# lint.sh: Runs syntax checks on all PKGBUILDs and verifies every source
# against its pinned checksum. A mismatch HARD-FAILS the run: pins are
# written at bump time from an authoritative claim (see PROVENANCE.md), so a
# disagreeing artifact is a security signal to investigate — never something
# to re-hash and paper over. A SKIP checksum or a plain http:// source fails
# the run too: SKIP turns verification off, for git sources as well (makepkg
# checksums the git archive of a #commit= or #tag= pin).

echo "==> Linting PKGBUILDs..."

# Find all directories containing PKGBUILD
ALL_PACKAGES=$(find . -maxdepth 3 -name PKGBUILD -printf '%h\n' | sed 's|\./||' | sort)

FAILURE=0

# makepkg refuses to run as root; CI runs it as the builder user.
CAN_MAKEPKG=1
if [ "$(id -u)" -eq 0 ] && ! id -u builder > /dev/null 2>&1; then
    echo "::warning::Running as root and 'builder' user not found. Skipping source checks and verification."
    CAN_MAKEPKG=0
fi

run_makepkg() {
    local pkg="$1"
    shift
    if [ "$(id -u)" -eq 0 ]; then
        su builder -c "cd $pkg && makepkg $*"
    else
        (cd "$pkg" && makepkg "$@")
    fi
}

for pkg in $ALL_PACKAGES; do
    echo "Checking $pkg/PKGBUILD..."

    # 1. Shell syntax check
    if ! bash -n "$pkg/PKGBUILD"; then
        echo "::error file=$pkg/PKGBUILD::Bash syntax error"
        FAILURE=1
    fi

    if [ $CAN_MAKEPKG -eq 1 ]; then
        # 2. No SKIP checksums, no plain http:// sources. Read from makepkg's
        # own parse, so multi-line arrays, every algorithm and per-arch
        # arrays are covered.
        if ! srcinfo=$(run_makepkg "$pkg" --printsrcinfo); then
            echo "::error file=$pkg/PKGBUILD::makepkg --printsrcinfo failed"
            FAILURE=1
        fi
        if grep -qE '^[[:space:]]*[a-z0-9]+sums(_[A-Za-z0-9_]+)? = SKIP$' <<< "$srcinfo"; then
            echo "::error file=$pkg/PKGBUILD::A checksum is SKIP, which turns verification off. Pin a real checksum (a git source pinned by #commit= or #tag= has one too: see PROVENANCE.md)."
            FAILURE=1
        fi
        if grep -qE '^[[:space:]]*source(_[A-Za-z0-9_]+)? = ([^:/]*::)?http://' <<< "$srcinfo"; then
            echo "::error file=$pkg/PKGBUILD::A source uses plain http://. Use https."
            FAILURE=1
        fi

        # 3. Source verification (checksum check)
        echo "Verifying sources for $pkg..."
        if ! run_makepkg "$pkg" --verifysource -f; then
            echo "::error file=$pkg/PKGBUILD::Source verification FAILED — the artifact does not match its pinned checksum. This is a security signal: find out why the upstream bytes changed before touching the pin (see PROVENANCE.md). Never re-pin just to make the build pass."
            FAILURE=1
        fi
    fi

    # 4. namcap check (if available)
    if command -v namcap > /dev/null; then
        if ! namcap -r PKGBUILD "$pkg/PKGBUILD" > /dev/null; then
            :
        fi
    fi
done

if [ $FAILURE -eq 1 ]; then
    echo "Linting failed."
    exit 1
fi

echo "Linting passed."
