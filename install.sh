#!/usr/bin/env bash
# airsenal-automation installer / bootstrapper.
#
#   curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash
#
# What it does (it never asks for, or stores, any credentials):
#   1. preflight   read-only checks; nothing is touched if one fails
#   2. install     clone, virtualenv + AIrsenal, notify_config.json (mode 600,
#                  from the example), systemd user units with your real paths
#   3. hand-off    tells you to run doctor.py, which checks your setup and
#                  explains where to get each credential
# If step 2 fails or is interrupted, everything this run created is removed and
# anything it replaced is restored. Re-running is safe and idempotent.
#
# Options:
#   --dir PATH   install location     (AIRSENAL_AUTOMATION_DIR, default ~/airsenal-automation)
#   --venv PATH  virtualenv location  (AIRSENAL_VENV, default <dir>/.venv)
#   --enable     enable the hourly systemd timer (default: off; run doctor first)
#   -h, --help
#
# The whole script lives in main() and runs on the last line, so a truncated
# download can never execute half a script.
set -euo pipefail
umask 077

REPO_URL="${AIRSENAL_AUTOMATION_REPO:-https://github.com/andwati/airsenal-automation.git}"
DIR="${AIRSENAL_AUTOMATION_DIR:-$HOME/airsenal-automation}"
VENV="${AIRSENAL_VENV:-}"
ENABLE=0

STAGE=""            # private temp dir for rendered files
CREATED=()          # paths this run created (removed on failure)
BACKUPS=()          # "dest|backup" for files this run replaced (restored on failure)
OK=0

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

cleanup() {
  local rc=$?
  if [ "$OK" != 1 ]; then
    if [ "$rc" -ne 0 ] && { [ "${#CREATED[@]}" -gt 0 ] || [ "${#BACKUPS[@]}" -gt 0 ]; }; then
      warn "install did not complete; rolling back what this run changed"
    fi
    local i b
    for ((i=${#CREATED[@]}-1; i>=0; i--)); do rm -rf -- "${CREATED[$i]}"; done
    for b in "${BACKUPS[@]}"; do cp -p -- "${b#*|}" "${b%%|*}" 2>/dev/null || true; done
  fi
  [ -n "$STAGE" ] && rm -rf -- "$STAGE"
  return "$rc"
}

# Install SRC at DEST with MODE, remembering how to undo it.
place() {
  local src=$1 dest=$2 mode=$3
  mkdir -p -- "$(dirname -- "$dest")"
  if [ -e "$dest" ]; then
    local bak="$STAGE/bak.${#BACKUPS[@]}"
    cp -p -- "$dest" "$bak"
    BACKUPS+=("$dest|$bak")
  else
    CREATED+=("$dest")
  fi
  install -m "$mode" -- "$src" "$dest"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir)    [ $# -ge 2 ] || die "--dir needs a path"; DIR="$2"; shift 2 ;;
      --venv)   [ $# -ge 2 ] || die "--venv needs a path"; VENV="$2"; shift 2 ;;
      --enable) ENABLE=1; shift ;;
      -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  VENV="${VENV:-$DIR/.venv}"

  # ---- 1. preflight (read-only) ------------------------------------------
  need git; need python3; need install
  python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
    || die "Python 3.10+ is required (found $(python3 -V 2>&1))."
  python3 -c 'import venv, ensurepip' 2>/dev/null \
    || die "python3 venv support is missing (Debian/Ubuntu: apt install python3-venv)."
  if [ -e "$DIR" ] && [ ! -d "$DIR/.git" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    die "$DIR exists and is not an airsenal-automation checkout; use --dir."
  fi

  trap cleanup EXIT
  trap 'exit 130' INT TERM HUP
  STAGE=$(mktemp -d)            # 0700 under umask 077

  # ---- 2. install (the messy part; rolled back on failure) ----------------
  if [ -d "$DIR/.git" ]; then
    say "Updating $DIR"
    git -C "$DIR" pull --ff-only --quiet
  else
    say "Cloning into $DIR"
    CREATED+=("$DIR")
    git clone --quiet "$REPO_URL" "$DIR"
  fi

  if [ ! -x "$VENV/bin/python" ]; then
    say "Creating virtualenv at $VENV"
    [ -e "$VENV" ] || CREATED+=("$VENV")
    python3 -m venv "$VENV"
  fi
  say "Installing AIrsenal (a few minutes)"
  "$VENV/bin/python" -m pip install --quiet --upgrade pip
  "$VENV/bin/python" -m pip install --quiet --upgrade airsenal requests
  PYTHON="$VENV/bin/python"

  if [ ! -f "$DIR/notify_config.json" ]; then
    place "$DIR/notify_config.example.json" "$DIR/notify_config.json" 600
    say "Created $DIR/notify_config.json (placeholders; doctor will tell you what to fill in)"
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
    local unit_dir="$HOME/.config/systemd/user" tpl
    tpl=$(<"$DIR/systemd/airsenal-gameweek-watch.service.in")
    tpl=${tpl//@INSTALL_DIR@/$DIR}; tpl=${tpl//@PYTHON@/$PYTHON}
    printf '%s\n' "$tpl" > "$STAGE/airsenal-gameweek-watch.service"
    place "$STAGE/airsenal-gameweek-watch.service" "$unit_dir/airsenal-gameweek-watch.service" 644
    place "$DIR/systemd/airsenal-gameweek-watch.timer" "$unit_dir/airsenal-gameweek-watch.timer" 644
    systemctl --user daemon-reload
    say "systemd user units installed"
    if [ "$ENABLE" = 1 ]; then
      loginctl enable-linger "$USER" 2>/dev/null || warn "could not enable lingering; run: loginctl enable-linger $USER"
      systemctl --user enable --now airsenal-gameweek-watch.timer
      say "hourly timer enabled"
    fi
  else
    warn "no systemd user session; skipping units (run gameweek_watch.py from cron instead)"
  fi

  OK=1
  cat <<MSG

Installed. It has not touched your FPL team and holds no credentials yet.

Next:
  1. See where to get each credential:  $PYTHON $DIR/doctor.py --explain
  2. Fill them in, then check your setup (re-run until nothing FAILs):
                                        $PYTHON $DIR/doctor.py
  3. Safe read-only preview:            $PYTHON $DIR/gameweek_watch.py --dry-run
  4. Go live (after the README's rollout steps):
                                        systemctl --user enable --now airsenal-gameweek-watch.timer
MSG
}

main "$@"
