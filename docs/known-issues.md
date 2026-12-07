# Known issues and design notes

A pre-ship review (2025) of all 879 script lines, ranked. Nothing here blocks the acceptance
run — items 1–2 are "know the workaround", the rest are follow-up material for a v1.1. Line
references are to the tree as of commit `2303aa3`.

## 1. `verify_torch` proves importability, not CUDA liveness

`verify_torch()` (comfy-setup.sh) returns "torch imports in `.venv`"; the
`torch.cuda.is_available()` result is printed and ignored. So a venv holding CPU-only or
wrong-arch wheels passes setup green and only fails at first generation.

Why the check still exists (the Spark obviously has CUDA — the venv might not):

- `uv pip install … --index-url …/cu130` can still resolve a CPU wheel on a partial index or
  stale cache; hardware CUDA doesn't fix a CPU torch inside `.venv`.
- The check is the tripwire for the repair path: setup re-runs always verify, and a broken
  import is what triggers automatic `uv pip install` repair. Remove it and A2's "recorded
  done but broken → repaired" guarantee goes with it.
- Dependency drift: a future ComfyUI tag bumps its torch floor; the verify catches a broken
  resolution before 45 GB of model downloads land on a dead env.

**Workaround / acceptance:** after the very first setup, run once by hand:

```bash
.venv/bin/python -c 'import torch; print(torch.cuda.is_available())'   # want: True
```

**If tightening later:** one line makes the name honest —
`"$py" -c 'import torch; assert torch.cuda.is_available()'` as the verify, at the cost of
failing setup on a transient driver hiccup a re-run would survive. Deliberately not done in
v1: a false-negative setup failure is more annoying than a late, loud generation error.

## 2. No repair path for a partially-cloned `ComfyUI/`

`stage_env` clones only `[[ ! -d ComfyUI ]]`. A `git clone` that dies mid-transfer (network
blip on first run) leaves a partial directory; the next run sees the dir, skips the clone, and
`install_torch_and_reqs` fails on the missing `requirements.txt` with an error that points
nowhere near the cause.

**Workaround / reset** (wipes nothing but derived state — models are the expensive part, and
they live under `ComfyUI/models/`, so a full reset re-downloads them; `--check` first to see
what survived):

```bash
rm -rf ComfyUI/ .venv/ state/setup.state && ./comfy-setup.sh
```

**If fixing later:** a `git -C ComfyUI rev-parse --is-inside-work-tree` sanity check before
trusting the directory, and clone-into-temp + swap on failure. ~3 lines in `stage_env`.

## 3. `LOG_KEEP` is a dead knob; `state/comfy.log` grows forever

`config.env` declares `LOG_KEEP=5` ("log rotations kept") and nothing reads it — grep for it
and the only hits are the declaration and this file. Related: `comfy-start.sh` appends
(`>>`) to `state/comfy.log` on every start with no rotation, so the log grows unboundedly
across months of starts.

Impact today: cosmetic. The log is text and start-frequency is human-scale; it would take
years to matter. But it's the one knob in a repo whose brand is "every knob is real" that
isn't.

**If fixing later:** either wire rotation into `comfy-start.sh` (keep `LOG_KEEP` generations
of `comfy.log.N` on start) or drop the knob from `config.env` until it does something.

## 4. Stop is process-graceful, not generation-graceful

`comfy-stop.sh` sends SIGTERM and, after `STOP_WAIT_S`, SIGKILL. ComfyUI handles neither
specially — Python's default TERM path — so a generation mid-flight is killed at whatever
buffer state it occupied. Partial outputs can land in `ComfyUI/output/`.

This is the intended trade: the script's contract is memory hygiene ("the RAM comes back, and
here's the proof"), not render integrity. The 60 s default drain exists so a *between-
generations* server exits cleanly; it is not a checkpoint-flush mechanism.

**Practice:** don't stop mid-render expecting a complete file; re-run the generation after
start if you do.

## 5. Tiny pid-recycling window in stop

Stop resolves the pid (`pid_alive_comfy`: alive AND cmdline contains `main.py`), then signals.
Between those two moments the pid could exit and be recycled by another `main.py` process, and
the TERM would hit the newcomer. Milliseconds-wide; on a single-user box with a handful of
processes, practically unreachable. Start has the same shape. Documented so a future
"stop killed something weird" report has a known answer.

**If fixing later:** `/proc/<pid>` stat-based start-time comparison before signaling, or
signal-then-verify-identity. Not worth the complexity in v1.

## 6. Cosmetics

- `# --- torch + ComdyUI deps` — typo in comfy-setup.sh (`ComdyUI`).
- Header comments in `comfy-setup.sh` / `comfy-start.sh` still narrate per-task history
  ("stage env lives here (task 4)", "logic lands in task 9") — stale now that those tasks
  shipped; headers should describe the present, not the changelog.
- `umask 177` in `prompt_hf_token` sets process-wide state that persists after the function
  returns. Harmless today (only `.env` is written later in the run) but it's a scope smell;
  save/restore or `install -m 600` would localize it.
- `http_code()` returns the empty string on transport failure; callers only classify that
  correctly via the `*)` catch-all in their `case`, not by an explicit branch. Works; brittle
  to future case-arm edits.
- `top_mem_procs` prints `comm` (15-char kernel name), so the warn table can show `python3`
  several times instead of distinguishing venvs. `args=` would be informative and wider;
  current form is fine for the table's "what's big?" purpose.

## Non-issues, checked and deliberately left alone

Recorded so they don't get re-litigated:

- **pidfile/baseline contract** — start and stop share one liveness predicate (`kill -0` AND
  cmdline has `main.py`), the MiB baseline, and the 5 GiB A8 tolerance. Symmetric, tested from
  both sides. Don't split it.
- **`state_set` atomicity** — tmp+`mv` is correct for the interrupted-run case.
- **Warn-only discipline** — every `kill` in the repo is preceded by a pidfile read of *our*
  record. No exceptions found.
- **Test stubs** — real pids, real signals, no clock mocking; the stub-PATH pattern keeps the
  suites honest without a framework.

---

# Second review — post-ship pass (2025-11-30, tree at `c6b3d9e`)

Independent review after the ship. Verification: `scripts/lint.sh` clean, all 8 suites green
(208 assertions). Verdict: approve as-is; nothing below blocks use. Ranked by leverage —
structural first, latent bugs second, cosmetics last. Items already in the register above are
cross-referenced, not duplicated.

## R1. Six near-identical manifest walkers in `comfy-setup.sh`

`models_missing_names` / `models_need_download` / `download_models` and the `loras_*` trio are
the same parse-check-act loop six times (~120 lines), differing only in the comment-stripped
`grep` filter and the `loras/` dest prefix. The concrete cost: the undersized-check logic
exists in four copies, so a fix to one silently misses the other three — the models and loras
paths *will* drift.

**If fixing:** one walker taking the filter regex and a dest-subdirectory; callers shrink to
one-liners. The biggest single simplification available in the repo.

## R2. `COMFYUI_TAG` silently ignored on re-runs; recorded tag never restored

Two halves of one state-machine gap in `stage_env`:

- If `ComfyUI/` exists, a newly set `COMFYUI_TAG` never takes effect and nothing says so —
  a future re-run with a stale pin produces a "why is it still on the old version" session.
- The resolved tag is persisted only on first clone. Delete `state/setup.state` while keeping
  the checkout and `comfyui_tag` is never re-recorded; the pin path is dead from then on.

**If fixing:** `warn` when the wanted tag differs from the recorded one, and re-record the tag
when the state file is missing but the checkout exists. A `git -C ComfyUI describe --tags`
recovers the current tag cheaply.

## R3. `LOG_KEEP` dead knob + unbounded `comfy.log`

Already tracked as issue 3 above; re-confirmed by this pass. The single highest-value
follow-up in this review is wiring or dropping that knob.

## R4. `pid_alive_comfy` matches `*main.py*` anywhere in args

`vim main.py` or another project's `main.py` server passes the liveness check. Low risk in
practice — the pid comes from our own pidfile and the window is ours — but anchoring to
`*ComfyUI/main.py*` or `python*main.py*` is free. Related but distinct from issue 5 above
(which is about the check-then-signal race, not the match looseness).

## R5. `read_env_file` `source`s `.env` — contract undocumented

`.env` executes as shell. Safe while only `prompt_hf_token` writes it, but a hand-edited
value like `HF_TOKEN=abc def` (unquoted space) breaks silently. One comment on
`prompt_hf_token` — "values must be shell-safe; file is sourced" — makes the contract
explicit. A full dotenv parser is not warranted.

## R6. Inverted rc convention in the need-download predicates

`models_need_download` / `loras_need_download` return 0 when work exists — backwards from
shell intuition — and the `n > 0 ? 0 : 1` arithmetic is the least readable idiom in the
repo. Commented, so livable; `(( n > 0 ))` would say the same thing in shell's own language.

## R7. `stage_auth` misattributes a network failure right after a 401

If the re-prompted token's verify dies on transport (rc 3), the die message says "cannot
reach huggingface.co" — technically true, but the user was rejected with 401 seconds earlier,
so a bad token is the likelier cause. Cosmetic; the 401 path itself is handled correctly.

## Cleared by this pass (no action)

- `state_get`'s unescaped key in its grep regex — keys are internal literals.
- `disk_free_gib` column-4 assumption — holds on Linux and macOS `df -k`.
- darwin `mem_available_gib` fallback approximation — dev-machine only, fit for purpose.
- `WITH_LORAS` env-beats-flag precedence — code matches its comment.
- `.env` permissions — `umask 177` before write is correct (see also issue 6 above re: scope).
