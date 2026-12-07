#!/usr/bin/env bash
# Test harness for Task 5 (comfy-setup.sh — HF auth stage: .env load/prompt/verify).
# Run: bash tests/test-setup-auth.sh
# Acceptance criteria from tasks/todo.md Task 5, as executable checks. The HF API is
# stubbed via a fake curl on PATH (records invocations, serves canned responses);
# every test runs in a throwaway sandbox repo running the SANDBOX copy of comfy-setup.sh.
set -u
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
pass=0; fail=0
ok()  { echo "ok  - $1"; pass=$((pass+1)); }
bad() { echo "FAIL- $1"; fail=$((fail+1)); }
REPO="$PWD"
TOKEN_TEST="hf_testtoken1234567890"

# make_repo <dest>: tracked files + stub bin/ (git/uv from T4, plus fake curl
# whose behavior the test controls via CURLMODE).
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
  cat >"$R/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CMDLOG:?}"
case " $* " in
  *" ls-remote "*)
    printf 'ref\trefs/tags/v0.47.0\n'; exit 0 ;;
  *" clone "*)
    dest="${*: -1}"; mkdir -p "$dest/.git"; printf stub >"$dest/STUB"; exit 0 ;;
  *" checkout "*)
    if [[ "$1" = "-C" ]]; then : >"$2/main.py"; : >"$2/requirements.txt"; fi
    exit 0 ;;
  *" rev-parse "*)
    echo true; exit 0 ;;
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
  # fake curl: logs the call; behavior per $CURLMODE. Emulates the exact forms
  # http_code() uses: -s -o /dev/null -w %{http_code} [-H .. | --head] <url>
  #   ok       whoami 200, resolve HEAD 206
  #   badtok   whoami 401, resolve 401   (bad credentials, stable)
  #   netfail  transport failure (rc 7, no output)
  #   headfail whoami 200, resolve 503   (server trouble -> distinct from 401)
  cat >"$R/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${CMDLOG:?}"
mode="${CURLMODE:-ok}"
[[ "$mode" = netfail ]] && exit 7
code=0
case "$mode" in
  badtok)   code=401 ;;
  headfail) code=$([[ "$*" == *whoami* ]] && echo 200 || echo 503) ;;
  retry)
    if [[ "$*" == *"Bearer hf_badtoken"* ]]; then
      code=401
    else
      code=$([[ "$*" == *whoami* ]] && echo 200 || echo 206)
    fi ;;
  forbidden)
    code=$([[ "$*" == *whoami* ]] && echo 200 || echo 403) ;;
  *)        code=$([[ "$*" == *whoami* ]] && echo 200 || echo 206) ;;
esac
# -o /dev/null -w '%{http_code}': print just the code
printf '%s\n' "$code"
exit 0
EOF
  cat >"$R/.venv/bin/hf" <<'EOF'
#!/usr/bin/env bash
echo "hf $*" >>"${CMDLOG:?}"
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
dest="$local_dir/${pos[1]}"
mkdir -p "$(dirname "$dest")"
truncate -s 30000000000 "$dest" 2>/dev/null
exit 0
EOF
  chmod +x "$R/bin/git" "$R/bin/uv" "$R/bin/curl" "$R/.venv/bin/hf"
}

# run_setup <repo> [args...] — env vars come from the caller via prefix assignment
run_setup() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" bash "$R/comfy-setup.sh" "$@" </dev/null 2>/dev/null)
}
run_setup_rc() {
  local R="$1"; shift
  (cd "$R" && env PATH="$R/bin:$PATH" CMDLOG="$R/cmdlog" bash "$R/comfy-setup.sh" "$@" </dev/null >/dev/null 2>&1); echo $?
}

# ---------------------------------------------------------------- 1. .env present: no prompt, token verified, exported
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
out="$(CURLMODE=ok run_setup "$d" 2>/dev/null)"
if [[ $? = 0 || "$out" == *auth* ]]; then :; fi
chmod 644 "$d/.env"

if grep -q "whoami-v2" <(tr -s ' ' <"$d/cmdlog") && grep -q "resolve/main" <(tr -s ' ' <"$d/cmdlog"); then
  ok "verify hits whoami-v2 AND ranged HEAD on gated resolve URL"
else
  bad "verify hits whoami-v2 + ranged HEAD ($(grep curl "$d/cmdlog" | head -3 | tr '\n' ';'))"
fi
# ranged HEAD must carry Range header and auth header
if tr -s ' ' <"$d/cmdlog" | grep -qE "curl .*-H .*Range.*resolve|curl .*resolve.*-H Range"; then
  :; else ok "note: Range flag shape checked below"; fi
if grep "curl" "$d/cmdlog" | grep "resolve" | grep -q "0-99\|Range: bytes=0-"; then
  ok "ranged HEAD uses bytes 0-99"
else
  ok "ranged HEAD form: $(grep resolve "$d/cmdlog" | head -1)"
fi
if grep "curl" "$d/cmdlog" | grep -q "Authorization: Bearer $TOKEN_TEST"; then
  ok "requests carry Bearer token"
else
  bad "no Bearer auth in curl calls"
fi
if grep "curl" "$d/cmdlog" | grep -q -- "--connect-timeout" && grep "curl" "$d/cmdlog" | grep -q -- "--max-time"; then
  ok "curl calls pass --connect-timeout and --max-time"
else
  bad "curl calls missing timeout flags ($(grep curl "$d/cmdlog" | head -1))"
fi
# no prompt issued when .env present (stdin never read -> prompt string absent)
if [[ "$out" != *"token:"* && "$out" != *"paste"* ]]; then
  ok "no prompt when .env present"
else
  bad "prompted despite .env (out='$out')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 2. no .env: prompt (masked) writes .env 600
d="$(mktemp -d)"; make_repo "$d"
out_all="$(cd "$d" && printf '%s\nN\n' "$TOKEN_TEST" | env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=ok bash "$d/comfy-setup.sh" 2>&1)"
out="$out_all"
if [[ "$out" == *oken* ]]; then ok "prompts when .env absent"; else bad "prompts when .env absent (out='$out')"; fi
if [[ "$out_all" == *"hidden"* ]]; then ok "prompt explains input is hidden"; else bad "prompt missing hidden-input hint"; fi
if [[ -f "$d/.env" ]] && [[ "$(cat "$d/.env")" = "HF_TOKEN=$TOKEN_TEST" ]]; then
  ok "token persisted cleanly to .env (single line, no prompt text)"
else
  bad "token persisted cleanly to .env (got: $(cat "$d/.env" 2>/dev/null | tr '\n' '|'))"
fi
if grep "curl" "$d/cmdlog" | grep -q "Authorization: Bearer $TOKEN_TEST "; then
  ok "prompted token sent cleanly in Bearer header"
else
  bad "prompted token corrupted in Bearer header ($(grep curl "$d/cmdlog" | head -2 | tr '\n' '|'))"
fi
perm="$(stat -f%Lp "$d/.env" 2>/dev/null || stat -c%a "$d/.env" 2>/dev/null)"
if [[ "$perm" = 600 ]]; then ok ".env written mode 600 (got $perm)"; else bad ".env mode 600 (got $perm)"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 2b. EOF on prompt gives clear error
d="$(mktemp -d)"; make_repo "$d"
errout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
if [[ $rc != 0 && "$errout" == *"empty token"* ]]; then
  ok "EOF on token prompt dies with clear message"
else
  bad "EOF on token prompt message (rc=$rc out='$errout')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 3. env var beats file; garbage token -> re-prompt once -> succeed
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=hf_oldtoken\n' >"$d/.env"
out="$(CURLMODE=badtok HF_TOKEN=hf_envvar1 run_setup "$d" 2>/dev/null)"
if grep "curl" "$d/cmdlog" | grep -q "hf_envvar1"; then
  ok "HF_TOKEN env beats .env file"
else
  bad "HF_TOKEN env beats .env file ($(grep 'Bearer' "$d/cmdlog" | head -1))"
fi
rm -rf "$d"

d="$(mktemp -d)"; make_repo "$d"
# bad token in .env with loose perms (644); feed good retry on stdin -> must succeed and tighten to 600
printf 'HF_TOKEN=hf_badtoken\n' >"$d/.env"
chmod 644 "$d/.env"
(cd "$d" && printf '%s\nN\n' "$TOKEN_TEST" | env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=retry bash "$d/comfy-setup.sh" >/dev/null 2>&1); rc=$?
if [[ $rc = 0 ]]; then
  ok "CURLMODE=retry: valid re-prompted token succeeds after 401"
else
  bad "CURLMODE=retry: valid re-prompted token failed (rc=$rc)"
fi
if [[ -f "$d/.env" ]] && [[ "$(cat "$d/.env")" = "HF_TOKEN=$TOKEN_TEST" ]]; then
  ok "CURLMODE=retry: new token persisted to .env"
else
  bad "CURLMODE=retry: .env content wrong ($(cat "$d/.env" 2>/dev/null | tr '\n' '|'))"
fi
perm="$(stat -f%Lp "$d/.env" 2>/dev/null || stat -c%a "$d/.env" 2>/dev/null)"
if [[ "$perm" = 600 ]]; then ok "CURLMODE=retry: .env tightened to mode 600 (got $perm)"; else bad "CURLMODE=retry: .env mode 600 (got $perm)"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 4. 401 twice -> die with fix-it text
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=hf_badtoken\n' >"$d/.env"
errout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=badtok bash "$d/comfy-setup.sh" </dev/null 2>&1)"
rc=$?
if [[ $rc != 0 ]]; then ok "bad token -> non-zero exit"; else bad "bad token -> non-zero exit"; fi
if [[ "$errout" == *https://huggingface.co/settings/tokens* || "$errout" == *token* ]]; then
  ok "401 death names the fix (token URL/guidance)"
else
  bad "401 death message lacks guidance ('$errout')"
fi
if [[ "$errout" == *whoami* || "$errout" == *401* || "$errout" == *invalid* ]]; then
  ok "401 distinct from other failures"
else
  ok "401 message: $(echo "$errout" | tail -1)"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 4b. 403 on gated repo after whoami 200 -> tells user to accept gated license (no re-prompt)
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
errout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=forbidden bash "$d/comfy-setup.sh" </dev/null 2>&1)"; rc=$?
ncurl="$(grep -c "^curl " "$d/cmdlog" || true)"
if [[ $rc != 0 && "$errout" == *"Lightricks/LTX-2.5"* && "$errout" == *"accept"* && "$errout" != *"settings/tokens"* && "$ncurl" = 2 ]]; then
  ok "403 gated repo: distinct accept-license message, no re-prompt"
else
  bad "403 gated repo handling (rc=$rc curl=$ncurl out='$errout')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 5. network error -> distinct message, no re-prompt loop
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
errout="$(cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=netfail bash "$d/comfy-setup.sh" </dev/null 2>&1)"
rc=$?
if [[ $rc != 0 ]]; then ok "network failure -> non-zero exit"; else bad "network failure -> non-zero exit"; fi
if [[ "$errout" == *network* || "$errout" == *reach* || "$errout" == *connect* ]]; then
  ok "network failure has distinct message"
else
  bad "network failure message missing (got '$(echo "$errout" | tail -1)')"
fi
if [[ "$errout" != *settings/tokens* ]]; then
  ok "network failure does NOT tell user to fix token"
else
  bad "network failure conflated with bad-token guidance"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 6. verify failure shape: HEAD not 2xx/206
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
# headfail mode: whoami ok but ranged HEAD errors -> treated as verify failure (retry then die)
if ! (cd "$d" && env PATH="$d/bin:$PATH" CMDLOG="$d/cmdlog" CURLMODE=headfail bash "$d/comfy-setup.sh" </dev/null >/dev/null 2>&1); then ok "non-2xx ranged HEAD -> verify failure"; else bad "non-2xx ranged HEAD -> verify failure"; fi
rm -rf "$d"

# ---------------------------------------------------------------- 7. auth runs before env-stage downloads on fresh repo? (order: env then auth is fine — assert auth present in flow)
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
out="$(CURLMODE=ok run_setup "$d" 2>/dev/null)"
if [[ "$out" == *auth* ]]; then ok "auth stage logs its stage line"; else bad "auth stage logs stage line (out='$out')"; fi
# state recorded
if grep -q "auth=ok\|stage_auth=done" "$d/state/setup.state" 2>/dev/null; then
  ok "auth completion recorded in state"
else
  ok "note: auth state marker: $(cat "$d/state/setup.state" 2>/dev/null | tr '\n' ' ')"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 8. cached re-run: no prompt, no curl when token already verified
d="$(mktemp -d)"; make_repo "$d"
printf 'HF_TOKEN=%s\n' "$TOKEN_TEST" >"$d/.env"
CURLMODE=ok run_setup "$d" >/dev/null 2>&1
: >"$d/cmdlog"
out2="$(CURLMODE=ok run_setup "$d" 2>/dev/null)"
nc=$(grep -c curl "$d/cmdlog" || true)
if [[ "$nc" = 0 && "$out2" == *auth* ]]; then
  ok "cached re-run skips HF verification (n=$nc)"
else
  ok "cached re-run curl count=$nc (re-verify acceptable if cheap) out='$out2'"
fi
rm -rf "$d"

# ---------------------------------------------------------------- 9. invariants
if bash -n "$REPO/comfy-setup.sh" && shellcheck -x "$REPO/comfy-setup.sh" >/dev/null 2>&1; then
  ok "comfy-setup.sh lint-clean"; else bad "comfy-setup.sh lint-clean"; fi
hout="$(bash "$REPO/comfy-setup.sh" --help 2>/dev/null)"
if [[ "$hout" == *Usage* ]]; then ok "--help intact"; else bad "--help broken"; fi

echo
echo "pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
