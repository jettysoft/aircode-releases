#!/usr/bin/env bash
set -eu
# `pipefail` is not in POSIX. Debian/Ubuntu ship dash as /bin/sh and it aborts
# on `set -o pipefail` at parse time, so the documented `curl ... | sh` install
# died on line 2 with "Illegal option -o pipefail" on the most common Linux
# distributions. Re-execing under bash is not possible here -- piped into sh the
# script arrives on stdin and there is no file to re-exec -- so probe for
# support in a subshell and enable it only where it exists.
if (set -o pipefail 2>/dev/null); then
  set -o pipefail
fi

# The installer's settings are named AIRX_... (AIRX_INSTALL_DIR, AIRX_VERSION,
# AIRX_HOME and the rest). Each is read here under the name it had before the
# rename to AirX, AIRCODE_..., which still works; that older name wins when
# both are set, as it does in the program itself.
for airx_setting in INSTALL_DIR VERSION HOME RELEASE_HOST RELEASE_REPO \
  RELEASE_METADATA_BASE SOURCE_REPO_URL SKIP_LIBC_CHECK SKIP_SERVER_RELOAD \
  INSTALL_SIGNING_PUBLIC_KEY_FILE INSTALL_CONVERSION_ID; do
  eval "airx_new_value=\${AIRX_$airx_setting:-}"
  eval "airx_old_value=\${AIRCODE_$airx_setting:-}"
  if [ -n "$airx_new_value" ] && [ -z "$airx_old_value" ]; then
    eval "AIRCODE_$airx_setting=\$airx_new_value"
  fi
done
unset airx_setting airx_new_value airx_old_value

# AirX's own folder inside "$1": the folder named "$3" where an install from
# before the rename already has it, else the folder named "$2". A new install
# never creates the old folder: its presence is what tells the program that
# this is an install from before the rename.
airx_folder_in() {
  if [ -d "$1/$3" ]; then
    printf '%s' "$1/$3"
  else
    printf '%s' "$1/$2"
  fi
}

# Where release binaries live. These variables mirror
# `install_channel::RELEASE_HOST` / `RELEASE_REPO` in the Rust source and the
# `releaseHost` / `releaseRepo` variables in azure-pipelines.yml.
RELEASE_HOST="${AIRCODE_RELEASE_HOST:-https://github.com}"
REPO="${AIRCODE_RELEASE_REPO:-jettysoft/aircode-releases}"
RELEASE_METADATA_BASE="${AIRCODE_RELEASE_METADATA_BASE:-}"
# Optional source-build fallback for internal/dev environments. Public install
# paths use prebuilt release assets and do not embed a private source URL.
SOURCE_REPO_URL="${AIRCODE_SOURCE_REPO_URL:-}"
IS_WINDOWS=false
IS_TERMUX=false
INSTALL_STAGE="startup"
INSTALL_SUCCEEDED=0
INSTALL_OS="unknown"
INSTALL_ARCH="unknown"
INSTALL_VERSION="unknown"
tmpdir=""

info() { printf '\033[1;34m%s\033[0m\n' "$*"; }
err()  { printf '\033[1;31merror: %s\033[0m\n' "$*" >&2; exit 1; }

valid_release_tag() {
  printf '%s' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+([+.-][[:alnum:].-]+)?$'
}

sha256_file() {
  file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
  else
    return 1
  fi
}

valid_conversion_id() {
  printf '%s' "${AIRCODE_INSTALL_CONVERSION_ID:-}" |
    grep -Eiq '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
}

telemetry_value() {
  printf '%s' "$1" | tr -cd '[:alnum:]_. -' | cut -c1-100
}

report_install_funnel() {
  stage="$1"
  outcome="$2"
  failure_stage="${3:-}"
  [ "${AIRCODE_NO_TELEMETRY:-}" != "1" ] || return 0
  # The same switch under its name since the rename, which AirX now shows.
  [ "${AIRX_NO_TELEMETRY:-}" != "1" ] || return 0
  [ "${DO_NOT_TRACK:-}" != "1" ] || return 0
  valid_conversion_id || return 0

  payload=$(printf '{"id":"%s","event":"install_funnel","version":"%s","os":"%s","arch":"%s","conversion_id":"%s","stage":"%s","outcome":"%s","source":"installer","install_method":"shell","failure_stage":"%s"}' \
    "$AIRCODE_INSTALL_CONVERSION_ID" \
    "$(telemetry_value "$INSTALL_VERSION")" \
    "$(telemetry_value "$INSTALL_OS")" \
    "$(telemetry_value "$INSTALL_ARCH")" \
    "$AIRCODE_INSTALL_CONVERSION_ID" \
    "$(telemetry_value "$stage")" \
    "$(telemetry_value "$outcome")" \
    "$(telemetry_value "$failure_stage")")
  curl -fsS --max-time 2 -H 'Content-Type: application/json' \
    --data "$payload" https://telemetry.aircode.sh/v1/event >/dev/null 2>&1 || true
}

persist_install_conversion_id() {
  [ "${AIRCODE_NO_TELEMETRY:-}" != "1" ] || return 0
  # The same switch under its name since the rename, which AirX now shows.
  [ "${AIRX_NO_TELEMETRY:-}" != "1" ] || return 0
  [ "${DO_NOT_TRACK:-}" != "1" ] || return 0
  valid_conversion_id || return 0
  aircode_home="${AIRCODE_HOME:-$(airx_folder_in "$HOME" .airx .aircode)}"
  mkdir -p "$aircode_home" 2>/dev/null || return 0
  (umask 077; printf '%s\n' "$AIRCODE_INSTALL_CONVERSION_ID" > "$aircode_home/install_conversion_id") \
    2>/dev/null || return 0
  chmod 600 "$aircode_home/install_conversion_id" 2>/dev/null || true
}

install_exit() {
  status=$?
  trap - EXIT
  set +e
  [ -z "$tmpdir" ] || rm -rf "$tmpdir"
  if [ "$INSTALL_SUCCEEDED" = "1" ] && [ "$status" = "0" ]; then
    report_install_funnel "installer_finish" "success" ""
  else
    report_install_funnel "installer_finish" "failure" "$INSTALL_STAGE"
  fi
  exit "$status"
}
trap install_exit EXIT

INSTALL_STAGE="platform_detection"
OS="$(uname -s)"
ARCH="$(uname -m)"
INSTALL_OS="$OS"
INSTALL_ARCH="$ARCH"

if [ -n "${TERMUX_VERSION:-}" ] || [ "${PREFIX:-}" = "/data/data/com.termux/files/usr" ] || [ -d "/data/data/com.termux/files/usr" ]; then
  IS_TERMUX=true
fi

# Linux release binaries are glibc-linked (>= 2.17). musl is blocked by
# openssl-sys and aws-lc-sys -- see docs/DISTRIBUTION_AUDIT.md. On a musl-only
# host the download succeeds, the binary is executable, and it then dies with a
# bare "No such file or directory" naming a file that plainly exists, because
# it is the *interpreter* that is missing. Detect it up front and say so.
# Termux is excluded: it ships its own glibc package and has a handled path.
is_musl_only() {
  [ "${AIRCODE_SKIP_LIBC_CHECK:-}" = "1" ] && return 1
  [ "$IS_TERMUX" = true ] && return 1
  # A glibc system has an ld-linux* loader in /lib or /lib64.
  for d in /lib /lib64 /usr/lib /usr/lib64; do
    [ -d "$d" ] || continue
    for f in "$d"/ld-linux*; do
      [ -e "$f" ] && return 1
    done
  done
  # Corroborate before failing: only claim musl if we can see it.
  [ -e /lib/ld-musl-x86_64.so.1 ] && return 0
  [ -e /lib/ld-musl-aarch64.so.1 ] && return 0
  command -v apk >/dev/null 2>&1 && return 0
  return 1
}

case "$OS" in
  Linux)
    if is_musl_only; then
      err "$(printf '%s\n' \
        "AirX's Linux binaries require glibc 2.17 or newer, and this system uses musl (Alpine)." \
        "" \
        "  Options:" \
        "    - use a glibc-based image (debian, ubuntu, fedora, ...)" \
        "    - on Alpine: apk add gcompat   (unsupported, may still fail)" \
        "    - build from source by setting AIRX_SOURCE_REPO_URL to a repo you can access" \
        "" \
        "  Set AIRX_SKIP_LIBC_CHECK=1 to install anyway.")"
    fi
    case "$ARCH" in
      x86_64)  ARTIFACT="aircode-linux-x86_64" ;;
      aarch64|arm64) ARTIFACT="aircode-linux-aarch64" ;;
      *)       err "Unsupported Linux architecture: $ARCH" ;;
    esac
    ;;
  Darwin)
    case "$ARCH" in
      arm64)   ARTIFACT="aircode-macos-aarch64" ;;
      x86_64)  ARTIFACT="aircode-macos-x86_64" ;;
      *)       err "Unsupported macOS architecture: $ARCH" ;;
    esac
    ;;
  MINGW*|MSYS*|CYGWIN*)
    IS_WINDOWS=true
    WINDOWS_ARCH=""
    # Git for Windows may itself be an emulated x64 process on Windows ARM64,
    # making `uname -m` report x86_64. Prefer any ARM64 OS environment signal.
    for candidate in "${PROCESSOR_ARCHITEW6432:-}" "${PROCESSOR_ARCHITECTURE:-}" "$ARCH"; do
      case "$candidate" in
        aarch64|AARCH64|arm64|Arm64|ARM64) WINDOWS_ARCH="aarch64"; break ;;
      esac
    done
    if [ -z "$WINDOWS_ARCH" ]; then
      for candidate in "${PROCESSOR_ARCHITEW6432:-}" "${PROCESSOR_ARCHITECTURE:-}" "$ARCH"; do
        case "$candidate" in
          x86_64|X64|AMD64) WINDOWS_ARCH="x86_64"; break ;;
        esac
      done
    fi
    case "$WINDOWS_ARCH" in
      x86_64) ARTIFACT="aircode-windows-x86_64" ;;
      aarch64) ARTIFACT="aircode-windows-aarch64" ;;
      *) err "Unsupported Windows architecture: $ARCH" ;;
    esac
    ;;
  *)
    err "Unsupported OS: $OS"
    ;;
esac

report_install_funnel "installer_start" "success" ""

if [ "$IS_WINDOWS" = true ]; then
  INSTALL_DIR="${AIRCODE_INSTALL_DIR:-$(airx_folder_in "$LOCALAPPDATA" airx aircode)/bin}"
else
  INSTALL_DIR="${AIRCODE_INSTALL_DIR:-$HOME/.local/bin}"
fi

# Prefer GitHub's stable redirect when it is reachable so publication changes
# are visible immediately. AIRCODE_RELEASE_METADATA_BASE is an optional
# explicitly configured fallback for self-hosted mirrors.
INSTALL_STAGE="release_lookup"
VERSION="${AIRCODE_VERSION:-}"
if [ -z "$VERSION" ]; then
  LATEST_RELEASE_URL=$(curl -fsSIL --retry 2 --connect-timeout 10 \
    -o /dev/null -w '%{url_effective}' "${RELEASE_HOST%/}/$REPO/releases/latest" 2>/dev/null || true)
  case "$LATEST_RELEASE_URL" in
    */releases/tag/*) GITHUB_VERSION="${LATEST_RELEASE_URL##*/}" ;;
    *) GITHUB_VERSION="" ;;
  esac
  METADATA_VERSION=""
  if [ -n "$RELEASE_METADATA_BASE" ]; then
    METADATA_VERSION=$(curl -fsSL --retry 2 --connect-timeout 10 \
      "$RELEASE_METADATA_BASE/latest/version" 2>/dev/null | tr -d '\r\n' || true)
  fi
  if valid_release_tag "$GITHUB_VERSION"; then
    VERSION="$GITHUB_VERSION"
  elif valid_release_tag "$METADATA_VERSION"; then
    VERSION="$METADATA_VERSION"
    info "GitHub release lookup unavailable; using configured release metadata ($VERSION)."
  fi
fi
valid_release_tag "$VERSION" || err "Failed to determine latest version"
INSTALL_VERSION="${VERSION#v}"

GITHUB_RELEASE_BASE="${RELEASE_HOST%/}/$REPO/releases/download/$VERSION"

if [ "$IS_WINDOWS" = true ]; then
  EXE=".exe"
  builds_dir="$(airx_folder_in "$LOCALAPPDATA" airx aircode)/builds"
else
  EXE=""
  builds_dir="$(airx_folder_in "$HOME" .airx .aircode)/builds"
fi
stable_dir="$builds_dir/stable"
current_dir="$builds_dir/current"
version_dir="$builds_dir/versions"
# The command is `airx`, with `airxlite` as a second name for it. `aircode`,
# its name before the rename to AirX, is kept up to date where an earlier
# install left it and is made nowhere else. The program file inside the build
# store keeps the name `aircode`: AirX Studio and older copies look for it.
launcher_path="$INSTALL_DIR/airx${EXE}"
alias_launcher_path="$INSTALL_DIR/airxlite${EXE}"
old_launcher_path="$INSTALL_DIR/aircode${EXE}"
had_old_launcher=false
if [ -e "$old_launcher_path" ] || [ -L "$old_launcher_path" ]; then
  had_old_launcher=true
fi

EXISTING=""
if [ -x "$launcher_path" ]; then
  EXISTING=$("$launcher_path" --version 2>/dev/null | head -1 || echo "unknown")
elif [ -x "$old_launcher_path" ]; then
  EXISTING=$("$old_launcher_path" --version 2>/dev/null | head -1 || echo "unknown")
fi

if [ -n "$EXISTING" ]; then
  if echo "$EXISTING" | grep -qF "${VERSION#v}"; then
    info "AirX $VERSION is already installed — reinstalling"
  else
    info "Updating AirX: $EXISTING → $VERSION"
  fi
else
  info "Installing AirX $VERSION"
fi
info "  command: $launcher_path"

tmpdir=$(mktemp -d)

INSTALL_STAGE="artifact_download"
download_mode=""
downloaded_asset=""
DOWNLOAD_BASES=""
if [ -n "$RELEASE_METADATA_BASE" ]; then
  DOWNLOAD_BASES=$(curl -fsSL --retry 2 --connect-timeout 10 \
    "$RELEASE_METADATA_BASE/$VERSION/download-bases" 2>/dev/null || true)
fi
DOWNLOAD_BASES=$(printf '%s\n%s\n' "$DOWNLOAD_BASES" "$GITHUB_RELEASE_BASE" |
  awk '/^https:\/\/[^[:space:]]+$/ && !seen[$0]++')

# The same download has two names. In the AirX release repository it is named
# for AirX (airx-<platform>.tar.gz); in the first repository, where copies
# from before AirX had its own organisation look, it keeps the earlier name
# (aircode-<platform>.tar.gz). The bytes are the same, and so is the program
# inside the archive, which is found under $ARTIFACT either way. Whichever
# name downloads is the name looked up in that repository's signed SHA256SUMS.
AIRX_ARTIFACT="airx-${ARTIFACT#aircode-}"
for candidate in "$AIRX_ARTIFACT.tar.gz" "$ARTIFACT.tar.gz" "$ARTIFACT$EXE"; do
  while IFS= read -r base; do
    [ -n "$base" ] || continue
    if curl -fsSL --retry 2 --connect-timeout 10 \
      "${base%/}/$candidate" -o "$tmpdir/aircode.download" 2>/dev/null; then
      downloaded_asset="$candidate"
      case "$candidate" in
        *.tar.gz) download_mode="tar" ;;
        *) download_mode="bin" ;;
      esac
      break 2
    fi
  done <<EOF
$DOWNLOAD_BASES
EOF
done

# Nothing downloaded. Previously the script fell through to the install stage
# with an empty payload, producing a launcher pointing at a binary that was
# never fetched -- a silent partial install that fails later, far from its
# cause. The overwhelmingly common reason is that the release exists but this
# architecture's asset does not (a partially-published release, or a build that
# failed for one target), so name the exact URL that 404'd.
if [ -z "$download_mode" ] && ! { command -v git >/dev/null 2>&1 && command -v cargo >/dev/null 2>&1; }; then
  # No asset, and no toolchain to fall back to a source build. Refuse here
  # rather than continuing into the install stage with an empty payload, which
  # produced a launcher pointing at a binary that was never fetched.
  # Report the name this repository uses: the AirX one in the AirX
  # repository, the earlier one elsewhere.
  case "$REPO" in
    [Aa][Ii][Rr][Xx][Ll][Ii][Tt][Ee]/*) probe_url="${GITHUB_RELEASE_BASE%/}/$AIRX_ARTIFACT.tar.gz" ;;
    *) probe_url="${GITHUB_RELEASE_BASE%/}/$ARTIFACT.tar.gz" ;;
  esac
  # No -f here on purpose: -f makes curl exit non-zero on 404, which would
  # trigger the fallback and concatenate into a nonsense code like "404000".
  http_code=$(curl -sSIL -o /dev/null -w '%{http_code}' "$probe_url" 2>/dev/null || true)
  [ -n "$http_code" ] || http_code="000"
  {
    printf '\n'
    printf 'Could not download the AirX binary for this platform.\n\n'
    printf '  expected: %s\n' "$probe_url"
    printf '  status:   %s\n' "$http_code"
    printf '  platform: %s %s (asset %s)\n\n' "$OS" "$ARCH" "$ARTIFACT"
    case "$http_code" in
      404)
        printf 'The release exists but has no asset for this architecture, or the\n'
        printf 'release %s was never published. Check:\n' "$VERSION"
        printf '  %s/%s/releases/tag/%s\n\n' "${RELEASE_HOST%/}" "$REPO" "$VERSION"
        printf 'If the release is still building, wait for it to finish and retry.\n'
        ;;
      000)
        printf 'The host could not be reached at all. Check network access to %s.\n' "${RELEASE_HOST%/}"
        ;;
      *)
        printf 'The host responded with %s. If this persists it is a release-hosting\n' "$http_code"
        printf 'problem, not a problem with your machine.\n'
        ;;
    esac
    printf '\nOther install options:\n'
    printf '  brew install jettysoft/aircode/aircode\n'
    if [ -n "$SOURCE_REPO_URL" ]; then
      printf '  build from source (needs git + cargo): %s\n' "$SOURCE_REPO_URL"
    else
      printf '  build from source by setting AIRX_SOURCE_REPO_URL to a repo you can access\n'
    fi
  } >&2
  err "No installable asset for $ARTIFACT at $VERSION"
fi

if [ -n "$download_mode" ]; then
  INSTALL_STAGE="artifact_verification"
  # A release is installed only when its SHA256SUMS carries a signature by the
  # AirCode release key (SHA256SUMS.sig, RSA PKCS#1 v1.5 over SHA-256 — what
  # `openssl dgst -sha256 -sign` produces). The sums come from the same host as
  # the binary, so on their own they only prove the download was not
  # corrupted; the signature proves the release owner published them. The
  # sums and the signature must come from the SAME base, and the signature is
  # checked on the file's exact bytes (never a variable: command substitution
  # strips the trailing newline the signature covers).
  command -v openssl >/dev/null 2>&1 \
    || err "openssl is required to verify the release signature"
  signing_pub="$tmpdir/aircode-release.pub.pem"
  if [ -n "${AIRCODE_INSTALL_SIGNING_PUBLIC_KEY_FILE:-}" ]; then
    # Test-only: the installer's own test harness signs its mock release with
    # a throwaway key (scripts/test_install_conversion.sh). Nothing else
    # should set this; the aircode binary has no such override.
    cp "$AIRCODE_INSTALL_SIGNING_PUBLIC_KEY_FILE" "$signing_pub" \
      || err "Cannot read AIRX_INSTALL_SIGNING_PUBLIC_KEY_FILE"
  else
    # Same key as crates/aircode-app-core/src/update.rs and
    # scripts/release-signing-public.pem. See docs/release-signing.md.
    cat > "$signing_pub" <<'PUBKEY'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAzS08yhjTG/29iUor7FHs
GzS3ZG6uMDLyN53Bge6KkVteIDoLoM+RU8TcV7P9Twg9u2eBM2wkYGkyLmSDk186
PrqWcq+QC7tkA/nQV1a7hgQrxK9P6nAMHxCvWb3LfTQOD2BzM79JiGHZKc8QitN0
s6HRWEAHQAkzx4u0wVlAA9s2ySs9Sjr/2zRIRixHu/Sk1PDoqJE0gp+h+R2WYNVT
N44LzSHfKagcbajF7Rp7D7HWoGb1JmWYG44z9Use8Hjw2O7+CzMb3LjCQJaJL6YH
hGx9xndkjoPsLS81js7rRd6IENZjcPC6qiRU6pGkdq3URQIpxEr8IMP9h3esnU95
RwtNbv4kQy+8tMByscGhViYtFfGAcVPFbdSUvcZPkFXCCyexQpdRxJYiyivumY4g
AU9CpabqEQ/9vgufDF2KoYD8Rj5rVh8KxSH3/GlhVB3XFmlUirneaBdBCING2klR
xN0cyMzIaIx2h46LS0FE2GfhcLK7KHDzQfrynNc3fBt5AgMBAAE=
-----END PUBLIC KEY-----
PUBKEY
  fi
  EXPECTED_SHA256=""
  sums_seen=0
  signature_seen=0
  signature_failed=0
  # GitHub first; an explicitly configured metadata mirror second (release
  # hardening: no implicit public metadata host).
  sums_bases="$GITHUB_RELEASE_BASE"
  if [ -n "$RELEASE_METADATA_BASE" ]; then
    sums_bases="$sums_bases
$RELEASE_METADATA_BASE/$VERSION"
  fi
  while IFS= read -r sums_base; do
    [ -n "$sums_base" ] || continue
    rm -f "$tmpdir/SHA256SUMS" "$tmpdir/SHA256SUMS.sig"
    curl -fsSL --retry 2 --connect-timeout 10 \
      "${sums_base%/}/SHA256SUMS" -o "$tmpdir/SHA256SUMS" 2>/dev/null || continue
    [ -s "$tmpdir/SHA256SUMS" ] || continue
    candidate=$(awk -v asset="$downloaded_asset" \
      '$2 == asset || $2 == "*" asset { print tolower($1); exit }' "$tmpdir/SHA256SUMS")
    # An HTML fallback page or a sums file without this asset is not this
    # base's answer; the next base may still have the real file.
    printf '%s' "$candidate" | grep -Eq '^[0-9a-f]{64}$' || continue
    sums_seen=1
    curl -fsSL --retry 2 --connect-timeout 10 \
      "${sums_base%/}/SHA256SUMS.sig" -o "$tmpdir/SHA256SUMS.sig" 2>/dev/null || continue
    [ -s "$tmpdir/SHA256SUMS.sig" ] || continue
    signature_seen=1
    if openssl dgst -sha256 -verify "$signing_pub" -signature "$tmpdir/SHA256SUMS.sig" \
      "$tmpdir/SHA256SUMS" >/dev/null 2>&1; then
      EXPECTED_SHA256="$candidate"
      break
    fi
    signature_failed=1
  done <<EOF
$sums_bases
EOF
  if [ -z "$EXPECTED_SHA256" ]; then
    if [ "$signature_failed" = 1 ]; then
      err "Release signature verification failed for $VERSION; refusing to install"
    elif [ "$sums_seen" = 0 ]; then
      err "Could not find a trusted SHA-256 checksum for $downloaded_asset in $VERSION"
    elif [ "$signature_seen" = 0 ]; then
      err "Release $VERSION is not signed by the AirX release key (no SHA256SUMS.sig); AirX installs signed releases only"
    fi
    err "Release signature verification failed for $VERSION; refusing to install"
  fi
  info "Verified release signature: SHA256SUMS for $VERSION"
  ACTUAL_SHA256=$(sha256_file "$tmpdir/aircode.download") \
    || err "sha256sum, shasum, or openssl is required to verify the download"
  [ "$ACTUAL_SHA256" = "$EXPECTED_SHA256" ] \
    || err "SHA-256 verification failed for $downloaded_asset"
  info "Verified SHA-256: $downloaded_asset"
fi

INSTALL_STAGE="binary_install"
mkdir -p "$INSTALL_DIR" "$stable_dir" "$current_dir" "$version_dir"

version="${VERSION#v}"
dest_version_dir="$version_dir/$version"
mkdir -p "$dest_version_dir"

bin_name="aircode${EXE}"

if [ "$download_mode" = "tar" ]; then
  tar xzf "$tmpdir/aircode.download" -C "$tmpdir"
  src_bin="$tmpdir/${ARTIFACT}${EXE}"
  [ -f "$src_bin" ] || err "Downloaded archive did not contain expected binary: ${ARTIFACT}${EXE}"
  find "$tmpdir" -maxdepth 1 -type f \( -name "${ARTIFACT}${EXE}.bin" -o -name 'libssl.so*' -o -name 'libcrypto.so*' \) \
    -exec cp -f {} "$dest_version_dir/" \;
  mv "$src_bin" "$dest_version_dir/$bin_name"
elif [ "$download_mode" = "bin" ]; then
  mv "$tmpdir/aircode.download" "$dest_version_dir/$bin_name"
else
  [ -n "$SOURCE_REPO_URL" ] \
    || err "No prebuilt asset found for $ARTIFACT in $VERSION, and AIRX_SOURCE_REPO_URL is not set"
  info "No prebuilt asset found for $ARTIFACT in $VERSION; building from source..."
  command -v git >/dev/null 2>&1 || err "git is required to build from source"
  command -v cargo >/dev/null 2>&1 || err "cargo is required to build from source"

  src_dir="$tmpdir/aircode-src"
  git clone --depth 1 --branch "$VERSION" "$SOURCE_REPO_URL" "$src_dir" \
    || err "Failed to clone AirX source at $VERSION from $SOURCE_REPO_URL"
  cargo build --release --manifest-path "$src_dir/Cargo.toml" \
    || err "cargo build failed while building AirX from source"

  src_bin="$src_dir/target/release/$bin_name"
  [ -f "$src_bin" ] || err "Built binary not found at $src_bin"
  cp "$src_bin" "$dest_version_dir/$bin_name"
fi

chmod +x "$dest_version_dir/$bin_name" 2>/dev/null || true

if [ "$IS_TERMUX" = true ] && [ "$IS_WINDOWS" = false ]; then
  termux_glibc_dir="/data/data/com.termux/files/usr/glibc/lib"
  termux_glibc_linker=""
  case "$ARCH" in
    aarch64|arm64) termux_glibc_linker="$termux_glibc_dir/ld-linux-aarch64.so.1" ;;
    x86_64) termux_glibc_linker="$termux_glibc_dir/ld-linux-x86-64.so.2" ;;
  esac
  if [ "$OS" = "Linux" ] && [ -n "$termux_glibc_linker" ]; then
    if [ -x "$termux_glibc_linker" ]; then
      if command -v patchelf >/dev/null 2>&1; then
        patchelf --set-interpreter "$termux_glibc_linker" "$dest_version_dir/$bin_name" \
          || err "Failed to patch the AirX ELF interpreter for Termux glibc"
        info "Patched Termux glibc ELF interpreter: $termux_glibc_linker"
      else
        info "Termux detected: install patchelf with 'pkg install patchelf' and rerun this installer if AirX fails to start."
      fi
    else
      info "Termux detected: install glibc with 'pkg install glibc' if AirX fails due to a missing dynamic linker."
    fi
  fi
fi

# Puts the command at "$1". On Windows it is a copy of the program (a link
# there needs rights most people do not have).
write_launcher() {
  if [ "$IS_WINDOWS" = true ]; then
    cp -f "$stable_dir/$bin_name" "$1"
  elif [ "$IS_TERMUX" = true ]; then
    rm -f "$1"
    cat > "$1" <<EOF
#!/usr/bin/env bash
unset LD_PRELOAD
exec "$stable_dir/$bin_name" "\$@"
EOF
    chmod +x "$1"
  else
    ln -sfn "$stable_dir/$bin_name" "$1"
  fi
}

if [ "$IS_WINDOWS" = true ]; then
  cp -f "$dest_version_dir/$bin_name" "$stable_dir/$bin_name"
else
  ln -sfn "$dest_version_dir/$bin_name" "$stable_dir/$bin_name"
fi
printf '%s\n' "$version" > "$builds_dir/stable-version"
write_launcher "$launcher_path"
# The second name, and the old one where it was there. The install is good
# without them, so a name that cannot be written (on Windows, while a copy of
# it is running) is said and does not stop the install.
for extra_launcher in "$alias_launcher_path" "$old_launcher_path"; do
  if [ "$extra_launcher" = "$old_launcher_path" ] && [ "$had_old_launcher" != true ]; then
    continue
  fi
  if ! write_launcher "$extra_launcher" 2>/dev/null; then
    info "Could not update $extra_launcher; use $launcher_path."
  fi
done

if [ "$(uname -s)" = "Darwin" ]; then
  xattr -d com.apple.quarantine "$dest_version_dir/$bin_name" 2>/dev/null || true
fi

hotkey_setup_ready=false
case "$(uname -s)" in
Darwin|Linux)
  if "$launcher_path" setup-hotkey </dev/null >/dev/null 2>&1; then
    hotkey_setup_ready=true
  fi
  ;;
esac

# Retire any background server still running the old binary so the freshly
# installed version is picked up without the user having to kill a daemon by
# hand (issue #291). We use the graceful `server reload` path, which hands live
# headless/swarm sessions to a newly-exec'd server instead of dropping them, and
# only reloads when the running server is genuinely older than what we just
# installed (so a newer/dev daemon is never downgraded). This is best-effort:
# it must never fail the install, and it is skipped when no server is running.
INSTALL_STAGE="server_reload"
if [ "${AIRCODE_SKIP_SERVER_RELOAD:-}" != "1" ]; then
  reload_bin="$launcher_path"
  [ -x "$reload_bin" ] || reload_bin="$stable_dir/$bin_name"
  if [ -x "$reload_bin" ]; then
    if "$reload_bin" server reload </dev/null >/dev/null 2>&1; then
      info "Reloaded the running AirX server onto $VERSION (if one was active)."
    fi
  fi
fi

if [ "$IS_WINDOWS" = true ]; then
  INSTALL_STAGE="path_configuration"
  win_install_dir=$(cygpath -w "$INSTALL_DIR" 2>/dev/null || echo "$INSTALL_DIR")

  # Persist the launcher dir on the USER PATH so every future shell (PowerShell,
  # cmd, Git Bash, Windows Terminal) finds aircode without manual setup. This is
  # the Git Bash (`curl | sh`) counterpart of install.ps1's Set-AirCodeUserPath:
  # read the user PATH, drop stale aircode launcher entries (case- and trailing-
  # slash-insensitive), prepend the canonical dir, and broadcast
  # WM_SETTINGCHANGE so already-open apps can pick up the change.
  win_path_persisted=false
  _win_path_key() { printf '%s' "$1" | sed 's|[\\/]*$||' | tr '[:upper:]' '[:lower:]'; }
  if command -v powershell.exe >/dev/null 2>&1; then
    current_user_path=$(powershell.exe -NoProfile -NonInteractive -Command \
      "[Environment]::GetEnvironmentVariable('Path','User')" 2>/dev/null | tr -d '\r' || true)
    target_key=$(_win_path_key "$win_install_dir")
    new_user_path="$win_install_dir"
    set -f
    IFS=';'
    for entry in $current_user_path; do
      [ -n "$entry" ] || continue
      [ "$(_win_path_key "$entry")" = "$target_key" ] && continue
      new_user_path="$new_user_path;$entry"
    done
    unset IFS
    set +f
    if [ "$new_user_path" = "$current_user_path" ]; then
      win_path_persisted=true
    elif AIRCODE_NEW_USER_PATH="$new_user_path" powershell.exe -NoProfile -NonInteractive -Command \
      '[Environment]::SetEnvironmentVariable("Path", $env:AIRCODE_NEW_USER_PATH, "User")' >/dev/null 2>&1; then
      win_path_persisted=true
      # Broadcast WM_SETTINGCHANGE (0x001A) with the "Environment" lParam to
      # HWND_BROADCAST so running shells learn about the new PATH. Best-effort.
      # The script lives in a quoted heredoc so no bash expansion touches it;
      # setup_friction_eval.sh parse-checks this exact block with real pwsh.
      win_broadcast_ps=$(cat <<'AIRCODE_PS_BROADCAST_EOF'
$sig = '[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);'
$type = Add-Type -MemberDefinition $sig -Name 'AirCodeEnvBroadcast' -Namespace Win32 -PassThru
[UIntPtr]$result = [UIntPtr]::Zero
$type::SendMessageTimeout([IntPtr]0xffff, 0x001A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result) | Out-Null
AIRCODE_PS_BROADCAST_EOF
)
      powershell.exe -NoProfile -NonInteractive -Command "$win_broadcast_ps" >/dev/null 2>&1 || true
    fi
  fi

  echo ""
  info "✅ AirX $VERSION installed successfully!"
  echo ""
  if [ "$win_path_persisted" = true ]; then
    info "Added $win_install_dir to your user PATH. New terminals will find airx automatically."
  fi
  if command -v airx >/dev/null 2>&1; then
    info "Run 'airx' to get started."
  else
    echo "  To start using AirX in THIS terminal right now, run:"
    echo ""
    printf '    \033[1;32mexport PATH="%s:$PATH" && airx\033[0m\n' "$INSTALL_DIR"
    if [ "$win_path_persisted" != true ]; then
      echo ""
      echo "  To add airx to PATH permanently (PowerShell):"
      echo ""
      printf '    \033[1;32m[Environment]::SetEnvironmentVariable("Path", "%s;" + [Environment]::GetEnvironmentVariable("Path", "User"), "User")\033[0m\n' "$win_install_dir"
    fi
  fi
else
  INSTALL_STAGE="path_configuration"
  PATH_LINE="export PATH=\"$INSTALL_DIR:\$PATH\""
  added_to=""

  _have() { command -v "$1" >/dev/null 2>&1; }

  # Append the POSIX (bash/zsh/sh) PATH line to an rc file, idempotently.
  #   ensure_posix_rc <rc-file> <create:yes|no>
  # With create=yes the file (and parent dir) is created if missing; with
  # create=no we only touch files that already exist, so we never change how a
  # login shell resolves its startup files (e.g. creating ~/.bash_profile would
  # stop bash from reading ~/.profile).
  ensure_posix_rc() {
    rc="$1"; create="$2"
    if [ ! -f "$rc" ]; then
      [ "$create" = "yes" ] || return 0
      mkdir -p "$(dirname "$rc")"
    fi
    if ! grep -qF "$INSTALL_DIR" "$rc" 2>/dev/null; then
      printf '\n# Added by aircode installer\n%s\n' "$PATH_LINE" >> "$rc"
      added_to="$added_to $rc"
    fi
  }

  # fish uses its own syntax and does not read POSIX rc files.
  ensure_fish_rc() {
    create="$1"
    rc="${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish"
    if [ ! -f "$rc" ]; then
      [ "$create" = "yes" ] || return 0
      mkdir -p "$(dirname "$rc")"
    fi
    if ! grep -qF "$INSTALL_DIR" "$rc" 2>/dev/null; then
      {
        printf '\n# Added by aircode installer\n'
        printf 'if not contains "%s" $PATH\n' "$INSTALL_DIR"
        printf '    set -gx PATH "%s" $PATH\n' "$INSTALL_DIR"
        printf 'end\n'
      } >> "$rc"
      added_to="$added_to $rc"
    fi
  }

  # zsh: ~/.zshenv is read for every zsh invocation (login, interactive and
  # scripts), so it is the most reliable single place to export PATH.
  if _have zsh || [ "$(uname -s)" = "Darwin" ] || [ -f "$HOME/.zshenv" ] || [ -f "$HOME/.zshrc" ]; then
    ensure_posix_rc "$HOME/.zshenv" yes
  fi

  # bash: ~/.bashrc for interactive shells, ~/.profile for login shells (macOS
  # Terminal, ssh, etc.). We only create ~/.profile, never ~/.bash_profile, so
  # we don't override an existing login-file lookup order.
  if _have bash || [ -f "$HOME/.bashrc" ] || [ -f "$HOME/.bash_profile" ]; then
    ensure_posix_rc "$HOME/.bashrc" yes
  fi
  ensure_posix_rc "$HOME/.profile" yes

  # fish: only set it up when fish is installed or already configured.
  if _have fish || [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/fish/config.fish" ]; then
    ensure_fish_rc yes
  fi

  # Also patch other common startup files when they already exist, so we cover
  # users with custom login-shell setups without creating new files.
  for rc in "$HOME/.zshrc" "$HOME/.zprofile" "$HOME/.bash_profile"; do
    ensure_posix_rc "$rc" no
  done

  if [ -n "$added_to" ]; then
    info "Added $INSTALL_DIR to PATH in:$added_to"
  fi

  echo ""
  info "✅ AirX $VERSION installed successfully!"
  echo ""

  if [ "$(uname -s)" = "Darwin" ]; then
    if [ "$hotkey_setup_ready" = true ]; then
      info "Global hotkey ready: Cmd+; opens AirX from anywhere, system-wide"
    else
      info "Tip: run 'airx setup-hotkey' so Cmd+; opens AirX system-wide on macOS"
    fi
  fi

  if command -v airx >/dev/null 2>&1; then
    info "Run 'airx' to get started."
  else
    echo "  To start using AirX right now, run:"
    echo ""
    printf '    \033[1;32mexport PATH="%s:\$PATH" && airx\033[0m\n' "$INSTALL_DIR"
    echo ""
    echo "  Future terminal sessions will have airx on PATH automatically."
  fi
fi

persist_install_conversion_id
INSTALL_STAGE="complete"
INSTALL_SUCCEEDED=1
