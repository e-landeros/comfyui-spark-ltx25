# comfyui-spark-ltx25

One-command ComfyUI + LTX-2.5 lifecycle for a single NVIDIA DGX Spark. Three bash scripts —
install everything, start the server with a memory pre-flight that never touches your other
workloads, stop it and prove the memory came back.

Built for the DGX Spark's 128 GB unified memory, where ComfyUI shares the machine with
training runs and anything else you have going: starting is cheap and warn-only, stopping is
verified.

**Scope, on purpose: one DGX Spark, LTX-2.5 workflows, nothing else.** Not multi-node, not
DGX workstation/monarch topologies, not other models (SDXL/Flux/Wan) or ComfyUI custom-node
packs. Every default — the cu130 wheels, the 70 GiB memory threshold, the 45 GB model
manifest, the single pidfile — assumes one GB10 box and one model family. If you want the
broader tool, ComfyUI's own manager handles it; these scripts handle exactly the case the
name advertises.

## Before you start

1. Create a [Hugging Face account](https://huggingface.co/join) if you don't have one.
2. Open [`Lightricks/LTX-2.5`](https://huggingface.co/Lightricks/LTX-2.5) and click **Agree / Access repository** to accept the model terms (a token alone will be rejected with `403` until terms are accepted).
3. Create a **Read** token at [huggingface.co/settings/tokens](https://huggingface.co/settings/tokens) and copy it.

## Quickstart

```bash
git clone https://github.com/e-landeros/comfyui-spark-ltx25.git
cd comfyui-spark-ltx25
./comfy-setup.sh                  # paste HF token when prompted (input is hidden), then ~45 GB download
./comfy-start.sh                  # prints http://<hostname>:8188 (give it ~15-20s to finish loading)
```

Then in ComfyUI's web UI: **Workflows → Browse Templates → Video**, load **LTX-2.5 Text to
Video**, and generate. Every model the template needs is already on disk — no node packs, no
manual model placement. Generated videos are saved under `ComfyUI/output/`.

When you're done:

```bash
./comfy-stop.sh                   # graceful stop, then verifies memory returned
```

## What each script does

### `comfy-setup.sh` — idempotent installer/repairer

First run: installs [uv](https://docs.astral.sh/uv/), creates a Python 3.12 venv, installs
PyTorch cu130 + ComfyUI, prompts once for a HuggingFace token (the `Lightricks/LTX-2.5` repo is
gated), downloads the 6 model files below. Every later run verifies each piece and repairs only
what's missing — a completed 21 GB download is never re-transferred.

```bash
./comfy-setup.sh                    # install / repair (keeps existing ComfyUI ref)
./comfy-setup.sh --update-comfyui   # update ComfyUI in place (latest v* tag, or ff-pull current branch)
COMFYUI_TAG=v0.48.0 ./comfy-setup.sh # pin or switch to a specific release tag (or COMFYUI_TAG=master)
LTX_WITH_LORAS=1 ./comfy-setup.sh   # also fetch the IC-LoRAs
./comfy-setup.sh --check            # verify only, change nothing, exit 1 if anything's absent
```

Interrupted downloads resume: the `hf` CLI picks up where a killed transfer left off, and
setup re-runs are safe at any time. Updating or switching `ComfyUI/` via `--update-comfyui`
or `COMFYUI_TAG=<ref>` runs in place (preserving `ComfyUI/models/`, `ComfyUI/user/`, and
`ComfyUI/custom_nodes/`) and re-installs `requirements.txt` against the `cu130` extra index;
if ComfyUI is running, restart it afterwards with `./comfy-stop.sh && ./comfy-start.sh`.

### `comfy-start.sh` — warn-only pre-flight + detached launch

Before launching, it checks disk and **available** memory (what `free -h` calls `available`,
i.e. after page cache). If another workload is holding RAM, it prints the top consumers by
name with their footprints and tells you — and changes nothing. Your training run is never
touched. The server then starts detached: logs in `state/<host>/comfy.log`, pid in `state/<host>/comfy.pid`.

```bash
./comfy-start.sh                  # pre-flight + detached launch on :8188
./comfy-start.sh --foreground     # attached, Ctrl-C stops (use inside Slurm srun/sbatch)
```

If the recorded pid turns out to be stale (crash, reboot), it's cleaned up with a notice and a
fresh server starts. Running start twice is a no-op the second time.

### `comfy-stop.sh` — graceful stop, verified

SIGTERM, bounded wait (`STOP_WAIT_S`, default 60 s), SIGKILL fallback — then it watches
available memory until it returns to within 5 GiB of the pre-start baseline and says so:

```
[comfy] memory released (available 96.4 GiB)
```

If memory hasn't settled when the wait expires, it prints `still settling` plus the same
top-consumers table so you can see what's holding on. It only ever signals the pid it recorded.

```bash
./comfy-stop.sh                   # graceful stop + memory verdict
./comfy-stop.sh --wait 120        # longer drain window
```

## The model manifest

Six files, all from the official repos, mirrored exactly from ComfyUI's built-in LTX-2.5
templates. Total ≈ 45 GB.

| # | Repo | File | → `ComfyUI/models/` | Size |
|---|---|---|---|---|
| 1 | `Lightricks/LTX-2.5` | `diffusion_models/ltx-2.5-22b-distilled-transformer-comfy-int8-convrot.safetensors` | `diffusion_models/` | 21.5 GB |
| 2 | `Lightricks/LTX-2.5` | `text_encoders/gemma4-12b-with-proj-ltx-2.5-comfy-int8-convrot.safetensors` | `text_encoders/` | 15.4 GB |
| 3 | `Comfy-Org/gemma-4` | `text_encoders/gemma4_e2b_it_int8_convrot.safetensors` | `text_encoders/` | 5.2 GB |
| 4 | `Lightricks/LTX-2.5` | `vae/ltx-2.5-video-vae-bf16.safetensors` | `vae/` | 1.5 GB |
| 5 | `Lightricks/LTX-2.5` | `vae/ltx-2.5-audio-vae-bf16.safetensors` | `vae/` | 0.4 GB |
| 6 | `Lightricks/LTX-2.5` | `latent_upscale_models/ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors` | `latent_upscale_models/` | 1.0 GB |

The distilled 22B transformer ships as int8 (`convrot` quantization) — that's what makes the
generation path fit comfortably in unified memory alongside other work. The manifest lives in
[`scripts/models.env`](scripts/models.env); edit there, not in the scripts.

## IC-LoRAs (opt-in)

The 16 official LTX-2.5 22B adapters from Lightricks' Creative Lab set. None ship by default;
opt in with `LTX_WITH_LORAS=1 ./comfy-setup.sh`, `./comfy-setup.sh --with-loras`, or by
answering `y` at the first-run prompt. All land in `ComfyUI/models/loras/` (~13.4 GB for the
full set).

| Adapter repo (`Lightricks/…`) | File | Size | What it's for |
|---|---|---|---|
| `LTX-2.5-22b-IC-LoRA-Day-To-Night` | `ltx-2.5-22b-ic-lora-day-to-night-0.9.safetensors` | 320 MB | relighting / day↔night restyle |
| `LTX-2.5-22b-IC-LoRA-Clean-Plate` | `ltx-2.5-22b-ic-lora-clean-plate-1.0.safetensors` | 320 MB | object removal / clean plate for compositing |
| `LTX-2.5-22b-IC-LoRA-Water-Simulation` | `ltx-2.5-22b-ic-lora-water-simulation-0.9.safetensors` | 880 MB | fluid sim onto footage |
| `LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler` | `ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors` | 320 MB | pixel-space 2× upscaler (pairs with #6 above) |
| `LTX-2.5-22b-IC-LoRA-Deblur` | `ltx-2.5-22b-ic-lora-deblur-0.9.safetensors` | 880 MB | footage sharpening |
| `LTX-2.5-22b-IC-LoRA-Decompression` | `ltx-2.5-22b-ic-lora-decompression-0.9.safetensors` | 880 MB | compression-artifact repair |
| `LTX-2.5-22b-IC-LoRA-Colorization` | `ltx-2.5-22b-ic-lora-colorization-0.9.safetensors` | 880 MB | b/w → color |
| `LTX-2.5-22b-LoRA-Cinemagraph` | `ltx-2.5-22b-lora-cinemagraph-0.9.safetensors` | 195 MB | living photo (single image → subtle motion) |
| `LTX-2.5-22b-LoRA-Slow-Motion-Control` | `ltx-2.5-22b-lora-slow-motion-control-1.0.safetensors` | 638 MB | retimed slow-mo |
| `LTX-2.5-22b-IC-LoRA-Ingredients` | `ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors` | 1.28 GB | multi-reference character/object consistency |
| `LTX-2.5-22b-IC-LoRA-SDR-To-HDR` | `ltx-2.5-22b-ic-lora-sdr-to-hdr-1.0.safetensors` | 1.28 GB | SDR → HDR grade (main adapter) |
| `LTX-2.5-22b-IC-LoRA-SDR-To-HDR` | `ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors` | 12 MB | HDR scene-embedding sidecar |
| `LTX-2.5-22b-IC-LoRA-Layout-To-Render` | `ltx-2.5-22b-ic-lora-layout-to-render-1.0.safetensors` | 1.28 GB | layout/sketch → render |
| `LTX-2.5-22b-IC-LoRA-Refine-Details` | `ltx-2.5-22b-ic-lora-refine-details-1.0.safetensors` | 1.28 GB | detail-refinement pass |
| `LTX-2.5-22b-IC-LoRA-Restore` | `ltx-2.5-22b-ic-lora-restore-1.0.safetensors` | 1.68 GB | restoration, scratch/damage repair |
| `LTX-2.5-22b-IC-LoRA-Alpha-Gen` | `ltx-2.5-22b-ic-lora-alpha-gen-0.9.safetensors` | 1.28 GB | alpha / matting generation |

Skipped one and want it later? `LTX_WITH_LORAS=1 ./comfy-setup.sh` again — it downloads only
what's missing.

## ComfyUI-LTXVideo nodes & example workflows

The core templates work out of the box, but Lightricks' [`ComfyUI-LTXVideo`](https://github.com/Lightricks/ComfyUI-LTXVideo) pack adds 18 LTX-2.5 workflows (T2V/I2V, A2V, T2A, IC-LoRA control/inpaint/outpaint/motion-track, TiledFusion 4K/8K, and 5 HDR workflows) along with the custom nodes they require.

### 1. Install the node pack via Manager (once for all users)

`ENABLE_MANAGER=1` is on by default in [`scripts/config.env`](scripts/config.env) and `comfy-setup.sh` installs `ComfyUI/manager_requirements.txt`. Because `HOST=0.0.0.0` binds a non-loopback address, Manager blocks flagged Registry packs until whitelisted:

```bash
echo "comfyui-ltxvideo" >> ComfyUI/user/__manager/nodepack-whitelist.list
```

Then in ComfyUI's web UI:

1. Click the **ComfyUI logo (top-left) → Manage Extensions**.
2. Search for **`ComfyUI-LTXVideo`** (by Lightricks) and click **Install**.
3. Restart ComfyUI cleanly from the terminal so the pidfile stays in sync:
   ```bash
   ./comfy-stop.sh && ./comfy-start.sh
   ```

Custom nodes and models are shared across all `--multi-user` profiles, so you only install the pack once.

### 2. Copy the 18 workflows to each user

`ComfyUI-LTXVideo` bundles the workflows under `example_workflows/2.5/`, which ComfyUI does not auto-register in the **Workflows** sidebar. Copy them into each user's `workflows/` folder (check `ls ComfyUI/user/` for each `<user-dir>`):

```bash
mkdir -p ComfyUI/user/<user-dir>/workflows
cp -r ComfyUI/custom_nodes/*/example_workflows/2.5 ComfyUI/user/<user-dir>/workflows/ltx-2.5
```

Refresh the browser and open them from **Workflows → `ltx-2.5/`**. *(Note: the example graphs default to `ltx-2.5-22b-distilled-transformer-bf16.safetensors` by name — switch the transformer dropdown to the installed `int8-convrot` file.)*

### 3. Optional: download the LTX-2.3 & workflow LoRAs

Some of the 18 graphs reference LTX-2.3 IC-LoRAs (and expect `ltx-2.5-22b-ic-lora-sdr-to-hdr-scene-emb.safetensors` inside `ComfyUI/models/embeddings/`). Run `./comfy-loras.sh` to download all missing workflow LoRAs/embeddings into the right directories (or `--23-only` if you already ran `--with-loras`):

```bash
./comfy-loras.sh                  # all 2.5 + 2.3 workflow LoRAs & embeddings
./comfy-loras.sh --23-only        # only the LTX-2.3 IC-LoRAs (+ copies scene-emb to embeddings/)
./comfy-loras.sh --check          # verify without downloading
```

*(Three of the LTX-2.3 repos — `In-Outpainting`, `Deblur`, and `Ingredients` — are gated on Hugging Face; if `./comfy-loras.sh` reports `403`, open the printed URL, accept the terms, and re-run.)*

## Memory on 128 GB unified

The Spark's CPU and GPU share one 128 GB pool, so "how much does generation need" is the whole
story:

- **~60–80 GB** is the realistic working set while LTX-2.5 22B int8 generates (weights +
  activations + text encoder, peaks with longer/higher-res clips)
- `comfy-start.sh` **warns below 70 GiB available** (`MEM_WARN_GIB` in
  [`scripts/config.env`](scripts/config.env)) — enough headroom for the int8 path, tight
  enough to be worth reading
- The warning is advisory by design: it names the heaviest processes and exits 0 either way.
  Lower it, raise it, or ignore it; nothing is ever killed automatically
- Generation while a big training run holds 80 GB will work but will swap-pressure; the
  warning exists so that's a decision, not a surprise

## Disk picture

| State | Footprint |
|---|---|
| Repo + venv + ComfyUI checkout (no models) | ~5 GB |
| + the 6 core model files | ~50 GB |
| + full IC-LoRA set | ~63 GB |
| + HF download cache + ComfyUI outputs, comfortable margin | 80 GB+ |

`comfy-start.sh` warns below 100 GiB free (`DISK_WARN_GIB`). The HF cache duplicates nothing
on disk — `hf download --local-dir` hardlinks/symlinks into the cache — but budget headroom
for outputs; a minute of 1080p video adds up.

## Layout

```
comfyui-spark-ltx25/
├── comfy-setup.sh            # installer / repairer (idempotent)
├── comfy-start.sh            # warn-only pre-flight + detached launch
├── comfy-stop.sh             # graceful stop + verified memory release
├── scripts/
│   ├── config.env            # every knob: port, thresholds, timeouts
│   ├── lib.sh                # shared helpers
│   └── models.env            # the manifest above (authoritative)
├── tests/                    # stub-based bash test suites (no framework)
├── spec/                     # design spec / acceptance matrix
└── state/                    # runtime: setup.state + per-host <host>/pid, logs, baselines (git-ignored)
```

`ComfyUI/` and `.venv/` are created inside the repo by setup and git-ignored — the checkout is
disposable, `state/setup.state` remembers what's done. Runtime files (`comfy.pid`, `comfy.log`,
`start.baseline`) are scoped under `state/<host>/` so nodes sharing a cluster filesystem do not
collide. Every path is derived from the repo root: clone it anywhere on the Spark and run.

Configuration is env-beats-file: `PORT=9000 ./comfy-start.sh` works, as does editing
`scripts/config.env`. Nothing is installed outside the repo except `uv` (`~/.local/bin`) if
you don't have it.

## Troubleshooting

**`token rejected by huggingface.co (401)`** — the `Lightricks/LTX-2.5` repo is gated; the
token needs *read* access. Create one at
[huggingface.co/settings/tokens](https://huggingface.co/settings/tokens), delete `.env` if a
bad one was stored, re-run setup. `cannot reach huggingface.co` is a network/DNS problem, not
a credential one — the token isn't touched in that path.

**`still settling` after stop** — memory returns asynchronously; the kernel can be holding
page cache that `available` hasn't relinquished yet, or your own next workload has already
claimed it. Wait a few seconds and check `free -h`; the number the scripts reason about is the
`available` column, which is what matters for the next launch.

**Disk warnings at start** — the 100 GiB threshold leaves room for outputs on top of the
~50 GB install. Prune `ComfyUI/output/` or old HF cache revisions
(`hf cache scan`, then `hf cache rm`) if you're close.

**Download interrupted mid-file** — just re-run setup. `hf` resumes partial transfers and the
size-verified manifest means a truncated file gets re-fetched, not trusted.

**Port already in use** — `PORT=8189 ./comfy-start.sh`, or stop the other listener.

## Requirements

- NVIDIA DGX Spark (GB10) running Ubuntu — the DGOS/DGX Spark playbook pattern (PyTorch cu130
  wheels) is what the installer follows
- `git`, `curl`; `uv` is bootstrapped automatically if missing
- A HuggingFace account + read token (gated repo)
- ~50 GB disk for the core install, ~63 GB with all LoRAs

## License

Code in this repo is MIT — see [LICENSE](LICENSE). The ComfyUI checkout and the LTX-2.5
model/LoRA weights keep their own licenses (ComfyUI is GPL-3; LTX-2.5 weights are under
Lightricks' community license — check the model cards on HF for terms).

Design background and the full acceptance matrix: [`spec/SPEC-comfyui-spark-ltx25.md`](spec/SPEC-comfyui-spark-ltx25.md).
