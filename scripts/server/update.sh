#!/usr/bin/env bash
# Bring the box to the latest commit. Cron runs this every 5 minutes; `--force` rebuilds regardless.
#
# Nothing is replaced until the new build has passed the self-tests, and the previous version comes back
# if the new one doesn't answer.
set -euo pipefail

# In a function so bash has read all of it before `git reset` rewrites this very file.
main() {
  local root=${TIMESLICE_HOME:-$HOME/.local/share/timeslice-web}
  # shellcheck disable=SC1091
  source "$root/config"
  exec 9>"$root/update.lock"
  flock -n 9 || exit 0
  cd "$root/src"
  git fetch -q origin "$BRANCH"
  local old new
  old=$(cat "$root/deployed" 2>/dev/null || true)
  new=$(git rev-parse FETCH_HEAD)
  if [[ ${1:-} != --force ]]; then
    [[ $new == "$old" || $new == "$(cat "$root/rejected" 2>/dev/null || true)" ]] && exit 0
    # Most commits only touch the Mac app. Those need no rebuild.
    if [[ -n $old ]] && git diff --quiet "$old" "$new" -- Package.swift .dockerignore Sources/CSQLite \
        Sources/TimesliceCore Sources/TimesliceServer Tests web scripts/server 2>/dev/null; then
      echo "$new" > "$root/deployed"
      exit 0
    fi
  fi
  git reset -q --hard "$new"
  echo "$(date -Is) building ${new:0:12}"
  if ! docker build -q -t timeslice-web:next --build-arg VERSION="${new:0:12}" -f scripts/server/Dockerfile .; then
    echo "$new" > "$root/rejected"      # don't rebuild a broken commit every five minutes
    echo "$(date -Is) ${new:0:12} failed to build or test; still running ${old:0:12}"
    exit 1
  fi
  docker image inspect timeslice-web:live >/dev/null 2>&1 && docker tag timeslice-web:live timeslice-web:previous
  docker tag timeslice-web:next timeslice-web:live
  if start "$root" && healthy; then
    echo "$new" > "$root/deployed"
    rm -f "$root/rejected"
    docker image prune -f --filter label=app=timeslice-web >/dev/null
    echo "$(date -Is) now running ${new:0:12}"
    return
  fi
  echo "$new" > "$root/rejected"
  echo "$(date -Is) ${new:0:12} didn't start:"
  docker logs --tail 20 timeslice-web 2>&1 || true
  if docker image inspect timeslice-web:previous >/dev/null 2>&1; then
    docker tag timeslice-web:previous timeslice-web:live
    start "$root" && healthy && echo "$(date -Is) went back to ${old:0:12}"
  fi
  exit 1
}

start() {
  docker rm -f timeslice-web >/dev/null 2>&1 || true
  # Host networking so the server can bind to the box's own loopback, where only Tailscale reaches it.
  docker run -d --name timeslice-web --restart unless-stopped --network host --user "$(id -u):$(id -g)" \
    --log-opt max-size=5m --log-opt max-file=2 \
    -e TIMESLICE_OWNER="$OWNER" -e TIMESLICE_PORT="$PORT" -e TZ="$ZONE" \
    -v "$1/data:/data" timeslice-web:live >/dev/null
}

healthy() {
  local _
  for _ in $(seq 20); do
    curl -fsS -m 2 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

main "$@"
