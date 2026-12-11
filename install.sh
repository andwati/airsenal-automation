#!/usr/bin/env bash
# airsenal-automation installer / bootstrapper.
#
#   curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash
#
# Order of work (so a failure never leaves a half-installed mess):
#   1. preflight   read-only checks; nothing is touched
#   2. prompts     FPL credentials + notification channels (from /dev/tty)
#   3. stage       secrets written into a private (0700) temp dir, mode 0600
#   4. install     credentials, clone, virtualenv, config, systemd units
#   Anything step 4 creates is removed (and anything it replaced is restored)
#   if the run fails or is interrupted. Re-running is safe and idempotent.
#
# Options:
#   --dir PATH   install location        (AIRSENAL_AUTOMATION_DIR, default ~/airsenal-automation)
#   --venv PATH  virtualenv location     (AIRSENAL_VENV, default <dir>/.venv)
#   --enable     enable the hourly systemd timer at the end (default: off)
#   -h, --help
#
# Non-interactive: set any of AIRSENAL_FPL_TEAM_ID, AIRSENAL_FPL_LOGIN,
# AIRSENAL_FPL_PASSWORD, AIRSENAL_NTFY_TOPIC, AIRSENAL_EMAIL_FROM,
# AIRSENAL_EMAIL_TO, AIRSENAL_EMAIL_APP_PASSWORD, AIRSENAL_TELEGRAM_TOKEN,
# AIRSENAL_TELEGRAM_CHAT_ID; a set variable is used instead of prompting.
#
# The whole script lives in main() and runs on the last line, so a truncated
# download can never execute half a script.
set -euo pipefail
umask 077

REPO_URL="${AIRSENAL_AUTOMATION_REPO:-https://github.com/andwati/airsenal-automation.git}"
DIR="${AIRSENAL_AUTOMATION_DIR:-$HOME/airsenal-automation}"
VENV="${AIRSENAL_VENV:-}"
ENABLE=0

STAGE=""            # private temp dir holding secrets until they are placed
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
    local i
    for ((i=${#CREATED[@]}-1; i>=0; i--)); do rm -rf -- "${CREATED[$i]}"; done
    for b in "${BACKUPS[@]}"; do
      cp -p -- "${b#*|}" "${b%%|*}" 2>/dev/null || true
    done
    [ "${#CREATED[@]}" -gt 0 ] || [ "${#BACKUPS[@]}" -gt 0 ] && say "rollback done"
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

# ask VAR "prompt" required|optional [secret]
# Uses the env var if already set, else prompts on /dev/tty.
ask() {
  local var=$1 prompt=$2 req=$3 secret=${4:-} val=""
  if [ -n "${!var:-}" ]; then return 0; fi
  if [ "$HAVE_TTY" = 1 ]; then
    while :; do
      if [ -n "$secret" ]; then
        printf '%s: ' "$prompt" >&2; IFS= read -rs -u 3 val; echo >&2
      else
        printf '%s: ' "$prompt" >&2; IFS= read -r -u 3 val
      fi
      [ -n "$val" ] || [ "$req" = optional ] && break
      echo "  required." >&2
    done
  elif [ "$req" = required ]; then
    die "$var is required (no terminal to prompt on; set it in the environment)."
  fi
  printf -v "$var" '%s' "$val"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir)    [ $# -ge 2 ] || die "--dir needs a path"; DIR="$2"; shift 2 ;;
      --venv)   [ $# -ge 2 ] || die "--venv needs a path"; VENV="$2"; shift 2 ;;
      --enable) ENABLE=1; shift ;;
      -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  VENV="${VENV:-$DIR/.venv}"
  DATA_HOME="${AIRSENAL_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/airsenal}"

  # ---- 1. preflight (read-only) ------------------------------------------
  need git; need python3; need install
  python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
    || die "Python 3.10+ is required (found $(python3 -V 2>&1))."
  python3 -c 'import venv, ensurepip' 2>/dev/null \
    || die "python3 venv support is missing (Debian/Ubuntu: apt install python3-venv)."
  if [ -e "$DIR" ] && [ ! -d "$DIR/.git" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    die "$DIR exists and is not an airsenal-automation checkout; use --dir."
  fi
  HAVE_TTY=0
  if [ -t 0 ]; then exec 3<&0; HAVE_TTY=1
  elif { exec 3</dev/tty; } 2>/dev/null; then HAVE_TTY=1; fi

  trap cleanup EXIT
  trap 'exit 130' INT TERM HUP
  STAGE=$(mktemp -d)            # 0700 under umask 077

  # ---- 2. prompts --------------------------------------------------------
  say "FPL credentials (stored in $DATA_HOME, mode 600; never in this repo)"
  local keep_fpl=0
  if [ -f "$DATA_HOME/FPL_TEAM_ID" ] && [ -f "$DATA_HOME/FPL_LOGIN" ] && [ -f "$DATA_HOME/FPL_PASSWORD" ] \
     && [ -z "${AIRSENAL_FPL_TEAM_ID:-}" ]; then
    keep_fpl=1; say "existing FPL credentials found; keeping them"
  fi
  if [ "$keep_fpl" = 0 ]; then
    ask AIRSENAL_FPL_TEAM_ID  "FPL team ID (number in the URL on fantasy.premierleague.com)" required
    [[ "$AIRSENAL_FPL_TEAM_ID" =~ ^[0-9]+$ ]] || die "FPL team ID must be a number."
    ask AIRSENAL_FPL_LOGIN    "FPL login email" required
    ask AIRSENAL_FPL_PASSWORD "FPL password" required secret
  fi

  local keep_cfg=0
  if [ -f "$DIR/notify_config.json" ] && [ -z "${AIRSENAL_NTFY_TOPIC:-}${AIRSENAL_EMAIL_FROM:-}${AIRSENAL_TELEGRAM_TOKEN:-}" ]; then
    keep_cfg=1; say "existing $DIR/notify_config.json found; keeping it"
  fi
  if [ "$keep_cfg" = 0 ]; then
    say "Notifications — press Enter to skip any channel"
    ask AIRSENAL_NTFY_TOPIC "ntfy topic (hard-to-guess string, e.g. airsenal-x7k2q9)" optional
    ask AIRSENAL_EMAIL_FROM "Gmail address to send from" optional
    if [ -n "${AIRSENAL_EMAIL_FROM:-}" ]; then
      ask AIRSENAL_EMAIL_TO           "Send notifications to [same address]" optional
      AIRSENAL_EMAIL_TO="${AIRSENAL_EMAIL_TO:-$AIRSENAL_EMAIL_FROM}"
      ask AIRSENAL_EMAIL_APP_PASSWORD "Gmail app password (myaccount.google.com/apppasswords)" required secret
    fi
    ask AIRSENAL_TELEGRAM_TOKEN "Telegram bot token from @BotFather" optional secret
    if [ -n "${AIRSENAL_TELEGRAM_TOKEN:-}" ]; then
      ask AIRSENAL_TELEGRAM_CHAT_ID "Telegram chat ID" required
    fi
    if [ -z "${AIRSENAL_NTFY_TOPIC:-}${AIRSENAL_EMAIL_FROM:-}${AIRSENAL_TELEGRAM_TOKEN:-}" ]; then
      warn "no notification channel configured; you will get no alerts until you edit notify_config.json"
    fi
  fi

  # ---- 3. stage secrets (private dir, correct modes) ----------------------
  if [ "$keep_fpl" = 0 ]; then
    printf '%s' "$AIRSENAL_FPL_TEAM_ID"  > "$STAGE/FPL_TEAM_ID"
    printf '%s' "$AIRSENAL_FPL_LOGIN"    > "$STAGE/FPL_LOGIN"
    printf '%s' "$AIRSENAL_FPL_PASSWORD" > "$STAGE/FPL_PASSWORD"
  fi
  if [ "$keep_cfg" = 0 ]; then
    python3 -I - "$STAGE/notify_config.json" <<'PY'
import json, os, sys
e = os.environ.get
cfg = {}
if e("AIRSENAL_NTFY_TOPIC"):
    cfg["ntfy_topic"] = e("AIRSENAL_NTFY_TOPIC")
if e("AIRSENAL_EMAIL_FROM"):
    cfg["email"] = {"from_address": e("AIRSENAL_EMAIL_FROM"),
                    "to_address": e("AIRSENAL_EMAIL_TO"),
                    "app_password": e("AIRSENAL_EMAIL_APP_PASSWORD")}
if e("AIRSENAL_TELEGRAM_TOKEN"):
    cfg["telegram"] = {"bot_token": e("AIRSENAL_TELEGRAM_TOKEN"),
                       "chat_id": e("AIRSENAL_TELEGRAM_CHAT_ID")}
with open(sys.argv[1], "w") as f:
    json.dump(cfg, f, indent=2); f.write("\n")
PY
  fi
  unset AIRSENAL_FPL_PASSWORD AIRSENAL_EMAIL_APP_PASSWORD AIRSENAL_TELEGRAM_TOKEN

  # ---- 4. install (the messy part; rolled back on failure) ----------------
  if [ "$keep_fpl" = 0 ]; then
    [ -d "$DATA_HOME" ] || { mkdir -p -- "$DATA_HOME"; CREATED+=("$DATA_HOME"); }
    for k in FPL_TEAM_ID FPL_LOGIN FPL_PASSWORD; do place "$STAGE/$k" "$DATA_HOME/$k" 600; done
    say "FPL credentials saved"
  fi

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

  if [ "$keep_cfg" = 0 ]; then
    place "$STAGE/notify_config.json" "$DIR/notify_config.json" 600
    say "Notification config written"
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

Done. Nothing has touched your FPL team yet.
  1. Safe preview (read-only):   $PYTHON $DIR/gameweek_watch.py --dry-run
  2. Test notifications + the 6h path using the steps in $DIR/README.md
  3. Go live:                    systemctl --user enable --now airsenal-gameweek-watch.timer
                                 (or re-run this installer with --enable)
MSG
}

main "$@"
