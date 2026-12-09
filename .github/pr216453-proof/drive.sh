#!/bin/bash
# Throwaway proof driver for openclaw/openclaw#216453. Runs only on a disposable GitHub macOS
# runner, against a staged copy of the real app, in a uniquely named profile. Never merged.
set -uo pipefail

label="$1"        # before | after
app="$2"          # staged .app
out="$3"          # artifact directory
mkdir -p "$out"
log="$out/$label-driver.log"
exec > >(tee -a "$log") 2>&1

exe="$app/Contents/MacOS/OpenClaw"
profile="pr216453-$label-$RANDOM"
state="$HOME/.openclaw-$profile"
mkdir -p "$state"
chmod 700 "$state"
printf '{"gateway":{"mode":"local"}}\n' > "$state/openclaw.json"

suite="ai.openclaw.mac.profile.$profile"
defaults write "$suite" openclaw.onboardingSeen -bool true
defaults write "$suite" openclaw.onboardingVersion -int 99
defaults write "$suite" openclaw.pauseEnabled -bool true

# The exact owner record a live CLI writes while it holds offline sqlite maintenance.
owner_path="$(/usr/bin/python3 - "$state/state/openclaw.sqlite" <<'PY'
import hashlib, os, sys
db = sys.argv[1]
cur, missing = db, []
while not os.path.exists(cur):
    cur, tail = os.path.split(cur)
    missing.append(tail)
canon = os.path.realpath(cur)
for part in reversed(missing):
    canon = os.path.join(canon, part)
digest = hashlib.sha256(canon.encode()).hexdigest()[:16]
print(os.path.join(os.path.dirname(os.path.dirname(canon)), "tmp", f"openclaw-{os.getuid()}", f"state.{digest}.lock"))
PY
)"
hold_maintenance() {
  # A long-lived holder process makes the lock live for the app's admission check.
  sleep 3600 &
  holder=$!
  mkdir -p "$(dirname "$owner_path")"
  printf '{"pid":%d,"createdAt":"2026-12-08T00:00:00.000Z","configPath":"%s","role":"sqlite-maintenance"}\n' \
    "$holder" "$state/openclaw.json" > "$owner_path"
  echo "[proof] holding sqlite-maintenance as pid $holder at $owner_path"
}
release_maintenance() {
  rm -f "$owner_path"
  kill "$holder" 2>/dev/null || true
  echo "[proof] released sqlite-maintenance"
}

env_run() {
  env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="${TMPDIR:-/tmp/}" \
    OPENCLAW_PROFILE="$profile" OPENCLAW_STATE_DIR="$state" OPENCLAW_CONFIG_PATH="$state/openclaw.json" \
    "$@"
}

shot() { /usr/sbin/screencapture -x "$out/$label-$1.png" && echo "[proof] captured $label-$1.png"; }
app_pid() { pgrep -f "^$exe" | head -1; }
window_titles() {
  /usr/bin/osascript -e "tell application \"System Events\" to get name of every window of (first process whose unix id is $1)" 2>/dev/null
}
window_text() {
  /usr/bin/osascript -e "tell application \"System Events\" to get value of every static text of every window of (first process whose unix id is $1)" 2>/dev/null
}
wait_for_window() {
  local pid="$1" limit="$2" i
  for ((i = 0; i < limit * 2; i++)); do
    [[ -n "$(window_titles "$pid")" ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.5
  done
  return 1
}

hold_maintenance

# Scenario 1: interactive launch while maintenance outlasts the bounded wait.
echo "[proof] scenario=interactive-wait start=$(date -u +%FT%TZ)"
env_run "$exe" --attach-only > "$out/$label-interactive.stdout" 2> "$out/$label-interactive.stderr" &
child=$!
started=$SECONDS
if wait_for_window "$child" 90; then
  elapsed=$((SECONDS - started))
  sleep 1
  echo "[proof] first window after ${elapsed}s: $(window_titles "$child")"
  echo "[proof] window text: $(window_text "$child")"
  shot "1-alert"
else
  echo "[proof] no window within 90s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
  shot "1-no-alert"
fi

if [[ "$label" == "after" ]]; then
  # Scenario 2: Retry while maintenance is still held keeps waiting, then Retry after release admits.
  release_maintenance
  /usr/bin/osascript -e "tell application \"System Events\" to click button \"Retry\" of first window of (first process whose unix id is $child)" \
    && echo "[proof] clicked Retry after release"
  for ((i = 0; i < 60; i++)); do
    [[ -S "$state/mac-control.sock" ]] && break
    sleep 0.5
  done
  if [[ -S "$state/mac-control.sock" ]]; then
    echo "[proof] Retry admitted startup: control socket listening at $state/mac-control.sock"
  else
    echo "[proof] Retry did not admit startup within 30s"
  fi
  shot "2-after-retry"
  kill -TERM "$child" 2>/dev/null
  wait "$child"; echo "[proof] interactive app exit=$?"

  # Scenario 3: external Quit (AppKit terminate) while the maintenance panel is open.
  hold_maintenance
  env_run "$exe" --attach-only > "$out/$label-quit.stdout" 2> "$out/$label-quit.stderr" &
  child=$!
  if wait_for_window "$child" 90; then
    shot "3-alert-before-quit"
    quit_started=$(/usr/bin/python3 -c 'import time; print(time.monotonic())')
    # AppKit external Quit (NSRunningApplication.terminate), the path the reviewer flagged.
    /usr/bin/osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($child).terminate" \
      && echo "[proof] sent AppKit terminate to pid $child"
    wait "$child"; code=$?
    quit_elapsed=$(/usr/bin/python3 -c "import time; print(f'{time.monotonic() - $quit_started:.2f}')")
    echo "[proof] external Quit with panel open: exit=$code after ${quit_elapsed}s (cleanup deadline 2.0s, SIGTERM failsafe 3.0s)"
  else
    echo "[proof] no panel for quit scenario"
    kill -TERM "$child" 2>/dev/null; wait "$child"
  fi
  release_maintenance
  hold_maintenance
fi

if [[ "$label" == "before" ]]; then
  # Before: show what main does with the same lock, then let the app exit on its own.
  for ((i = 0; i < 30; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 1; done
  if kill -0 "$child" 2>/dev/null; then
    osascript -e "tell application \"System Events\" to click button 1 of first window of (first process whose unix id is $child)" >/dev/null 2>&1
    sleep 2
    kill -TERM "$child" 2>/dev/null
  fi
  wait "$child"; echo "[proof] before app exit=$?"
fi

# Scenario 4: --no-activate background launch with the wait expired.
echo "[proof] scenario=no-activate start=$(date -u +%FT%TZ)"
env_run "$exe" --no-activate --background-only --attach-only > "$out/$label-noactivate.stdout" 2> "$out/$label-noactivate.stderr" &
child=$!
for ((i = 0; i < 120; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 1; done
if kill -0 "$child" 2>/dev/null; then
  echo "[proof] --no-activate still running after 120s; terminating"
  kill -TERM "$child"
fi
wait "$child"; echo "[proof] --no-activate exit=$?"
echo "[proof] --no-activate stderr (credential lines):"
grep -i 'credential\|maintenance\|reopen' "$out/$label-noactivate.stderr" || echo "(none)"

release_maintenance
defaults delete "$suite" >/dev/null 2>&1 || true
rm -rf "$state"
echo "[proof] done label=$label"
