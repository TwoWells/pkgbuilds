# Contributing to pkgbuilds

This guide provides instructions for building, testing, and adding packages to this repository.

The checksum trust policy is [PROVENANCE.md](PROVENANCE.md): read it before
touching any pin. How CI builds, signs and publishes is under [CI](#ci)
below.

## Development Environment

These instructions assume you are using Arch Linux.

### Make targets

A `Makefile` wraps the common workflows (run `make help` for the full list).
Per-package targets take `PKG=<name>`:

```bash
make build PKG=themis     # makepkg -sf
make test PKG=themis-bin  # build, then run check.sh smoke test
make checksums PKG=themis # updpkgsums
make srcinfo PKG=themis   # regenerate .SRCINFO
```

Repo-wide: `make fmt` (shfmt), `make shellcheck`, `make lint` (full CI lint),
and `make pre-commit`. These mirror the CI and pre-commit configuration, so
passing them locally matches what CI runs.

### Building Packages Locally

```bash
cd pkgs/[package-name]
makepkg -s
```

Common flags:

- `-s`: Install missing dependencies automatically
- `-f`: Force rebuild (overwrite existing package)

### Updating Checksums

If you change source URLs or manually bump versions, re-pin the checksums.
`SKIP` is rejected, by CI (`scripts/lint.sh`) and by the
`forbid-checksum-skip` pre-commit hook, so checksums must be real. That
includes `git+…#commit=` sources: makepkg checksums the `git archive` of the
pinned commit.

```bash
make checksums PKG=<name>   # or: cd pkgs/<name> && updpkgsums
```

Note that `updpkgsums` hashes whatever it downloads — fine for local work,
but the automated bumps pin from published claims instead, and CI hard-fails
on any mismatch. See [PROVENANCE.md](PROVENANCE.md) before re-pinning to
"fix" a red build.

## Repository Structure

```text
pkgs/
├── catenary-bin/
│   ├── PKGBUILD
│   ├── .local           # ← build + publish to GitHub releases
│   └── check.sh
├── lattice-markdown/
│   ├── PKGBUILD
│   └── .aur             # ← push to AUR only
└── some-package/
    ├── PKGBUILD
    ├── .local           # ← can have both markers
    ├── .aur
    └── check.sh
```

### Target Markers

| Marker   | Behavior                             |
| -------- | ------------------------------------ |
| `.local` | Build and publish to GitHub releases |
| `.aur`   | Push PKGBUILD to AUR                 |

> **Repository name:** the pacman repo and its database are named
> `twowells` (`twowells.db`), set via `REPO_NAME` in
> `scripts/lib/common.sh`. It was `markwells-dev` until the 2026-08 split;
> that name (and the personal packages) moved to
> [m-wells/pkgbuilds](https://github.com/m-wells/pkgbuilds), and
> `OLD_REPO_NAME` here drove the one-time database migration.

## Adding a New Package

1. Create directory in `pkgs/` (name must match `pkgname`)
2. Add `PKGBUILD` (for a TwoWells project, start from the templates under
   [TwoWells upstreams](#twowells-upstreams))
3. Add target marker (`.local`, `.aur`, or both)
4. Add `check.sh` smoke test (for `.local` packages)
5. Add version check script in `scripts/packages/[pkgname].sh`

### TwoWells upstreams

For an in-house project, follow the release contract and the whole pipeline
works with zero overrides — copy the `lattice-markdown`/`lattice-markdown-bin`
pair as templates (source build and prebuilt binary respectively):

- Releases tagged `vX.Y.Z`; the source package builds
  `--locked` from the tag's archive tarball, so `Cargo.lock` must be committed.
- The `-bin` package needs a `<name>-x86_64-unknown-linux-gnu.tar.gz` asset
  with the binary at the archive root, and `LICENSE` present in the tagged
  tree (fetched separately — release tarballs ship only the binary).
- The watcher polls every 30 minutes, but in-house releases don't wait for it:
  share the `DIST_DISPATCH_TOKEN` org secret with the upstream repo and add
  the `notify-distribution` job to its release workflow (copy it from
  [Lattice's release.yml](https://github.com/TwoWells/Lattice/blob/main/.github/workflows/release.yml)) —
  it dispatches `watch.yml` here the moment a release is cut.

## Automated Updates

Version checks run via GitHub Actions. Add a script in `scripts/packages/`:

```bash
# scripts/packages/example.sh
check_example() {
  local latest=$(curl -s "https://api.example.com/version")
  perform_update "example" "$latest"
}
check_example
```

Common version sources:

- **npm**: `npm view @scope/package version`
- **PyPI**: `curl -s https://pypi.org/pypi/package/json | jq -r .info.version`
- **GitHub**: `curl -s https://api.github.com/repos/org/repo/releases/latest | jq -r .tag_name`

## CI

`build.yml` runs on every push to `main`, on pull requests from this repo,
and on dispatch. The watcher dispatches it after each bump, because a push
made with the workflow token triggers no workflows.

- **prepare** sets up an Arch container and runs `scripts/lint.sh`: syntax,
  no `SKIP` checksum or plain `http://` source, and `makepkg --verifysource`
  for every package. It then picks the `.local` packages whose version
  differs from the published database.
- **build** builds them in dependency order with `makepkg -s`. Dependencies
  come from pacman alone: the official repos, this repo's published packages
  and the run's local repo. There is no AUR helper (PROVENANCE.md).
- **publish** (`main` only) signs every new package and the database, then
  cuts a release (below).
- **aur-publish** (`main` only, independent of the build) pushes each
  `.aur` package's `PKGBUILD` and generated `.SRCINFO`; an unchanged package
  is a no-op. A failure opens or updates an issue (`aur-publish-alert`), and
  `reconcile.yml` re-drives the publish four times a day if the AUR has
  drifted.

### Releases

pacman reads `releases/latest/download`, so each publish is a new release,
cut atomically by `scripts/ci/release.sh`:

1. Download the current release's assets and overlay this run's packages,
   database and signatures.
2. Keep exactly this repo's database files and the packages the database
   lists. Superseded versions, and anything else, are dropped.
3. Verify every database and package against its signature, and abort on
   any that is missing or bad.
4. Upload everything to a draft release on a timestamped tag, then publish
   it as latest. The previous release stays live until then.
5. Keep the last 3 releases, the new one included, for rollback.

### Manual runs

```bash
gh workflow run build.yml -f force_rebuild=true    # rebuild and republish every .local package
gh workflow run build.yml -f fix_signatures=true   # re-sign the database and every package (e.g. after a key rotation)
```

Publishing without a package change is only ever one of these inputs, never
a commit message.

### Secrets

| Secret                | Purpose                                            |
| --------------------- | -------------------------------------------------- |
| `GPG_PRIVATE_KEY`     | The repo signing key (packages and database)       |
| `GPG_PASSPHRASE`      | Unlocks the signing key                            |
| `AUR_SSH_PRIVATE_KEY` | Pushes to the AUR git repos                        |
| `AUR_USERNAME`        | AUR commit author                                  |
| `AUR_EMAIL`           | AUR commit email                                   |
| `GITHUB_TOKEN`        | Release uploads, issues and dispatches (automatic) |

### Container gotchas

- `archlinux:base-devel` has no `git`. Every job installs it before
  `actions/checkout`, which otherwise downloads a tarball with no `.git`.
- It has no `openssh` either: `setup.sh` installs it, and `aur-publish.sh`
  points `GIT_SSH_COMMAND` at the AUR key and at the AUR host keys pinned in
  `keys/aur_known_hosts`. If Arch rotates a host key, every AUR clone fails
  with "Host key verification failed": check the new fingerprints against
  the [AUR home page](https://aur.archlinux.org), then update that file
  (`ssh-keyscan aur.archlinux.org` prints the lines, `ssh-keygen -lf`
  their fingerprints).
- A package with an epoch has a colon in its filename, which Actions
  artifacts reject; `build.sh` renames it (`:` becomes `.`).
