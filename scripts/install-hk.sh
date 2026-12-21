#!/usr/bin/env bash
# Install the pinned hk release binary from vendor/hk/manifest.toml into
# vendor/hk/bin and set up hk's per-repo git hooks (replacing the legacy
# scripts/hooks/pre-commit symlink).
#
# Usage: scripts/install-hk.sh [--force] [--force-local] [--check] [--uninstall]
#
#   (no flags)     download the pinned release if needed, then install hooks
#   --force        redownload the release even if the installed version matches
#   --force-local  install per-repo hooks even when global hk hooks exist
#   --check        verify only: no downloads, no changes; prints OK on success
#   --uninstall    remove hk hooks and vendor/hk/bin (manifest.toml and hk.pkl stay)

set -euo pipefail

log()  { printf '\033[1;34mLOG\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARN\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31mERR\033[0m %s\n' "$*" >&2; }

usage() {
  printf 'usage: scripts/install-hk.sh [--force] [--force-local] [--check] [--uninstall]\n' >&2
}

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  err "not inside a git repository; run from the repo or any of its subdirectories"
  exit 1
}
cd "$REPO_ROOT"

MANIFEST="vendor/hk/manifest.toml"

MODE="install"
FORCE_DOWNLOAD=0
FORCE_LOCAL=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE_DOWNLOAD=1 ;;
    --force-local) FORCE_LOCAL=1 ;;
    --check) MODE="check" ;;
    --uninstall) MODE="uninstall" ;;
    -h|--help) usage; exit 0 ;;
    *) err "unknown flag: $1"; usage; exit 2 ;;
  esac
  shift
done
if [[ "$MODE" != "install" && ( $FORCE_DOWNLOAD -eq 1 || $FORCE_LOCAL -eq 1 ) ]]; then
  err "--force and --force-local only apply to the default install mode"
  exit 2
fi

# --- platform selection and manifest parsing ---------------------------------

OS="$(uname -s)"
ARCH="$(uname -m)"
case "${OS}-${ARCH}" in
  Darwin-arm64) PLATFORM_KEY="darwin-aarch64" ;;
  Linux-x86_64) PLATFORM_KEY="linux-x86_64-musl" ;;
  Linux-aarch64) PLATFORM_KEY="linux-aarch64-musl" ;;
  *)
    err "unsupported platform: ${OS}-${ARCH}"
    err "the manifest defines assets only for: darwin-aarch64, linux-x86_64-musl, linux-aarch64-musl (there is no asset for e.g. darwin-x86_64)"
    exit 1
    ;;
esac

MANIFEST_DATA="$(python3 - "$MANIFEST" "$PLATFORM_KEY" <<'PY'
import sys

if sys.version_info < (3, 11):
    sys.stderr.write(
        "scripts/install-hk.sh: python3 >= 3.11 is required to parse %s "
        "(needs tomllib); found %d.%d\n"
        % (sys.argv[1], sys.version_info[0], sys.version_info[1])
    )
    sys.exit(2)

import tomllib

manifest_path, platform_key = sys.argv[1], sys.argv[2]
try:
    with open(manifest_path, "rb") as fh:
        manifest = tomllib.load(fh)
    asset = manifest["assets"][platform_key]
    fields = [
        str(manifest["version"]),
        str(manifest["repo"]),
        str(manifest["install"]["dir"]),
        str(manifest["hooks"]["scope"]),
        str(asset["file"]),
        str(asset["sha256"]),
    ]
except (OSError, KeyError) as exc:
    sys.stderr.write("scripts/install-hk.sh: cannot read %s: %s\n" % (manifest_path, exc))
    sys.exit(2)

sys.stdout.write("\t".join(fields))
PY
)" || exit 1
IFS=$'\t' read -r HK_VERSION HK_REPO HK_DIR HK_SCOPE HK_FILE HK_SHA256 <<<"$MANIFEST_DATA"

if [[ ! "$HK_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  err "manifest sha256 for $PLATFORM_KEY is not a 64-character hex digest: $HK_SHA256"
  exit 1
fi
case "$HK_DIR" in
  ""|/*|*..*) err "manifest install dir must be a safe relative path, got: '$HK_DIR'"; exit 1 ;;
esac
if [[ "$HK_SCOPE" != "local" ]]; then
  err "this installer only supports [hooks] scope \"local\", got: \"$HK_SCOPE\""
  exit 1
fi

BIN_DIR="$REPO_ROOT/$HK_DIR"
HK_BIN="$BIN_DIR/hk"

# --- helpers -------------------------------------------------------------------

get_installed_version() {
  "$HK_BIN" --version 2>/dev/null || true
}

is_current() {
  [[ -x "$HK_BIN" ]] && get_installed_version | grep -qF "$HK_VERSION"
}

git_supports_hook_config() {
  local major minor
  read -r major minor < <(git --version | sed -E 's/^git version ([0-9]+)\.([0-9]+).*/\1 \2/')
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  (( major > 2 || (major == 2 && minor >= 54) ))
}

hooks_installed() {
  if git_supports_hook_config; then
    [[ -n "$(git config --local --get hook.hk-pre-commit.command 2>/dev/null || true)" ]]
  else
    [[ -e "$(git rev-parse --git-path hooks)/pre-commit" ]]
  fi
}

# --- download and install the pinned binary ------------------------------------

download_bin() {
  local tmpdir tgz url actual staging
  if ! command -v curl >/dev/null 2>&1; then
    err "curl is required to download the hk release"
    exit 1
  fi
  # The tarball lives outside the repo and is removed on any exit path.
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/hk-install.XXXXXX")"
  trap 'rm -rf "$tmpdir"' EXIT
  tgz="$tmpdir/hk.tar.gz"
  url="https://github.com/${HK_REPO}/releases/download/v${HK_VERSION}/${HK_FILE}"
  log "downloading $url"
  if ! curl --fail --location --retry 3 --output "$tgz" "$url"; then
    err "download failed: $url"
    exit 1
  fi

  if command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$tgz" | cut -d' ' -f1)"
  elif command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$tgz" | cut -d' ' -f1)"
  else
    err "no sha256 tool found (need shasum or sha256sum)"
    exit 1
  fi
  if [[ "$actual" != "$HK_SHA256" ]]; then
    err "checksum mismatch for $HK_FILE"
    err "expected $HK_SHA256"
    err "got      $actual"
    exit 1
  fi
  log "sha256 verified: $HK_SHA256"

  # Extract only the hk binary member; the rest of the tarball is discarded.
  tar -xzf "$tgz" -C "$tmpdir" hk

  mkdir -p "$BIN_DIR"
  staging="$BIN_DIR/.hk.download.$$"
  install -m 0755 "$tmpdir/hk" "$staging"
  mv -f "$staging" "$HK_BIN"

  rm -rf "$tmpdir"
  trap - EXIT
}

# --- git hook setup --------------------------------------------------------------

setup_hooks() {
  if [[ ! -f "$REPO_ROOT/hk.pkl" ]]; then
    err "hk.pkl is required at $REPO_ROOT/hk.pkl but was not found;"
    err "hk hooks have nothing to run without it, so nothing was installed"
    exit 1
  fi

  if ! "$HK_BIN" validate; then
    err "hk validate failed; fix hk.pkl before installing hooks"
    exit 1
  fi

  if [[ "$FORCE_LOCAL" -eq 0 ]] && [[ -n "$(git config --global --get-regexp '^hook\.hk-' 2>/dev/null || true)" ]]; then
    warn "global hk hooks are configured (git config --global --get-regexp '^hook.hk-'):"
    git config --global --get-regexp '^hook\.hk-' >&2 || true
    warn "hk would skip installing hooks for this repository because a global"
    warn "installation is already the single source of truth (hooks would run twice)"
    warn "remedy: run 'hk uninstall --global', or re-run this script with --force-local"
    exit 1
  fi

  local hooks_dir pre_commit target
  hooks_dir="$(git rev-parse --git-path hooks)"
  pre_commit="$hooks_dir/pre-commit"
  if [[ -L "$pre_commit" || -e "$pre_commit" ]]; then
    if [[ -L "$pre_commit" ]]; then
      target="$(readlink "$pre_commit")"
      if [[ "$target" == *"scripts/hooks/pre-commit" ]]; then
        rm "$pre_commit"
        log "removed legacy pre-commit symlink -> $target (the target file is untouched)"
      elif grep -q hk "$pre_commit" 2>/dev/null; then
        log "existing pre-commit symlink looks like an hk hook; leaving it for hk install"
      else
        err "$pre_commit is a symlink to $target, which is not the legacy project hook"
        err "remove it manually, then re-run scripts/install-hk.sh"
        exit 1
      fi
    elif grep -q hk "$pre_commit" 2>/dev/null; then
      log "existing pre-commit hook looks like an hk shim; leaving it for hk install"
    else
      err "$pre_commit exists and is not an hk hook; refusing to replace it"
      err "remove it manually (or port its behavior into hk.pkl), then re-run scripts/install-hk.sh"
      exit 1
    fi
  fi

  local path_hk
  path_hk="$(command -v hk || true)"
  if [[ -n "$path_hk" && ! "$path_hk" -ef "$HK_BIN" ]]; then
    warn "a different hk is first on PATH: $path_hk (vendored binary: $HK_BIN)"
    warn "hk hooks invoke 'hk' from PATH with the vendored directory only as a"
    warn "fallback, so the PATH copy wins; remove it or adjust PATH if unintended"
  fi

  if [[ "$FORCE_LOCAL" -eq 1 ]]; then
    "$HK_BIN" install --force-local
  else
    "$HK_BIN" install
  fi

  if ! hooks_installed; then
    err "hk did not leave a pre-commit hook behind; installation failed"
    exit 1
  fi
}

print_summary() {
  printf 'hk %s\n' "$HK_VERSION"
  printf 'binary: %s\n' "$HK_BIN"
  if git_supports_hook_config; then
    printf 'hooks: %s via git config hook.hk-pre-commit.command\n' "$HK_SCOPE"
  else
    printf 'hooks: %s via a .git/hooks/ shim\n' "$HK_SCOPE"
  fi
  printf 'verify: scripts/install-hk.sh --check\n'
  printf 'uninstall: scripts/install-hk.sh --uninstall\n'
}

# --- modes ------------------------------------------------------------------------

run_check() {
  local failed=0
  if ! is_current; then
    err "vendored hk binary missing or not at manifest version $HK_VERSION: $HK_BIN"
    failed=1
  fi
  if ! "$HK_BIN" validate >/dev/null 2>&1; then
    err "hk validate failed (is hk.pkl broken?)"
    failed=1
  fi
  if ! hooks_installed; then
    err "hk pre-commit hook is not installed for this repository"
    failed=1
  fi
  if [[ "$failed" -ne 0 ]]; then
    exit 1
  fi
  printf 'OK: hk %s at %s, %s hooks installed\n' "$HK_VERSION" "$HK_BIN" "$HK_SCOPE"
}

run_uninstall() {
  if [[ -x "$HK_BIN" ]]; then
    if "$HK_BIN" uninstall; then
      log "hk hooks removed from this repository"
    else
      warn "hk uninstall reported a failure; continuing"
    fi
  else
    log "no vendored hk binary at $HK_BIN; skipping hk uninstall"
  fi
  rm -rf "$BIN_DIR"
  log "removed $HK_DIR (kept: $MANIFEST, hk.pkl)"
}

case "$MODE" in
  check)
    run_check
    ;;
  uninstall)
    run_uninstall
    ;;
  install)
    if is_current && [[ "$FORCE_DOWNLOAD" -eq 0 ]]; then
      log "hk $HK_VERSION already installed at $HK_BIN; skipping download (use --force to redownload)"
    else
      download_bin
    fi
    if ! is_current; then
      err "installed hk does not report the manifest version $HK_VERSION: $(get_installed_version)"
      exit 1
    fi
    setup_hooks
    print_summary
    ;;
esac
