# airsenal-automation

Standalone gameweek deadline watcher for [AIrsenal](https://github.com/alan-turing-institute/AIrsenal).
Lives outside the AIrsenal repo and imports it as an installed library — never
modifies AIrsenal itself.

- ~24h before each FPL transfer deadline: runs the AIrsenal pipeline with
  `max_hit=0` (free transfers only) and sends a recommendation summary by
  email + [ntfy.sh](https://ntfy.sh) push.
- ~6h before deadline: re-runs the same pipeline and, since `max_hit=0`
  guarantees no point hits, automatically applies the transfers, starting
  lineup, and captain/vice-captain, then sends a confirmation.
- Runs hourly via a systemd user timer (`Persistent=true`, `OnBootSec=2min`),
  so a missed hour (PC off) is caught up on next boot/login.

## Setup

1. `cp notify_config.example.json notify_config.json`, fill in a secret
   [ntfy.sh](https://ntfy.sh) topic name and a Gmail
   [app password](https://myaccount.google.com/apppasswords), then
   `chmod 600 notify_config.json`.
2. FPL credentials/team ID are picked up from AIrsenal's own config
   (`~/.local/share/airsenal` or `$AIRSENAL_HOME`) — nothing FPL-related is
   stored in this repo.
3. Symlink the systemd units into `~/.config/systemd/user/` with
   [GNU Stow](https://www.gnu.org/software/stow/) (the `systemd/` package
   mirrors `$HOME`, e.g. `systemd/.config/systemd/user/*.service`), then
   enable the timer:
   ```
   stow --dir=. --target="$HOME" --restow systemd
   systemctl --user daemon-reload
   systemctl --user enable --now airsenal-gameweek-watch.timer
   ```
   Re-running `stow --restow systemd` after editing a unit file re-links it
   and you just need a `daemon-reload` to pick up the change — no manual
   copying.

## Testing

```
python gameweek_watch.py --dry-run
AIRSENAL_WATCH_FAKE_NOW=2026-08-20T17:30:00Z python gameweek_watch.py --dry-run
```

`--dry-run` always builds and prints a preview recommendation; it never
applies transfers/lineup or sends real notifications.
