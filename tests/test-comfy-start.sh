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
HOST_STUB="testhost"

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
if [[ "${PYSTUB:-record}" = crash ]]; then
  echo "RuntimeError: CUDA error: no kernel image" >&2
  exit 1
fi
if [[ "${PYSTUB:-record}" = serve ]]; then
  # stay alive ~30s unless SERVE_S given; ignore signals-friendly plain sleep
  sleep "${SERVE_S:-30}" &
  echo "$!" >"${PYSTUB_PIDFILE:-/dev/null}"
  wait $!
fi
exit 0
EOF
  chmod +x "$R/.venv/bin/python"
  # df stub when DF_WRAP=1: simulates long NFS path wrapping on df -k (without -P)
  cat >"$R/bin/df" <<'EOF'
#!/usr/bin/env bash
if [[ "${DF_WRAP:-0}" = 1 ]]; then
  if [[ " $* " == *" -P"* ]]; then
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
    printf '10.0.0.1:/very/long/nfs/export/path/spark 1000000000 400000000 600000000 40%% /mnt/cluster\n'
  else
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
    printf '10.0.0.1:/very/long/nfs/export/path/spark\n'
    printf '                      1000000000 400000000 600000000 40%% /mnt/cluster\n'
  fi
  exit 0
fi
exec /bin/df "$@"
EOF
  chmod +x "$R/bin/df"
  # ps stub for liveness cmdline matching: PIDARGS holds "PID:CMD"
  cat >"$R/bin/ps" <<'EOF'
#!/usr/bin/env bash
# emulate: ps -p PID -o args=  (and pass through -o rss forms to real ps, with sandbox fallback)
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
if ! /bin/ps "$@" 2>/dev/null; then
  printf '  RSS   PID COMMAND\n'
  printf '1048576 1001 python3\n524288 1002 ray\n262144 1003 jupyter\n131072 1004 bash\n65536 1005 sshd\n'
fi
EOF
  chmod +x "$R/bin/ps"
}

run_start() {  # run_start <repo> [args...] (env via caller prefix)
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" HOST_ID="${HOST_ID:-$HOST_STUB}" \
    bash "$R/comfy-start.sh" "$@" </dev/null 2>/dev/null)
}
run_start_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" HOST_ID="${HOST_ID:-$HOST_STUB}" \
    bash "$R/comfy-start.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}
start_out() {  # capture stdout+stderr
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" HOST_ID="${HOST_ID:-$HOST_STUB}" \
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
if [[ -f "$d/state/$HOST_STUB/comfy.pid" && -s "$d/state/$HOST_STUB/comfy.pid" ]]; then
  ok "state/$HOST_STUB/comfy.pid written"
else
  bad "state/$HOST_STUB/comfy.pid missing"
fi
if [[ -f "$d/state/$HOST_STUB/start.baseline" ]] && grep -qE '^[0-9.]+$' "$d/state/$HOST_STUB/start.baseline"; then
  ok "state/$HOST_STUB/start.baseline numeric (MiB)"
else
  bad "start.baseline missing/non-numeric ($(cat "$d/state/$HOST_STUB/start.baseline" 2>/dev/null))"
fi
if [[ -f "$d/state/$HOST_STUB/comfy.log" ]]; then ok "state/$HOST_STUB/comfy.log created as stdout target"; else bad "comfy.log missing"; fi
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
PYSTUB=serve SERVE_S=10 run_start "$d" >/dev/null 2>&1
srvpid="$(cat "$d/state/$HOST_STUB/comfy.pid")"
# register the "server" as alive in the ps registry with a ComfyUI cmdline
printf '%s\t%s/ComfyUI/main.py --listen 0.0.0.0 --port 8188\n' "$srvpid" "$d" >"$d/psreg"
: >"$d/cmdlog"
out2="$(PSREG="$d/psreg" start_out "$d")"; rc2=$?
nhup=$(grep -c "^py " "$d/cmdlog" || true)
if [[ $rc2 = 0 ]]; then ok "A6: second start rc0"; else bad "A6 second start rc=$rc2"; fi
if [[ "$nhup" = 0 ]]; then ok "A6: no duplicate launch"; else bad "A6 launched again (n=$nhup)"; fi
if [[ "$out2" == *ready* || "$out2" == *"already"* ]]; then ok "A6: says already running"; else bad "A6 no already-running message ('$out2')"; fi
kill "$srvpid" 2>/dev/null; wait "$srvpid" 2>/dev/null || true
rm -rf "$d"

# ---------------------------------------------------------------- 4. stale pidfile: dead pid recorded -> notice + fresh launch
d="$(mktemp -d)"; make_repo "$d"
mkdir -p "$d/state/$HOST_STUB"; echo 999999 >"$d/state/$HOST_STUB/comfy.pid"   # unlikely-live pid; registry empty => dead
out="$(PSREG="$d/psreg" PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "stale pidfile -> recovers, rc0"; else bad "stale pidfile rc=$rc"; fi
if [[ "$out" == *stale* || "$out" == *notice* ]]; then ok "stale pidfile notice printed"; else bad "no stale notice ('$out')"; fi
newpid="$(cat "$d/state/$HOST_STUB/comfy.pid" 2>/dev/null)"
if [[ -n "$newpid" && "$newpid" != 999999 ]]; then ok "pidfile refreshed"; else bad "pidfile not refreshed ('$newpid')"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 5. pid alive but NOT comfy (foreign) -> treated stale, foreign untouched
d="$(mktemp -d)"; make_repo "$d"
sleep 30 & hogpid=$!
printf '%s\t/bin/bash foreign-job\n' "$hogpid" >"$d/psreg"
mkdir -p "$d/state/$HOST_STUB"
echo "$hogpid" >"$d/state/$HOST_STUB/comfy.pid"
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

# ---------------------------------------------------------------- 11. cluster host isolation + df -Pk + crash detect + log rotation + URL
# 11a. two cluster nodes sharing one repo do not collide
d="$(mktemp -d)"; make_repo "$d"
HOST_ID=spark-01 PYSTUB=record run_start "$d" >/dev/null 2>&1
p1="$(cat "$d/state/spark-01/comfy.pid" 2>/dev/null)"
printf '%s\t%s/ComfyUI/main.py --listen 0.0.0.0 --port 8188\n' "$p1" "$d" >"$d/psreg"
out_b="$(HOST_ID=spark-02 PSREG="$d/psreg" PYSTUB=record start_out "$d")"
p2="$(cat "$d/state/spark-02/comfy.pid" 2>/dev/null)"
if [[ -n "$p1" && -n "$p2" && "$out_b" != *"already running"* ]]; then
  ok "cluster host-scoped state isolates spark-01 and spark-02"
else
  bad "cluster host isolation failed (p1=$p1 p2=$p2 out_b='$out_b')"
fi
rm -rf "$d"

# 11b. wrapped NFS df -k line does not falsely warn 0GiB free
d="$(mktemp -d)"; make_repo "$d"
out="$(DF_WRAP=1 MEM_WARN_GIB=0 DISK_WARN_GIB=100 PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 && "$out" != *"disk:"* ]]; then
  ok "df -Pk avoids false 0GiB warning on wrapped NFS lines"
else
  bad "wrapped df line triggered false disk warning (rc=$rc out='$out')"
fi
rm -rf "$d"

# 11c. startup crash (exit 1 immediately) surfaces non-zero and clears pidfile
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=crash start_out "$d")"; rc=$?
if [[ $rc != 0 && "$out" == *"CUDA error"* && ! -f "$d/state/$HOST_STUB/comfy.pid" ]]; then
  ok "startup crash fails loudly with log tail and clears pidfile"
else
  bad "startup crash handling wrong (rc=$rc pid=$(ls "$d/state/$HOST_STUB/comfy.pid" 2>/dev/null) out='$out')"
fi
rm -rf "$d"

# 11d. LOG_KEEP log rotation
d="$(mktemp -d)"; make_repo "$d"
mkdir -p "$d/state/$HOST_STUB"
echo "gen0" >"$d/state/$HOST_STUB/comfy.log"
echo "gen1" >"$d/state/$HOST_STUB/comfy.log.1"
echo "gen2" >"$d/state/$HOST_STUB/comfy.log.2"
LOG_KEEP=2 PYSTUB=record run_start "$d" >/dev/null 2>&1
if [[ -f "$d/state/$HOST_STUB/comfy.log.1" && "$(cat "$d/state/$HOST_STUB/comfy.log.1")" = "gen0" \
   && -f "$d/state/$HOST_STUB/comfy.log.2" && "$(cat "$d/state/$HOST_STUB/comfy.log.2")" = "gen1" \
   && ! -f "$d/state/$HOST_STUB/comfy.log.3" ]]; then
  ok "LOG_KEEP=2 rotates logs and prunes old rotations"
else
  bad "LOG_KEEP rotation failed ($(ls -la "$d/state/$HOST_STUB"))"
fi
rm -rf "$d"

# 11e. URL shows hostname instead of localhost when HOST=0.0.0.0
d="$(mktemp -d)"; make_repo "$d"
out="$(HOST=0.0.0.0 PYSTUB=record start_out "$d")"
if [[ "$out" != *"http://localhost:"* && "$out" == *"http://"*":8188"* ]]; then
  ok "HOST=0.0.0.0 prints reachable hostname URL"
else
  bad "HOST=0.0.0.0 URL still uses localhost ('$out')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 12. --enable-manager flag & ENABLE_MANAGER env
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && grep -q -- "--enable-manager" "$d/cmdlog"; then
  ok "default start passes --enable-manager"
else
  bad "default start missing --enable-manager (rc=$rc cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(ENABLE_MANAGER=0 PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && ! grep -q -- "--enable-manager" "$d/cmdlog"; then
  ok "ENABLE_MANAGER=0 env omits --enable-manager"
else
  bad "ENABLE_MANAGER=0 env passed --enable-manager (rc=$rc out='$out' cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(ENABLE_MANAGER=0 PYSTUB=record start_out "$d" --enable-manager)"; rc=$?
if [[ $rc = 0 ]] && grep -q -- "--enable-manager" "$d/cmdlog"; then
  ok "--enable-manager flag overrides ENABLE_MANAGER=0"
else
  bad "--enable-manager flag failed (rc=$rc out='$out' cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 13. --front-end-version & FRONT_END_VERSION
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && grep -q -- "--front-end-version Comfy-Org/ComfyUI_frontend@latest" "$d/cmdlog"; then
  ok "default start passes --front-end-version Comfy-Org/ComfyUI_frontend@latest"
else
  bad "default start missing --front-end-version (rc=$rc cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(FRONT_END_VERSION="" PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && ! grep -q -- "--front-end-version" "$d/cmdlog"; then
  ok "empty FRONT_END_VERSION omits --front-end-version"
else
  bad "empty FRONT_END_VERSION still passed flag (rc=$rc cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record start_out "$d" --front-end-version Comfy-Org/ComfyUI_frontend@1.0.0)"; rc=$?
if [[ $rc = 0 ]] && grep -q -- "--front-end-version Comfy-Org/ComfyUI_frontend@1.0.0" "$d/cmdlog"; then
  ok "--front-end-version flag overrides default"
else
  bad "--front-end-version flag failed (rc=$rc out='$out' cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 13b. ALLOW_FLAGGED_NODEPACKS
d="$(mktemp -d)"; make_repo "$d"
out="$(PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && grep -q '^allow_flagged_nodepack_install = true$' "$d/ComfyUI/user/__manager/config.ini" 2>/dev/null; then
  ok "default start configures allow_flagged_nodepack_install = true"
else
  bad "default start missing allow_flagged_nodepack_install = true (rc=$rc)"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(ALLOW_FLAGGED_NODEPACKS=0 PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && [[ ! -e "$d/ComfyUI/user/__manager/config.ini" ]]; then
  ok "ALLOW_FLAGGED_NODEPACKS=0 skips Manager config.ini"
else
  bad "ALLOW_FLAGGED_NODEPACKS=0 touched Manager config.ini (rc=$rc)"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(ENABLE_MANAGER=0 PYSTUB=record start_out "$d")"; rc=$?
if [[ $rc = 0 ]] && [[ ! -e "$d/ComfyUI/user/__manager/config.ini" ]]; then
  ok "ENABLE_MANAGER=0 skips Manager config.ini"
else
  bad "ENABLE_MANAGER=0 touched Manager config.ini (rc=$rc)"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 14. invariants
if bash -n "$REPO/comfy-start.sh" && shellcheck -x "$REPO/comfy-start.sh" >/dev/null 2>&1; then
  ok "comfy-start.sh lint-clean"; else bad "comfy-start.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-start.sh" --help 2>/dev/null)"
if [[ "$hout" == *Usage* && "$hout" == *--enable-manager* && "$hout" == *--front-end-version* ]]; then
  ok "--help intact and documents --enable-manager and --front-end-version"
else
  bad "--help broken or missing flags"
fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
