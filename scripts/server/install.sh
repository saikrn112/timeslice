#!/usr/bin/env bash
# Set up the web version of Timeslice on the Linux box. Safe to run again. See README.md beside this.
set -euo pipefail

me=$(id -un)      # $USER is unset in some shells
root=${TIMESLICE_HOME:-$HOME/.local/share/timeslice-web}
branch=${BRANCH:-main}
port=${PORT:-8790}
repo=${REPO:-https://github.com/saikrn112/timeslice.git}

for tool in git docker tailscale curl python3 flock crontab; do
  command -v "$tool" >/dev/null || { echo "Missing: $tool"; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "Docker isn't usable by $me (is it running? are you in the docker group?)"; exit 1; }

# The Tailscale account this box belongs to is the only one let in.
owner=${OWNER:-$(tailscale status --json | python3 -c '
import json, sys
s = json.load(sys.stdin)
print(s["User"][str(s["Self"]["UserID"])]["LoginName"])')}

mkdir -p "$root/data/.config/timeslice"
chmod 700 "$root/data"
[[ -d $root/src/.git ]] || git clone -q --branch "$branch" "$repo" "$root/src"
{
  printf 'BRANCH=%q\nPORT=%q\nOWNER=%q\n' "$branch" "$port" "$owner"
  printf 'ZONE=%q\n' "$(timedatectl show -p Timezone --value 2>/dev/null || echo America/Los_Angeles)"
} > "$root/config"

echo "Building. The first one takes several minutes."
"$root/src/scripts/server/update.sh" --force

# Adds one path. Whatever else this address serves is left alone.
if ! tailscale serve status 2>/dev/null | grep -q '/timeslice\b'; then
  tailscale serve --bg --set-path=/timeslice "http://127.0.0.1:$port/timeslice" \
    || { echo "If that was a permission error, run: sudo tailscale set --operator=$me   then this script again."; exit 1; }
fi

# Cron starts with a bare environment, so a non-default folder has to be spelled out.
line="*/5 * * * * TIMESLICE_HOME='$root' $root/src/scripts/server/update.sh >> $root/update.log 2>&1"
others=$(crontab -l 2>/dev/null | grep -vF "$root/src/scripts/server/update.sh" || true)
printf '%s\n' ${others:+"$others"} "$line" | crontab -

echo
echo "Running for $owner. Address:"
tailscale serve status | grep -m1 -o 'https://[^ ]*' | sed 's#/*$#/timeslice/#'
[[ -f $root/data/.config/timeslice/env ]] || cat <<TEXT

Sync needs the same Google client as the Macs. From a Mac:
  scp ~/.config/timeslice/env $me@$(hostname):$root/data/.config/timeslice/env
Then: docker restart timeslice-web, and connect Google Drive in the web app's settings.
TEXT
