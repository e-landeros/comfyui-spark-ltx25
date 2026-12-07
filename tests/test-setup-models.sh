#!/usr/bin/env bash
# Test harness for Task 6 (comfy-setup.sh — model manifest download/verify).
# Run: bash tests/test-setup-models.sh
# Acceptance from tasks/todo.md Task 6: parse scripts/models.env entries
# hf:<repo>|<file>|<models-subdir>|<min-bytes>; present&&size>=min -> ok (cached);
# else `hf download` with resume; --check verifies only, exit 1 listing missing;
# interrupted run resumes without re-transferring complete files.
# The hf CLI is a stub driven by HFSTUB mode; every test runs in a sandbox repo
# executing the SANDBOX copy of comfy-setup.sh.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

# make_repo <dest>: tracked files + stub bin/{git,uv,curl} + fake hf.
# HFSTUB controls the fake: ok = downloads instantly (writes the file at the
# requested local-dir path, tiny but >= min? no — min-bytes comes from the
# manifest; the stub writes MIN bytes of padding via the file's manifest entry),
# grow = only fills half the size (simulates short file -> verify fails), fail = rc 1.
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
  # uv stub: venv subcommand materializes python stub (as T4/T5 suites)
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
  # fake hf: hf download <repo> <file> --local-dir <dir> [more...]
  # writes <dir>/<file> sized per $HFNBYTES (default 4096); grow mode writes half
  cat >"$R/bin/hf" <<'EOF'
#!/usr/bin/env bash
echo "hf $*" >>"${CMDLOG:?}"
[[ "${HFSTUB:-ok}" = fail ]] && exit 1
local=; file=""
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    --local-dir) local="${args[$((i+1))]}"; i=$((i+1)) ;;
    download) ;;
    *) [[ -z "$file" ]] && repo="${args[$i]}" || { [[ -z "$file" ]] && file="${args[$i]}"; } ;;
  esac
done
# first non-flag arg after 'download' is repo, second is the file path
repos=(); files=()
for ((i=0; i<${#args[@]}; i++)); do
  a="${args[$i]}"
  case "$a" in --*) i=$((i+1)); continue ;; download) continue ;; esac
  repos+=("$a")
done
repo="${repos[0]}"; file="${repos[1]}"
dest="$local/$file"
mkdir -p "$(dirname "$dest")"
n="${HFNBYTES:-30000000000}"
if [[ "${HFSTUB:-ok}" = grow ]]; then n=$((n/2)); fi
truncate -s "$n" "$dest"   # sparse file: wc -c sees full size, near-zero disk
exit 0
EOF
  chmod +x "$R/bin/git" "$R/bin/uv" "$R/bin/curl" "$R/bin/hf"
  # a pre-made venv python so env stage is a no-op... env stage needs .venv bin python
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
    bash "$R/comfy-setup.sh" "$@" 2>/dev/null)
}
run_setup_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-setup.sh" "$@" >/dev/null 2>&1); echo $?
}

# ---------------------------------------------------------------- 0. manifest exists with 6 entries + loras section
if [[ -f scripts/models.env ]]; then ok "scripts/models.env exists"; else bad "scripts/models.env exists"; fi
nent=$(grep -cE '^MDL\|' scripts/models.env 2>/dev/null || echo 0)
if [[ "$nent" = 6 ]]; then ok "manifest has 6 MDL entries"; else bad "manifest has 6 MDL entries (got $nent)"; fi
if grep -qE '^#\|' scripts/models.env || grep -q "IC-LoRA" scripts/models.env; then
  ok "IC-LoRA section present (commented)"
else
  bad "IC-LoRA section present"
fi
if shellcheck -x scripts/models.env >/dev/null 2>&1 || bash -n scripts/models.env; then
  ok "models.env parseable"; else bad "models.env parseable"; fi

# ---------------------------------------------------------------- 1. fresh run downloads all 6 via hf, correct dest tree
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1; rc=$?
if [[ $rc = 0 ]]; then ok "setup rc0 with stubbed downloads"; else bad "setup rc0 (rc=$rc)"; fi
nhf=$(grep -c "^hf download" "$d/cmdlog")
if [[ "$nhf" = 6 ]]; then ok "6 hf download invocations"; else bad "6 hf downloads (got $nhf)"; fi
# files land under ComfyUI/models/<subdir>
if [[ -f "$d/ComfyUI/models/diffusion_models/ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors" \
   && -f "$d/ComfyUI/models/vae/ltx-2.5-video-vae-bf16.safetensors" \
   && -f "$d/ComfyUI/models/latent_upscale_models/ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors" ]]; then
  ok "files placed in ComfyUI/models/<subdir>"
else
  bad "file layout under ComfyUI/models"
fi
# cross-repo same-subdir (Comfy-Org gemma into text_encoders) not clobbered
n=$(find "$d/ComfyUI/models/text_encoders" -type f 2>/dev/null | wc -l | tr -d ' ')
if [[ "$n" = 2 ]]; then ok "both text_encoders present (LTX + Comfy-Org)"; else bad "text_encoders count=2 (got $n)"; fi
# state marker
if grep -q "stage_models=done\|models=done" "$d/state/setup.state"; then
  ok "models completion recorded"
else
  bad "models state marker missing ($(cat "$d/state/setup.state" | tr '\n' ' '))"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. cached: complete files not re-downloaded
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
out="$(run_setup "$d" 2>/dev/null)"
nhf=$(grep -c "^hf download" "$d/cmdlog")
if [[ "$nhf" = 0 && "$out" == *cached* ]]; then
  ok "re-run: 0 downloads, cached verdict printed"
else
  bad "re-run re-downloaded (n=$nhf) or no cached line ('$out')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 3. missing one file -> exactly one download (A3)
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
rm "$d/ComfyUI/models/vae/ltx-2.5-video-vae-bf16.safetensors"
: >"$d/cmdlog"
run_setup "$d" >/dev/null 2>&1
nhf=$(grep -c "^hf download" "$d/cmdlog")
if [[ "$nhf" = 1 ]]; then ok "A3: deleted file -> exactly 1 re-download"; else bad "A3 single re-download (got $nhf)"; fi
if grep "hf download" "$d/cmdlog" | grep -q "vae/ltx-2.5-video-vae-bf16"; then
  ok "A3: the re-download is the deleted file"
else
  bad "A3 wrong file re-downloaded"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. short file (size < min) -> re-fetch
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
# shrink the audio vae below its manifest minimum
truncate -s 1000 "$d/ComfyUI/models/vae/ltx-2.5-audio-vae-bf16.safetensors"
run_setup "$d" >/dev/null 2>&1
nhf=$(grep -c "^hf download" "$d/cmdlog")
if [[ "$nhf" = 1 ]]; then ok "undersized file triggers re-download"; else bad "undersized re-download (got $nhf)"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 5. --check: exit 0 complete / 1 listing missing, no mutation
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
before="$(find "$d/ComfyUI/models" -type f | sort)"
: >"$d/cmdlog"
cout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" --check 2>/dev/null)"
crc=$?
nhf=$(grep -c "^hf download" "$d/cmdlog")
after="$(find "$d/ComfyUI/models" -type f | sort)"
if [[ $crc = 0 && "$cout" == *ok* ]]; then ok "A4: --check green on complete install"; else bad "A4 --check green (rc=$crc out='$cout')"; fi
if [[ $nhf = 0 && "$before" = "$after" ]]; then ok "--check downloads nothing, mutates nothing"; else bad "--check mutated (dl=$nhf)"; fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
rm "$d/ComfyUI/models/vae/ltx-2.5-audio-vae-bf16.safetensors"
cout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" --check 2>/dev/null)"; crc=$?
if [[ $crc = 1 && "$cout" == *ltx-2.5-audio-vae* ]]; then
  ok "--check exit 1 naming the missing file"
else
  bad "--check missing-file report (rc=$crc out='$cout')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 6. resume flag present in hf invocation
d="$(mktemp -d)"; make_repo "$d"
run_setup "$d" >/dev/null 2>&1
# resume is hf's default; assert no --force-download flag (which would defeat it)
if grep "^hf download" "$d/cmdlog" | grep -q "force-download"; then
  bad "hf invoked with --force-download (kills resume)"
else
  ok "hf invoked resume-safe (no force-download)"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 7. hf failure surfaces (stub fail mode)
d="$(mktemp -d)"; make_repo "$d"
rc="$(HFSTUB=fail run_setup_rc "$d")"
if [[ $rc != 0 ]]; then ok "hf download failure -> non-zero exit"; else bad "hf failure swallowed (rc=0)"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 8. invariants
if bash -n "$REPO/comfy-setup.sh" && shellcheck -x "$REPO/comfy-setup.sh" >/dev/null 2>&1; then
  ok "comfy-setup.sh lint-clean"; else bad "comfy-setup.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-setup.sh" --help 2>/dev/null)"
if [[ "$hout" == *Usage* ]]; then ok "--help intact"; else bad "--help broken"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
