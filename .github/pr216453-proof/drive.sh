#!/bin/bash
# Throwaway proof driver for openclaw/openclaw#216453. Runs only on a disposable GitHub macOS
# runner, against a staged copy of the real app, in a uniquely named profile. Never merged.
set -uo pipefail

label="$1"        # before | after-unmodified | after-capture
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

holder=""
db_locker=""
db_lock_ready=""
external_exit_code=""
external_exit_elapsed=""

cleanup_helpers() {
  if [[ -n "$holder" ]]; then kill "$holder" 2>/dev/null || true; fi
  if [[ -n "$db_locker" ]]; then kill "$db_locker" 2>/dev/null || true; fi
}
trap cleanup_helpers EXIT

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
cred_db="$state/client/credentials.sqlite"

hold_maintenance() {
  if [[ -n "$holder" ]] && kill -0 "$holder" 2>/dev/null && [[ -f "$owner_path" ]]; then
    return 0
  fi
  # A long-lived holder process makes the lock live for the app's admission check.
  sleep 3600 &
  holder=$!
  mkdir -p "$(dirname "$owner_path")"
  printf '{"pid":%d,"createdAt":"2026-12-08T00:00:00.000Z","configPath":"%s","role":"sqlite-maintenance"}\n' \
    "$holder" "$state/openclaw.json" > "$owner_path"
  echo "[proof] holding sqlite-maintenance as pid $holder at $owner_path"
}
release_maintenance() {
  local held=0
  if [[ -f "$owner_path" ]]; then rm -f "$owner_path"; held=1; fi
  if [[ -n "$holder" ]]; then
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    holder=""
    held=1
  fi
  if [[ "$held" == "1" ]]; then echo "[proof] released sqlite-maintenance"; fi
}

# A second connection holds SQLite's EXCLUSIVE lock on the credential database.
# The app's own 5 s busy timeout must expire before it reports the separate in-use notice.
hold_credential_db_lock() {
  db_lock_ready="$out/$label-db-lock-ready"
  rm -f "$db_lock_ready"
  /usr/bin/python3 - "$cred_db" "$db_lock_ready" > "$out/$label-db-lock.log" 2>&1 <<'PY' &
import signal, sqlite3, sys, time
db, ready = sys.argv[1], sys.argv[2]
stop = False
def handle(*_):
    global stop
    stop = True
signal.signal(signal.SIGTERM, handle)
signal.signal(signal.SIGINT, handle)
con = sqlite3.connect(db, isolation_level=None, timeout=0.1)
con.execute("PRAGMA locking_mode=EXCLUSIVE")
con.execute("BEGIN EXCLUSIVE")
with open(ready, "w") as fh:
    fh.write("locked\n")
while not stop:
    time.sleep(0.05)
try:
    con.execute("ROLLBACK")
except Exception:
    pass
con.close()
PY
  db_locker=$!
  for ((i = 0; i < 100; i++)); do
    [[ -f "$db_lock_ready" ]] && break
    kill -0 "$db_locker" 2>/dev/null || break
    sleep 0.1
  done
  if [[ -f "$db_lock_ready" ]]; then
    echo "[proof] holding SQLite EXCLUSIVE lock on credential database as pid $db_locker at $cred_db"
  else
    echo "[proof] credential database lock holder did not become ready:"
    sed 's/^/[proof]   /' "$out/$label-db-lock.log" 2>/dev/null || true
  fi
}
release_credential_db_lock() {
  if [[ -n "$db_locker" ]] && kill -0 "$db_locker" 2>/dev/null; then
    kill "$db_locker" 2>/dev/null || true
    for ((i = 0; i < 50; i++)); do kill -0 "$db_locker" 2>/dev/null || break; sleep 0.1; done
    kill -KILL "$db_locker" 2>/dev/null || true
    wait "$db_locker" 2>/dev/null || true
    echo "[proof] released SQLite EXCLUSIVE lock on credential database"
  fi
  db_locker=""
  rm -f "$db_lock_ready"
}

env_run() {
  # Always backgrounded: exec keeps $! equal to the app's pid instead of a wrapper subshell's.
  exec env -i HOME="$HOME" PATH="/usr/bin:/bin:/usr/sbin:/sbin" TMPDIR="${TMPDIR:-/tmp/}" \
    OPENCLAW_PROFILE="$profile" OPENCLAW_STATE_DIR="$state" OPENCLAW_CONFIG_PATH="$state/openclaw.json" \
    "$@"
}

shot() { /usr/sbin/screencapture -x "$out/$label-$1.png" && echo "[proof] captured $label-$1.png"; }
socket_state() { if [[ -S "$state/mac-control.sock" ]]; then echo yes; else echo no; fi; }
window_titles() {
  /usr/bin/osascript -e "tell application \"System Events\" to get name of every window of (first process whose unix id is $1)" 2>/dev/null
}
window_count() {
  /usr/bin/osascript -e "tell application \"System Events\" to count windows of (first process whose unix id is $1)" 2>/dev/null
}
wait_for_window() {
  local pid="$1" limit="$2" i
  for ((i = 0; i < limit * 2; i++)); do
    [[ "$(window_count "$pid")" =~ ^[1-9] ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.5
  done
  return 1
}
wait_for_socket() {
  local limit="$1" i
  for ((i = 0; i < limit * 2; i++)); do
    [[ -S "$state/mac-control.sock" ]] && return 0
    sleep 0.5
  done
  return 1
}

ax() {
  # ax <pid> dump | ax <pid> press <label>; SwiftUI exposes labels via AXTitle/AXDescription, not "name".
  /usr/bin/osascript -l JavaScript - "$@" <<'JXA'
function run(argv) {
  const se = Application("System Events");
  const proc = se.processes.whose({ unixId: Number(argv[0]) })[0];
  const label = (e) => { for (const a of ["AXTitle", "AXDescription", "AXValue"]) { try { const v = e.attributes.byName(a).value(); if (v) return String(v); } catch (_) {} } return ""; };
  const out = [];
  for (const w of proc.windows()) {
    for (const e of w.entireContents()) {
      let role = ""; try { role = e.role(); } catch (_) {}
      const text = label(e);
      if (argv[1] === "press" && role === "AXButton" && text === argv[2]) { e.actions.byName("AXPress").perform(); return "pressed " + text; }
      if (text && (role === "AXStaticText" || role === "AXButton")) out.push(role.replace("AX", "") + ": " + text);
    }
  }
  return argv[1] === "press" ? "no button " + argv[2] : out.join(" | ");
}
JXA
}
now() { /usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
elapsed_since() { /usr/bin/perl -e "printf '%.2f', $(now) - $1"; }

reap() {
  # Isolate scenarios: no instance (or its bundled CLI child) may keep the profile lock.
  local left
  left="$(pgrep -fl "$app/Contents" || true)"
  if [[ -n "$left" ]]; then
    echo "[proof] leftover processes after $1:"; echo "$left"
    pkill -TERM -f "$app/Contents" || true; sleep 3; pkill -KILL -f "$app/Contents" || true
  fi
  rm -f "/tmp/openclaw-$(id -u)-app-instances/ai.openclaw.mac.profile.$profile.lock"
}
quit_app() {
  local pid="$1"
  /usr/bin/osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" >/dev/null 2>&1 \
    || kill -TERM "$pid" 2>/dev/null
  for ((i = 0; i < 20; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$pid" 2>/dev/null && kill -TERM "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null; echo "[proof] app $pid exit=$?"
}

external_terminate() {
  # AppKit external Quit (NSRunningApplication.terminate), the path the reviewer flagged.
  local pid="$1" started code i
  started=$(now)
  /usr/bin/osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" >/dev/null 2>&1 \
    && echo "[proof] sent AppKit terminate to pid $pid" \
    || { echo "[proof] AppKit terminate returned false for pid $pid; sending SIGTERM"; kill -TERM "$pid" 2>/dev/null || true; }
  for ((i = 0; i < 40; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.25
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "[proof] pid $pid still alive 10s after external Quit; sending SIGTERM failsafe"
    kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < 20; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  fi
  if kill -0 "$pid" 2>/dev/null; then
    echo "[proof] pid $pid still alive after failsafe; killing"
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null; code=$?
  external_exit_code="$code"
  external_exit_elapsed="$(elapsed_since "$started")"
  echo "[proof] external Quit exit=$code after ${external_exit_elapsed}s"
}

dismiss_alert() {
  local pid="$1"
  /usr/bin/osascript -e "tell application \"System Events\"
    set p to first process whose unix id is $pid
    set frontmost of p to true
    delay 0.3
    try
      click button 1 of first window of p
    on error
      key code 36
    end try
  end tell" >/dev/null 2>&1 && echo "[proof] dismissed alert via button 1 / Return" || echo "[proof] could not dismiss alert via System Events"
}

finalize() {
  release_maintenance
  release_credential_db_lock
  /usr/bin/log show --last 25m --style compact --predicate 'subsystem == "ai.openclaw"' > "$out/$label-unified.log" 2>&1 || true
  grep -iE 'credential|maintenance|busy|in use' "$out/$label-unified.log" | tail -60 | sed 's/^/[proof] log: /'
  defaults delete "$suite" >/dev/null 2>&1 || true
  rm -rf "$state"
  echo "[proof] done label=$label"
}

run_unattended() {
  local name="$1"; shift
  local limit=300
  if [[ "$label" == "before" ]]; then limit=60; fi
  echo "[proof] scenario=$name start=$(date -u +%FT%TZ)"
  env_run "$exe" "$@" > "$out/$label-$name.stdout" 2> "$out/$label-$name.stderr" &
  child=$!
  local started saw_prompt=0 terminated=0 code elapsed i prompt_text
  started=$(now)
  for ((i = 0; i < limit; i++)); do
    if ! kill -0 "$child" 2>/dev/null; then break; fi
    if [[ "$(window_count "$child" 2>/dev/null)" =~ ^[1-9] ]]; then
      if ((saw_prompt == 0)); then
        saw_prompt=1
        elapsed="$(elapsed_since "$started")"
        prompt_text="$(ax "$child" dump 2>&1)"
        echo "[proof] $name: window/prompt detected after ${elapsed}s: $(window_titles "$child")"
        echo "[proof] $name panel contents: $prompt_text"
        shot "$name-prompt"
      fi
      echo "[proof] $name: prompt detected; terminating app to continue"
      external_terminate "$child"
      terminated=1
      break
    fi
    sleep 0.5
  done
  if ((terminated == 0)) && kill -0 "$child" 2>/dev/null; then
    echo "[proof] $name still running after $((limit / 2))s; terminating"
    external_terminate "$child"
    terminated=1
  fi
  if ((terminated == 0)); then
    wait "$child" 2>/dev/null; code=$?
    elapsed="$(elapsed_since "$started")"
    echo "[proof] $name exit=$code elapsed=${elapsed}s prompt_shown=$saw_prompt socket_listening=$(socket_state)"
  else
    echo "[proof] $name exit=$external_exit_code elapsed=${external_exit_elapsed}s prompt_shown=$saw_prompt socket_listening=$(socket_state)"
  fi
  echo "[proof] $name stderr (non-empty lines):"
  if [[ -s "$out/$label-$name.stderr" ]]; then
    grep -v '^[[:space:]]*$' "$out/$label-$name.stderr" | sed 's/^/[proof]   /' | head -20
  else
    echo "[proof]   (empty)"
  fi
  reap "$name"
}

# Scenario 0: an ordinary first launch prepares this profile's credentials, as on an installed Mac.
echo "[proof] scenario=initialize start=$(date -u +%FT%TZ)"
env_run "$exe" --attach-only > "$out/$label-init.stdout" 2> "$out/$label-init.stderr" &
child=$!
if wait_for_socket 180; then
  echo "[proof] initialized: credentials admitted, control socket listening"
else
  echo "[proof] initialization did not admit credentials (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
  shot "0-init-failed"
fi
quit_app "$child"
reap initialize
echo "[proof] socket after initialize quit: $(socket_state)"
ls -la "$state" "$state/client" 2>/dev/null | sed 's/^/[proof] state: /'

# ---------------------------------------------------------------------------
# Baseline (main BEFORE_REF): reproduce the pre-PR behavior for contrast.
# ---------------------------------------------------------------------------
if [[ "$label" == "before" ]]; then
  hold_maintenance

  echo "[proof] scenario=interactive-maintenance start=$(date -u +%FT%TZ)"
  env_run "$exe" --attach-only > "$out/$label-interactive.stdout" 2> "$out/$label-interactive.stderr" &
  child=$!
  started=$(now)
  if wait_for_window "$child" 30; then
    elapsed="$(elapsed_since "$started")"
    sleep 1
    panel_text="$(ax "$child" dump 2>&1)"
    echo "[proof] first window after ${elapsed}s: $(window_titles "$child")"
    echo "[proof] panel contents: $panel_text"
    case "$panel_text" in
      *"OpenClaw client credentials need recovery"*) echo "[proof] matches generic credential-recovery alert: yes" ;;
      *) echo "[proof] matches generic credential-recovery alert: no" ;;
    esac
    shot "1-alert"
    dismiss_alert "$child"
    for ((i = 0; i < 30; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 0.5; done
    if kill -0 "$child" 2>/dev/null; then
      echo "[proof] app still alive after dismissing alert; terminating"
      quit_app "$child"
    else
      wait "$child" 2>/dev/null; echo "[proof] interactive app exit=$?"
    fi
  else
    echo "[proof] no alert window within 30s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
    shot "1-no-alert"
    quit_app "$child"
  fi
  reap interactive

  run_unattended "bgonly" --background-only
  run_unattended "noactivate" --no-activate
  run_unattended "elevationhost" --elevation-host

  release_maintenance

  echo "[proof] scenario=credential-db-contention start=$(date -u +%FT%TZ)"
  hold_credential_db_lock
  env_run "$exe" --attach-only > "$out/$label-db-contention.stdout" 2> "$out/$label-db-contention.stderr" &
  child=$!
  started=$(now)
  if wait_for_window "$child" 30; then
    elapsed="$(elapsed_since "$started")"
    sleep 1
    panel_text="$(ax "$child" dump 2>&1)"
    echo "[proof] contention alert appeared after ${elapsed}s: $(window_titles "$child")"
    echo "[proof] contention panel contents: $panel_text"
    case "$panel_text" in
      *"OpenClaw client credentials need recovery"*) echo "[proof] matches generic recovery instead of a separate in-use notice: yes" ;;
      *) echo "[proof] matches generic recovery instead of a separate in-use notice: no" ;;
    esac
    shot "4-in-use-alert"
    echo "[proof] socket while alert open: $(socket_state)"
    dismiss_alert "$child"
    for ((i = 0; i < 30; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 0.5; done
    if kill -0 "$child" 2>/dev/null; then
      echo "[proof] contention app still alive after dismissing alert; terminating"
      quit_app "$child"
    else
      wait "$child" 2>/dev/null; echo "[proof] contention app exit=$?"
    fi
  else
    echo "[proof] no contention alert within 30s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
    shot "4-in-use-no-alert"
    quit_app "$child"
  fi
  reap contention
  release_credential_db_lock
  finalize
  exit 0
fi

# ---------------------------------------------------------------------------
# PR head (after): revised maintenance prompt, cancellation, unattended modes,
# and separate SQLite credential-database contention notice.
# ---------------------------------------------------------------------------

# Scenario 1: interactive launch, revised Retry/Quit prompt, release, Retry -> socket.
echo "[proof] scenario=interactive-wait start=$(date -u +%FT%TZ)"
hold_maintenance
env_run "$exe" --attach-only > "$out/$label-interactive.stdout" 2> "$out/$label-interactive.stderr" &
child=$!
started=$(now)
if wait_for_window "$child" 120; then
  elapsed="$(elapsed_since "$started")"
  sleep 1
  panel_text="$(ax "$child" dump 2>&1)"
  echo "[proof] first window after ${elapsed}s: $(window_titles "$child")"
  echo "[proof] panel contents: $panel_text"
  case "$panel_text" in
    *"OpenClaw is waiting for state maintenance"*) echo "[proof] prompt title matches revised Retry/Quit panel: yes" ;;
    *) echo "[proof] prompt title matches revised Retry/Quit panel: no" ;;
  esac
  case "$panel_text" in
    *"Choose Retry when maintenance finishes."*) echo "[proof] prompt message matches revised Retry/Quit panel: yes" ;;
    *) echo "[proof] prompt message matches revised Retry/Quit panel: no" ;;
  esac
  case "$panel_text" in
    *"Your credentials were not changed"*) echo "[proof] old prompt wording still present: yes" ;;
    *) echo "[proof] old prompt wording still present: no" ;;
  esac
  echo "[proof] socket before Retry: $(socket_state)"
  shot "1-alert"

  release_maintenance
  r="$(ax "$child" press Retry 2>&1)"
  echo "[proof] Retry via AX: $r"
  if [[ "$r" != pressed* ]]; then
    # SwiftUI hosts the buttons without AX children here; Retry is the panel's default action (Return).
    echo "[proof] AX roles in panel: $(/usr/bin/osascript -e "tell application \"System Events\" to get role of entire contents of every window of (first process whose unix id is $child)" 2>&1 | tr -s ' ' | cut -c1-400)"
    /usr/bin/osascript -e "tell application \"System Events\"
      set p to first process whose unix id is $child
      set frontmost of p to true
      delay 0.5
      key code 36
    end tell" >/dev/null 2>&1 && echo "[proof] Retry: pressed Return (default action) on the panel"
  fi
  if wait_for_socket 60; then
    echo "[proof] Retry admitted startup: control socket listening at $state/mac-control.sock"
  else
    echo "[proof] Retry did not admit startup within 30s; socket_listening=$(socket_state)"
  fi
  sleep 1
  echo "[proof] windows after Retry: $(window_count "$child" 2>/dev/null)"
  shot "2-after-retry"
  quit_app "$child"
  reap interactive
else
  echo "[proof] no panel within 120s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
  echo "[proof] process tree under the app:"
  pgrep -fl "$app/Contents" | sed 's/^/[proof]   /'
  shot "1-no-alert"
  release_maintenance
  quit_app "$child"
  reap interactive
fi

# Scenario 2: external Quit during the bounded wait (before the prompt appears).
echo "[proof] scenario=external-quit-wait start=$(date -u +%FT%TZ)"
hold_maintenance
env_run "$exe" --attach-only > "$out/$label-quit-wait.stdout" 2> "$out/$label-quit-wait.stderr" &
child=$!
started=$(now)
sleep 5
elapsed="$(elapsed_since "$started")"
echo "[proof] at ${elapsed}s: alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no) windows=$(window_count "$child" 2>/dev/null) socket=$(socket_state)"
shot "3-quit-during-wait-before-quit"
external_terminate "$child"
echo "[proof] external Quit during wait: exit=$external_exit_code after ${external_exit_elapsed}s"
echo "[proof] socket immediately after exit: $(socket_state)"
echo "[proof] app processes immediately after exit: $(pgrep -f "$app/Contents" | wc -l | tr -d ' ')"
sleep 70
echo "[proof] socket 70s after external Quit during wait: $(socket_state)"
echo "[proof] app processes 70s after external Quit during wait: $(pgrep -f "$app/Contents" | wc -l | tr -d ' ')"
reap wait-quit

# Scenario 3: external Quit with the maintenance panel open.
echo "[proof] scenario=external-quit-panel start=$(date -u +%FT%TZ)"
env_run "$exe" --attach-only > "$out/$label-quit-panel.stdout" 2> "$out/$label-quit-panel.stderr" &
child=$!
started=$(now)
if wait_for_window "$child" 120; then
  elapsed="$(elapsed_since "$started")"
  sleep 1
  panel_text="$(ax "$child" dump 2>&1)"
  echo "[proof] panel open after ${elapsed}s: $(window_titles "$child")"
  echo "[proof] panel contents before Quit: $panel_text"
  case "$panel_text" in
    *"OpenClaw is waiting for state maintenance"*"Choose Retry when maintenance finishes."*) echo "[proof] panel matches revised Retry/Quit prompt: yes" ;;
    *) echo "[proof] panel matches revised Retry/Quit prompt: no" ;;
  esac
  shot "4-alert-before-quit"
  external_terminate "$child"
  echo "[proof] external Quit with panel open: exit=$external_exit_code after ${external_exit_elapsed}s"
  echo "[proof] socket immediately after exit: $(socket_state)"
  release_maintenance
  sleep 10
  echo "[proof] socket 10s after external Quit with panel open and maintenance released: $(socket_state)"
  echo "[proof] app processes 10s after exit: $(pgrep -f "$app/Contents" | wc -l | tr -d ' ')"
else
  echo "[proof] no panel for quit-with-panel scenario within 120s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
  shot "4-no-panel"
  release_maintenance
  quit_app "$child"
fi
reap quit-panel

# Scenario 4: real credential-database lock -> separate in-use notice after SQLite's wait.
echo "[proof] scenario=credential-db-contention start=$(date -u +%FT%TZ)"
hold_credential_db_lock
env_run "$exe" --attach-only > "$out/$label-db-contention.stdout" 2> "$out/$label-db-contention.stderr" &
child=$!
started=$(now)
if wait_for_window "$child" 30; then
  elapsed="$(elapsed_since "$started")"
  sleep 1
  panel_text="$(ax "$child" dump 2>&1)"
  echo "[proof] contention notice appeared after ${elapsed}s: $(window_titles "$child")"
  echo "[proof] contention panel contents: $panel_text"
  case "$panel_text" in
    *"OpenClaw client credentials are in use"*) echo "[proof] notice title matches separate in-use notice: yes" ;;
    *) echo "[proof] notice title matches separate in-use notice: no" ;;
  esac
  case "$panel_text" in
    *"Reopen OpenClaw when the other operation finishes."*) echo "[proof] notice message matches separate in-use notice: yes" ;;
    *) echo "[proof] notice message matches separate in-use notice: no" ;;
  esac
  echo "[proof] notice appeared after SQLite timeout without extra maintenance wait: $(/usr/bin/perl -e "print(($elapsed < 20 && $elapsed >= 3) ? 'yes' : 'no')")"
  echo "[proof] socket while contention notice open: $(socket_state)"
  shot "5-in-use-notice"
  dismiss_alert "$child"
  for ((i = 0; i < 40; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$child" 2>/dev/null; then
    echo "[proof] contention app still alive after dismissing notice; terminating"
    quit_app "$child"
  else
    wait "$child" 2>/dev/null; echo "[proof] contention app exit=$?"
  fi
else
  echo "[proof] no contention notice within 30s (alive=$(kill -0 "$child" 2>/dev/null && echo yes || echo no))"
  shot "5-in-use-no-notice"
  quit_app "$child"
fi
reap contention
release_credential_db_lock
echo "[proof] socket after releasing credential database lock: $(socket_state)"

# Scenario 5: unattended launch modes each by themselves, maintenance still held.
hold_maintenance

run_unattended "bgonly" --background-only
run_unattended "noactivate" --no-activate
run_unattended "elevationhost" --elevation-host

release_maintenance
finalize
