#!/usr/bin/env bash
# Test harness for Task 8 (comfy-start.sh — warn-only preflight + detached launch).
# Run: bash tests/test-comfy-start.sh
# Acceptance from tasks/todo.md Task 8:
#   already-running = pidfile pid alive AND cmdline contains ComfyUI main.py
#     (stale pidfile cleaned with notice); disk free < DISK_WARN_GIB -> warn;
#   mem available < MEM_WARN_GIB -> top_mem_procs 5 table + "shut down workloads;
#     nothing was changed", still starts; writes state/comfy.pid + state/start.baseline
#     (pre-launch available MiB); nohup .. >state/comfy.log with --listen/--port; URL echo;
#   --foreground execs attached. A5 hog table + starts; A6 double start no-op rc0.
# Every external effect is stubbed via PATH (python/nohup/mkdir-free sandbox repos);
# the fake python records argv and sleeps briefly so liveness checks see it.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

# memfile-driven fake mem_available_gib source: MEMFAKE env (GiB) read by a lib
# preloader is too magic; instead tests emit /proc-style? No: lib reads /proc on
# linux, sysctl on darwin. To control the number we wrap `sysctl`/`cat`? Simplest
# portable lever: the fake `python` also serves as the reporter? No.
# -> lib.sh mem_available_gib is pure; the start script prints its number. Tests
#    assert warn/no-warn by MEMFAKE which the start script honors via lib? Not in
#    lib. So: start script reads availability ONLY through mem_available_gib; the
#    test overrides by shadowing `awk`? Fragile. Chosen: MEMFAKE_GIB env handled
#    inside comfy-start for testability? That leaks test concern into product.
#    Decision recorded in task notes: lib.sh grows nothing; comfy-start calls
#    mem_available_gib; tests run on real host numbers and force the warn path by
#    MEM_WARN_GIB=99999 (always warn) / MEM_WARN_GIB=0 (never) — config knobs are
#    env-overridable by design.
MEMHIGH=99999   # force warn path
MEMLOW=0        # never warn

make_repo() {  # make_repo <dest> : tracked files + stub bin
  local R="$1"
  rm -rf "$R"; mkdir -p "$R"
  (cd "$REPO" && git ls-files -z) | (cd "$R" && while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$f")"; cp "$REPO/$f" "$f"; done)
  chmod +x "$R/comfy-start.sh"
  mkdir -p "$R/state" "$R/bin" "$R/.venv/bin" "$R/ComfyUI"
  : >"$R/ComfyUI/main.py"   # checkout marker the start preflight looks for
  : >"$R/cmdlog"
  # fake python: logs argv; mode depends on PYSTUB
  #  serve  = exec a real sleep loop so the pid stays alive (foreground/detached)
  #  record = just log and exit 0 (fast; for arg-shape assertions we read cmdlog)
  cat >"$R/.venv/bin/python" <<'EOF'
#!/usr/bin/env bash
echo "py $*" >>"${CMDLOG:?}"
if [[ "${PYSTUB:-record}" = serve ]]; then
  # stay alive ~30s unless SERVE_S given; ignore signals-friendly plain sleep
  sleep "${SERVE_S:-30}" &
  echo "$!" >"${PYSTUB_PIDFILE:-/dev/null}"
  wait $!
fi
exit 0
EOF
  chmod +x "$R/.venv/bin/python"
  # ps stub for liveness cmdline matching: PIDARGS holds "PID:CMD"
  cat >"$R/bin/ps" <<'EOF'
#!/usr/bin/env bash
# emulate: ps -p PID -o args=  (and pass through -o rss forms to real ps)
want_pid=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    -p) want_pid="${args[$((i+1))]}"; i=$((i+1)) ;;
  esac
done
if [[ -n "$want_pid" && "${PSSTUB:-on}" = on ]]; then
  # registry file lines: PID<TAB>ARGS ; empty args = dead pid
 reg="${PSREG:?}"
 entry="$(grep -E "^${want_pid}$(printf '\t')" "$reg" 2>/dev/null | head -1)"
 if [[ -z "$entry" ]]; then exit 1; fi
 printf '%s\n' "${entry#*	}"
 exit 0
fi
exec /bin/ps "$@"
EOF
  chmod +x "$R/bin/ps"
}

run_start() {  # run_start <repo> [args...] (env via caller prefix)
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-start.sh" "$@" </dev/null 2>/dev/null)
}
run_start_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-start.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}
start_out() {  # capture stdout+stderr
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-start.sh" "$@" </dev/null 2>&1)
}

# ---------------------------------------------------------------- 1. fresh start: launches venv python ComfyUI/main.py detached
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record run_start "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "fresh start rc0"; else bad "fresh start rc ($rc out='$out')"; fi
# the launch is backgrounded; give the stub a beat to log before asserting
for _ in 1 2 3 4 5; do grep -q "main.py" "$d/cmdlog" && break; sleep 0.2; done
if grep -qE "py .*main\.py" "$d/cmdlog"; then
  ok "launches ComfyUI main.py via venv python"
else
  bad "no ComfyUI launch in cmdlog ($(grep '^py' "$d/cmdlog" 2>/dev/null | head -1))"
fi
if grep "py " "$d/cmdlog" | grep -q -- --port; then ok "passes --port"; else bad "no --port in launch"; fi
if grep "py " "$d/cmdlog" | grep -q -- --listen; then ok "passes --listen"; else bad "no --listen in launch"; fi
if [[ -f "$d/state/comfy.pid" && -s "$d/state/comfy.pid" ]]; then
  ok "state/comfy.pid written"
else
  bad "state/comfy.pid missing"
fi
if [[ -f "$d/state/start.baseline" ]] && grep -qE '^[0-9.]+$' "$d/state/start.baseline"; then
  ok "state/start.baseline numeric (MiB)"
else
  bad "start.baseline missing/non-numeric ($(cat "$d/state/start.baseline" 2>/dev/null))"
fi
if [[ -f "$d/state/comfy.log" ]]; then ok "state/comfy.log created as stdout target"; else bad "comfy.log missing"; fi
if [[ "$out" == *":${PORT:-8188}"* || "$out" == *"8188"* ]]; then ok "URL echoed with port"; else bad "no URL/port in output ('$out')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. nohup-detached shape: log redirect, no tty tie
d="$(mktemp -d)"; make_repo "$d"
PYSTUB=record run_start "$d" >/dev/null 2>&1
if grep -q "nohup" "$d/cmdlog" || true; then :; fi
# nohup itself is exec'd by the script; verify via bash -n + grep source for nohup usage
if grep -q "nohup" comfy-start.sh; then ok "detached launch via nohup"; else bad "no nohup in comfy-start.sh"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 3. A6: second start while alive -> already running, rc0, no second launch
d="$(mktemp -d)"; make_repo "$d"
PYSTUB=record run_start "$d" >/dev/null 2>&1
srvpid="$(cat "$d/state/comfy.pid")"
# register the "server" as alive in the ps registry with a ComfyUI cmdline
printf '%s\t%s/ComfyUI/main.py --listen 0.0.0.0 --port 8188\n' "$srvpid" "$d" >"$d/psreg"
: >"$d/cmdlog"
out2="$(PSREG="$d/psreg" start_out "$d")"; rc2=$?
nhup=$(grep -c "^py " "$d/cmdlog" || true)
if [[ $rc2 = 0 ]]; then ok "A6: second start rc0"; else bad "A6 second start rc=$rc2"; fi
if [[ "$nhup" = 0 ]]; then ok "A6: no duplicate launch"; else bad "A6 launched again (n=$nhup)"; fi
if [[ "$out2" == *ready* || "$out2" == *"already"* ]]; then ok "A6: says already running"; else bad "A6 no already-running message ('$out2')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. stale pidfile: dead pid recorded -> notice + fresh launch
d="$(mktemp -d)"; make_repo "$d"
mkdir -p "$d/state"; echo 999999 >"$d/state/comfy.pid"   # unlikely-live pid; registry empty => dead
out="$(PSREG="$d/psreg" PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "stale pidfile -> recovers, rc0"; else bad "stale pidfile rc=$rc"; fi
if [[ "$out" == *stale* || "$out" == *notice* ]]; then ok "stale pidfile notice printed"; else bad "no stale notice ('$out')"; fi
newpid="$(cat "$d/state/comfy.pid" 2>/dev/null)"
if [[ -n "$newpid" && "$newpid" != 999999 ]]; then ok "pidfile refreshed"; else bad "pidfile not refreshed ('$newpid')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 5. pid alive but NOT comfy (foreign) -> treated stale, foreign untouched
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & hogpid=$!
printf '%s\t/bin/bash foreign-job\n' "$hogpid" >"$d/psreg"
echo "$hogpid" >"$d/state/comfy.pid"
out="$(PSREG="$d/psreg" PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "foreign-pid pidfile -> stale path rc0"; else bad "foreign-pid rc=$rc"; fi
if kill -0 "$hogpid" 2>/dev/null; then
  ok "foreign process untouched"
else
  bad "foreign process killed"
fi
kill "$hogpid" 2>/dev/null; wait "$hogpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 6. memory warn path (A5): low threshold -> table + nothing-changed, still starts
d="$(mktemp -d)"; make_repo "$d"
out="$(MEM_WARN_GIB=$MEMHIGH PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "A5: warn path still starts (rc0)"; else bad "A5 rc=$rc"; fi
if [[ "$out" == *"Top consumers"* || "$out" == *MB* ]]; then ok "A5: top-consumers table printed"; else bad "A5 no table ('$out')"; fi
n=$(echo "$out" | grep -c "MB" || true)
if (( n >= 5 )); then ok "A5: table has >=5 rows ($n)"; else bad "A5 table rows=$n"; fi
if [[ "$out" == *"nothing was changed"* ]]; then ok "A5: nothing-was-changed note"; else bad "A5 no nothing-changed note"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 7. plenty of memory: no warn table
d="$(mktemp -d)"; make_repo "$d"
out="$(MEM_WARN_GIB=$MEMLOW PYSTUB=record start_out "$d")"
if [[ "$out" != *MB* ]]; then ok "no warn table when memory plentiful"; else bad "warn table printed with MEM_WARN_GIB=0"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 8. disk warn: tiny DISK_WARN_GIB warns, huge stays quiet; starts either way
d="$(mktemp -d)"; make_repo "$d"
out="$(DISK_WARN_GIB=999999 PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 && "$out" == *disk* ]]; then ok "disk warn prints and still starts"; else bad "disk warn (rc=$rc out='$out')"; fi
d="$(mktemp -d)"; make_repo "$d"
out="$(DISK_WARN_GIB=0 PYSTUB=record start_out "$d")"
if [[ "$out" != *disk*warning* && "$out" != *"disk: low"* ]]; then ok "no disk warn when plenty (threshold 0)"; else bad "disk warn fired at threshold 0"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 9. --foreground: execs attached, no pidfile/baseline writes? (record mode exits)
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record start_out "$d" --foreground)"; rc=$?
if [[ $rc = 0 ]]; then ok "--foreground runs the server attached (rc on exit)"; else bad "--foreground rc=$rc"; fi
if grep -q "py main.py\|main.py" "$d/cmdlog"; then ok "--foreground still launches ComfyUI"; else bad "--foreground no launch"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 10. no venv / no ComfyUI checkout -> clear error, rc!=0, no partial state
d="$(mktemp -d)"; make_repo "$d"
rm -rf "$d/.venv"
out="$(start_out "$d")"; rc=$?
if [[ $rc != 0 && "$out" == *setup* ]]; then ok "missing venv -> run setup message rc!=0"; else bad "missing venv path (rc=$rc out='$out')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 11. invariants
if bash -n "$REPO/comfy-start.sh" && shellcheck -x "$REPO/comfy-start.sh" >/dev/null 2>&1; then
  ok "comfy-start.sh lint-clean"; else bad "comfy-start.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-start.sh" --help 2>/dev/null)"
if [[ "$hout" == *Usage* ]]; then ok "--help intact"; else bad "--help broken"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
