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

## Quick install

Requires Linux with systemd (user session), `git`, and Python 3.10+ with `venv`.

```bash
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash
```

The installer works in this order, so a failed run never leaves a mess:

1. read-only preflight (git, Python 3.10+, venv support);
2. prompts for your FPL team ID/login/password and any notification channels
   (ntfy, Gmail, Telegram — press Enter to skip one);
3. secrets go into a private temp dir and are installed mode `600`
   (FPL credentials in `~/.local/share/airsenal`, notification config in the
   checkout);
4. only then the messy part: clone to `~/airsenal-automation`, create a
   virtualenv with [AIrsenal](https://github.com/alan-turing-institute/AIrsenal),
   and install the systemd user units with your real paths.

If anything fails or you press Ctrl-C, everything that run created is removed
and anything it replaced is restored. Re-running is safe: it keeps existing
credentials/config, updates the checkout, and refreshes the venv. It does
**not** enable the timer, because the 6h-before-deadline run changes your live
FPL team — enable it yourself once you have worked through the rollout steps
below, or pass `--enable`:

```bash
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/andwati/airsenal-automation/main/install.sh | bash -s -- --dir ~/apps/airsenal-automation --enable
```

For unattended installs, set `AIRSENAL_FPL_TEAM_ID`, `AIRSENAL_FPL_LOGIN`,
`AIRSENAL_FPL_PASSWORD` and optionally `AIRSENAL_NTFY_TOPIC`,
`AIRSENAL_EMAIL_FROM`/`_TO`/`_APP_PASSWORD`, `AIRSENAL_TELEGRAM_TOKEN`/`_CHAT_ID`
in the environment; set values are used instead of prompting.

Options: `--dir PATH` (env `AIRSENAL_AUTOMATION_DIR`), `--venv PATH`
(env `AIRSENAL_VENV`), `--enable`. As always, you can read the script before
piping it to a shell: <https://github.com/andwati/airsenal-automation/blob/main/install.sh>.

## Setup

After installing, set these once so the commands below are copy-pasteable:

```bash
export AIRSENAL_AUTOMATION_DIR="$HOME/airsenal-automation"
export AIRSENAL_PYTHON="$AIRSENAL_AUTOMATION_DIR/.venv/bin/python"
```

1. **Notifications config**
   The installer already created `notify_config.json` (mode 600) from the
   example; just fill it in:
   ```bash
   $EDITOR "$AIRSENAL_AUTOMATION_DIR/notify_config.json"
   ```
   Any of the three top-level keys (`ntfy_topic`, `email`, `telegram`) can be
   omitted entirely to disable that channel — `notify()` only sends on
   whichever ones are present.

   - `ntfy_topic` — pick a hard-to-guess string (e.g. `airsenal-<random>`).
     This is your private push channel on [ntfy.sh](https://ntfy.sh) — no
     signup required. Subscribe from your phone via the ntfy app, or watch
     it in a browser at `https://ntfy.sh/<your-topic>`.
   - `email.app_password` — generate one at
     [myaccount.google.com/apppasswords](https://myaccount.google.com/apppasswords)
     (your regular Gmail password won't work over SMTP). Also set
     `email.from_address` / `email.to_address` to your own address(es).
   - `telegram.bot_token` / `telegram.chat_id` — create a bot and get your
     chat ID:
     1. Message [@BotFather](https://t.me/BotFather) on Telegram, send
        `/newbot`, and follow the prompts. It replies with a token like
        `123456789:AAExampleTokenValueHere` — that's `telegram.bot_token`.
     2. Send your new bot any message (e.g. "hi") so it has a chat to reply
        into — bots can't message you first.
     3. Fetch your chat ID:
        ```bash
        curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" | python3 -m json.tool
        ```
        Look for `"chat":{"id": ...}` in the response — that number is
        `telegram.chat_id`.

2. **FPL credentials** — picked up automatically from AIrsenal's own config
   (`~/.local/share/airsenal`, or wherever `$AIRSENAL_HOME` points), exactly
   as set up via `airsenal_env set`. Nothing FPL-related is stored in this
   repo.

3. **Systemd units** are installed by `install.sh` into
   `~/.config/systemd/user/`, rendered from `systemd/*.in` with your paths.
   After editing a template, re-run the installer to regenerate them.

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
