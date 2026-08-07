#!/usr/bin/env python3
"""
Gameweek deadline watcher for AIrsenal.

Run hourly (via systemd timer). On each tick:
  - Cheaply checks the next FPL transfer deadline (no DB/prediction work).
  - ~24h before deadline: runs the full AIrsenal pipeline with max_hit=0
    (free transfers only) and sends a recommendation summary by email + push.
  - ~6h before deadline: re-runs the same pipeline and, since max_hit=0
    guarantees no point hits, applies the transfers/lineup/captain
    automatically, then sends a confirmation.

Imports AIrsenal as an installed library only; never modifies the AIrsenal
repo or its behaviour.

Usage:
  python gameweek_watch.py             # normal hourly tick
  python gameweek_watch.py --dry-run   # always builds + prints a preview
                                        # recommendation; never applies
                                        # anything or sends real notifications

Testing without waiting for a real deadline:
  AIRSENAL_WATCH_FAKE_NOW=2026-08-06T12:00:00Z python gameweek_watch.py
"""

from __future__ import annotations

import argparse
import json
import os
import smtplib
import ssl
import subprocess
import sys
import traceback
from datetime import datetime, timezone
from email.message import EmailMessage
from pathlib import Path

import requests

SCRIPT_DIR = Path(__file__).resolve().parent
CONFIG_PATH = SCRIPT_DIR / "notify_config.json"
STATE_PATH = SCRIPT_DIR / "state.json"
LOG_PATH = SCRIPT_DIR / "logs" / "watch.log"

# hours-before-deadline windows the plan calls for
NOTIFY_WINDOW_HOURS = (23, 25)
APPLY_WINDOW_HOURS = (5, 7)


def log(msg: str) -> None:
    line = f"{datetime.now(timezone.utc).isoformat()} {msg}"
    print(line)
    LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    with open(LOG_PATH, "a") as f:
        f.write(line + "\n")


def load_config() -> dict:
    if not CONFIG_PATH.exists():
        msg = (
            f"Missing {CONFIG_PATH}. Copy notify_config.example.json to "
            "notify_config.json, fill it in, and chmod 600 it."
        )
        raise RuntimeError(msg)
    return json.loads(CONFIG_PATH.read_text())


def load_state() -> dict:
    if STATE_PATH.exists():
        return json.loads(STATE_PATH.read_text())
    return {"last_notified_deadline": None, "last_auto_apply_deadline": None}


def save_state(state: dict) -> None:
    STATE_PATH.write_text(json.dumps(state, indent=2))


def current_time() -> datetime:
    fake = os.environ.get("AIRSENAL_WATCH_FAKE_NOW")
    if fake:
        return datetime.fromisoformat(fake.replace("Z", "+00:00"))
    return datetime.now(timezone.utc)


def parse_deadline(deadline_str: str) -> datetime:
    return datetime.fromisoformat(deadline_str.replace("Z", "+00:00"))


def find_next_deadline(
    deadlines: list[str], now: datetime
) -> tuple[str, datetime, float] | None:
    """Return (deadline_str, deadline_dt, hours_left) for the soonest future
    deadline, or None if there isn't one."""
    upcoming = []
    for d in deadlines:
        dt = parse_deadline(d)
        hours_left = (dt - now).total_seconds() / 3600
        if hours_left > 0:
            upcoming.append((d, dt, hours_left))
    if not upcoming:
        return None
    return min(upcoming, key=lambda x: x[2])


def send_email(config: dict, subject: str, body: str) -> None:
    email_cfg = config["email"]
    msg = EmailMessage()
    msg["Subject"] = subject
    msg["From"] = email_cfg["from_address"]
    msg["To"] = email_cfg["to_address"]
    msg.set_content(body)
    context = ssl.create_default_context()
    with smtplib.SMTP_SSL("smtp.gmail.com", 465, context=context) as server:
        server.login(email_cfg["from_address"], email_cfg["app_password"])
        server.send_message(msg)


def send_push(config: dict, title: str, message: str) -> None:
    topic = config["ntfy_topic"]
    subprocess.run(
        [
            "curl",
            "-s",
            "-d",
            message,
            "-H",
            f"Title: {title}",
            f"https://ntfy.sh/{topic}",
        ],
        check=True,
        capture_output=True,
    )


def send_telegram(config: dict, title: str, message: str) -> None:
    telegram_cfg = config["telegram"]
    bot_token = telegram_cfg["bot_token"]
    chat_id = telegram_cfg["chat_id"]
    text = f"*{title}*\n\n{message}"
    # Telegram messages cap at 4096 chars; truncate defensively.
    if len(text) > 4096:
        text = text[:4090] + "\n[...]"
    resp = requests.post(
        f"https://api.telegram.org/bot{bot_token}/sendMessage",
        data={
            "chat_id": chat_id,
            "text": text,
            "parse_mode": "Markdown",
        },
        timeout=15,
    )
    resp.raise_for_status()


def notify(config: dict, subject: str, body: str) -> None:
    if "email" in config:
        try:
            send_email(config, subject, body)
        except Exception:
            log("Failed to send email notification:\n" + traceback.format_exc())
    if "ntfy_topic" in config:
        try:
            send_push(config, subject, body)
        except Exception:
            log("Failed to send push notification:\n" + traceback.format_exc())
    if "telegram" in config:
        try:
            send_telegram(config, subject, body)
        except Exception:
            log("Failed to send telegram notification:\n" + traceback.format_exc())


def run_pipeline_and_get_summary(fpl_team_id: int) -> tuple[str, bool]:
    """Run update_database -> run_prediction -> run_optimize_squad(max_hit=0)
    and return (plain-English summary, whether any transfers are suggested).
    """
    import multiprocessing

    from airsenal.framework.schema import session_scope
    from airsenal.framework.utils import CURRENT_SEASON, NEXT_GAMEWEEK
    from airsenal.framework.utils import get_gameweeks_array
    from airsenal.framework.utils import session as query_session
    from airsenal.scripts.airsenal_run_pipeline import (
        run_optimize_squad,
        run_prediction,
        setup_chips,
        update_database,
    )
    from airsenal.scripts.get_transfer_suggestions import (
        build_strategy_string,
        get_transfer_suggestions,
    )

    gw_range = get_gameweeks_array(weeks_ahead=3)
    num_thread = multiprocessing.cpu_count()
    chips_played = setup_chips(
        wildcard_week=-1,
        free_hit_week=-1,
        triple_captain_week=-1,
        bench_boost_week=-1,
    )

    with session_scope() as dbsession:
        update_database(fpl_team_id, True, dbsession)
        run_prediction(gw_range=gw_range, dbsession=dbsession)
        run_optimize_squad(
            num_thread=num_thread,
            gw_range=gw_range,
            fpl_team_id=fpl_team_id,
            dbsession=dbsession,
            chips_played=chips_played,
            max_transfers=2,
            max_hit=0,  # never recommend a point hit
            allow_unused=False,
        )

    rows = get_transfer_suggestions(
        query_session,
        gameweek=NEXT_GAMEWEEK,
        season=CURRENT_SEASON,
        fpl_team_id=fpl_team_id,
    )
    if not rows:
        summary = (
            f"No transfer changes recommended - current squad is already "
            f"optimal for GW{NEXT_GAMEWEEK} (free transfers only)."
        )
        return summary, False

    summary = build_strategy_string(rows)
    if rows[0].chip_played:
        summary += f"\nChip to play: {rows[0].chip_played}"
    return summary, True


def apply_recommendation(fpl_team_id: int) -> str:
    """Apply whatever is in the transfer_suggestion table (guaranteed free
    since it was generated with max_hit=0), then set lineup/captain/
    vice-captain. Returns a short description of what was done."""
    from airsenal.scripts.make_transfers import (
        get_gw_transfer_suggestions,
        make_transfers,
    )
    from airsenal.scripts.set_lineup import set_lineup

    suggestions = get_gw_transfer_suggestions(fpl_team_id)
    if suggestions and (suggestions[0][0] or suggestions[0][1]):
        make_transfers(fpl_team_id, skip_check=True)
        transfers_note = "Transfers applied."
    else:
        transfers_note = "No transfers to apply."

    set_lineup(fpl_team_id, skip_check=True)
    return f"{transfers_note} Starting lineup and captain/vice-captain set."


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help=(
            "Always build and print a preview recommendation, ignoring the "
            "notify/apply windows and per-deadline state. Never applies "
            "transfers/lineup or sends real notifications."
        ),
    )
    args = parser.parse_args()

    from airsenal.framework.data_fetcher import FPLDataFetcher

    fetcher = FPLDataFetcher()
    fpl_team_id = fetcher.FPL_TEAM_ID
    if not fpl_team_id:
        log("FPL_TEAM_ID not configured (see `airsenal_env set`). Aborting.")
        sys.exit(1)

    try:
        deadlines = fetcher.get_transfer_deadlines()
    except Exception:
        log("Failed to fetch transfer deadlines:\n" + traceback.format_exc())
        sys.exit(1)

    now = current_time()
    nd = find_next_deadline(deadlines, now)
    if nd is None:
        log("No upcoming transfer deadlines found. Exiting.")
        return
    deadline_str, _deadline_dt, hours_left = nd
    log(f"Next deadline {deadline_str}, {hours_left:.2f}h away.")

    if args.dry_run:
        log("Dry run: building preview recommendation (windows/state ignored).")
        summary, _has_suggestions = run_pipeline_and_get_summary(fpl_team_id)
        preview = (
            f"[dry-run] Next deadline: {deadline_str} "
            f"({hours_left:.1f}h away)\n\n{summary}"
        )
        print(preview)
        log(preview)
        return

    config = load_config()
    state = load_state()
    apply_lo, apply_hi = APPLY_WINDOW_HOURS
    notify_lo, notify_hi = NOTIFY_WINDOW_HOURS

    if (
        apply_lo <= hours_left <= apply_hi
        and state.get("last_auto_apply_deadline") != deadline_str
    ):
        log("In auto-apply window; running pipeline...")
        try:
            summary, _ = run_pipeline_and_get_summary(fpl_team_id)
            applied_note = apply_recommendation(fpl_team_id)
            notify(
                config,
                f"[AIrsenal] Applied GW changes ({deadline_str})",
                f"{applied_note}\n\n{summary}",
            )
            state["last_auto_apply_deadline"] = deadline_str
            save_state(state)
            log("Auto-apply complete.")
        except Exception:
            err = traceback.format_exc()
            log("Auto-apply failed:\n" + err)
            notify(
                config,
                "[AIrsenal] MANUAL ACTION NEEDED - auto-apply failed",
                (
                    f"Auto-apply failed for deadline {deadline_str}. "
                    f"Please check your team manually.\n\n{err}"
                ),
            )
    elif (
        notify_lo <= hours_left <= notify_hi
        and state.get("last_notified_deadline") != deadline_str
    ):
        log("In notify window; running pipeline...")
        try:
            summary, _ = run_pipeline_and_get_summary(fpl_team_id)
            notify(
                config,
                f"[AIrsenal] GW deadline in ~24h ({deadline_str})",
                summary,
            )
            state["last_notified_deadline"] = deadline_str
            save_state(state)
            log("Notification sent.")
        except Exception:
            err = traceback.format_exc()
            log("Recommendation pipeline failed:\n" + err)
            notify(
                config,
                "[AIrsenal] MANUAL ACTION NEEDED - recommendation failed",
                (
                    f"Failed to generate a recommendation for deadline "
                    f"{deadline_str}.\n\n{err}"
                ),
            )
    else:
        log("Outside notify/apply windows; nothing to do.")


if __name__ == "__main__":
    main()
