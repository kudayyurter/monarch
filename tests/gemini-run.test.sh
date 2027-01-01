#!/usr/bin/env bash
# Tests for skills/gemini-review/run.sh using a fake agy.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN="$ROOT/skills/gemini-review/run.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export MONARCH_POLL_SECONDS=1

fails=0
check() { # name, expected, actual
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; fails=$((fails + 1)); fi
}

# Fake agy: behavior chosen by FAKE_MODE. Prints the answer agy prints with --output-format json.
cat > "$TMP/agy" <<'EOF'
#!/usr/bin/env bash
pwd -P > "$FAKE_SEEN/cwd"; printf '%s\n' "$@" > "$FAKE_SEEN/args"; command -v open > "$FAKE_SEEN/open"
case "${FAKE_MODE:-}" in
  ok) echo '{"status":"SUCCESS","structured_output":{"findings":[{"severity":"major","category":"correctness","file":"a.ts","line":3,"endLine":4,"problem":"p","fix":"f"}]}}' ;;
  empty) echo '{"status":"SUCCESS","structured_output":{"findings":[]}}' ;;
  noanswer) echo '{"status":"ERROR","error":"Authentication required"}' ;;
  write) if touch "$PWD/written.txt" 2>/dev/null; then echo '{"status":"ERROR","error":"could write"}'; else echo '{"status":"SUCCESS","structured_output":{"findings":[]}}'; fi ;;
  slow) exec sleep 30 ;;
  crash) echo "boom" >&2; exit 7 ;;
esac
EOF
# Fake sandbox: drops "-f <profile>" and runs the rest.
printf '#!/usr/bin/env bash\nshift 2\nexec "$@"\n' > "$TMP/sandbox"
chmod +x "$TMP/agy" "$TMP/sandbox"
export MONARCH_AGY_BIN="$TMP/agy" MONARCH_SANDBOX_BIN="$TMP/sandbox" FAKE_SEEN="$TMP"
mkdir -p "$TMP/repo"

# success
id="$(FAKE_MODE=ok "$RUN" start --cd "$TMP/repo" --base main)"
outp="$("$RUN" wait "$id" --max 20)"; code=$?
check "success exit" 0 "$code"
check "success json" "major" "$(printf '%s' "$outp" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).findings[0].severity))')"
check "prompt has base" "1" "$(grep -c 'git diff main...HEAD' "$id/prompt.md")"
check "agy gets the prompt" "1" "$(grep -c 'git diff main...HEAD' "$TMP/args")"
check "agy never uses a shared server" "1" "$(grep -cx -- '--no-server' "$TMP/args")"
check "agy runs in the repo" "$(cd "$TMP/repo" && pwd -P)" "$(cat "$TMP/cwd")"
check "agy cannot open a browser" "$id/bin/open" "$(cat "$TMP/open")"

# no findings is a valid answer
id="$(FAKE_MODE=empty "$RUN" start --cd "$TMP/repo" --base main)"
check "empty findings" '{"findings":[]}' "$("$RUN" wait "$id" --max 20)"

# an answer without findings is a failure, not an empty review
id="$(FAKE_MODE=noanswer "$RUN" start --cd "$TMP/repo" --base main)"
err="$("$RUN" wait "$id" --max 20 2>&1 > /dev/null)"; code=$?
check "no answer exit" 1 "$code"
check "no answer says why" "1" "$(printf '%s' "$err" | grep -c 'Authentication required')"

# the real sandbox keeps agy from changing the branch
if [ -x /usr/bin/sandbox-exec ]; then
  id="$(FAKE_MODE=write FAKE_SEEN=/dev/null MONARCH_SANDBOX_BIN=/usr/bin/sandbox-exec "$RUN" start --cd "$TMP/repo" --base main)"
  check "sandbox denies writes" '{"findings":[]}' "$("$RUN" wait "$id" --max 20 2>&1)"
fi

# brief is injected
printf 'Goal: add modulo\n' > "$TMP/brief.md"
id="$(FAKE_MODE=ok "$RUN" start --cd "$TMP/repo" --base main --brief "$TMP/brief.md")"
check "prompt has brief" "1" "$(grep -c 'Goal: add modulo' "$id/prompt.md")"
"$RUN" wait "$id" --max 20 > /dev/null

# timeout
id="$(FAKE_MODE=slow "$RUN" start --cd "$TMP/repo" --base main --timeout 2)"
"$RUN" wait "$id" --max 20 > /dev/null 2>&1; code=$?
check "timeout exit" 3 "$code"

# still running
id="$(FAKE_MODE=slow "$RUN" start --cd "$TMP/repo" --base main --timeout 4)"
"$RUN" wait "$id" --max 1 > /dev/null 2>&1; code=$?
check "still running exit" 4 "$code"
"$RUN" wait "$id" --max 20 > /dev/null 2>&1

# crash
id="$(FAKE_MODE=crash "$RUN" start --cd "$TMP/repo" --base main)"
"$RUN" wait "$id" --max 20 > /dev/null 2>&1; code=$?
check "crash exit" 1 "$code"

# no sandbox: never run unprotected
MONARCH_SANDBOX_BIN="$TMP/missing" "$RUN" start --cd "$TMP/repo" --base main > /dev/null 2>&1; code=$?
check "no sandbox exit" 2 "$code"

# not installed
MONARCH_AGY_BIN="$TMP/missing-agy" "$RUN" start --cd "$TMP/repo" --base main > /dev/null 2>&1; code=$?
check "not installed exit" 2 "$code"

# usage
"$RUN" start --cd "$TMP/repo" > /dev/null 2>&1; code=$?
check "usage exit" 64 "$code"

[ "$fails" -eq 0 ] && echo "all gemini-run tests passed" || { echo "$fails failed"; exit 1; }
