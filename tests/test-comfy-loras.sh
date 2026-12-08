#!/usr/bin/env bash
# Test harness for comfy-loras.sh (optional downloader for all 2.5 workflow LoRAs + 2.3 IC-LoRAs).
# Run: bash tests/test-comfy-loras.sh
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"

make_repo() {
  local R="$1"
  rm -rf "$R"; mkdir -p "$R/scripts" "$R/state" "$R/bin" "$R/.venv/bin" "$R/ComfyUI/models"
  cp "$REPO/scripts/lib.sh" "$R/scripts/lib.sh"
  cp "$REPO/scripts/config.env" "$R/scripts/config.env"
  [[ -f "$REPO/scripts/workflow-loras.env" ]] && cp "$REPO/scripts/workflow-loras.env" "$R/scripts/workflow-loras.env"
  if [[ -f "$REPO/comfy-loras.sh" ]]; then
    cp "$REPO/comfy-loras.sh" "$R/comfy-loras.sh"
    chmod +x "$R/comfy-loras.sh"
  fi
  : >"$R/ComfyUI/main.py"
  : >"$R/cmdlog"
  printf 'HF_TOKEN=hf_testtoken1234567890\n' >"$R/.env"

  cat >"$R/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${CURL_CODE:-200}"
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
file="${pos[1]:-}"
dest="$local_dir/$file"
[[ -n "$file" && -n "$local_dir" ]] || exit 1
mkdir -p "$(dirname "$dest")"
n="${HFNBYTES:-1500000000}"
truncate -s "$n" "$dest"
exit 0
EOF
  chmod +x "$R/bin/curl" "$R/bin/hf"
  ln -s "$R/bin/hf" "$R/.venv/bin/hf"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$R/.venv/bin/python"
  chmod +x "$R/.venv/bin/python"
}

run_loras() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-loras.sh" "$@" </dev/null 2>&1)
}
run_loras_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" HOME="$R/home" \
    bash "$R/comfy-loras.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

# ---------------------------------------------------------------- 0. manifest format & coverage
if [[ -f scripts/workflow-loras.env ]]; then
  nent=$(grep -cE '^MDL\|' scripts/workflow-loras.env 2>/dev/null || true)
  if [[ "$nent" = 10 ]]; then
    ok "workflow-loras.env declares 10 entries ($nent)"
  else
    bad "workflow-loras.env should declare 10 entries (got $nent)"
  fi
  badfmt=0
  while IFS= read -r line; do
    [[ $(printf '%s' "$line" | awk -F'|' '{print NF}') = 5 ]] || badfmt=1
    repo=$(printf '%s' "$line" | cut -d'|' -f2)
    file=$(printf '%s' "$line" | cut -d'|' -f3)
    sub=$(printf '%s' "$line" | cut -d'|' -f4)
    min=$(printf '%s' "$line" | cut -d'|' -f5)
    [[ "$repo" == hf:Lightricks/* && "$file" == *.safetensors ]] || badfmt=1
    [[ "$sub" = loras || "$sub" = embeddings ]] || badfmt=1
    [[ "$min" =~ ^[0-9]+$ ]] || badfmt=1
  done < <(grep -E '^MDL\|' scripts/workflow-loras.env)
  if [[ "$badfmt" = 0 ]]; then
    ok "workflow-loras.env entries well-formed"
  else
    bad "workflow-loras.env format invalid"
  fi
else
  bad "scripts/workflow-loras.env exists"
fi

# ---------------------------------------------------------------- 1. --check on empty models exits 1
d="$(mktemp -d)"; make_repo "$d"
rc="$(run_loras_rc "$d" --check)"
out="$(run_loras "$d" --check || true)"
if [[ "$rc" = 1 && "$out" == *"missing:"* && ! -s "$d/cmdlog" ]]; then
  ok "--check reports missing files and exits 1 without downloading"
else
  bad "--check on empty models (rc=$rc out='$out')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. fresh run downloads all 10 + creates ltx25_general_refine alias
d="$(mktemp -d)"; make_repo "$d"
out="$(run_loras "$d")"; rc=$?
if [[ $rc = 0 ]]; then ok "fresh run exits 0"; else bad "fresh run rc=$rc ($out)"; fi
if [[ -f "$d/ComfyUI/models/loras/ltx-2.3-22b-ic-lora-in-outpainting-0.9.safetensors" \
   && -f "$d/ComfyUI/models/loras/ltx-2.3-22b-ic-lora-motion-track-control-ref0.5.safetensors" \
   && -f "$d/ComfyUI/models/loras/ltx-2.3-22b-ic-lora-union-control-ref0.5.safetensors" \
   && -f "$d/ComfyUI/models/loras/ltx-2.3-22b-ic-lora-deblur-0.9.safetensors" \
   && -f "$d/ComfyUI/models/loras/ltx-2.3-22b-ic-lora-ingredients-0.9.safetensors" \
   && -f "$d/ComfyUI/models/embeddings/ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors" \
   && -L "$d/ComfyUI/models/loras/ltx25_general_refine.safetensors" \
   && -e "$d/ComfyUI/models/loras/ltx25_general_refine.safetensors" ]]; then
  ok "all 2.3/2.5 loras, embeddings, and ltx25_general_refine symlink present"
else
  bad "missing downloaded files or symlink"
fi

# ---------------------------------------------------------------- 3. --check exits 0 after download & re-run is cached
rc="$(run_loras_rc "$d" --check)"
if [[ "$rc" = 0 ]]; then ok "--check exits 0 when complete"; else bad "--check after download rc=$rc"; fi
: >"$d/cmdlog"
out="$(run_loras "$d")"; rc=$?
if [[ $rc = 0 && ! -s "$d/cmdlog" ]]; then
  ok "cached re-run skips hf downloads"
else
  bad "cached re-run invoked hf ($(cat "$d/cmdlog"))"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. copies scene-emb from loras/ to embeddings/ without re-downloading
d="$(mktemp -d)"; make_repo "$d"
mkdir -p "$d/ComfyUI/models/loras"
truncate -s 15000000 "$d/ComfyUI/models/loras/ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors"
out="$(run_loras "$d" --23-only)"; rc=$?
if [[ $rc = 0 && -f "$d/ComfyUI/models/embeddings/ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors" ]] \
   && ! grep -q "sdr-to-hdr-scene-emb" "$d/cmdlog"; then
  ok "copies existing sdr-to-hdr-scene-emb from loras/ to embeddings/ without re-downloading"
else
  bad "scene-emb copy/reuse failed (rc=$rc cmd='$(cat "$d/cmdlog")')"
fi

# ---------------------------------------------------------------- 5. --23-only skips 2.5 downloads
if ! grep -q "LTX-2.5-" "$d/cmdlog" && grep -q "LTX-2.3-" "$d/cmdlog"; then
  ok "--23-only downloads only LTX-2.3 entries"
else
  bad "--23-only filter failed (cmd='$(cat "$d/cmdlog")')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 6. 403 gated repo surfaces helpful acceptance URL
d="$(mktemp -d)"; make_repo "$d"
out="$(HFSTUB=fail CURL_CODE=403 run_loras "$d" || true)"
if [[ "$out" == *"403"* && "$out" == *"https://huggingface.co/"* ]]; then
  ok "403 gated failure prints HuggingFace acceptance URL"
else
  bad "403 gated guidance missing (out='$out')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 7. invariants
if [[ -f "$REPO/comfy-loras.sh" ]] && bash -n "$REPO/comfy-loras.sh" && shellcheck -x "$REPO/comfy-loras.sh" >/dev/null 2>&1; then
  ok "comfy-loras.sh lint-clean"
else
  bad "comfy-loras.sh lint-clean"
fi
if [[ -x "$REPO/comfy-loras.sh" ]]; then ok "comfy-loras.sh executable"; else bad "comfy-loras.sh executable"; fi
hout="$(bash "$REPO/comfy-loras.sh" --help 2>/dev/null || true)"
if [[ "$hout" == *Usage* ]]; then ok "--help intact"; else bad "--help broken"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
