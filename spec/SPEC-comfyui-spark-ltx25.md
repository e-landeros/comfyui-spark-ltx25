# Spec: comfyui-spark-ltx25 — V1

One-command ComfyUI + LTX-2.5 lifecycle for a single NVIDIA DGX Spark. Public repo; the README
doubles as the model/adapter/workflow reference for single-Spark owners.

## Objective

A DGX Spark owner shares the machine between several workloads. This repo gives them:

1. `comfy-setup.sh` — first run: install uv, create the Python env, install ComfyUI + pinned
   torch (cu130), download the 6 official LTX-2.5 model files (~45 GB). Every later run: verify
   each piece and repair only what is missing. The HF token is prompted for interactively on
   first run (gated repo `Lightricks/LTX-2.5`), or taken from `.env`.
2. `comfy-start.sh` — pre-flight check of available unified memory and disk; **warn only** when
   other workloads are hogging RAM (name the top consumers, never kill them); then launch
   ComfyUI on `0.0.0.0:8188` detached, with logs under `state/`.
3. `comfy-stop.sh` — graceful stop of the ComfyUI server, then verify GPU/CUDA memory was
   released back to the system, and say so.

User stories

- As the owner, after `git clone` + `./comfy-setup.sh` (one token prompt) + `./comfy-start.sh`,
  I open `http://<spark-ip>:8188`, load the built-in *LTX-2.5 Text to Video* template, and
  generate a clip with audio — no other installs, no docs archaeology.
- As the owner, when I start ComfyUI while a training run is live, the script prints which
  processes hold how much RAM and tells me to shut them down if generation would squeeze; it
  changes nothing.
- As the owner, after `./comfy-stop.sh`, `free -g` shows the memory back and a re-run of another
  workload's launcher succeeds.
- As a blog reader, the README alone tells me what gets installed, how big it is, what the
  memory picture on a 128 GB Spark is, and how to add the official IC-LoRAs later.

## Tech Stack

- Bash (POSY-ish, `set -euo pipefail`), tested against Ubuntu on DGX Spark (GB10, 128 GB unified)
- [uv](https://docs.astral.sh/uv/) for Python env management (installed to `~/.local/bin` if absent)
- Python 3.12 venv via uv, inside the repo (`./.venv`, git-ignored)
- PyTorch cu130 wheels (`--index-url https://download.pytorch.org/whl/cu130`) — Spark pattern from
  NVIDIA's dgx-spark-playbooks
- ComfyUI, defaulting to newest stable `vX.Y[.Z]` tag (overridable via `COMFYUI_TAG=<tag|branch>` in `scripts/config.env` or env; updated in place via `--update-comfyui`)
- `huggingface_hub` CLI (`hf`) for authenticated downloads with resume
- ComfyUI's bundled `comfyui-workflow-templates` provides the LTX-2.5 templates — no custom nodes

Model manifest (authoritative, mirrors ComfyUI's official LTX-2.5 templates):

| # | Repo | File | → `ComfyUI/models/` | Size |
|---|---|---|---|---|
| 1 | `Lightricks/LTX-2.5` | `diffusion_models/ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors` | `diffusion_models/` | 21.5 GB |
| 2 | `Lightricks/LTX-2.5` | `text_encoders/gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors` | `text_encoders/` | 15.4 GB |
| 3 | `Comfy-Org/gemma-4` | `text_encoders/gemma4_e2b_it_int8_convrot.safetensors` | `text_encoders/` | 5.2 GB |
| 4 | `Lightricks/LTX-2.5` | `vae/ltx-2.5-video-vae-bf16.safetensors` | `vae/` | 1.5 GB |
| 5 | `Lightricks/LTX-2.5` | `vae/ltx-2.5-audio-vae-bf16.safetensors` | `vae/` | 0.4 GB |
| 6 | `Lightricks/LTX-2.5` | `latent_upscale_models/ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors` | `latent_upscale_models/` | 1.0 GB |

Opt-in IC-LoRAs (`--with-loras` / `LTX_WITH_LORAS=1`; also offered as a yes/no prompt on first
run): the official `Lightricks/LTX-2.5-22b-IC-LoRA-*` / `LTX-2.5-22b-LoRA-*` single-file repos,
each → `ComfyUI/models/loras/`. The full list lives in `scripts/models.env` with one line per
adapter, commented-out by default except the two the templates use patterns for (none do — start
empty, README documents all 15 with sizes).

## Commands

```bash
# setup (idempotent; safe on every run)
./comfy-setup.sh                    # full install/verify; prompts for HF token on first run
./comfy-setup.sh --update-comfyui   # update ComfyUI in place (latest v* tag or ff-pull current branch)
COMFYUI_TAG=master ./comfy-setup.sh # switch to or install a branch/tag ref in place
LTX_WITH_LORAS=1 ./comfy-setup.sh
./comfy-setup.sh --check            # verify only, change nothing (CI/cron friendly)

# lifecycle
./comfy-start.sh                 # preflight + launch detached on :8188
./comfy-start.sh --foreground    # attach to the log, Ctrl-C stops (debug)
./comfy-stop.sh                  # graceful stop + memory-released verification
./comfy-stop.sh --wait 60        # custom drain timeout

# dev/QA
shellcheck comfy-*.sh scripts/*.sh
bash -n comfy-*.sh               # syntax gate, runs everywhere
```

The scripts are self-locating (`cd "$(dirname "$0")"`); they may be run from anywhere. All
paths (venv, ComfyUI, models, state) derive from the repo root.

## Project Structure

```
comfyui-spark-ltx25/
├── comfy-start.sh            # preflight + launch
├── comfy-stop.sh             # graceful stop + memory verification
├── comfy-setup.sh            # idempotent installer/repairer
├── scripts/
│   ├── lib.sh                # shared: colors, logging, sudo-prefixed helpers, lockfile
│   ├── config.env            # ports, versions, ComfyUI tag, thresholds (committed)
│   └── models.env            # the model manifest; IC-LoRA section commented (committed)
├── spec/SPEC-comfyui-spark-ltx25.md
├── docs/intent/comfyui-spark-ltx25.md
├── .env.example              # HF_TOKEN=... (committed); .env git-ignored
├── .gitignore                # .env, .venv/, ComfyUI/, state/, models cache
├── README.md                 # the blog-linked doc: what/why/sizes/memory/how-to
└── state/                    # git-ignored: comfy.pid, comfy.log, setup.state
```

`ComfyUI/` is cloned into the repo root and git-ignored — the repo is the anchor, the checkout is
disposable, `state/setup.state` records completed stages so re-runs skip them.

## Code Style

```bash
#!/usr/bin/env bash
set -euo pipefail
# --- one-line role comment per block, no narration ---
source "$(dirname "$0")/scripts/lib.sh"
require_linux            # fails with a clear message on non-Spark hosts

log "checking unified memory"
avail_gib=$(mem_available_gib)
if (( avail_gib < MEM_WARN_GIB )); then
    warn "only ${avail_gib}GiB available (need ~${MEM_WARN_GIB}GiB for LTX-2.5). Top consumers:"
    top_mem_procs 5 | sed 's/^/  /'
    warn "shut down unneeded workloads, then re-run. Nothing was changed."
fi
```

- functions prefixed per script (`setup_`, `start_`, `stop_`) or shared in `lib.sh`
- `log/warn/err` from `lib.sh`; no bare `echo` for user-facing output
- every long-running step is resumable and logged to `state/*.log`, never only to the tty
- env overrides beat `config.env` defaults; `config.env` comments document each knob

## Testing Strategy

Bash scripts: no unit framework — verification is (a) `shellcheck` clean as a commit gate,
(b) `bash -n` syntax gate, (c) a `--check`/`--dry-run` mode on the destructive paths asserted in
review, (d) the manual acceptance matrix below on the Spark, recorded as checkmarks in the PR.

| # | Scenario | Expected |
|---|---|---|
| A1 | fresh Spark: `comfy-setup.sh`, paste token at prompt | installs everything; `.env` written 600; ends with start instructions |
| A2 | re-run `comfy-setup.sh` | all stages report `ok`, nothing re-downloaded, exits 0 < 1 min |
| A3 | delete one model file, re-run setup | only that file re-downloads (resume) |
| A4 | `comfy-setup.sh --check` on a complete install | exits 0, prints per-item ok |
| A5 | `comfy-start.sh` with a big `python -c` RAM hog running | prints the hog in the warn table, still starts |
| A6 | `comfy-start.sh` twice | second says already running + URL, exits 0 |
| A7 | generate via LTX-2.5 t2v template | video + audio out |
| A8 | `comfy-stop.sh` then `free -g` | available memory within ~5 GiB of pre-start value; says `memory released` |
| A9 | `comfy-stop.sh` when nothing runs | says not running, exits 0 |
| A10 | `LTX_WITH_LORAS=1 ./comfy-setup.sh` on existing install | downloads only the loras |

## Boundaries

- **Always:** warn-only on foreign processes; `set -euo pipefail`; token to `.env` mode 600;
  resume-capable downloads; idempotent every script; `state/` and `.env` git-ignored.
- **Ask first:** changing the model manifest; changing port/paths defaults; adding custom nodes
  or non-official repos; bumping the pinned ComfyUI tag.
- **Never:** kill or stop any process it did not start; commit `.env` or tokens; run pip/uv
  outside the repo venv; proceed past a failed download with a partial file silently.

## Success Criteria

1. A2/A4 pass: setup is provably idempotent (`--check` green, re-run no-op).
2. A5: memory warning names the real top consumers with GiB figures, changes nothing, start
   continues.
3. A7: generation works from the built-in template with zero manual node/model setup.
4. A8: after stop, free memory returns to within ~5 GiB of the pre-start baseline, verified by
   the script itself and by `free -g`.
5. README states the 6-file manifest with sizes, the IC-LoRA table, the ~45/60/80 GB disk
   pictures, and the 128 GB unified-memory story; a reader can run it cold.
6. `shellcheck` + `bash -n` clean on all committed `.sh`.
7. Repo is public at `e-landeros/comfyui-spark-ltx25` with no secrets in history.

## Out of Scope (Deferred)

- DGX monarch / multi-Spark — different topology, different scripts.
- Auto-stopping other workloads (owner said warn-only, deliberately).
- Non-LTX models (SDXL/Flux/Wan), model-manager UIs, ComfyUI custom-node packs.
- systemd unit / boot persistence — plain scripts V1; trivial to add later.
- Mirror/proxy for HF downloads (HF_ENDPOINT) — note in README troubleshooting instead.
- Windows/macOS dev-machine linting of runtime paths — CI runs shellcheck only.

## Open Questions

1. ComfyUI pin: latest stable tag at implementation time (record exact tag in `config.env`) —
   confirm or name a tag you trust?
2. `comfy-start.sh` memory threshold: warn below **70 GiB available** (fits int8 generation with
   headroom on 128 GB) — right number, or tighter/looser?
3. Do you want the first-run IC-LoRA prompt at all, or strictly flag/env driven (silence =
   skip)?
