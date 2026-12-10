#!/usr/bin/env bash
# Test harness for Task 4 (comfy-setup.sh — environment stage: uv, venv, torch cu130, ComfyUI tag).
# Run: bash tests/test-setup-env.sh
# Acceptance criteria from tasks/todo.md Task 4, as executable checks. Network-touching
# commands (git/uv) are stubbed via PATH; every test runs in a throwaway sandbox repo and
# executes the SANDBOX's own copy of comfy-setup.sh so REPO_ROOT/state land in the sandbox.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

# make_repo <dest>: tracked files only (state/ is runtime data), plus stub bin/git + bin/uv
# that log their argv to $R/cmdlog, and a stub .venv/bin/python recording its invocation.
make_repo() {
  local R="$1"
  rm -rf "$R"; mkdir -p "$R"
  (cd "$REPO" && git ls-files -z) | (cd "$R" && while IFS= read -r -d '' f; do
    mkdir -p "$(dirname "$f")"; cp "$REPO/$f" "$f"; done)
  chmod +x "$R/comfy-setup.sh"
  mkdir -p "$R/state" "$R/bin" "$R/.venv/bin"
  : >"$R/cmdlog"
  cat >"$R/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CMDLOG:?}"
if [[ "${GIT_FAIL_LS:-0}" = 1 && " $* " == *" ls-remote "* ]]; then
  exit 128
fi
case " $* " in
  *" ls-remote "*)
    printf 'ref\trefs/tags/v0.9.1\nref\trefs/tags/v0.10.1\nref\trefs/tags/v0.46.4\nref\trefs/tags/v0.47.0\n'
    exit 0 ;;
  *" clone "*)
    dest="${*: -1}"; mkdir -p "$dest/.git"; printf stub >"$dest/STUB"; exit 0 ;;
  *" checkout "*)
    # Support git -C <dir> checkout ...
    if [[ "$1" = "-C" ]]; then
      dir="$2"
      : >"$dir/main.py"; : >"$dir/requirements.txt"; : >"$dir/manager_requirements.txt"
      printf '%s\n' "${*: -1}" >"$dir/.tag"
    fi
    exit 0 ;;
  *" rev-parse "*)
    if [[ "$1" = "-C" && -d "$2/.git" ]]; then
      echo true; exit 0
    fi
    exit 128 ;;
  *" describe "*)
    if [[ "$1" = "-C" && -f "$2/.tag" ]]; then
      cat "$2/.tag"; exit 0
    fi
    exit 128 ;;
esac
exit 0
EOF
  cat >"$R/bin/uv" <<'EOF'
#!/usr/bin/env bash
echo "uv $*" >>"${CMDLOG:?}"
# emulate `uv venv <dir>`: materialize the stub venv python in the requested dir
if [[ " $* " == *" venv "* ]]; then
  vdir="${2:-}"
  mkdir -p "$vdir/bin"
  cat >"$vdir/bin/python" <<'PYEOF'
#!/usr/bin/env bash
echo "py $*" >>"${CMDLOG:-/dev/null}"
if [[ "${TORCH_OK:-1}" != 1 ]]; then echo cuda-fail >&2; exit 1; fi
exit 0
PYEOF
  chmod +x "$vdir/bin/python"
fi
exit 0
EOF
  # auth stage (T5) runs after env: seed a token + curl stub so it verifies ok
  printf 'HF_TOKEN=hf_setuptok1234567890\n' >"$R/.env"
  cat >"$R/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${CMDLOG:?}"
[[ " $* " == *whoami* ]] && printf 200 || printf 206
exit 0
EOF
  # models stage (T6) bootstraps hf from .venv/bin/hf; pre-seed a stub so the
  # env-stage assertions about pip installs stay scoped to T4 behavior
  cat >"$R/.venv/bin/hf" <<'EOF'
#!/usr/bin/env bash
echo "hf $*" >>"${CMDLOG:-/dev/null}"
f=""; dir=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  a="${args[$i]}"
  case "$a" in
    --local-dir) dir="${args[$((i+1))]}"; i=$((i+1)); continue ;;
    download) continue ;;
    --*) i=$((i+1)); continue ;;
  esac
  [[ -z "$f" ]] && f="$a"
done
repo="$f"; file=""
# second positional is the file
for ((i=0; i<${#args[@]}; i++)); do :; done
pos=()
for a in "$@"; do
  case "$a" in download|--*) continue ;; esac
  pos+=("$a")
done
file="${pos[1]}"
dest="$dir/$file"; mkdir -p "$(dirname "$dest")"; truncate -s 30000000000 "$dest" 2>/dev/null
exit 0
EOF
  chmod +x "$R/.venv/bin/hf"
  chmod +x "$R/bin/git" "$R/bin/uv" "$R/bin/curl"
}

# seed_venv <repo>: pre-existing .venv (as after a prior real run) for cached/repair tests
seed_venv() {
  local R="$1"
  [[ -x "$R/.venv/bin/python" ]] && return 0
  PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" "$R/bin/uv" venv "$R/.venv" --python 3.12 >/dev/null
}

# make_real_git_repo <dest>: sandbox using REAL system git against a local bare
# upstream repo (file://$R/upstream.git) while stubbing uv/curl/hf.
make_real_git_repo() {
  local R="$1" real_git
  real_git="$(command -v git)"
  make_repo "$R"
  cat >"$R/bin/git" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" https://"* || " \$* " == *" http://"* ]]; then
  echo "test-guard: unexpected network git call: \$*" >&2
  exit 128
fi
exec "$real_git" "\$@"
EOF
  chmod +x "$R/bin/git"
  git init --bare -b master "$R/upstream.git" >/dev/null 2>&1
  git -C "$R/upstream.git" config uploadpack.allowFilter true
  git clone "file://$R/upstream.git" "$R/work" >/dev/null 2>&1
  git -C "$R/work" config user.email test@example.com
  git -C "$R/work" config user.name test
  mkdir -p "$R/work/custom_nodes" "$R/work/comfy_extras"
  printf 'print("comfy")\n' >"$R/work/main.py"
  printf 'torch\n' >"$R/work/requirements.txt"
  printf 'comfyui_manager==4.5\n' >"$R/work/manager_requirements.txt"
  printf '# default node\n' >"$R/work/custom_nodes/websocket_image_save.py"
  git -C "$R/work" add . && git -C "$R/work" commit -m "v0.47.3" >/dev/null 2>&1
  git -C "$R/work" tag v0.47.3
  git -C "$R/work" push origin master --tags >/dev/null 2>&1
}

run_real_setup() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" COMFYUI_URL="file://$R/upstream.git" \
    bash "$R/comfy-setup.sh" "$@" </dev/null 2>&1)
}
run_real_setup_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" COMFYUI_URL="file://$R/upstream.git" \
    bash "$R/comfy-setup.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

# run_setup <repo> [args...] — runs the SANDBOX copy of comfy-setup.sh inside the sandbox
run_setup() {
  local R="$1"; shift
  (cd "$R" && PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" bash "$R/comfy-setup.sh" "$@" </dev/null 2>/dev/null)
}
run_setup_rc() {
  local R="$1"; shift
  (cd "$R" && PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" bash "$R/comfy-setup.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

# ---------------------------------------------------------------- happy path
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null; rc=$?
if [[ $rc = 0 ]]; then ok "setup exits 0 on fresh sandbox"; else bad "setup exits 0 on fresh sandbox (rc=$rc)"; fi

# uv venv with python 3.12, into the sandbox .venv
if tr -s ' ' <"$d/cmdlog" | grep -q "uv venv .*/\.venv --python 3.12"; then
  ok "uv venv --python 3.12 invoked"
else
  bad "uv venv --python 3.12 invoked ($(grep 'uv venv' "$d/cmdlog"))"
fi

# torch/torchvision/torchaudio from the cu130 index; ComfyUI requirements use --extra-index-url cu130
if tr -s ' ' <"$d/cmdlog" | grep -q "uv pip install .*torch torchvision torchaudio.*--index-url https://download.pytorch.org/whl/cu130"; then
  ok "torch+torchvision+torchaudio cu130 install present"
else
  bad "torch+torchvision+torchaudio cu130 install present ($(grep 'uv pip install' "$d/cmdlog" | head -1))"
fi
if tr -s ' ' <"$d/cmdlog" | grep -q "uv pip install .*requirements.txt.*--extra-index-url https://download.pytorch.org/whl/cu130"; then
  ok "requirements.txt passes --extra-index-url cu130"
else
  bad "requirements.txt passes --extra-index-url cu130 ($(grep 'requirements.txt' "$d/cmdlog" | head -1))"
fi
if tr -s ' ' <"$d/cmdlog" | grep -q "uv pip install .*manager_requirements.txt.*--extra-index-url https://download.pytorch.org/whl/cu130"; then
  ok "manager_requirements.txt passes --extra-index-url cu130"
else
  bad "manager_requirements.txt passes --extra-index-url cu130 ($(grep 'manager_requirements.txt' "$d/cmdlog" | head -1))"
fi
tord=$(grep -n "torch" "$d/cmdlog" | head -1 | cut -d: -f1)
rord=$(grep -n "requirements" "$d/cmdlog" | head -1 | cut -d: -f1)
if [[ -n "$tord" && -n "$rord" && "$tord" -lt "$rord" ]]; then
  ok "torch install precedes requirements.txt"
else
  bad "torch install precedes requirements.txt (t=$tord r=$rord)"
fi

# ComfyUI cloned (not pip-installed) at the resolved newest tag; tag recorded in state
if grep -q "clone .*ComfyUI" "$d/cmdlog"; then ok "ComfyUI git clone invoked"; else bad "ComfyUI git clone invoked"; fi
if grep -q "comfyui_tag=v0.47.0" "$d/state/setup.state" 2>/dev/null; then
  ok "state records comfyui_tag=v0.47.0"
else
  bad "state records comfyui_tag (got: $(grep comfyui_tag "$d/state/setup.state" 2>/dev/null))"
fi
# v0.47.0 must beat v0.10.1 under version sort
if tr -s ' ' <"$d/cmdlog" | grep -qE "checkout (--quiet )?v0.47.0|--branch v0.47.0"; then
  ok "newest tag wins (v0.47.0 over v0.10.1)"
else
  bad "newest tag wins ($(grep -e clone -e checkout "$d/cmdlog" | tr '\n' ' '))"
fi

# venv python import verification ran and checked torchaudio + cuda wheel
if grep -q "py -c" "$d/cmdlog" && grep "py -c" "$d/cmdlog" | grep -q "torchaudio" && grep "py -c" "$d/cmdlog" | grep -q "version.cuda"; then
  ok "torch verify checks torchaudio and torch.version.cuda"
else
  bad "torch verify checks torchaudio and torch.version.cuda ($(grep 'py -c' "$d/cmdlog" | head -1))"
fi
rm -rf "$d"

# ---------------------------------------------------------------- cached re-run (A2)
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
out2="$(run_setup "$d" 2>/dev/null)"
if [[ "$out2" == *"env: ok (cached)"* ]]; then
  ok "re-run prints stage env: ok (cached)"
else
  bad "re-run prints ok (cached) (out='$out2')"
fi
nv=$(grep -c "uv pip install" "$d/cmdlog" || true)
if [[ "$nv" = 0 ]]; then ok "cached run skips pip installs"; else bad "cached run skips pip installs (n=$nv)"; fi
nc=$(grep -c " clone " "$d/cmdlog" || true)
if [[ "$nc" = 0 ]]; then ok "cached run skips clone"; else bad "cached run skips clone (n=$nc)"; fi
if grep -q "py -c" "$d/cmdlog"; then ok "cached run still verifies torch"; else bad "cached run still verifies torch"; fi
rm -rf "$d"

# ---------------------------------------------------------------- COMFYUI_TAG pin override
d="$(mktemp -d)"; make_repo "$d"
(cd "$d" && PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" COMFYUI_TAG=v0.46.4 bash "$d/comfy-setup.sh" </dev/null >/dev/null 2>&1)
if tr -s ' ' <"$d/cmdlog" | grep -qE "checkout (--quiet )?v0.46.4|--branch v0.46.4"; then
  ok "COMFYUI_TAG=v0.46.4 override pins checkout"
else
  bad "COMFYUI_TAG override pins checkout ($(grep -e clone -e checkout "$d/cmdlog" | tr '\n' ' '))"
fi
if grep -q "comfyui_tag=v0.46.4" "$d/state/setup.state"; then ok "override tag recorded in state"; else bad "override tag recorded in state"; fi
rm -rf "$d"

# ---------------------------------------------------------------- broken venv -> repair, not cached-ok
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
out3="$(cd "$d" && PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" TORCH_OK=0 bash "$d/comfy-setup.sh" </dev/null 2>/dev/null)"
if [[ "$out3" != *"ok (cached)"* ]]; then
  ok "broken torch import not reported cached"
else
  bad "broken torch import not reported cached (out='$out3')"
fi
nr=$(grep -c "uv pip install" "$d/cmdlog" || true)
if [[ "$nr" -ge 1 ]]; then ok "broken venv triggers repair install"; else bad "broken venv triggers repair install (n=$nr)"; fi
rm -rf "$d"

# ---------------------------------------------------------------- --check never mutates
d="$(mktemp -d)"; make_repo "$d"
before="$(find "$d/state" -type f | sort)"
cout="$(run_setup "$d" --check)"; crc=$?
if [[ $crc = 1 ]]; then ok "--check on empty state exits 1"; else bad "--check on empty state exits 1 (rc=$crc)"; fi
after="$(find "$d/state" -type f | sort)"
if [[ "$before" = "$after" ]]; then ok "--check writes no state"; else bad "--check writes no state"; fi
if [[ "$cout" == *missing* ]]; then ok "--check reports what is missing"; else bad "--check reports missing (out='$cout')"; fi
# --check on a complete install: green, exit 0
d2="$(mktemp -d)"; make_repo "$d2"
run_setup "$d2" >/dev/null 2>&1
crc2="$(run_setup_rc "$d2" --check)"
if [[ $crc2 = 0 ]]; then ok "--check green on complete install"; else bad "--check green on complete install (rc=$crc2)"; fi
rm -rf "$d" "$d2"

# ---------------------------------------------------------------- partial/deleted ComfyUI + --check edge cases
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
# Simulate partial/broken ComfyUI dir while stage_env=done
rm -rf "$d/ComfyUI"; mkdir -p "$d/ComfyUI"
: >"$d/cmdlog"
run_setup "$d" >/dev/null 2>&1
if [[ -f "$d/ComfyUI/main.py" ]] && grep -q "clone .*ComfyUI" "$d/cmdlog"; then
  ok "partial ComfyUI dir repaired even when stage_env=done"
else
  bad "partial ComfyUI dir NOT repaired when stage_env=done"
fi
rm -rf "$d"

# --check fails when ComfyUI exists without main.py, finds ~/.local/bin/uv, and checks opted-in loras
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
rm -f "$d/ComfyUI/main.py"
crc_nomain="$(run_setup_rc "$d" --check)"
if [[ "$crc_nomain" != 0 ]]; then ok "--check fails when ComfyUI/main.py missing"; else bad "--check passed without ComfyUI/main.py"; fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
mkdir -p "$d/fakehome/.local/bin"
mv "$d/bin/uv" "$d/fakehome/.local/bin/uv"
crc_localuv="$(cd "$d" && HOME="$d/fakehome" PATH="$d/bin:/usr/bin:/bin" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" --check </dev/null >/dev/null 2>&1; echo $?)"
if [[ "$crc_localuv" = 0 ]]; then ok "--check finds ~/.local/bin/uv even when not on PATH"; else bad "--check failed for ~/.local/bin/uv (rc=$crc_localuv)"; fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" --with-loras >/dev/null 2>&1
rm -f "$d/ComfyUI/models/loras/"*.safetensors
crc_loras="$(run_setup_rc "$d" --check)"
if [[ "$crc_loras" != 0 ]]; then ok "--check checks loras when loras_done=1 in state"; else bad "--check ignored missing loras when loras_done=1"; fi
rm -rf "$d"

# network failure in latest_comfyui_tag surfaces friendly error
d="$(mktemp -d)"; make_repo "$d"
errout="$(cd "$d" && GIT_FAIL_LS=1 PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
if [[ $rc != 0 && "$errout" == *"could not resolve newest ComfyUI tag"* ]]; then
  ok "ls-remote failure surfaces friendly die message"
else
  bad "ls-remote failure message missing (rc=$rc out='$errout')"
fi
rm -rf "$d"

# missing git/curl preflight dies with clear message
d="$(mktemp -d)"; make_repo "$d"
rm -f "$d/bin/curl"
mkdir -p "$d/nocurl"
for b in /usr/bin/*; do
  bn="$(basename "$b")"
  [[ "$bn" = curl ]] && continue
  ln -s "$b" "$d/nocurl/$bn"
done
errout="$(cd "$d" && PATH="$d/bin:$d/nocurl:/bin" bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
if [[ $rc != 0 && "$errout" == *"curl is required"* ]]; then
  ok "missing curl caught in preflight"
else
  bad "missing curl preflight (rc=$rc out='$errout')"
fi
rm -rf "$d"

# low disk space before downloads -> aborts cleanly before hf download; cached re-run still allowed
d="$(mktemp -d)"; make_repo "$d"
cat >"$d/bin/df" <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/nvme0n1 100000000 80000000 20971520 80%% /\n'
EOF
chmod +x "$d/bin/df"
errout="$(cd "$d" && PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
nhf="$(grep -c "^hf download" "$d/cmdlog" || true)"
if [[ $rc != 0 && "$nhf" = 0 && "$errout" == *"free disk"* ]]; then
  ok "low disk space aborts before starting 45GB downloads"
else
  bad "low disk preflight failed (rc=$rc hf=$nhf out='$errout')"
fi
rm -rf "$d"

# cached install with low remaining disk still passes setup (no false failure on re-run)
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
cat >"$d/bin/df" <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/nvme0n1 100000000 80000000 20971520 80%% /\n'
EOF
chmod +x "$d/bin/df"
rc_cached="$(run_setup_rc "$d")"
if [[ "$rc_cached" = 0 ]]; then
  ok "low remaining disk does not block already-downloaded cached re-run"
else
  bad "cached re-run blocked by disk check (rc=$rc_cached)"
fi
rm -rf "$d"

# torch.cuda.is_available() == False emits warn without failing setup
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
cat >"$d/.venv/bin/python" <<'EOF'
#!/usr/bin/env bash
echo "py $*" >>"${CMDLOG:-/dev/null}"
echo "CUDA_OK=False"
exit 0
EOF
chmod +x "$d/.venv/bin/python"
out_cuda="$(cd "$d" && PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
if [[ $rc = 0 && "$out_cuda" == *"torch.cuda.is_available() is False"* ]]; then
  ok "verify_torch warns when torch.cuda.is_available() is False"
else
  bad "verify_torch live CUDA warning missing (rc=$rc out='$out_cuda')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- branch/master support & --update-comfyui (real git against local bare upstream)
# 1. fresh install with COMFYUI_TAG=master, state recovery on master, --check on master
d="$(mktemp -d)"; make_real_git_repo "$d"
printf 'class Ideogram46MagicPrompt: pass\n' >"$d/work/comfy_extras/nodes_ideogram4.py"
git -C "$d/work" add . && git -C "$d/work" commit -m "ideogram on master" >/dev/null 2>&1
git -C "$d/work" push origin master >/dev/null 2>&1

out_m="$(COMFYUI_TAG=master run_real_setup "$d")"; rc=$?
sym="$(git -C "$d/ComfyUI" symbolic-ref --short HEAD 2>/dev/null || true)"
if [[ $rc = 0 && "$sym" = "master" && -f "$d/ComfyUI/comfy_extras/nodes_ideogram4.py" ]] \
   && grep -q "^comfyui_tag=master$" "$d/state/setup.state" 2>/dev/null; then
  ok "COMFYUI_TAG=master fresh install checks out master and records state"
else
  bad "COMFYUI_TAG=master fresh install (rc=$rc sym='$sym' state='$(cat "$d/state/setup.state" 2>/dev/null | tr '\n' ' ')' out='$out_m')"
fi

# Delete setup.state while ComfyUI is on master -> re-run recovers comfyui_tag=master
rm -f "$d/state/setup.state"
run_real_setup "$d" >/dev/null; rc_rec=$?
if [[ $rc_rec = 0 ]] && grep -q "^comfyui_tag=master$" "$d/state/setup.state" 2>/dev/null; then
  ok "re-run with missing setup.state recovers comfyui_tag=master on branch"
else
  bad "state recovery on master failed (rc=$rc_rec state='$(cat "$d/state/setup.state" 2>/dev/null | tr '\n' ' ')')"
fi

# --check passes on master and fails when explicit COMFYUI_TAG mismatches
crc_m="$(run_real_setup_rc "$d" --check)"
crc_m_eq="$(COMFYUI_TAG=master run_real_setup_rc "$d" --check)"
crc_m_diff="$(COMFYUI_TAG=v0.47.3 run_real_setup_rc "$d" --check)"
if [[ "$crc_m" = 0 && "$crc_m_eq" = 0 && "$crc_m_diff" != 0 ]]; then
  ok "--check passes on master and catches explicit COMFYUI_TAG mismatch"
else
  bad "--check on master failed (plain=$crc_m eq=$crc_m_eq diff=$crc_m_diff)"
fi
rm -rf "$d"

# 2. broken ComfyUI repair via clone_comfyui preserves models/, user/, and custom_nodes/
d="$(mktemp -d)"; make_real_git_repo "$d"
run_real_setup "$d" >/dev/null
mkdir -p "$d/ComfyUI/models/loras" "$d/ComfyUI/user/default/workflows" "$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo"
printf 'keep-lora' >"$d/ComfyUI/models/loras/keep.safetensors"
printf '{"wf":1}' >"$d/ComfyUI/user/default/workflows/wf.json"
printf '# custom' >"$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo/node.py"
rm -f "$d/ComfyUI/main.py"
run_real_setup "$d" >/dev/null; rc_rep=$?
if [[ $rc_rep = 0 && -f "$d/ComfyUI/main.py" ]] \
   && [[ "$(cat "$d/ComfyUI/models/loras/keep.safetensors" 2>/dev/null)" = "keep-lora" ]] \
   && [[ "$(cat "$d/ComfyUI/user/default/workflows/wf.json" 2>/dev/null)" = '{"wf":1}' ]] \
   && [[ "$(cat "$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo/node.py" 2>/dev/null)" = "# custom" ]]; then
  ok "broken ComfyUI repair preserves models/, user/, and custom_nodes/"
else
  bad "broken ComfyUI repair lost user/custom_nodes/models (rc=$rc_rep)"
fi
rm -rf "$d"

# 3. --update-comfyui on tagged checkout updates to newest v* tag in place, preserves dirs, keeps cu130 torch
d="$(mktemp -d)"; make_real_git_repo "$d"
run_real_setup "$d" >/dev/null
mkdir -p "$d/ComfyUI/models/diffusion_models" "$d/ComfyUI/user/default/workflows" "$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo"
printf 'model-bytes' >"$d/ComfyUI/models/diffusion_models/m.safetensors"
printf '{"ok":true}' >"$d/ComfyUI/user/default/workflows/mine.json"
printf '# node' >"$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo/node.py"

printf 'class Ideogram46MagicPrompt: pass\n' >"$d/work/comfy_extras/nodes_ideogram4.py"
printf 'torch\ncomfy-aimdo==0.6.2\n' >"$d/work/requirements.txt"
printf 'comfyui_manager==4.6\n' >"$d/work/manager_requirements.txt"
git -C "$d/work" add . && git -C "$d/work" commit -m "v0.48.0" >/dev/null 2>&1
git -C "$d/work" tag v0.48.0
git -C "$d/work" push origin master --tags >/dev/null 2>&1

: >"$d/cmdlog"
out_up="$(run_real_setup "$d" --update-comfyui)"; rc_up=$?
desc_up="$(git -C "$d/ComfyUI" describe --tags --exact-match 2>/dev/null || true)"
ntorch="$(grep -c "uv pip install .*torch torchvision torchaudio" "$d/cmdlog" || true)"
nreq="$(grep -c "uv pip install .*requirements.txt --extra-index-url https://download.pytorch.org/whl/cu130" "$d/cmdlog" || true)"
nmreq="$(grep -c "uv pip install .*manager_requirements.txt --extra-index-url https://download.pytorch.org/whl/cu130" "$d/cmdlog" || true)"
if [[ $rc_up = 0 && "$desc_up" = "v0.48.0" && -f "$d/ComfyUI/comfy_extras/nodes_ideogram4.py" ]] \
   && grep -q "^comfyui_tag=v0.48.0$" "$d/state/setup.state" 2>/dev/null \
   && [[ "$(cat "$d/ComfyUI/models/diffusion_models/m.safetensors" 2>/dev/null)" = "model-bytes" ]] \
   && [[ "$(cat "$d/ComfyUI/user/default/workflows/mine.json" 2>/dev/null)" = '{"ok":true}' ]] \
   && [[ "$(cat "$d/ComfyUI/custom_nodes/ComfyUI-LTXVideo/node.py" 2>/dev/null)" = "# node" ]] \
   && [[ "$ntorch" = 0 && "$nreq" -ge 1 && "$nmreq" -ge 1 ]]; then
  ok "--update-comfyui bumps v0.47.3 -> v0.48.0 in place, preserves dirs, reinstalls reqs w/ cu130 extra-index"
else
  bad "--update-comfyui tag bump (rc=$rc_up desc='$desc_up' ntorch=$ntorch nreq=$nreq nmreq=$nmreq out='$out_up')"
fi
rm -rf "$d"

# 4. --update-comfyui on master fast-forward pulls new commits and reinstalls requirements
d="$(mktemp -d)"; make_real_git_repo "$d"
COMFYUI_TAG=master run_real_setup "$d" >/dev/null
mkdir -p "$d/ComfyUI/user" "$d/ComfyUI/custom_nodes"
printf 'keep-user' >"$d/ComfyUI/user/u.txt"
printf 'keep-cn' >"$d/ComfyUI/custom_nodes/cn.py"

printf 'print("new")\n' >"$d/work/new_node.py"
git -C "$d/work" add . && git -C "$d/work" commit -m "master update" >/dev/null 2>&1
git -C "$d/work" push origin master >/dev/null 2>&1

: >"$d/cmdlog"
out_ff="$(run_real_setup "$d" --update-comfyui)"; rc_ff=$?
sym_ff="$(git -C "$d/ComfyUI" symbolic-ref --short HEAD 2>/dev/null || true)"
if [[ $rc_ff = 0 && "$sym_ff" = "master" && -f "$d/ComfyUI/new_node.py" ]] \
   && grep -q "^comfyui_tag=master$" "$d/state/setup.state" 2>/dev/null \
   && [[ "$(cat "$d/ComfyUI/user/u.txt" 2>/dev/null)" = "keep-user" ]] \
   && [[ "$(cat "$d/ComfyUI/custom_nodes/cn.py" 2>/dev/null)" = "keep-cn" ]] \
   && grep -q "requirements.txt --extra-index-url https://download.pytorch.org/whl/cu130" "$d/cmdlog"; then
  ok "--update-comfyui on master fast-forward pulls and preserves user/custom_nodes"
else
  bad "--update-comfyui master ff (rc=$rc_ff sym='$sym_ff' out='$out_ff')"
fi
rm -rf "$d"

# 5. explicit COMFYUI_TAG switches tag -> master and master -> tag in place
d="$(mktemp -d)"; make_real_git_repo "$d"
run_real_setup "$d" >/dev/null
mkdir -p "$d/ComfyUI/user" "$d/ComfyUI/custom_nodes"
printf 'u1' >"$d/ComfyUI/user/u1.txt"
printf 'c1' >"$d/ComfyUI/custom_nodes/c1.py"
printf 'class Ideogram46MagicPrompt: pass\n' >"$d/work/comfy_extras/nodes_ideogram4.py"
git -C "$d/work" add . && git -C "$d/work" commit -m "v0.48.0" >/dev/null 2>&1
git -C "$d/work" tag v0.48.0
printf 'print("tip")\n' >"$d/work/master_only.py"
git -C "$d/work" add . && git -C "$d/work" commit -m "ahead of v0.48.0" >/dev/null 2>&1
git -C "$d/work" push origin master --tags >/dev/null 2>&1

rc_sw1="$(COMFYUI_TAG=master run_real_setup_rc "$d")"
sym_sw1="$(git -C "$d/ComfyUI" symbolic-ref --short HEAD 2>/dev/null || true)"
rc_sw2="$(COMFYUI_TAG=v0.48.0 run_real_setup_rc "$d")"
desc_sw2="$(git -C "$d/ComfyUI" describe --tags --exact-match 2>/dev/null || true)"
if [[ "$rc_sw1" = 0 && "$sym_sw1" = "master" ]] && grep -q "^comfyui_tag=v0.48.0$" "$d/state/setup.state" \
   && [[ "$rc_sw2" = 0 && "$desc_sw2" = "v0.48.0" && ! -f "$d/ComfyUI/master_only.py" ]] \
   && [[ "$(cat "$d/ComfyUI/user/u1.txt" 2>/dev/null)" = "u1" ]] \
   && [[ "$(cat "$d/ComfyUI/custom_nodes/c1.py" 2>/dev/null)" = "c1" ]]; then
  ok "COMFYUI_TAG switches tag -> master -> tag in place without losing user/custom_nodes"
else
  bad "COMFYUI_TAG ref switching (rc1=$rc_sw1 sym1='$sym_sw1' rc2=$rc_sw2 desc2='$desc_sw2')"
fi
rm -rf "$d"

# 6. dirty tracked file or diverged master fails cleanly without git reset --hard
d="$(mktemp -d)"; make_real_git_repo "$d"
COMFYUI_TAG=master run_real_setup "$d" >/dev/null
printf '# local edit\n' >>"$d/ComfyUI/main.py"
printf 'print("upstream")\n' >"$d/work/up.py"
git -C "$d/work" add . && git -C "$d/work" commit -m "upstream" >/dev/null 2>&1
git -C "$d/work" push origin master >/dev/null 2>&1
out_dirty="$(run_real_setup "$d" --update-comfyui)"; rc_dirty=$?
if [[ $rc_dirty != 0 ]] && grep -q "# local edit" "$d/ComfyUI/main.py"; then
  ok "dirty tracked file aborts update cleanly without overwriting local edits"
else
  bad "dirty tracked file handling (rc=$rc_dirty out='$out_dirty')"
fi
git -C "$d/ComfyUI" checkout -- main.py
git -C "$d/ComfyUI" config user.email test@example.com
git -C "$d/ComfyUI" config user.name test
printf '# local commit\n' >"$d/ComfyUI/local.py"
git -C "$d/ComfyUI" add local.py && git -C "$d/ComfyUI" commit -m "local diverge" >/dev/null 2>&1
out_div="$(run_real_setup "$d" --update-comfyui)"; rc_div=$?
if [[ $rc_div != 0 && -f "$d/ComfyUI/local.py" ]]; then
  ok "diverged branch refuses non-fast-forward pull without losing local commit"
else
  bad "diverged branch handling (rc=$rc_div out='$out_div')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- repo invariants
if bash -n "$REPO/comfy-setup.sh" && shellcheck -x "$REPO/comfy-setup.sh" >/dev/null 2>&1; then
  ok "comfy-setup.sh lint-clean"; else bad "comfy-setup.sh lint-clean"; fi
if [[ -x "$REPO/comfy-setup.sh" ]]; then ok "comfy-setup.sh executable"; else bad "comfy-setup.sh executable"; fi
hout="$(bash "$REPO/comfy-setup.sh" --help 2>/dev/null)"; hrc=$?
if [[ $hrc = 0 && "$hout" == *Usage* && "$hout" == *"--update-comfyui"* && "$hout" == *"COMFYUI_TAG"* ]]; then
  ok "--help intact and documents --update-comfyui"; else bad "--help missing --update-comfyui"; fi

# lib.sh state helpers round-trip in isolation (sandbox STATE_DIR)
sd="$(mktemp -d)"
out4="$(cd "$REPO" && STATE_DIR="$sd" bash -c 'source scripts/lib.sh; state_set k1 v1; state_set k2 v2; state_set k1 v1b; echo "$(state_get k1)/$(state_get k2)"' 2>/dev/null)"
if [[ "$out4" = v1b/v2 ]]; then ok "state_set/get round-trip + overwrite"; else bad "state helpers ($out4)"; fi
rm -rf "$sd"

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
