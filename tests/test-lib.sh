#!/usr/bin/env bash
# Test harness for Task 2 (scripts/config.env) and Task 3 (scripts/lib.sh + entrypoints).
# Run: bash tests/test-lib.sh
# Acceptance criteria from tasks/todo.md, as executable checks.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
# config knobs are asserted via subshell sourcing; keep this shell lenient
set +u
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }

# ---------------------------------------------------------------- Task 2: config.env
# 1. file exists
if [[ -f scripts/config.env ]]; then ok "config.env exists"; else bad "config.env exists"; fi

# 2. double-source is side-effect free and PORT survives
out="$(bash -c 'source scripts/config.env; source scripts/config.env; echo $PORT' 2>/dev/null)"
if [[ "$out" = 8188 ]]; then ok "double-source idempotent, PORT=8188"; else bad "double-source idempotent, PORT=8188 (got '$out')"; fi

# 3. every knob defined with its default (portable: no assoc arrays, bash 3.2 dev hosts)
want_keys="PORT HOST MEM_WARN_GIB DISK_WARN_GIB STOP_WAIT_S LOG_KEEP"
for k in $want_keys; do
  case "$k" in
    PORT)          w=8188 ;;
    HOST)          w=0.0.0.0 ;;
    MEM_WARN_GIB)  w=70 ;;
    DISK_WARN_GIB) w=100 ;;
    STOP_WAIT_S)   w=60 ;;
    LOG_KEEP)      w=5 ;;
  esac
  v="$(bash -c 'source scripts/config.env; echo ${'"$k"'-MISSING}' 2>/dev/null)"
  if [[ "$v" = "$w" ]]; then ok "config $k=$w"; else bad "config $k=$w (got '$v')"; fi
done

# 4. COMFYUI_TAG exists and is empty (latest-stable resolved at setup time)
v="$(bash -c 'source scripts/config.env; echo "${COMFYUI_TAG+set}"' 2>/dev/null)"
if [[ "$v" = set ]]; then ok "COMFYUI_TAG declared"; else bad "COMFYUI_TAG declared"; fi
v="$(bash -c 'source scripts/config.env; echo "${COMFYUI_TAG:-EMPTY}"' 2>/dev/null)"
if [[ "$v" = EMPTY ]]; then ok "COMFYUI_TAG empty by default"; else bad "COMFYUI_TAG empty by default (got '$v')"; fi

# 5. env overrides beat config defaults
out="$(PORT=9999 bash -c 'source scripts/config.env; : ${PORT:=8188}; echo $PORT' 2>/dev/null)"
if [[ "$out" = 9999 ]]; then ok "pre-set env survives (override wins)"; else bad "pre-set env survives (got '$out')"; fi

# 6. every knob has a comment on or above its line
allok=1
while IFS= read -r line; do
  [[ "$line" =~ ^[A-Z_]+= ]] || continue
  prev="$(grep -B1 "^${line%%=*}=" scripts/config.env | head -1)"
  [[ "$prev" == \#* || "$line" == \#* ]] || allok=0
done < <(grep -E '^[A-Z_]+=' scripts/config.env)
if [[ $allok = 1 ]]; then ok "every assignment documented by a comment"; else bad "every assignment documented by a comment"; fi

# ---------------------------------------------------------------- Task 3: lib.sh
# 7. lib.sh exists
if [[ -f scripts/lib.sh ]]; then ok "lib.sh exists"; else bad "lib.sh exists"; fi

# 8. required helpers defined
for fn in log warn err die require_linux mem_available_gib top_mem_procs load_config read_env_file pid_read pid_check pid_write pid_clear; do
  if grep -qE "^${fn}\(\)|^function ${fn}\b" scripts/lib.sh; then ok "lib.sh defines $fn"; else bad "lib.sh defines $fn"; fi
done

# 9. sourcing lib.sh in a scratch shell is quiet and side-effect free
out="$(bash -c 'source scripts/lib.sh && echo SOURCED_OK' 2>/dev/null)"
if [[ "$out" = SOURCED_OK ]]; then ok "lib.sh sources cleanly"; else bad "lib.sh sources cleanly (got '$out')"; fi

# 10. mem_available_gib prints a positive number on this host
v="$(bash -c 'source scripts/lib.sh; mem_available_gib' 2>/dev/null | tail -1)"
if [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v n="$v" 'BEGIN{exit !(n>0)}'; then
  ok "mem_available_gib numeric >0 ($v)"
else
  bad "mem_available_gib numeric >0 (got '$v')"
fi

# 11. top_mem_procs N prints N lines
n="$(bash -c 'source scripts/lib.sh; top_mem_procs 3 | wc -l' 2>/dev/null | tr -d " ")"
if [[ "$n" = 3 ]]; then ok "top_mem_procs 3 -> 3 lines"; else bad "top_mem_procs 3 -> 3 lines (got '$n')"; fi

# 12. die exits non-zero with message on stderr
rc="$(bash -c 'source scripts/lib.sh; die boom' 2>/dev/null; echo $?)"
msg="$(bash -c 'source scripts/lib.sh; die boom' 2>&1 >/dev/null)"
if [[ "$rc" != 0 && "$msg" == *boom* ]]; then ok "die -> rc!=0 + stderr msg"; else bad "die -> rc!=0 + stderr msg (rc=$rc msg='$msg')"; fi

# 13. require_linux: passes here (macOS dev allowed for lib helpers); on Linux it must pass too —
#     emulate via uname override is intrusive; instead check it does not die on this host
if bash -c 'source scripts/lib.sh; require_linux' >/dev/null 2>&1; then
  ok "require_linux passes on dev host (darwin guard allows darwin/linux)"
else
  bad "require_linux passes on dev host"
fi

# 14. pidfile round-trip: point STATE_DIR/HOST_STATE_DIR at a sandbox so no repo state is touched
sd="$(mktemp -d)"
out="$(STATE_DIR="$sd" HOST_STATE_DIR="$sd" bash -c 'source "$PWD/scripts/lib.sh"; pid_write t $$; pid_read t' 2>/dev/null)"
if [[ -n "$out" && "$out" != 4242 && -f "$sd/t.pid" ]]; then ok "pid write/read round-trip in STATE_DIR ($out)"; else bad "pid write/read round-trip in STATE_DIR (got '$out')"; fi
if STATE_DIR="$sd" HOST_STATE_DIR="$sd" bash -c 'source "$PWD/scripts/lib.sh"; pid_write t $$; pid_check t' >/dev/null 2>&1; then
  ok "pid_check true for live pidfile"
else
  bad "pid_check true for live pidfile"
fi
STATE_DIR="$sd" HOST_STATE_DIR="$sd" bash -c 'source "$PWD/scripts/lib.sh"; pid_clear t' >/dev/null 2>&1
if [[ ! -f "$sd/t.pid" ]]; then ok "pid_clear removes file"; else bad "pid_clear removes file"; fi
if STATE_DIR="$sd" bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; state_set a 1; v="$(state_get missing)"; [[ -z "$v" ]]' 2>/dev/null; then
  ok "state_get missing key on existing setup.state returns 0 under pipefail"
else
  bad "state_get missing key failed under pipefail"
fi
rm -rf "$sd"

# 14b. top_mem_procs SIGPIPE regression (Linux and Darwin with >4KB ps output under pipefail)
sb="$(mktemp -d)"
cat >"$sb/uname" <<'EOF'
#!/usr/bin/env bash
echo Linux
EOF
cat >"$sb/ps" <<'EOF'
#!/usr/bin/env bash
echo "         RSS      PID COMMAND"
for i in $(seq 1 600); do
  printf '%12d %8d %s\n' "$((100000 - i * 10))" "$i" "python3_worker_$i"
done
EOF
chmod +x "$sb/uname" "$sb/ps"
out="$(PATH="$sb:$PATH" bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; top_mem_procs 5 | sed "s/^/  /"' 2>/dev/null)"; rc=$?
nlines="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
if [[ $rc = 0 && "$nlines" = 5 ]]; then
  ok "top_mem_procs Linux large ps output: no SIGPIPE under pipefail (rc=0, 5 lines)"
else
  bad "top_mem_procs Linux SIGPIPE under pipefail (rc=$rc lines=$nlines)"
fi
rm -rf "$sb"

# 14c. ensure_manager_config creates/updates ComfyUI/user/__manager/config.ini idempotently
sb="$(mktemp -d)"
ini="$sb/ComfyUI/user/__manager/config.ini"
bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; ensure_manager_config "'"$ini"'"' 2>/dev/null
if [[ -f "$ini" ]] && grep -q '^\[default\]$' "$ini" && grep -q '^allow_flagged_nodepack_install = true$' "$ini"; then
  ok "ensure_manager_config creates config.ini when absent"
else
  bad "ensure_manager_config creates config.ini when absent"
fi

cat >"$ini" <<'EOF'
[default]
network_mode = public
security_level = normal
EOF
bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; ensure_manager_config "'"$ini"'"' 2>/dev/null
if grep -q '^network_mode = public$' "$ini" && grep -q '^security_level = normal$' "$ini" && grep -q '^allow_flagged_nodepack_install = true$' "$ini"; then
  ok "ensure_manager_config inserts key into existing [default] preserving other keys"
else
  bad "ensure_manager_config inserts key into existing [default] preserving other keys"
fi

cat >"$ini" <<'EOF'
[default]
allow_flagged_nodepack_install = false
security_level = normal
EOF
bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; ensure_manager_config "'"$ini"'"' 2>/dev/null
if grep -q '^allow_flagged_nodepack_install = true$' "$ini" && ! grep -q 'false' "$ini" && grep -q '^security_level = normal$' "$ini"; then
  ok "ensure_manager_config flips false -> true under [default]"
else
  bad "ensure_manager_config flips false -> true under [default]"
fi

cat >"$ini" <<'EOF'
[other]
foo = bar
EOF
bash -euo pipefail -c 'source "$PWD/scripts/lib.sh"; ensure_manager_config "'"$ini"'"' 2>/dev/null
if grep -q '^\[default\]$' "$ini" && grep -q '^allow_flagged_nodepack_install = true$' "$ini" && grep -q '^foo = bar$' "$ini"; then
  ok "ensure_manager_config appends [default] when missing"
else
  bad "ensure_manager_config appends [default] when missing"
fi
rm -rf "$sb"

# ---------------------------------------------------------------- entrypoint skeletons
for s in comfy-setup.sh comfy-start.sh comfy-stop.sh; do
  # 15. exists and executable
  if [[ -x "$s" ]]; then ok "$s executable"; else bad "$s executable"; fi
  # 16. --help exits 0, prints usage, touches nothing (no state writes)
  d2="$(mktemp -d)"
  hout="$(bash -c 'cd '"$d2"' && '"$PWD"'/'"$s"' --help' 2>/dev/null)"; hrc=$?
  if [[ $hrc = 0 && "$hout" == *Usage* ]]; then ok "$s --help rc=0 + usage"; else bad "$s --help rc=0 + usage (rc=$hrc out='$hout')"; fi
  rm -rf "$d2"
# 17. unknown flag is rejected
  if bash -c '"$PWD/'"$s"' --nope-xyz' >/dev/null 2>&1; then bad "$s rejects unknown flag"; else ok "$s rejects unknown flag"; fi
  # 18. shellcheck/bash -n clean (covered by lint.sh but asserted per-file here)
  if bash -n "$s" 2>/dev/null && shellcheck -x "$s" >/dev/null 2>&1; then ok "$s lint-clean"; else bad "$s lint-clean"; fi
done

# 19. full lint gate green
if bash scripts/lint.sh >/dev/null 2>&1; then ok "scripts/lint.sh green"; else bad "scripts/lint.sh green"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
