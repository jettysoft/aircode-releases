#!/usr/bin/env bash
# Uninstall AirX (the commands airx, airxlite and, from before the rename,
# aircode) and, optionally, all user data.
#
# Default: removes installed binaries, build channels, and the launcher
# symlink, but keeps user data (config, auth, sessions, logs) so a clean
# reinstall picks up where you left off.
#
# Flags:
#   --purge     Also delete ~/.airx (config, auth, sessions, logs, memory), and
#               ~/.aircode, the same folder on an install from before the rename.
#   --dry-run   Print what would be removed without deleting anything.
#   --yes       Skip the confirmation prompt.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/jettysoft/aircode-releases/main/uninstall.sh | bash
#   bash scripts/uninstall.sh --purge
set -euo pipefail

info() { printf '\033[1;34m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
err()  { printf '\033[1;31merror: %s\033[0m\n' "$*" >&2; exit 1; }

PURGE=false
DRY_RUN=false
ASSUME_YES=false

for arg in "$@"; do
  case "$arg" in
    --purge)   PURGE=true ;;
    --dry-run) DRY_RUN=true ;;
    --yes|-y)  ASSUME_YES=true ;;
    --help|-h)
      sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) err "Unknown flag: $arg (supported: --purge, --dry-run, --yes)" ;;
  esac
done

OS="$(uname -s)"
case "$OS" in
  MINGW*|MSYS*|CYGWIN*)
    HOME_PARENT="${LOCALAPPDATA:?LOCALAPPDATA not set}"
    HOME_NAMES=("airx" "aircode")
    EXE=".exe"
    ;;
  *)
    HOME_PARENT="$HOME"
    HOME_NAMES=(".airx" ".aircode")
    EXE=""
    ;;
esac

# AirX's own folders: the one a new install has, and the one an install from
# before the rename keeps. A computer can hold either or, after an older copy
# was run again, both; every one that exists is cleaned.
AIRX_HOMES=()
for name in "${HOME_NAMES[@]}"; do
  [ -d "$HOME_PARENT/$name" ] && AIRX_HOMES+=("$HOME_PARENT/$name")
done

# Where the commands are. The setting is AIRX_INSTALL_DIR; its name before the
# rename still works and wins when both are set.
INSTALL_DIR_SETTING="${AIRCODE_INSTALL_DIR:-${AIRX_INSTALL_DIR:-}}"
LAUNCHER_DIRS=()
if [ -n "$INSTALL_DIR_SETTING" ]; then
  LAUNCHER_DIRS+=("$INSTALL_DIR_SETTING")
elif [ "$EXE" = ".exe" ]; then
  for name in "${HOME_NAMES[@]}"; do
    LAUNCHER_DIRS+=("$HOME_PARENT/$name/bin")
  done
else
  LAUNCHER_DIRS+=("$HOME/.local/bin")
fi

# The commands: `airx`, its second name `airxlite`, and `aircode` from before
# the rename to AirX.
LAUNCHER_NAMES=("airx$EXE" "airxlite$EXE" "aircode$EXE")

# Whether the command at "$1" is ours to remove. `aircode` always was. The two
# new names are checked first, because the folder they sit in (~/.local/bin)
# is shared with other tools: ours is a link into the build store, a file
# inside AirX's own folder (Windows), a copy of the installed program, or the
# small wrapper the installer writes on Termux.
is_our_launcher() {
  local path="$1"
  [ -e "$path" ] || [ -L "$path" ] || return 1
  case "${path##*/}" in
    aircode|aircode.exe) return 0 ;;
  esac
  if [ -L "$path" ]; then
    case "$(readlink "$path")" in
      */.airx/builds/*|*/airx/builds/*|*/.aircode/builds/*|*/aircode/builds/*) return 0 ;;
    esac
    return 1
  fi
  local airx_home channel
  for airx_home in ${AIRX_HOMES[@]+"${AIRX_HOMES[@]}"}; do
    case "$path" in
      "$airx_home"/*) return 0 ;;
    esac
    for channel in stable current; do
      if [ -f "$airx_home/builds/$channel/aircode$EXE" ] && cmp -s "$path" "$airx_home/builds/$channel/aircode$EXE"; then
        return 0
      fi
    done
  done
  # The Termux wrapper: a few lines of shell that start the installed program.
  local start
  start="$(head -c 400 "$path" 2>/dev/null | tr -d '\0' || true)"
  case "$start" in
    *builds/stable/aircode*) return 0 ;;
  esac
  return 1
}

# Collect removal targets.
TARGETS=()
LAUNCHERS=()
for launcher_dir in "${LAUNCHER_DIRS[@]}"; do
  for name in "${LAUNCHER_NAMES[@]}"; do
    if is_our_launcher "$launcher_dir/$name"; then
      LAUNCHERS+=("$launcher_dir/$name")
      TARGETS+=("$launcher_dir/$name (command)")
    fi
  done
done
for airx_home in ${AIRX_HOMES[@]+"${AIRX_HOMES[@]}"}; do
  if [ "$PURGE" = true ]; then
    TARGETS+=("$airx_home (ALL user data: config, auth, sessions, logs, memory)")
  elif [ -d "$airx_home/builds" ]; then
    TARGETS+=("$airx_home/builds (installed binaries: stable/current/canary/versions)")
  fi
done

# Compatibility wrapper installed by some setups.
SELFDEV_WRAPPER="$HOME/.local/bin/selfdev"
if [ -f "$SELFDEV_WRAPPER" ] && grep -q "aircode" "$SELFDEV_WRAPPER" 2>/dev/null; then
  TARGETS+=("$SELFDEV_WRAPPER (selfdev wrapper)")
fi

# The launch shortcut's helper on macOS: a LaunchAgent that runs the program
# from the build store, so it goes with it (it would otherwise keep starting a
# program that is no longer there). Only AirX's own helper is touched, the one
# that runs the shortcut listener; com.jcode.hotkey is its name from before the
# rename to AirCode.
HOTKEY_AGENTS=()
if [ "$OS" = "Darwin" ]; then
  for label in com.aircode.hotkey com.jcode.hotkey; do
    agent="$HOME/Library/LaunchAgents/$label.plist"
    if [ -f "$agent" ] && grep -q -- '--listen-macos-hotkey' "$agent" 2>/dev/null; then
      HOTKEY_AGENTS+=("$agent")
      TARGETS+=("$agent (launch shortcut helper)")
    fi
  done
fi

if [ ${#TARGETS[@]} -eq 0 ]; then
  info "Nothing to uninstall: no AirX installation found."
  exit 0
fi

info "The following will be removed:"
for t in "${TARGETS[@]}"; do
  printf '  - %s\n' "$t"
done
if [ "$PURGE" = false ]; then
  for airx_home in ${AIRX_HOMES[@]+"${AIRX_HOMES[@]}"}; do
    warn "User data in $airx_home is kept (config, auth, sessions, logs)."
  done
  warn "Run with --purge for a full wipe."
fi

if [ "$DRY_RUN" = true ]; then
  info "Dry run: nothing was deleted."
  exit 0
fi

if [ "$ASSUME_YES" = false ]; then
  if [ -t 0 ]; then
    printf 'Proceed? [y/N] '
    read -r reply
    case "$reply" in
      y|Y|yes|YES) ;;
      *) info "Aborted."; exit 1 ;;
    esac
  else
    # Piped (curl | bash): require explicit --yes to avoid accidental deletion.
    err "stdin is not a terminal; re-run with --yes to confirm (e.g. curl ... | bash -s -- --yes)"
  fi
fi

# Stop any running aircode server so files are not recreated mid-wipe.
if command -v pkill >/dev/null 2>&1; then
  pkill -f 'aircode( .*)? serve' 2>/dev/null || true
fi

remove() {
  local path="$1"
  if [ -e "$path" ] || [ -L "$path" ]; then
    rm -rf -- "$path"
    info "Removed $path"
  fi
}

for agent in ${HOTKEY_AGENTS[@]+"${HOTKEY_AGENTS[@]}"}; do
  launchctl unload "$agent" >/dev/null 2>&1 || true
  remove "$agent"
done
for launcher in ${LAUNCHERS[@]+"${LAUNCHERS[@]}"}; do
  remove "$launcher"
done
for airx_home in ${AIRX_HOMES[@]+"${AIRX_HOMES[@]}"}; do
  if [ "$PURGE" = true ]; then
    remove "$airx_home"
  else
    remove "$airx_home/builds"
  fi
done
if [ -f "$SELFDEV_WRAPPER" ] && grep -q "aircode" "$SELFDEV_WRAPPER" 2>/dev/null; then
  remove "$SELFDEV_WRAPPER"
fi

# On Windows (Git Bash), also remove the launcher dir from the persisted user
# PATH, mirroring what install.sh added. Case- and trailing-slash-insensitive,
# best-effort: a PATH cleanup failure must not fail the uninstall.
case "$OS" in
  MINGW*|MSYS*|CYGWIN*)
    if command -v powershell.exe >/dev/null 2>&1; then
      _win_path_key() { printf '%s' "$1" | sed 's|[\\/]*$||' | tr '[:upper:]' '[:lower:]'; }
      # Every folder the commands can be in (see LAUNCHER_DIRS), one at a time.
      for launcher_dir in "${LAUNCHER_DIRS[@]}"; do
        win_launcher_dir=$(cygpath -w "$launcher_dir" 2>/dev/null || echo "$launcher_dir")
        current_user_path=$(powershell.exe -NoProfile -NonInteractive -Command \
          "[Environment]::GetEnvironmentVariable('Path','User')" 2>/dev/null | tr -d '\r' || true)
        target_key=$(_win_path_key "$win_launcher_dir")
        new_user_path=""
        set -f
        IFS=';'
        for entry in $current_user_path; do
          [ -n "$entry" ] || continue
          [ "$(_win_path_key "$entry")" = "$target_key" ] && continue
          if [ -z "$new_user_path" ]; then new_user_path="$entry"; else new_user_path="$new_user_path;$entry"; fi
        done
        unset IFS
        set +f
        if [ "$new_user_path" != "$current_user_path" ]; then
          if AIRCODE_NEW_USER_PATH="$new_user_path" powershell.exe -NoProfile -NonInteractive -Command \
            '[Environment]::SetEnvironmentVariable("Path", $env:AIRCODE_NEW_USER_PATH, "User")' >/dev/null 2>&1; then
            info "Removed $win_launcher_dir from your user PATH."
          fi
        fi
      done
    fi
    ;;
esac

# On Linux the launch shortcuts live in the desktop's own keyboard settings,
# which this script does not edit.
if [ "$OS" = "Linux" ]; then
  for airx_home in ${AIRX_HOMES[@]+"${AIRX_HOMES[@]}"}; do
    if [ -d "$airx_home/hotkey" ]; then
      warn "Launch shortcuts you set up for AirX stay in your desktop's keyboard settings; remove the entries named aircode there."
      break
    fi
  done
fi

info "AirX uninstalled."
if [ "$PURGE" = false ]; then
  info "Reinstall with: curl -fsSL https://raw.githubusercontent.com/jettysoft/aircode-releases/main/install.sh | bash"
else
  info "All AirX data wiped. Reinstall with: curl -fsSL https://raw.githubusercontent.com/jettysoft/aircode-releases/main/install.sh | bash"
fi
