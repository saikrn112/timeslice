# Timeslice on the web

The iPhone's reinstall-free version: a small server on the Linux box, opened from a Home Screen icon.
It is one more synced device, `iphone-cloud`, beside the Macs and the installed iPhone app.

- `Sources/TimesliceServer`: the server. Uses `TimesliceCore` for every rule and total.
- `web/`: the app itself. Plain files, no build step.
- `scripts/server/`: install and update.

## Install (once, on the box)

Needs Docker, Tailscale, git, curl, python3 and cron.

```bash
git clone https://github.com/saikrn112/timeslice.git /tmp/timeslice && /tmp/timeslice/scripts/server/install.sh
```

Then copy the Google client from a Mac, as the script prints, restart the container, open the address in a
Mac browser, and use Settings → Connect Google Drive.

On the iPhone, with Tailscale on: open the address in Safari, Share → Add to Home Screen, and open it from
the icon.

## How it behaves

- **Updates.** Cron runs `update.sh` every 5 minutes. A new commit on `main` (or the branch given as
  `BRANCH=… install.sh`) is built and self-tested, then
  swapped in; the previous version comes back if the new one doesn't answer. The phone picks it up the next
  time it is opened online. Log: `~/.local/share/timeslice-web/update.log`.
- **Offline.** Taps are kept on the phone with their times and sent on the next open. `TimerReplay` applies
  them by the later-start-wins rule. iOS gives web apps no background sync, so nothing is sent while closed.
- **Who gets in.** Only the Tailscale account that owns the box, from the identity header Tailscale Serve
  adds. The server binds to loopback so that header can't be forged from the network.
- **One shared address.** Every app on it shares an origin, hence the `timeslice` names on storage and
  caches. If a phone shows another app at `/timeslice/`, that app's old service worker was registered at the
  root; load the page once more.
- **Data.** `~/.local/share/timeslice-web/data`, or under `TIMESLICE_HOME` if that was set for the install. Google Drive holds the same history.

## Try it locally

```bash
swift run TimesliceSeed --preset screenshot --db /tmp/ts/timeslice.db
TIMESLICE_DB_PATH=/tmp/ts/timeslice.db TIMESLICE_SYNC_FOLDER=/tmp/ts/sync TIMESLICE_WEB_DIR=web \
  TIMESLICE_OWNER=me@example.com swift run TimesliceServer
```

Requests need a `Tailscale-User-Login: me@example.com` header, which a small proxy or a browser extension
can add. The server target builds on Linux only.
