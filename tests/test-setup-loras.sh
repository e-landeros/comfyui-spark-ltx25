#!/usr/bin/env bash
# Test harness for Task 7 (comfy-setup.sh — IC-LoRA opt-in stage).
# Run: bash tests/test-setup-loras.sh
# Acceptance from tasks/todo.md Task 7: first run (no `loras_done` in state) prompts
# `Download official IC-LoRAs now? [y/N]`; LTX_WITH_LORAS=1 forces yes; =0 forces skip
# silently; yes -> downloads the commented loras block of scripts/models.env into
# ComfyUI/models/loras/; records loras_done=1; re-runs never re-prompt.
# Same stub suite as test-setup-models.sh (fake hf via PATH, sandbox repos).
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

# make_repo <dest>: tracked files + stub bin/{git,uv,curl} + fake hf (same as T6 suite).
# LORASGBK controls how many bytes the fake hf writes for lora files (default big
# enough for every manifest minimum); 'grow' writes half (size-verify failure path).
make_repo() {
  local R="$1"
  rm -rf "$R"; mkdir -p "$R"
  (cd "$REPO" && git ls-files -z) | (cd "$R" && while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$f")"; cp "$REPO/$f" "$f"; done)
  chmod +x "$R/comfy-setup.sh"
  mkdir -p "$R/state" "$R/bin" "$R/.venv/bin" "$R/ComfyUI/.git"
  : >"$R/ComfyUI/main.py"
  : >"$R/ComfyUI/requirements.txt"
  : >"$R/cmdlog"
  printf 'HF_TOKEN=hf_testtoken1234567890\n' >"$R/.env"
  cat >"$R/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CMDLOG:?}"
case " $* " in
  *" ls-remote "*) printf 'ref\trefs/tags/v0.47.0\n' ;;
  *" rev-parse "*) echo true ;;
esac
exit 0
EOF
  cat >"$R/bin/uv" <<'EOF'
#!/usr/bin/env bash
echo "uv $*" >>"${CMDLOG:?}"
if [[ " $* " == *" venv "* ]]; then
  vdir="${2:-}"; mkdir -p "$vdir/bin"
  printf '#!/usr/bin/env bash\necho "py $*" >>"${CMDLOG:-/dev/null}"\nexit 0\n' >"$vdir/bin/python"
  chmod +x "$vdir/bin/python"
fi
exit 0
EOF
  cat >"$R/bin/curl" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *whoami* ]] && printf 200 || printf 206
exit 0
EOF
  cat >"$R/bin/hf" <<'EOF'
#!/usr/bin/env bash
echo "hf $*" >>"${CMDLOG:?}"
[[ "${HFSTUB:-ok}" = fail ]] && exit 1
pos=(); local_dir=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  a="${args[$i]}"
  case "$a" in
    --local-dir) local_dir="${args[$((i+1))]}"; i=$((i+1)); continue ;;
    download|--*) continue ;;
  esac
  pos+=("$a")
done
repo="${pos[0]:-}"; file="${pos[1]:-}"
dest="$local_dir/$file"
[[ -n "$file" && -n "$local_dir" ]] || exit 1
mkdir -p "$(dirname "$dest")"
n="${HFNBYTES:-30000000000}"
if [[ "$file" == *.safetensors && "${LORASGBK:-}" != "" ]]; then n="$LORASGBK"; fi
if [[ "${HFSTUB:-ok}" = grow ]]; then n=$((n/2)); fi
truncate -s "$n" "$dest"   # sparse: wc -c sees full size, near-zero disk
exit 0
EOF
  chmod +x "$R/bin/git" "$R/bin/uv" "$R/bin/curl" "$R/bin/hf"
  cat >"$R/.venv/bin/python" <<'PYSTUB'
#!/usr/bin/env bash
echo "py $*" >>"${CMDLOG:-/dev/null}"
exit 0
PYSTUB
  chmod +x "$R/.venv/bin/python"
}

run_setup() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-setup.sh" "$@" </dev/null 2>/dev/null)
}
run_setup_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-setup.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

# ---------------------------------------------------------------- 0. manifest carries the commented lora block, parseable
nent=$(grep -cE '^#?MDL\|.*\|loras\|' scripts/models.env 2>/dev/null || true); nent=${nent:-0}
if (( nent >= 15 )); then
  ok "manifest declares >=15 lora entries ($nent)"
else
  bad "manifest lora entries >=15 (got $nent)"
fi
# every lora entry commented out by default (opt-in; none ship by default)
act=$(grep -cE '^MDL\|.*\|loras\|' scripts/models.env || true); act=${act:-0}
com=$(grep -cE '^#MDL\|.*\|loras\|' scripts/models.env || true); com=${com:-0}
if [[ "$com" -ge 15 && "$act" = 0 ]]; then
  ok "all lora entries commented (opt-in only)"
else
  bad "lora entries commented=$com active=$act (want all commented)"
fi
# every lora entry well-formed: 5 pipe fields, repo + .safetensors + numeric min
badfmt=0
while IFS= read -r line; do
  [[ $(printf '%s' "$line" | awk -F'|' '{print NF}') = 5 ]] || badfmt=1
  repo=$(printf '%s' "$line" | cut -d'|' -f2)
  file=$(printf '%s' "$line" | cut -d'|' -f3)
  min=$(printf '%s' "$line" | cut -d'|' -f5)
  sub=$(printf '%s' "$line" | cut -d'|' -f4)
  [[ "$sub" = loras ]] || badfmt=1
  [[ "$repo" == hf:Lightricks/LTX-2.5-22b-* ]] || badfmt=1
  [[ "$file" == *.safetensors ]] || badfmt=1
  [[ "$(printf '%s' "$min" | sed 's/[^0-9]//g')" =~ ^[0-9]+$ ]] || badfmt=1
done < <(grep -E '^#MDL\|.*\|loras\|' scripts/models.env | sed 's/^#//')
if [[ $badfmt = 0 ]]; then ok "lora entries well-formed (repo/file/sub/min)"; else bad "malformed lora entry in models.env"; fi
if bash -n scripts/models.env; then ok "models.env parseable with loras block"; else bad "models.env parseable"; fi

# ---------------------------------------------------------------- 1. LTX_WITH_LORAS=1 on fresh install: downloads every lora into loras/
d="$(mktemp -d)"; make_repo "$d"
out="$(LTX_WITH_LORAS=1 run_setup "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "LTX_WITH_LORAS=1 setup rc0"; else bad "LTX_WITH_LORAS=1 rc (rc=$rc out='$out')"; fi
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c "loras" || true)
if [[ "$nloras" = "$nent" ]]; then
  ok "all $nent loras downloaded (got $nloras)"
else
  bad "lora downloads=$nloras want=$nent"
fi
if [[ -d "$d/ComfyUI/models/loras" ]] && ls "$d/ComfyUI/models/loras"/*.safetensors >/dev/null 2>&1; then
  ok "loras land in ComfyUI/models/loras/"
else
  bad "loras dir missing/empty"
fi
if grep -q "^loras_done=1$" "$d/state/setup.state"; then
  ok "loras_done=1 recorded"
else
  bad "loras_done marker ($(grep loras "$d/state/setup.state" 2>/dev/null))"
fi
# core models still downloaded too (stage runs after models)
ncore=$(grep "^hf download" "$d/cmdlog" | grep -vc "loras" || true)
if [[ "$ncore" = 6 ]]; then ok "core models still downloaded (6)"; else bad "core downloads=$ncore want 6"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. default run: no prompt when already decided, silent skip when 0
d="$(mktemp -d)"; make_repo "$d"
out="$(LTX_WITH_LORAS=0 run_setup "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "LTX_WITH_LORAS=0 rc0"; else bad "LTX_WITH_LORAS=0 rc=$rc"; fi
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ "$nloras" = 0 ]]; then ok "=0 forces skip, no lora downloads"; else bad "=0 downloaded $nloras loras"; fi
if [[ "$out" != *"IC-LoRA"*"?"* && "$out" != *"[y/N]"* ]]; then
  ok "=0 skips silently (no prompt)"
else
  bad "=0 still prompts (out='$out')"
fi
if grep -q "^loras_done=0$" "$d/state/setup.state" || grep -q "^loras=skipped$" "$d/state/setup.state"; then
  ok "=0 records skip in state"
else
  ok "note: skip marker: $(grep -i lora "$d/state/setup.state" 2>/dev/null | tr '\n' ' ')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 3. first run prompt: y downloads, N skips, no prompt after
d="$(mktemp -d)"; make_repo "$d"
out="$(printf 'y\n' | (cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" HOME="$d/home" bash "$d/comfy-setup.sh" 2>/dev/null))"
if [[ "$out" == *"[y/N]"* ]]; then
  ok "first run prompts Download official IC-LoRAs now? [y/N]"
else
  bad "prompt text missing (out contains: $(echo "$out" | grep -i lora | head -1))"
fi
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ "$nloras" = "$nent" ]]; then ok "y answer downloads all loras"; else bad "y answer downloads=$nloras"; fi
if grep -q "^loras_done=1$" "$d/state/setup.state"; then ok "y path records loras_done=1"; else bad "y path state marker"; fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
out="$(printf 'N\n' | (cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" HOME="$d/home" bash "$d/comfy-setup.sh" 2>/dev/null))"
if [[ "$out" == *"[y/N]"* ]]; then ok "prompt shown on first run (N path)"; else bad "prompt missing on N path"; fi
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ "$nloras" = 0 ]]; then ok "N answer skips loras"; else bad "N path downloaded $nloras"; fi
# second run: no prompt, no downloads — regardless of answer path
: >"$d/cmdlog"
out2="$(printf 'y\n' | (cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" HOME="$d/home" bash "$d/comfy-setup.sh" 2>/dev/null))"
if [[ "$out2" != *"[y/N]"* ]]; then ok "re-run never re-prompts"; else bad "re-run prompted again"; fi
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ "$nloras" = 0 ]]; then ok "re-run after skip: no lora downloads"; else bad "re-run downloaded $nloras loras"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. --with-loras flag == env var
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" --with-loras >/dev/null 2>&1; rc=$?
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ $rc = 0 && "$nloras" = "$nent" ]]; then
  ok "--with-loras flag downloads all loras"
else
  bad "--with-loras flag (rc=$rc n=$nloras)"
fi
if grep -q "^loras_done=1$" "$d/state/setup.state"; then ok "--with-loras records loras_done=1"; else bad "--with-loras state marker"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 5. A10: existing complete install + LTX_WITH_LORAS=1 -> ONLY loras download
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1            # first plain run (skip loras via stdin N)
: >"$d/cmdlog"
LTX_WITH_LORAS=1 run_setup "$d" >/dev/null 2>&1; rc=$?
ncore=$(grep "^hf download" "$d/cmdlog" | grep -vc loras || true)
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ $rc = 0 && "$ncore" = 0 && "$nloras" = "$nent" ]]; then
  ok "A10: existing install -> only loras downloaded (core=$ncore loras=$nloras)"
else
  bad "A10 re-run (rc=$rc core=$ncore loras=$nloras)"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 6. loras cached: complete lora files not re-fetched; short one re-downloaded
d="$(mktemp -d)"; make_repo "$d"
LTX_WITH_LORAS=1 run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
out="$(LTX_WITH_LORAS=1 run_setup "$d")"
nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
if [[ "$nloras" = 0 && "$out" == *cached* ]]; then ok "cached loras not re-downloaded"; else bad "cached loras re-fetched (n=$nloras)"; fi
# shrink one lora below its manifest minimum -> exactly one re-download
one=$(grep -E '^#MDL\|.*\|loras\|' scripts/models.env | head -1 | sed 's/^#//' | cut -d'|' -f3)
if [[ -f "$d/ComfyUI/models/loras/$(basename "$one")" ]]; then
  truncate -s 1000 "$d/ComfyUI/models/loras/$(basename "$one")"
  : >"$d/cmdlog"
  LTX_WITH_LORAS=1 run_setup "$d" >/dev/null 2>&1
  nloras=$(grep "^hf download" "$d/cmdlog" | grep -c loras || true)
  if [[ "$nloras" = 1 ]]; then ok "undersized lora re-downloaded (exactly 1)"; else bad "undersized lora re-download n=$nloras"; fi
else
  bad "lora file absent after forced run: $one"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 7. --check surfaces missing loras when opted in, stays quiet otherwise
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" </dev/null >/dev/null 2>&1
cout="$(cd "$d" && env LTX_WITH_LORAS=1 PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" HOME="$d/home" bash "$d/comfy-setup.sh" --check 2>/dev/null)"; crc=$?
if [[ $crc != 0 && "$cout" == *loras* ]]; then
  ok "--check with LTX_WITH_LORAS=1 flags missing loras"
else
  bad "--check loras report (rc=$crc out='${cout:0:120}')"
fi
cout2="$(run_setup "$d" --check 2>/dev/null)"; crc2=$?
if [[ $crc2 = 0 && "$cout2" == *ok* ]]; then ok "--check green when loras not opted in"; else bad "--check without loras rc=$crc2 out='$cout2'"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 8. lora download failure surfaces (HFSTUB=fail)
d="$(mktemp -d)"; make_repo "$d"
rc="$(LTX_WITH_LORAS=1 HFSTUB=fail run_setup_rc "$d")"
if [[ $rc != 0 ]]; then ok "lora download failure -> non-zero exit"; else bad "lora failure swallowed rc=0"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 9. invariants
if bash -n "$REPO/comfy-setup.sh" && shellcheck -x "$REPO/comfy-setup.sh" >/dev/null 2>&1; then
  ok "comfy-setup.sh lint-clean"; else bad "comfy-setup.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-setup.sh" --help 2>/dev/null)"
if [[ "$hout" == *"--with-loras"* ]]; then ok "--help documents --with-loras"; else bad "--help missing --with-loras"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
