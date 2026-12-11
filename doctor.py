#!/usr/bin/env python3
"""Check an airsenal-automation install and explain how to fix what's missing.

Usage:
  python doctor.py              # run all checks (includes one read-only FPL API call)
  python doctor.py --offline    # skip network checks
  python doctor.py --fix-perms  # chmod 600 the secret files
  python doctor.py --explain    # where to get every setting, then exit

Never prints secret values. Exit status is 1 if any check FAILs.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import stat
import subprocess
import sys
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
CONFIG = HERE / "notify_config.json"
UNIT = "airsenal-gameweek-watch"

EXPLAIN = """\
WHERE TO GET EACH SETTING
=========================

FPL credentials  (stored by AIrsenal as files in {home}, mode 600;
                  an environment variable of the same name overrides the file)

  FPL_TEAM_ID   Log in at https://fantasy.premierleague.com, open "Points" or
                "Pick Team". The number in the URL is your team ID:
                  .../entry/1234567/event/10  ->  1234567
                  airsenal_env set -k FPL_TEAM_ID -v 1234567

  FPL_LOGIN     The email address you log in to the FPL site with.
                  airsenal_env set -k FPL_LOGIN -v you@example.com

  FPL_PASSWORD  Your FPL password. Used only by AIrsenal to apply transfers.
                To keep it out of shell history:
                  read -rs -p 'FPL password: ' p; echo
                  airsenal_env set -k FPL_PASSWORD -v "$p"; unset p
                (If you sign in to FPL with Google/Apple/Facebook, set a normal
                 password first via "Forgot password" on the FPL login page.)

Notifications  (notify_config.json in {here}, mode 600; keep any ONE channel,
                delete the keys you don't use)

  ntfy_topic            Make up a hard-to-guess string, e.g. airsenal-x7k2q9m4.
                        Anyone who knows it can read your alerts, so treat it
                        like a password. Install the ntfy app (or open
                        https://ntfy.sh/<topic>) and subscribe to that topic.
                        No account needed.

  email.from_address    The Gmail address that sends the alerts.
  email.to_address      Where alerts are delivered (can be the same address).
  email.app_password    NOT your Gmail password. Turn on 2-Step Verification,
                        then create an app password at
                        https://myaccount.google.com/apppasswords
                        (16 characters; spaces optional).

  telegram.bot_token    In Telegram, message @BotFather, send /newbot, follow
                        the prompts. It replies with 123456789:AAxxxx...
  telegram.chat_id      Send your new bot any message, then open
                        https://api.telegram.org/bot<TOKEN>/getUpdates
                        and read "chat":{{"id": ...}}. That number is the chat ID.
"""

counts = {"PASS": 0, "WARN": 0, "FAIL": 0}
COLORS = {"PASS": "32", "WARN": "33", "FAIL": "31"}


def report(level: str, msg: str, hint: str | None = None) -> None:
    counts[level] += 1
    tag = f"\033[{COLORS[level]}m{level}\033[0m" if sys.stdout.isatty() else level
    print(f"[{tag}] {msg}")
    if hint:
        for line in hint.splitlines():
            print(f"       {line}")


def airsenal_home() -> Path:
    if os.environ.get("AIRSENAL_HOME"):
        return Path(os.environ["AIRSENAL_HOME"])
    try:
        from platformdirs import user_data_dir

        return Path(user_data_dir("airsenal"))
    except ImportError:
        base = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local/share")
        return Path(base) / "airsenal"


def mode_of(p: Path) -> int:
    return stat.S_IMODE(p.stat().st_mode)


def check_perms(p: Path, fix: bool) -> None:
    if mode_of(p) & 0o077:
        if fix:
            p.chmod(0o600)
            report("PASS", f"{p} was group/world readable; fixed to 600")
        else:
            report("WARN", f"{p} is mode {mode_of(p):o}, should be 600",
                   f"chmod 600 {p}   (or: python doctor.py --fix-perms)")


def check_python() -> None:
    if sys.version_info < (3, 10):
        report("FAIL", f"Python {sys.version.split()[0]} is too old (need 3.10+)")
    else:
        report("PASS", f"Python {sys.version.split()[0]}")
    try:
        import airsenal  # noqa: F401
        from airsenal import __version__

        report("PASS", f"AIrsenal {__version__} importable")
    except ImportError:
        report("FAIL", "AIrsenal is not installed in this Python",
               "Run doctor with the venv's python (see install output), or re-run install.sh.")


def check_fpl(fix: bool, offline: bool) -> str | None:
    home = airsenal_home()
    team_id = None
    missing = False
    for key, how in (
        ("FPL_TEAM_ID", "airsenal_env set -k FPL_TEAM_ID -v <number from your FPL URL>"),
        ("FPL_LOGIN", "airsenal_env set -k FPL_LOGIN -v <your FPL email>"),
        ("FPL_PASSWORD", "airsenal_env set -k FPL_PASSWORD -v <your FPL password>"),
    ):
        f = home / key
        val = os.environ.get(key)
        if val is None and f.exists():
            val = f.read_text().strip()
            check_perms(f, fix)
        if not val:
            missing = True
            report("FAIL", f"{key} is not set", how)
        else:
            if key == "FPL_TEAM_ID":
                if val.isdigit():
                    team_id = val
                else:
                    report("FAIL", "FPL_TEAM_ID is not a number", how)
                    continue
            report("PASS", f"{key} is set")
    if missing:
        print("       Run `python doctor.py --explain` for where to find each value.")
    if team_id and not offline:
        try:
            req = urllib.request.Request(
                f"https://fantasy.premierleague.com/api/entry/{team_id}/",
                headers={"User-Agent": "airsenal-automation-doctor"},
            )
            with urllib.request.urlopen(req, timeout=15) as r:
                data = json.load(r)
            report("PASS", f"FPL team {team_id} exists: \"{data.get('name', '?')}\"")
        except Exception as e:  # noqa: BLE001
            report("WARN", f"could not verify FPL team {team_id} ({e.__class__.__name__}: {e})",
                   "Check the ID, or run with --offline if this machine has no internet.")
    return team_id


def placeholder(v: object) -> bool:
    return isinstance(v, str) and (v.startswith("REPLACE") or v.endswith("@example.com"))


def check_notify(fix: bool) -> None:
    if not CONFIG.exists():
        report("FAIL", f"{CONFIG} is missing",
               f"cp {HERE}/notify_config.example.json {CONFIG} && chmod 600 {CONFIG}")
        return
    check_perms(CONFIG, fix)
    try:
        cfg = json.loads(CONFIG.read_text())
    except json.JSONDecodeError as e:
        report("FAIL", f"{CONFIG.name} is not valid JSON: {e}")
        return
    channels = 0
    topic = cfg.get("ntfy_topic")
    if topic is not None:
        if not topic or placeholder(topic):
            report("FAIL", "ntfy_topic is still the placeholder",
                   "Pick a hard-to-guess string (python doctor.py --explain), or delete the key.")
        else:
            channels += 1
            report("PASS", "ntfy channel configured")
    email = cfg.get("email")
    if email is not None:
        bad = [k for k in ("from_address", "to_address", "app_password")
               if not email.get(k) or placeholder(email.get(k))]
        if bad:
            report("FAIL", f"email settings incomplete/placeholder: {', '.join(bad)}",
                   "Fill them in (python doctor.py --explain), or delete the \"email\" block.")
        else:
            channels += 1
            report("PASS", "email channel configured")
    tg = cfg.get("telegram")
    if tg is not None:
        bad = [k for k in ("bot_token", "chat_id")
               if not tg.get(k) or placeholder(tg.get(k))]
        if bad:
            report("FAIL", f"telegram settings incomplete/placeholder: {', '.join(bad)}",
                   "Fill them in (python doctor.py --explain), or delete the \"telegram\" block.")
        else:
            channels += 1
            report("PASS", "telegram channel configured")
    if channels == 0:
        report("FAIL", "no notification channel is configured",
               "Keep at least one of ntfy_topic / email / telegram in notify_config.json.")


def systemctl(*args: str) -> str:
    r = subprocess.run(["systemctl", "--user", *args], capture_output=True, text=True)
    return r.stdout.strip()


def check_systemd() -> None:
    if not shutil.which("systemctl"):
        report("WARN", "systemctl not found; schedule gameweek_watch.py with cron instead")
        return
    unit = Path.home() / ".config/systemd/user" / f"{UNIT}.service"
    if not unit.exists():
        report("WARN", "systemd units are not installed", "Re-run install.sh.")
        return
    report("PASS", "systemd units installed")
    exec_line = next((ln for ln in unit.read_text().splitlines() if ln.startswith("ExecStart=")), "")
    py = exec_line.removeprefix("ExecStart=").split(" ")[0]
    if py and not Path(py).exists():
        report("FAIL", f"unit points to a Python that does not exist: {py}", "Re-run install.sh.")
    if systemctl("is-enabled", f"{UNIT}.timer") == "enabled":
        report("PASS", "hourly timer is enabled",
               f"next run: see `systemctl --user list-timers {UNIT}.timer`")
    else:
        report("WARN", "hourly timer is NOT enabled (nothing will run automatically)",
               "Finish the dry-run steps in the README, then:\n"
               f"systemctl --user enable --now {UNIT}.timer")
    user = os.environ.get("USER", "")
    if user and shutil.which("loginctl"):
        out = subprocess.run(["loginctl", "show-user", user, "-p", "Linger"],
                             capture_output=True, text=True).stdout.strip()
        if out == "Linger=yes":
            report("PASS", "lingering enabled (timer runs while logged out)")
        else:
            report("WARN", "lingering is off: the timer stops when you log out",
                   f"loginctl enable-linger {user}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--offline", action="store_true", help="skip network checks")
    ap.add_argument("--fix-perms", action="store_true", help="chmod 600 secret files")
    ap.add_argument("--explain", action="store_true", help="show where to get each setting")
    a = ap.parse_args()
    if a.explain:
        print(EXPLAIN.format(home=airsenal_home(), here=HERE))
        return 0
    check_python()
    check_fpl(a.fix_perms, a.offline)
    check_notify(a.fix_perms)
    check_systemd()
    print(f"\n{counts['PASS']} passed, {counts['WARN']} warnings, {counts['FAIL']} failed")
    if counts["FAIL"] == 0:
        print("Next: python gameweek_watch.py --dry-run   (read-only preview)")
    return 1 if counts["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main())
