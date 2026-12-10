#!/usr/bin/env bash
# comfy-setup.sh — idempotent installer/repairer for ComfyUI + LTX-2.5.
# First run: uv + venv + torch(cu130) + ComfyUI + model downloads (one token prompt).
# Every later run: verify each piece, repair only what is missing.
# Stage env lives here (tasks/todo T4); auth/models/loras stages arrive in T5-T7.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/lib.sh"

CHECK_ONLY=0
UPDATE_COMFYUI=0
WITH_LORAS="${LTX_WITH_LORAS:-}"

COMFYUI_URL="${COMFYUI_URL:-https://github.com/Comfy-Org/ComfyUI}"
TORCH_INDEX="${TORCH_INDEX:-https://download.pytorch.org/whl/cu130}"

usage() {
    cat <<EOF
Usage: comfy-setup.sh [options]

Install or repair the local ComfyUI + LTX-2.5 stack. Safe to re-run any time.

Options:
  --check            verify only; change nothing (exit 1 listing what is missing)
  --update-comfyui   update existing ComfyUI/ (latest v* tag, or pull current branch)
  --with-loras       also fetch the official IC-LoRAs (same as LTX_WITH_LORAS=1)
  --help             show this help and exit

Environment:
  COMFYUI_TAG=<ref>    pin a ComfyUI tag or branch, e.g. v0.48.0 or master (default: newest v* tag)
  LTX_WITH_LORAS=1|0   force-yes / force-skip the IC-LoRA prompt
  HF_TOKEN             taken from .env when present; prompted for otherwise
EOF
}

# --- uv on PATH or installed to ~/.local/bin (astral.sh installer, no sudo)
ensure_uv() {
    if command -v uv >/dev/null 2>&1; then
        log "uv: ok ($(command -v uv))"
        return 0
    fi
    local uvbin="$HOME/.local/bin/uv"
    if [[ -x "$uvbin" ]]; then
        PATH="$HOME/.local/bin:$PATH"
        log "uv: ok ($uvbin)"
        return 0
    fi
    log "installing uv to ~/.local/bin"
    curl -LsSf https://astral.sh/uv/install.sh | env UV_UNMANAGED_INSTALL="$HOME/.local/bin" sh
    PATH="$HOME/.local/bin:$PATH"
    command -v uv >/dev/null 2>&1 || die "uv install did not produce a runnable binary"
}

# --- newest stable ComfyUI tag: plain vX.Y[.Z] tags, version-sorted
latest_comfyui_tag() {
    local tag
    tag="$(git ls-remote --tags --refs "$COMFYUI_URL" 2>/dev/null \
        | awk -F/ '{print $NF}' | grep -E '^v[0-9]+(\.[0-9]+)*$' | sort -V | tail -1 || true)"
    [[ -n "$tag" ]] || die "could not resolve newest ComfyUI tag — check network"
    printf '%s' "$tag"
}

# --- ComfyUI + Manager Python deps into .venv using cu130 as extra index
install_comfyui_reqs() {
    local py="$REPO_ROOT/.venv/bin/python"
    log "installing ComfyUI requirements"
    uv pip install --python "$py" -r "$REPO_ROOT/ComfyUI/requirements.txt" --extra-index-url "$TORCH_INDEX"
    if [[ -f "$REPO_ROOT/ComfyUI/manager_requirements.txt" ]]; then
        log "installing ComfyUI Manager requirements"
        uv pip install --python "$py" -r "$REPO_ROOT/ComfyUI/manager_requirements.txt" --extra-index-url "$TORCH_INDEX"
    fi
}

# --- torch + ComfyUI deps into .venv; cu130 index first, extra-index for reqs
install_torch_and_reqs() {
    local py="$REPO_ROOT/.venv/bin/python"
    log "installing torch+torchvision+torchaudio (cu130) — large download"
    uv pip install --python "$py" torch torchvision torchaudio --index-url "$TORCH_INDEX"
    install_comfyui_reqs
}

# --- verify the venv imports torch/torchvision/torchaudio with CUDA support
verify_torch() {
    local py="$REPO_ROOT/.venv/bin/python" out
    [[ -x "$py" ]] || return 1
    out="$("$py" -c 'import torch, torchvision, torchaudio; assert torch.version.cuda, "CPU-only torch"; print("CUDA_OK=" + str(torch.cuda.is_available()))' 2>/dev/null)" || return 1
    if [[ "$out" == *"CUDA_OK=False"* ]]; then
        warn "CUDA wheel installed, but torch.cuda.is_available() is False (check NVIDIA driver >= 580 or GPU access)"
    fi
}

# --- true iff ComfyUI checkout has a valid git work tree and entrypoints
comfyui_checkout_ok() {
    [[ -f "$REPO_ROOT/ComfyUI/main.py" && -f "$REPO_ROOT/ComfyUI/requirements.txt" ]] \
        && git -C "$REPO_ROOT/ComfyUI" rev-parse --is-inside-work-tree >/dev/null 2>&1
}

# --- active branch name when ComfyUI HEAD is on a branch; empty when detached
comfyui_current_branch() {
    local dir="$REPO_ROOT/ComfyUI" branch=""
    branch="$(git -C "$dir" symbolic-ref --short HEAD 2>/dev/null || true)"
    if [[ -n "$branch" ]]; then
        printf '%s' "$branch"
    fi
}

# --- current checkout ref: branch name, else exact tag, else short commit SHA
comfyui_current_ref() {
    local dir="$REPO_ROOT/ComfyUI" ref=""
    ref="$(comfyui_current_branch)"
    if [[ -n "$ref" ]]; then
        printf '%s' "$ref"
        return 0
    fi
    ref="$(git -C "$dir" describe --tags --exact-match 2>/dev/null || true)"
    if [[ -n "$ref" ]]; then
        printf '%s' "$ref"
        return 0
    fi
    ref="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || true)"
    if [[ "$ref" =~ ^[0-9a-fA-F]{7,}$ ]]; then
        printf '%s' "$ref"
    fi
}

# --- resolve target ComfyUI ref when updating or cloning
resolve_comfyui_target() {
    local mode="$1" recorded="${2:-}" branch=""
    if [[ -n "${COMFYUI_TAG:-}" ]]; then
        printf '%s' "$COMFYUI_TAG"
        return 0
    fi
    if [[ "$mode" = "update" ]]; then
        branch="$(comfyui_current_branch)"
        if [[ -n "$branch" ]]; then
            printf '%s' "$branch"
            return 0
        fi
        latest_comfyui_tag
        return 0
    fi
    if [[ -n "$recorded" ]]; then
        printf '%s' "$recorded"
    else
        latest_comfyui_tag
    fi
}

# --- clone ComfyUI at branch/tag into a staging dir and swap cleanly
clone_comfyui() {
    local ref="$1" tmp="$REPO_ROOT/ComfyUI.tmp.$$" d
    rm -rf "$tmp"
    log "cloning ComfyUI at $ref"
    git clone --no-checkout --filter=blob:none "$COMFYUI_URL" "$tmp"
    git -C "$tmp" checkout --quiet "$ref"
    for d in models user custom_nodes; do
        if [[ -d "$REPO_ROOT/ComfyUI/$d" ]]; then
            rm -rf "${tmp:?}/$d"
            mv "$REPO_ROOT/ComfyUI/$d" "$tmp/$d"
        fi
    done
    rm -rf "$REPO_ROOT/ComfyUI"
    mv "$tmp" "$REPO_ROOT/ComfyUI"
    state_set comfyui_tag "$ref"
}

# --- fetch release tags from origin without pulling unrelated remote branches
fetch_comfyui_tags() {
    local dir="$REPO_ROOT/ComfyUI"
    git -C "$dir" fetch --force origin 'refs/tags/*:refs/tags/*' 2>/dev/null \
        || git -C "$dir" fetch origin --tags 2>/dev/null
}

# --- fetch target branch or tags from origin and switch/ff-pull in place
update_comfyui() {
    local target="$1" dir="$REPO_ROOT/ComfyUI" is_branch=0 recorded=""
    if ! git -C "$dir" diff --quiet || ! git -C "$dir" diff --cached --quiet; then
        die "ComfyUI/ has uncommitted tracked changes — commit, stash, or discard them before updating"
    fi
    log "updating ComfyUI to $target"
    if [[ "$target" =~ ^v[0-9]+(\.[0-9]+)*$ ]]; then
        fetch_comfyui_tags || die "failed to fetch $target from origin — check network"
    elif git -C "$dir" fetch origin "+refs/heads/${target}:refs/remotes/origin/${target}" 2>/dev/null; then
        is_branch=1
    else
        fetch_comfyui_tags || die "failed to fetch $target from origin — check network or ref name"
    fi

    if (( is_branch )); then
        if git -C "$dir" show-ref --verify --quiet "refs/heads/$target"; then
            git -C "$dir" checkout --quiet "$target"
            git -C "$dir" merge --ff-only "origin/$target" \
                || die "ComfyUI branch '$target' could not fast-forward — resolve local divergence manually"
        else
            git -C "$dir" checkout --quiet -b "$target" "origin/$target"
        fi
    else
        git -C "$dir" checkout --quiet "$target" \
            || die "failed to checkout ComfyUI ref '$target'"
    fi

    recorded="$(comfyui_current_ref)"
    state_set comfyui_tag "${recorded:-$target}"
}

# --- stage env: uv + venv + torch(cu130) + ComfyUI checkout (tags or branches).
#     Skips work recorded done in state, ALWAYS re-verifies checkout and venv,
#     and updates/switches ComfyUI in place on --update-comfyui or COMFYUI_TAG drift.
stage_env() {
    local cur recorded_tag current_ref target
    cur="$(state_get stage_env)"
    local stage_done=0 need_install=0 need_update=0
    [[ "$cur" = "done" ]] && stage_done=1
    (( ! stage_done )) && need_install=1

    if ! comfyui_checkout_ok; then
        (( stage_done )) && warn "stage env: ComfyUI checkout missing or incomplete — repairing"
        need_install=1
    else
        current_ref="$(comfyui_current_ref)"
        if [[ -n "${COMFYUI_TAG:-}" && "$COMFYUI_TAG" != "$current_ref" ]]; then
            need_update=1
        elif (( UPDATE_COMFYUI )); then
            need_update=1
        fi
    fi

    if (( need_install || need_update )); then
        ensure_uv
        if [[ ! -x "$REPO_ROOT/.venv/bin/python" ]]; then
            log "creating .venv (python 3.12)"
            uv venv "$REPO_ROOT/.venv" --python 3.12
        fi
        if ! comfyui_checkout_ok; then
            recorded_tag="$(state_get comfyui_tag)"
            if (( UPDATE_COMFYUI )) && [[ -z "${COMFYUI_TAG:-}" && ( -z "$recorded_tag" || "$recorded_tag" =~ ^v[0-9]+(\.[0-9]+)*$ ) ]]; then
                target="$(latest_comfyui_tag)"
            else
                target="$(resolve_comfyui_target clone "$recorded_tag")"
            fi
            clone_comfyui "$target"
            install_torch_and_reqs
        else
            if (( need_update )); then
                target="$(resolve_comfyui_target update)"
                update_comfyui "$target"
            fi
            if (( need_install )) || ! verify_torch >/dev/null 2>&1; then
                install_torch_and_reqs
            else
                install_comfyui_reqs
            fi
            need_install=1
        fi
    fi

    # Recover or sync tag/branch metadata when checkout exists
    if comfyui_checkout_ok; then
        current_ref="$(comfyui_current_ref)"
        recorded_tag="$(state_get comfyui_tag)"
        if [[ -n "$current_ref" && "$current_ref" != "$recorded_tag" ]]; then
            state_set comfyui_tag "$current_ref"
        fi
    fi

    if verify_torch; then
        if [[ "${ENABLE_MANAGER:-0}" = "1" && "${ALLOW_FLAGGED_NODEPACKS:-0}" = "1" ]] && [[ -d "$REPO_ROOT/ComfyUI" ]]; then
            ensure_manager_config
        fi
        state_set stage_env "done"
        if (( ! need_install )); then
            log "stage env: ok (cached)"
        else
            log "stage env: ok"
        fi
        return 0
    fi

    if (( stage_done )); then
        warn "stage env: recorded done but venv is broken — repairing"
        ensure_uv
        install_torch_and_reqs
        verify_torch || die "venv repair failed: torch still not importable (.venv may need deleting)"
        state_set stage_env "done"
        log "stage env: ok (repaired)"
        return 0
    fi

    die "stage env: install failed — torch not importable in .venv"
}

# --- silent curl; prints only the HTTP code (or empty on transport failure)
http_code() {  # http_code <url> [extra curl args...]
    local url="$1"; shift
    curl -s --connect-timeout 10 --max-time 30 -o /dev/null -w '%{http_code}' "$@" "$url"
}

# --- HF token verification: whoami-v2 (token valid?) + ranged HEAD on the gated
#     LTX-2.5 repo (token must READ the files stage models will download).
#     rc 0 = verified; 2 = bad token (401/403 on whoami or 401 on repo);
#     rc 4 = valid token but gated repo terms not accepted (403 on repo);
#     rc 3 = network/server trouble.
verify_hf_token() {
    local token="$1" code
    code="$(http_code https://huggingface.co/api/whoami-v2 -H "Authorization: Bearer $token")" || return 3
    case "$code" in
        200) ;;
        401 | 403) return 2 ;;
        *) return 3 ;;
    esac
    code="$(http_code \
        "https://huggingface.co/Lightricks/LTX-2.5/resolve/main/vae/ltx-2.5-video-vae-bf16.safetensors" \
        -H "Authorization: Bearer $token" -H "Range: bytes=0-99" --head)" || return 3
    case "$code" in
        200 | 206 | 302) return 0 ;;  # 302 = CDN redirect w/o -L; 206 = ranged ok: both prove read access
        401) return 2 ;;
        403) return 4 ;;
        *) return 3 ;;
    esac
}

# --- masked token prompt; persists .env mode 600; prints the token on stdout.
#     UI text goes to stderr so $(prompt_hf_token) captures ONLY the token.
#     Note: .env is sourced as shell, so values must be shell-safe.
prompt_hf_token() {
    local token=""
    printf 'Create a read token at https://huggingface.co/settings/tokens (input is hidden — paste token and press Enter).\n' >&2
    read -r -s -p "HF token: " token || true
    printf '\n' >&2
    token="${token%$'\r'}"
    [[ -n "$token" ]] || die "empty token -- nothing to verify (set HF_TOKEN or run interactively)"
    (umask 177; printf 'HF_TOKEN=%s\n' "$token" >"$REPO_ROOT/.env")
    chmod 600 "$REPO_ROOT/.env"
    printf '%s\n' "$token"
}

# --- load-or-prompt, verify; ONE re-prompt when a stored token gets 401;
#     distinct errors for bad-credentials vs gated-license vs network. Exports HF_TOKEN.
stage_auth() {
    local token="" source="stored"
    if [[ -n "${HF_TOKEN:-}" ]]; then
        token="$HF_TOKEN"; source="environment"
    elif [[ -f "$REPO_ROOT/.env" ]]; then
        read_env_file "$REPO_ROOT/.env"
        token="${HF_TOKEN:-}"
    fi
    if [[ -z "$token" ]]; then
        token="$(prompt_hf_token)"
        source="prompt"
    fi
    log "stage auth: verifying token ($source)"

    local vrc=0
    verify_hf_token "$token" || vrc=$?
    if [[ $vrc = 2 && "$source" != prompt ]]; then
        warn "stored token rejected (401) -- prompt once more"
        token="$(prompt_hf_token)"
        source="prompt"
        vrc=0
        verify_hf_token "$token" || vrc=$?
    fi

    if [[ $vrc = 0 ]]; then
        export HF_TOKEN="$token"
        state_set stage_auth "done"
        log "stage auth: ok"
    elif [[ $vrc = 2 ]]; then
        die "token rejected by huggingface.co (401). Create a working token at https://huggingface.co/settings/tokens, then re-run."
    elif [[ $vrc = 4 ]]; then
        die "token is valid, but Lightricks/LTX-2.5 denied access (403). Visit https://huggingface.co/Lightricks/LTX-2.5, accept the gated repo terms, and re-run (token saved in .env)."
    else
        die "cannot reach huggingface.co -- check network/DNS and re-run (token NOT modified; verification only)"
    fi
}

# names each manifest entry whose file is absent/undersized (for --check output)
models_missing_names() {
    local tag rfile rest repo file sub min dest sz
    while IFS='|' read -r tag rfile rest; do
        [[ "$tag" = MDL && "$rfile" == hf:* ]] || continue
        file="$(printf '%s' "$rest" | cut -d'|' -f1)"
        sub="$(printf '%s' "$rest" | cut -d'|' -f2)"
        min="$(printf '%s' "$rest" | cut -d'|' -f3)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ ! -f "$dest" ]]; then
            log "missing: models/$file"
            continue
        fi
        sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz < min )) && log "undersized: models/$file (${sz}B < ${min}B)"
    done <"$LIB_DIR/models.env"
}

# --- manifest models: present AND >= min-bytes, else hf download (resume is
#     hf's default; never --force-download). --check verifies without mutating.
models_need_download() {
    local repo file sub min dest n=0
    while IFS='|' read -r tag rfile rest; do
        [[ "$tag" = MDL && "$rfile" == hf:* ]] || continue
        repo="${rfile#hf:}"
        file="$(printf '%s' "$rest" | cut -d'|' -f1)"
        sub="$(printf '%s' "$rest" | cut -d'|' -f2)"
        min="$(printf '%s' "$rest" | cut -d'|' -f3)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            local sz; sz=$(wc -c <"$dest" | tr -d ' ')
            (( sz >= min )) || { n=$((n+1)); continue; }
        else
            n=$((n+1))
        fi
    done <"$LIB_DIR/models.env"
    return $(( n > 0 ? 0 : 1 ))  # 0 = something needs downloading
}

download_models() {
    local repo file sub min dest line
    while IFS='|' read -r line; do
        [[ "$line" != MDL* ]] && continue
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"
        repo="${repo#hf:}"
        file="$(printf '%s' "$line" | cut -d'|' -f3)"
        sub="$(printf '%s' "$line" | cut -d'|' -f4)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            local sz; sz=$(wc -c <"$dest" | tr -d ' ')
            if (( sz >= min )); then
                log "model $sub/$(basename "$file"): ok (cached)"
                continue
            fi
            log "model $sub/$(basename "$file"): undersized ($sz < $min) — re-downloading"
        else
            log "model $sub/$(basename "$file"): missing — downloading"
        fi
        mkdir -p "$REPO_ROOT/ComfyUI/models"
        hf download "$repo" "$file" --local-dir "$REPO_ROOT/ComfyUI/models"
        sz=0
        [[ -f "$dest" ]] && sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz >= min )) || die "download did not produce $dest (${sz}B; expected >= ${min}B)"
    done <"$LIB_DIR/models.env"
}

# --- stage models: ensure hf CLI, then download-or-skip per manifest entry
stage_models() {
    local py="$REPO_ROOT/.venv/bin/python"
    if [[ ! -x "$REPO_ROOT/.venv/bin/hf" ]]; then
        log "installing huggingface_hub CLI into .venv"
        uv pip install --python "$py" "huggingface_hub"
    fi
    PATH="$REPO_ROOT/.venv/bin:$PATH"
    download_models
    state_set stage_models "done"
    log "stage models: ok"
}

# --- loras manifest: the COMMENTED (#MDL|...|loras|...) block of models.env,
#     opt-in only. Same cached/undersized/missing rules as the core stage.
loras_missing_names() {
    local line file min dest sz
    while IFS= read -r line; do
        line="${line#\#}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ ! -f "$dest" ]]; then
            log "missing: models/$file"
            continue
        fi
        sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz < min )) && log "undersized: models/$file (${sz}B < ${min}B)"
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
}

loras_need_download() {  # rc 0 = at least one lora absent/undersized
    local line file min dest sz n=0
    while IFS= read -r line; do
        line="${line#\#}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            (( sz >= min )) || n=$((n+1))
        else
            n=$((n+1))
        fi
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
    return $(( n > 0 ? 0 : 1 ))
}

download_loras() {
    local line repo file min dest sz
    while IFS= read -r line; do
        line="${line#\#}"
        repo="$(printf '%s' "$line" | cut -d'|' -f2)"
        repo="${repo#hf:}"
        file="loras/$(printf '%s' "$line" | cut -d'|' -f3)"
        min="$(printf '%s' "$line" | cut -d'|' -f5)"
        dest="$REPO_ROOT/ComfyUI/models/$file"
        if [[ -f "$dest" ]]; then
            sz=$(wc -c <"$dest" | tr -d ' ')
            if (( sz >= min )); then
                log "lora $file: ok (cached)"
                continue
            fi
            log "lora $file: undersized ($sz < $min) — re-downloading"
        else
            log "lora $file: missing — downloading"
        fi
        mkdir -p "$REPO_ROOT/ComfyUI/models/loras"
        hf download "$repo" "$(basename "$file")" --local-dir "$REPO_ROOT/ComfyUI/models/loras"
        sz=0
        [[ -f "$dest" ]] && sz=$(wc -c <"$dest" | tr -d ' ')
        (( sz >= min )) || die "download did not produce $dest (${sz}B; expected >= ${min}B)"
    done < <(grep -E '^#MDL\|.*\|loras\|' "$LIB_DIR/models.env")
}

# --- opt-in decision. Precedence: LTX_WITH_LORAS env / --with-loras flag
#     (re-decides every run: 1 = yes, 0 = silent skip) over the recorded state;
#     undecided first runs get one [y/N] prompt.
wants_loras() {  # rc 0 = download loras this run
    case "$WITH_LORAS" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    local cur
    cur="$(state_get loras_done)"
    case "$cur" in
        1) return 0 ;;
        0) return 1 ;;
    esac
    printf 'Download official IC-LoRAs now? [y/N] '
    local ans=""
    read -r ans || true
    printf '%s\n' "${ans:-N}" >&2   # echo the (defaulted) answer for the transcript
    [[ "$ans" == [yY]* ]]
}

stage_loras() {
    if wants_loras; then
        if loras_need_download; then
            download_loras
        else
            log "stage loras: ok (cached)"
        fi
        state_set loras_done 1
        log "stage loras: ok"
    else
        state_set loras_done 0
        log "stage loras: skipped (opt in later: LTX_WITH_LORAS=1 ./comfy-setup.sh)"
    fi
}

# --- check-only mode: report missing pieces, exit 1 if anything is absent
check_env() {
    local missing=0 check_loras=0
    if ! command -v uv >/dev/null 2>&1 && [[ ! -x "$HOME/.local/bin/uv" ]]; then
        log "missing: uv"; missing=1
    fi
    [[ -x "$REPO_ROOT/.venv/bin/python" ]] || { log "missing: .venv (python 3.12)"; missing=1; }
    if [[ ! -x "$REPO_ROOT/.venv/bin/hf" ]] && ! command -v hf >/dev/null 2>&1; then
        log "missing: huggingface_hub CLI (.venv/bin/hf)"; missing=1
    fi
    if ! comfyui_checkout_ok; then
        log "missing: ComfyUI checkout"
        missing=1
    elif [[ -n "${COMFYUI_TAG:-}" ]]; then
        local current_ref
        current_ref="$(comfyui_current_ref)"
        if [[ -n "$current_ref" && "$COMFYUI_TAG" != "$current_ref" ]]; then
            log "mismatch: ComfyUI is at $current_ref (expected $COMFYUI_TAG)"
            missing=1
        fi
    fi
    verify_torch || { log "missing/broken: torch/CUDA wheel import in .venv"; missing=1; }
    if models_need_download; then
        models_missing_names
        missing=1
    fi
    if [[ "$WITH_LORAS" = 1 ]] || [[ -z "$WITH_LORAS" && "$(state_get loras_done)" = 1 ]]; then
        check_loras=1
    fi
    if (( check_loras )) && loras_need_download; then
        loras_missing_names
        missing=1
    fi
    if (( missing )); then
        log "check: env incomplete (see missing items above)"
        return 1
    fi
    log "check: env ok"
}

# --- preflight_setup: require git/curl and verify free disk before downloading
preflight_setup() {
    command -v git >/dev/null 2>&1 || die "git is required — install git (e.g. sudo apt install git) and re-run"
    command -v curl >/dev/null 2>&1 || die "curl is required — install curl (e.g. sudo apt install curl) and re-run"

    local need_dl=0 min_gib=60 free_gib
    if models_need_download; then
        need_dl=1
    fi
    if [[ "$WITH_LORAS" = 1 ]] && loras_need_download; then
        need_dl=1
        min_gib=75
    fi
    if (( need_dl )); then
        free_gib="$(disk_free_gib)"
        if (( free_gib < min_gib )); then
            die "not enough free disk space: ${free_gib} GiB available, need at least ${min_gib} GiB before downloading"
        fi
    fi
}

main() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check) CHECK_ONLY=1 ;;
            --update-comfyui) UPDATE_COMFYUI=1 ;;
            --with-loras) WITH_LORAS=1 ;;
            --help) usage; return 0 ;;
            *) err "unknown option: $1"; usage >&2; return 2 ;;
        esac
        shift
    done

    load_config
    # env beats flag; empty = decided by state, else the first-run prompt
    WITH_LORAS="${LTX_WITH_LORAS:-$WITH_LORAS}"
    if (( CHECK_ONLY )); then
        check_env
        return $?
    fi

    preflight_setup
    stage_env
    stage_auth
    stage_models
    stage_loras
    log "setup: complete — start with ./comfy-start.sh (web UI on :${PORT})"
}

main "$@"
