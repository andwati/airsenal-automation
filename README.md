# airsenal-automation

Standalone gameweek deadline watcher for [AIrsenal](https://github.com/alan-turing-institute/AIrsenal).
Lives outside the AIrsenal repo and imports it as an installed library — never
modifies AIrsenal itself.

- ~24h before each FPL transfer deadline: runs the AIrsenal pipeline with
  `max_hit=0` (free transfers only) and sends a recommendation summary by
  email, [ntfy.sh](https://ntfy.sh) push, and/or Telegram (any combination —
  each channel is optional).
- ~6h before deadline: re-runs the same pipeline and, since `max_hit=0`
  guarantees no point hits, automatically applies the transfers, starting
  lineup, and captain/vice-captain, then sends a confirmation.
- Runs hourly via a systemd user timer (`Persistent=true`, `OnBootSec=2min`),
  so a missed hour (PC off) is caught up on next boot/login.

Docs site: <https://andwati.github.io/airsenal-automation/> (source in `docs/`).

## Quick install

Requires Linux with systemd (user session), `git`, and Python 3.10+ with `venv`.

```bash
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash
```

The installer never asks for or stores credentials. It does a read-only
preflight (git, Python 3.10+, venv support), then clones to
`~/airsenal-automation`, creates a virtualenv with
[AIrsenal](https://github.com/alan-turing-institute/AIrsenal), creates
`notify_config.json` (mode `600`, placeholders) and installs the systemd user
units with your real paths. If anything fails or you press Ctrl-C, everything
that run created is removed and anything it replaced is restored. Re-running
is safe: it keeps your config, updates the checkout and refreshes the venv.

It does **not** enable the timer, because the 6h-before-deadline run changes
your live FPL team. Fill in your settings, run the doctor, work through the
rollout steps below, then enable it (or pass `--enable`):

```bash
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash -s -- --dir ~/apps/airsenal-automation --enable
```

Options: `--dir PATH` (env `AIRSENAL_AUTOMATION_DIR`), `--venv PATH`
(env `AIRSENAL_VENV`), `--enable`. As always, you can read the script before
piping it to a shell: <https://github.com/andwati/airsenal-automation/blob/main/install.sh>.

## Setup

After installing, set these once so the commands below are copy-pasteable:

```bash
export AIRSENAL_AUTOMATION_DIR="$HOME/airsenal-automation"
export AIRSENAL_PYTHON="$AIRSENAL_AUTOMATION_DIR/.venv/bin/python"
```

Then fill in your settings (see [Where to get each setting](#where-to-get-each-setting))
and run the doctor until nothing says `FAIL`:

```bash
"$AIRSENAL_PYTHON" "$AIRSENAL_AUTOMATION_DIR/doctor.py"             # check everything
"$AIRSENAL_PYTHON" "$AIRSENAL_AUTOMATION_DIR/doctor.py" --explain   # where to get each value
"$AIRSENAL_PYTHON" "$AIRSENAL_AUTOMATION_DIR/doctor.py" --fix-perms # chmod 600 secret files
```

The doctor checks Python and AIrsenal, your FPL credentials (and confirms the
team ID exists via one read-only call to the public FPL API; use `--offline`
to skip), `notify_config.json` (valid JSON, no leftover placeholders, at least
one channel), file permissions, and the systemd units/timer/lingering. It never
prints secret values.

## Where to get each setting

**FPL credentials** are stored by AIrsenal as files in `~/.local/share/airsenal`
(mode `600`); an environment variable of the same name overrides the file. Set
them with `airsenal_env` from the venv (`$AIRSENAL_AUTOMATION_DIR/.venv/bin/airsenal_env`).

| Setting | Where to get it | How to set it |
|---|---|---|
| `FPL_TEAM_ID` | Log in at [fantasy.premierleague.com](https://fantasy.premierleague.com), open **Points** or **Pick Team**. The number in the URL is your team ID: `.../entry/1234567/event/10` → `1234567`. | `airsenal_env set -k FPL_TEAM_ID -v 1234567` |
| `FPL_LOGIN` | The email you log in to the FPL site with. | `airsenal_env set -k FPL_LOGIN -v you@example.com` |
| `FPL_PASSWORD` | Your FPL password (AIrsenal uses it to apply transfers). If you sign in with Google/Apple/Facebook, use "Forgot password" on the FPL login page to create a normal one first. | `read -rs -p 'FPL password: ' p; echo; airsenal_env set -k FPL_PASSWORD -v "$p"; unset p` |

**Notifications** live in `notify_config.json` (mode `600`). Keep at least one
channel and delete the keys you don't use.

| Setting | Where to get it |
|---|---|
| `ntfy_topic` | Make up a hard-to-guess string, e.g. `airsenal-x7k2q9m4`. Anyone who knows it can read your alerts, so treat it like a password. Install the [ntfy](https://ntfy.sh) app (or open `https://ntfy.sh/<topic>`) and subscribe to it. No account needed. |
| `email.from_address` / `email.to_address` | The Gmail address that sends the alerts, and where they are delivered (can be the same). |
| `email.app_password` | Not your Gmail password. Enable 2-Step Verification, then create an app password at [myaccount.google.com/apppasswords](https://myaccount.google.com/apppasswords) (16 characters). |
| `telegram.bot_token` | In Telegram, message [@BotFather](https://t.me/BotFather), send `/newbot` and follow the prompts. It replies with a token like `123456789:AAExampleTokenValueHere`. |
| `telegram.chat_id` | Send your new bot any message (bots can't message you first), then run `curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" \| python3 -m json.tool` and read `"chat":{"id": ...}`. |

## Testing and rollout

Work through these roughly in order. Steps 1–4 are fully safe (read-only
against your live FPL team, no real notifications sent). Step 5 onward
touches your real team and makes the automation permanent, so take those at
your own pace.

1. **Dry-run the pipeline** — builds and prints a preview recommendation;
   never applies anything or sends real notifications, regardless of how
   close the next deadline actually is:
   ```bash
   cd "$AIRSENAL_AUTOMATION_DIR"
   "$AIRSENAL_PYTHON" gameweek_watch.py --dry-run
   ```

2. **Find your next real deadline**, to build realistic test timestamps:
   ```bash
   "$AIRSENAL_PYTHON" -c "
   from airsenal.framework.data_fetcher import FPLDataFetcher
   print(FPLDataFetcher().get_transfer_deadlines()[:3])
   "
   ```
   Pick the soonest upcoming one, e.g. `2026-08-21T17:30:00Z`, and derive:
   - `NOTIFY_TEST_TIME` = deadline minus ~24h (e.g. `2026-08-20T18:00:00Z`)
   - `APPLY_TEST_TIME` = deadline minus ~6h (e.g. `2026-08-21T11:30:00Z`)

3. **Test the 24h notify path for real** (sends an actual email + push —
   confirm both arrive with a sensible recommendation):
   ```bash
   cd "$AIRSENAL_AUTOMATION_DIR"
   AIRSENAL_WATCH_FAKE_NOW="$NOTIFY_TEST_TIME" "$AIRSENAL_PYTHON" gameweek_watch.py
   ```

4. **Preview the 6h auto-apply path** (still safe — `--dry-run` overrides
   any real action). Read the printed summary carefully: it's exactly what
   a real run would apply.
   ```bash
   cd "$AIRSENAL_AUTOMATION_DIR"
   AIRSENAL_WATCH_FAKE_NOW="$APPLY_TEST_TIME" "$AIRSENAL_PYTHON" gameweek_watch.py --dry-run
   ```

5. **Only once you trust step 4's output**, run the 6h path for real once,
   deliberately, and check your team on the FPL website afterward to
   confirm it matches what step 4 previewed:
   ```bash
   cd "$AIRSENAL_AUTOMATION_DIR"
   AIRSENAL_WATCH_FAKE_NOW="$APPLY_TEST_TIME" "$AIRSENAL_PYTHON" gameweek_watch.py
   ```
   This **will** call the FPL API and change your live team (transfers,
   lineup, captain/vice-captain).

6. **Enable the hourly timer** — this is what makes it fully automatic
   going forward:
   ```bash
   systemctl --user enable --now airsenal-gameweek-watch.timer
   systemctl --user list-timers airsenal-gameweek-watch.timer
   ```

7. **Trigger one real run manually and watch it work:**
   ```bash
   systemctl --user start airsenal-gameweek-watch.service
   journalctl --user -u airsenal-gameweek-watch.service -f
   ```

8. **Confirm boot/login catch-up works** (`Persistent=true` means a missed
   hourly tick, e.g. because the machine was off, runs as soon as the timer
   is next active):
   ```bash
   systemctl --user stop airsenal-gameweek-watch.timer
   # wait past an hour boundary, or just trust Persistent=true
   systemctl --user start airsenal-gameweek-watch.timer
   systemctl --user list-timers airsenal-gameweek-watch.timer
   ```
   Also make sure lingering is enabled so the timer keeps firing even when
   you're not logged into a graphical session:
   ```bash
   loginctl enable-linger "$USER"
   ```

**Logs:** `$AIRSENAL_AUTOMATION_DIR/logs/watch.log`, and
`journalctl --user -u airsenal-gameweek-watch.service`.

## License

[MIT](LICENSE)
