#!/usr/bin/env bash
# airsenal-automation installer / bootstrapper.
#
#   curl -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash
#
# Options (pass after `bash -s --`, or set the matching env var):
#   --dir PATH       install location          (AIRSENAL_AUTOMATION_DIR, default ~/airsenal-automation)
#   --venv PATH      virtualenv for AIrsenal   (AIRSENAL_VENV, default <dir>/.venv)
#   --enable         enable the hourly systemd timer when done (default: leave disabled)
#   -h, --help
#
# Safe to re-run: it updates the checkout, keeps your notify_config.json and
# never touches your FPL credentials. The timer is NOT enabled unless you ask,
# because the 6h-before-deadline run changes your live FPL team.
set -euo pipefail

REPO_URL="${AIRSENAL_AUTOMATION_REPO:-https://github.com/andwati/airsenal-automation.git}"
DIR="${AIRSENAL_AUTOMATION_DIR:-$HOME/airsenal-automation}"
VENV="${AIRSENAL_VENV:-}"
ENABLE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)    DIR="$2"; shift 2 ;;
    --venv)   VENV="$2"; shift 2 ;;
    --enable) ENABLE=1; shift ;;
    -h|--help) sed -n '2,15p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
VENV="${VENV:-$DIR/.venv}"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

need git
need python3
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
  || die "Python 3.10+ is required (found $(python3 -V 2>&1))."
python3 -c 'import venv, ensurepip' 2>/dev/null \
  || die "python3 venv support is missing (Debian/Ubuntu: apt install python3-venv)."

# 1. Fetch / update the repo
if [ -d "$DIR/.git" ]; then
  say "Updating $DIR"
  git -C "$DIR" pull --ff-only
else
  if [ -e "$DIR" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    die "$DIR exists and is not an empty git checkout."
  fi
  say "Cloning into $DIR"
  git clone "$REPO_URL" "$DIR"
fi

# 2. Python environment with AIrsenal
if [ ! -x "$VENV/bin/python" ]; then
  say "Creating virtualenv at $VENV"
  python3 -m venv "$VENV"
fi
say "Installing AIrsenal (this can take a few minutes)"
"$VENV/bin/python" -m pip install --quiet --upgrade pip
"$VENV/bin/python" -m pip install --quiet --upgrade airsenal requests
PYTHON="$VENV/bin/python"

# 3. Notification config
if [ ! -f "$DIR/notify_config.json" ]; then
  cp "$DIR/notify_config.example.json" "$DIR/notify_config.json"
  chmod 600 "$DIR/notify_config.json"
  say "Created $DIR/notify_config.json (edit it before enabling the timer)"
fi

# 4. systemd user units (rendered with this machine's real paths)
if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  UNIT_DIR="$HOME/.config/systemd/user"
  mkdir -p "$UNIT_DIR"
  sed -e "s|@INSTALL_DIR@|$DIR|g" -e "s|@PYTHON@|$PYTHON|g" \
    "$DIR/systemd/airsenal-gameweek-watch.service.in" > "$UNIT_DIR/airsenal-gameweek-watch.service"
  cp "$DIR/systemd/airsenal-gameweek-watch.timer" "$UNIT_DIR/"
  systemctl --user daemon-reload
  say "Installed systemd user units in $UNIT_DIR"
  if [ "$ENABLE" = 1 ]; then
    loginctl enable-linger "$USER" 2>/dev/null || true
    systemctl --user enable --now airsenal-gameweek-watch.timer
    say "Hourly timer enabled"
  fi
else
  say "systemd user session not available; skipping unit install (run gameweek_watch.py from cron instead)"
fi

cat <<MSG

Done. Next steps:
  1. Set your FPL credentials:   $VENV/bin/airsenal_env set    # FPL_TEAM_ID, login, etc.
  2. Edit notifications:         \$EDITOR $DIR/notify_config.json
  3. Safe preview (no changes):  $PYTHON $DIR/gameweek_watch.py --dry-run
  4. When happy, enable timer:   systemctl --user enable --now airsenal-gameweek-watch.timer
     (or re-run this installer with --enable)

See $DIR/README.md for the full testing and rollout walkthrough.
MSG
