#!/usr/bin/env bash
# Test harness for Task 9 (comfy-stop.sh — graceful stop + memory verification).
# Run: bash tests/test-comfy-stop.sh
# Acceptance from tasks/todo.md Task 9:
#   no pidfile/not-running -> `not running`, exit 0 (A9);
#   SIGTERM -> poll up to STOP_WAIT_S -> SIGKILL fallback;
#   after exit polls mem_available_gib until >= baseline - 5 GiB or --wait expires;
#   prints `memory released (available NN GiB)` or `still settling; top consumers:` table;
#   never signals any pid but its own recorded one; stale-pidfile path handled.
# Kill-wait exercised with a stub sleeper process (real pid, real signals, real exit).
# Foreign processes are never signalled: the test records a live foreign pid and
# asserts it survives the stop.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

# mem watch: the stop script reads availability only through lib mem_available_gib
# (/proc on linux, sysctl/vm_stat on darwin). Tests steer the recovery verdict via
# the baseline file: write a LOW baseline so real host memory trivially exceeds
# baseline-5 (released path), or a HUGE baseline so it never recovers (still-settling
# path). Same env-knob philosophy as the start suite: no product hooks for tests.
RELEASED_BASELINE=1     # MiB; any host has >= 1 GiB... MiB even: always recovered
HELD_BASELINE=9999999   # MiB; ~10 TB: unreachable -> timeout path
HOST_STUB="testhost"

make_repo() {  # make_repo <dest> : tracked files + stub bin + pid/ps registry
  local R="$1"
  rm -rf "$R"; mkdir -p "$R"
  (cd "$REPO" && git ls-files -z) | (cd "$R" && while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$f")"; cp "$REPO/$f" "$f"; done)
  chmod +x "$R/comfy-stop.sh"
  mkdir -p "$R/state" "$R/bin" "$R/.venv/bin" "$R/ComfyUI"
  : >"$R/cmdlog"
  # ps stub: serves `ps -p PID -o args=` from PSREG (PID<TAB>ARGS lines; empty args
  # or missing line = dead pid) so liveness of the recorded server is test-controlled
  cat >"$R/bin/ps" <<'EOF'
#!/usr/bin/env bash
want_pid=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    -p) want_pid="${args[$((i+1))]}"; i=$((i+1)) ;;
  esac
done
if [[ -n "$want_pid" && "${PSSTUB:-on}" = on ]]; then
  reg="${PSREG:?}"
  entry="$(grep -E "^${want_pid}$(printf '\t')" "$reg" 2>/dev/null | head -1)"
  if [[ -z "$entry" ]]; then exit 1; fi
  printf '%s\n' "${entry#*	}"
  exit 0
fi
if ! /bin/ps "$@" 2>/dev/null; then
  printf '  RSS   PID COMMAND\n'
  printf '1048576 1001 python3\n524288 1002 ray\n262144 1003 jupyter\n131072 1004 bash\n65536 1005 sshd\n'
fi
EOF
  chmod +x "$R/bin/ps"
}

# reg_add <reg> <pid> <args...>: register a live pid's cmdline ('-' = dead)
reg_add() { local reg="$1" pid="$2"; shift 2; printf '%s\t%s\n' "$pid" "$*" >>"$reg"; }
reg_dead() { local reg="$1" pid="$2"; printf '%s\t\n' "$pid" >>"$reg"; }

run_stop() {  # run_stop <repo> [args...] — stdout+stderr captured
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" HOST_ID="${HOST_ID:-$HOST_STUB}" \
    bash "$R/comfy-stop.sh" "$@" </dev/null 2>&1)
}
run_stop_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" HOST_ID="${HOST_ID:-$HOST_STUB}" \
    bash "$R/comfy-stop.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

seed_server() {  # seed_server <repo> <pid> [args] : pidfile + psreg entry
  local R="$1" pid="$2"; shift 2
  mkdir -p "$R/state/$HOST_STUB"
  printf '%s\n' "$pid" >"$R/state/$HOST_STUB/comfy.pid"
  reg_add "$R/psreg" "$pid" "${*:-$R/ComfyUI/main.py --listen 0.0.0.0 --port 8188}"
}

# ---------------------------------------------------------------- 1. A9: no pidfile -> `not running`, exit 0
d="$(mktemp -d)"; make_repo "$d"
out="$(run_stop "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "A9: no pidfile rc0"; else bad "A9 no pidfile rc ($rc)"; fi
if [[ "$out" == *"not running"* ]]; then ok "A9: says not running"; else bad "A9 message ('$out')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. A9b: pidfile pid dead -> not running, exit 0, pidfile cleared
d="$(mktemp -d)"; make_repo "$d"
mkdir -p "$d/state/$HOST_STUB"
echo 999999 >"$d/state/$HOST_STUB/comfy.pid"
: >"$d/psreg"
out="$(PSREG="$d/psreg" run_stop "$d")"; rc=$?
if [[ $rc = 0 && "$out" == *"not running"* ]]; then ok "A9: dead-pid pidfile -> not running rc0"; else bad "A9 dead-pid (rc=$rc out='$out')"; fi
if [[ ! -s "$d/state/$HOST_STUB/comfy.pid" ]]; then ok "stale pidfile cleared on stop"; else bad "stale pidfile kept"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 3. graceful stop: SIGTERM to recorded pid only, waits for exit
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
out="$(PSREG="$d/psreg" STOP_WAIT_S=10 run_stop "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "stop of live recorded pid rc0"; else bad "stop rc ($rc out='$out')"; fi
sleep 0.3
if kill -0 "$srvpid" 2>/dev/null; then
  bad "recorded server still alive after stop"
  kill "$srvpid" 2>/dev/null
else
  ok "recorded server terminated"
fi
wait "$srvpid" 2>/dev/null
if [[ ! -s "$d/state/$HOST_STUB/comfy.pid" ]]; then ok "pidfile cleared after stop"; else bad "pidfile kept after stop"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. never signals foreign pids
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & foreign=$!
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
PSREG="$d/psreg" STOP_WAIT_S=10 run_stop "$d" >/dev/null 2>&1
sleep 0.2
fk=1; sk=1
kill -0 "$foreign" 2>/dev/null && fk=0
kill -0 "$srvpid" 2>/dev/null && sk=1 || sk=0
if [[ $fk = 0 ]]; then ok "foreign process untouched"; else bad "foreign process killed"; fi
if [[ $sk = 0 ]]; then ok "server stopped, foreign alive"; else bad "server state wrong"; fi
kill "$foreign" "$srvpid" 2>/dev/null; wait "$foreign" "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 5. SIGKILL fallback: pid ignoring TERM dies within the wait window
d="$(mktemp -d)"; make_repo "$d"
# a sleeper that traps TERM for up to 3s (dodges the first graceful window)
cat >"$d/slowdie.sh" <<'EOF'
trap 'sleep 3' TERM
while :; do sleep 0.2; done
EOF
bash "$d/slowdie.sh" & srvpid=$!
seed_server "$d" "$srvpid"
out="$(PSREG="$d/psreg" STOP_WAIT_S=6 run_stop "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "stubborn pid stopped via KILL fallback rc0"; else bad "KILL fallback rc ($rc)"; fi
sleep 0.5
if kill -0 "$srvpid" 2>/dev/null; then
  bad "stubborn pid still alive after stop"
  kill -9 "$srvpid" 2>/dev/null
else
  ok "stubborn pid dead (TERM-then-KILL path ran)"
fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 6. A8 released: baseline low -> `memory released (available N GiB)`
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
printf '%s\n' "$RELEASED_BASELINE" >"$d/state/$HOST_STUB/start.baseline"
out="$(PSREG="$d/psreg" STOP_WAIT_S=10 run_stop "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "A8 happy stop rc0"; else bad "A8 rc ($rc)"; fi
if [[ "$out" == *"memory released"* && "$out" == *"GiB)"* ]]; then
  ok "A8: prints memory released (available NN GiB)"
else
  bad "A8 released message missing ('$out')"
fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 7. A8 held: unreachable baseline -> still-settling + top-consumers table
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
printf '%s\n' "$HELD_BASELINE" >"$d/state/$HOST_STUB/start.baseline"
out="$(PSREG="$d/psreg" STOP_WAIT_S=1 run_stop "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "A8 timeout path still rc0 (warn-only)"; else bad "A8 timeout rc ($rc)"; fi
if [[ "$out" == *"still settling"* ]]; then ok "A8: still-settling verdict printed"; else bad "A8 no still-settling ('$out')"; fi
if echo "$out" | grep -q "MB"; then ok "A8: top consumers table on timeout"; else bad "A8 no consumers table"; fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 7b. A8 delayed release: polls until memory returns within --wait
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
printf '20480\n' >"$d/state/$HOST_STUB/start.baseline"   # 20 GiB baseline -> 15 GiB target
cat >"$d/bin/uname" <<'EOF'
#!/usr/bin/env bash
echo Darwin
EOF
cat >"$d/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *pagesize*) echo 16384 ;;
  *page_free_count*) echo 100 ;;
esac
EOF
cat >"$d/bin/vm_stat" <<'EOF'
#!/usr/bin/env bash
c=0
[[ -f "${VCOUNT:?}" ]] && c="$(cat "$VCOUNT")"
c=$((c+1)); printf '%s\n' "$c" >"$VCOUNT"
if (( c <= 2 )); then
  echo "Pages inactive: 100."
  echo "Pages speculative: 0."
  echo "Pages purgeable: 0."
else
  echo "Pages inactive: 2000000."
  echo "Pages speculative: 0."
  echo "Pages purgeable: 0."
fi
EOF
chmod +x "$d/bin/uname" "$d/bin/sysctl" "$d/bin/vm_stat"
out="$(VCOUNT="$d/vcount" PSREG="$d/psreg" STOP_WAIT_S=3 run_stop "$d")"; rc=$?
if [[ $rc = 0 && "$out" == *"memory released"* ]]; then
  ok "A8 delayed release: polls until memory returns"
else
  bad "A8 delayed release did not poll (rc=$rc out='$out')"
fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 7c. cluster host isolation: stop on spark-02 ignores spark-01
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & p1=$!
mkdir -p "$d/state/spark-01"
printf '%s\n' "$p1" >"$d/state/spark-01/comfy.pid"
reg_add "$d/psreg" "$p1" "$d/ComfyUI/main.py --listen 0.0.0.0 --port 8188"
out="$(HOST_ID=spark-02 PSREG="$d/psreg" run_stop "$d")"; rc=$?
if [[ $rc = 0 && "$out" == *"not running"* ]] && kill -0 "$p1" 2>/dev/null && [[ -f "$d/state/spark-01/comfy.pid" ]]; then
  ok "cluster host isolation: spark-02 stop ignores spark-01"
else
  bad "cluster host isolation failed (rc=$rc out='$out')"
fi
kill "$p1" 2>/dev/null; wait "$p1" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 8. no baseline file: stop still works, no crash, sane verdict
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
out="$(PSREG="$d/psreg" STOP_WAIT_S=5 run_stop "$d")"; rc=$?
if [[ $rc = 0 && "$out" != *Traceback* ]]; then ok "missing baseline -> graceful verdict rc0"; else bad "missing baseline (rc=$rc out='$out')"; fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 9. --wait override honored (fast timeout observed)
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & srvpid=$!
seed_server "$d" "$srvpid"
printf '%s\n' "$HELD_BASELINE" >"$d/state/$HOST_STUB/start.baseline"
t0=$SECONDS
PSREG="$d/psreg" run_stop "$d" --wait 1 >/dev/null 2>&1
dt=$((SECONDS - t0))
if (( dt <= 4 )); then ok "--wait 1 honored (~${dt}s)"; else bad "--wait ignored (took ${dt}s)"; fi
wait "$srvpid" 2>/dev/null
rm -rf "$d"

# ---------------------------------------------------------------- 10. --wait=VALUE form and bad usage
d="$(mktemp -d)"; make_repo "$d"
out="$(run_stop "$d" --wait=3)"; rc=$?
if [[ $rc = 0 ]]; then ok "--wait=3 accepted"; else bad "--wait= form rc ($rc)"; fi
if run_stop "$d" --wait >/dev/null 2>&1; then bad "--wait w/o value rejected"; else ok "--wait w/o value rejected"; fi
if run_stop "$d" --nope >/dev/null 2>&1; then bad "unknown flag rejected"; else ok "unknown flag rejected"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 11. invariants
if bash -n "$REPO/comfy-stop.sh" && shellcheck -x "$REPO/comfy-stop.sh" >/dev/null 2>&1; then
  ok "comfy-stop.sh lint-clean"; else bad "comfy-stop.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-stop.sh --help" 2>/dev/null)"
hout="$(bash "$REPO/comfy-stop.sh" --help 2>/dev/null)"
if [[ "$hout" == *Usage* ]]; then ok "--help intact"; else bad "--help broken"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
