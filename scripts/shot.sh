#!/bin/bash
# Screenshot a tab of the built-from-source app.
#
# Why this exists: four rounds of Planner redesign were done blind, on the belief that macOS UI "can't
# be screenshotted". That is only true without the Screen Recording grant — with it,
# `screencapture -l <windowID>` captures a named window even when it isn't frontmost. So the loop is:
# build, launch with TIMESLICE_DEMO_TAB, capture, look, change something.
#
# Usage: scripts/shot.sh [tab] [out.png] [width] [height]
set -euo pipefail
TAB="${1:-planner}"
OUT="${2:-/tmp/timeslice-$TAB.png}"
W="${3:-720}"
H="${4:-920}"
cd "$(dirname "$0")/.."

swift build

pkill -f "\.build/.*/TimesliceApp" 2>/dev/null || true
sleep 0.4

# Against a COPY of the database. The app syncs and can write on launch, and a screenshot must not be
# able to change your data. WAL sidecars have to come along or the copy is missing recent commits.
# DB_SRC lets a stress run point at a doctored copy instead of your real database.
SRC="${DB_SRC:-$HOME/Library/Application Support/Timeslice/timeslice.db}"
SHOT_DB="/tmp/timeslice-shot/timeslice.db"
mkdir -p /tmp/timeslice-shot
if [ -f "$SRC" ]; then
  # Clear the sidecars FIRST. They are copied only when the source has them, so a WAL left behind by an
  # earlier run against a different database (say the real one, then a DB_SRC demo) was paired with the
  # wrong file — the app then never opened a window, with an empty log to show for it.
  rm -f "$SHOT_DB-wal" "$SHOT_DB-shm"
  # DEVICE=<id> makes the capture app BE that device, so a seeded database's own device lane is this one
  # instead of an empty extra lane named after the machine taking the screenshot.
  if [ -n "${DEVICE:-}" ]; then printf %s "$DEVICE" >| "$(dirname "$SHOT_DB")/device-id"; fi
  cp "$SRC" "$SHOT_DB"
  [ -f "$SRC-wal" ] && cp "$SRC-wal" "$SHOT_DB-wal"
  [ -f "$SRC-shm" ] && cp "$SRC-shm" "$SHOT_DB-shm"
fi

# WAKING=5 renders the page as if the waking day were five hours, against the copied database only.
EXTRA=()
if [ -n "${WAKING:-}" ]; then
  EXTRA+=(TIMESLICE_WAKING_HOURS="$WAKING")
fi

env "${EXTRA[@]+"${EXTRA[@]}"}" \
  TIMESLICE_DEMO_TAB="$TAB" TIMESLICE_WINDOW_SIZE="${W}x${H}" \
  TIMESLICE_PLANNER_UNIT="${PLANNER_UNIT:-week}" \
  TIMESLICE_PLANNER_OFFSET="${PLANNER_OFFSET:-0}" \
  TIMESLICE_PLANNER_INTENDED="${INTENDED:-0}" \
  TIMESLICE_SCROLL="${SCROLL:-top}" \
  TIMESLICE_SHOW_ARCHIVED="${ARCHIVED:-0}" \
  TIMESLICE_PLANNER_METHOD="${METHOD:-}" \
  TIMESLICE_DORMANT_DAYS="${DORMANT:-}" \
  TIMESLICE_OPEN_SETTINGS="${SETTINGS:-0}" \
  TIMESLICE_SCOPE="${SCOPE:-}" \
  TIMESLICE_MONTH_RESOLUTION="${RES:-}" \
  TIMESLICE_SYNC_WARN="${SYNC_WARN:-0}" \
  TIMESLICE_OPEN_ALLOCATIONS="${ALLOC:-0}" \
  TIMESLICE_OPEN_CUSTOM="${CUSTOM:-}" \
  TIMESLICE_SELECT="${SELECT:-}" \
  TIMESLICE_LIST_ORDER="${ORDER:-}" \
  TIMESLICE_OPEN_PALETTE="${PALETTE:-}" \
  TIMESLICE_PALETTE_QUERY="${PALETTE_Q:-}" \
  TIMESLICE_UNIT="${UNIT:-}" \
  TIMESLICE_DAY="${DAY:-}" \
  TIMESLICE_MICRO_PAUSE="${MICROPAUSE:-}" \
  TIMESLICE_BREAK_SECONDS="${BREAK:-}" \
  TIMESLICE_FORCE_BREAK="${FORCE_BREAK:-}" \
  TIMESLICE_FORCE_TOAST="${TOAST:-}" \
  TIMESLICE_OPEN_WINDOW=1 TIMESLICE_DB_PATH="$SHOT_DB" TIMESLICE_SANDBOX_ROLE=shot \
  ./.build/debug/TimesliceApp >/tmp/shot-app.log 2>&1 &
APP_PID=$!
trap 'kill $APP_PID 2>/dev/null || true' EXIT

# Wait for THIS process's window, not any Timeslice window — the installed copy is usually running too,
# and capturing its window silently returns a screenshot of the previous build.
ID=""
for _ in $(seq 1 40); do
  ID=$(./.build/debug/TimesliceWindowID "$APP_PID" 2>/dev/null | head -1 || true)
  [ -n "$ID" ] && break
  sleep 0.5
done
if [ -z "$ID" ]; then
  echo "no window from pid $APP_PID; app log:" >&2
  tail -20 /tmp/shot-app.log >&2
  exit 1
fi

sleep 1.5                      # let the first data load and the charts settle

# Optional: hover a point first, so the capture includes a tooltip. HOVER="x,y" in screen coordinates.
# Otherwise park the pointer in the corner: a cursor that happens to rest over a row highlights it, and
# hovering an allocation SELECTS it — which once photographed a "1 selected" state nobody chose.
if [ -n "${HOVER:-}" ]; then
  ./.build/debug/TimesliceHover "${HOVER%,*}" "${HOVER#*,}"
  sleep 2.2                    # macOS tooltip delay is about 1.5s
else
  ./.build/debug/TimesliceHover 2 2 2>/dev/null || true
  sleep 0.4
fi
rm -f "$OUT"
# SCREEN=1 captures the whole display instead of the window. Needed for anything that isn't IN the main
# window — the break reminder is a floating panel, so `-l <windowID>` returns a screenshot without it.
# PromptPanel also excludes itself from capture unless TIMESLICE_SEED_DEMO=1, which the caller must set.
if [ -n "${SCREEN:-}" ]; then
  sleep 2
  screencapture -x -o "$OUT"
else
  screencapture -x -o -l "$ID" "$OUT"
fi
echo "$OUT"
