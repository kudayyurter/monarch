#!/usr/bin/env bash
# Run a Gemini review of <base>...HEAD in the background and collect JSON findings.
#
#   run.sh start --cd <dir> --base <branch> [--brief <file>] [--out <json>] [--timeout <seconds>]
#       Prints the run directory (the run id) and returns immediately.
#   run.sh wait <run-dir> [--max <seconds>]
#       Blocks until Gemini finishes or --max seconds pass. Prints findings JSON on success.
#
# Exit codes: 0 ok, 1 Gemini failed, 2 skipped (agy, node or the sandbox is missing),
#             3 timed out, 4 still running (wait only), 64 usage error.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGY="${MONARCH_AGY_BIN:-agy}"
MODEL="${MONARCH_GEMINI_MODEL:-gemini-4-neon-high}"
SANDBOX="${MONARCH_SANDBOX_BIN:-/usr/bin/sandbox-exec}"
POLL="${MONARCH_POLL_SECONDS:-5}"

usage() { sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 64; }

cmd_start() {
  local dir="" base="" brief="" out="" timeout=900
  while [ $# -gt 0 ]; do
    case "$1" in
      --cd) dir="$2"; shift 2 ;;
      --base) base="$2"; shift 2 ;;
      --brief) brief="$2"; shift 2 ;;
      --out) out="$2"; shift 2 ;;
      --timeout) timeout="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$dir" ] && [ -n "$base" ] || usage

  command -v "$AGY" >/dev/null 2>&1 || { echo "agy not installed" >&2; exit 2; }
  command -v node >/dev/null 2>&1 || { echo "node not installed" >&2; exit 2; }
  # agy has no read-only mode: without the sandbox it could change the branch.
  [ -x "$SANDBOX" ] || { echo "no sandbox-exec: a read-only Gemini review needs macOS" >&2; exit 2; }

  dir="$(cd "$dir" 2>/dev/null && pwd -P)" || { echo "no such directory" >&2; exit 64; }
  local run="$dir/.monarch/gemini/$(date +%Y%m%d-%H%M%S)-$$"
  mkdir -p "$run/tmp" "$run/bin"
  [ -n "$out" ] || out="$run/findings.json"
  echo "$out" > "$run/out_path"

  # When signed out, agy opens its login page. Nobody is there to use it.
  printf '#!/bin/sh\nexit 0\n' > "$run/bin/open"
  chmod +x "$run/bin/open"

  # Everything is allowed except writing files outside the run directory and agy's own state.
  node -e '
    const q = p => JSON.stringify(p)
    const [run, home] = process.argv.slice(1)
    console.log(`(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write* (subpath ${q(run)}) (subpath ${q(home + "/.gemini")}) (subpath "/dev"))`)
  ' "$run" "$HOME" > "$run/sandbox.sb"
  node -e 'console.log(JSON.stringify({ notifications: false, trustedWorkspaces: [process.argv[1]] }))' "$dir" > "$run/settings.json"

  local brief_text=""
  if [ -n "$brief" ] && [ -f "$brief" ]; then
    brief_text="Brief (the intended change):"$'\n\n'"$(cat "$brief")"
  fi
  local tmpl prompt
  tmpl="$(cat "$HERE/prompt.md")"
  prompt="${tmpl//\{\{BASE\}\}/$base}"
  prompt="${prompt//\{\{BRIEF\}\}/$brief_text}"
  printf '%s\n' "$prompt" > "$run/prompt.md"

  # Detached supervisor: runs agy, enforces the timeout, writes the exit status.
  # --no-server: a shared agy server would do the work outside the sandbox.
  nohup bash -c '
    run="$1"; agy="$2"; dir="$3"; schema="$4"; out="$5"; timeout="$6"; model="$7"; sandbox="$8"
    cd "$dir" || { echo 1 > "$run/status"; exit 1; }
    PATH="$run/bin:$PATH" TMPDIR="$run/tmp" GIT_OPTIONAL_LOCKS=0 \
      "$sandbox" -f "$run/sandbox.sb" "$agy" --no-server --model "$model" --dangerously-skip-permissions \
      --settings "$run/settings.json" --output-format json --json-schema "$schema" --print="$(cat "$run/prompt.md")" \
      < /dev/null > "$run/answer.json" 2> "$run/log" &
    apid=$!
    echo "$apid" > "$run/pid"
    elapsed=0
    while kill -0 "$apid" 2>/dev/null; do
      if [ "$elapsed" -ge "$timeout" ]; then
        echo timeout > "$run/timed_out"
        kill "$apid" 2>/dev/null
        break
      fi
      sleep 1; elapsed=$((elapsed + 1))
    done
    wait "$apid"; code=$?
    if [ "$code" = 0 ]; then
      node -e "
        const fs = require(\"fs\"), a = JSON.parse(fs.readFileSync(process.argv[1], \"utf8\"))
        const f = a.structured_output && a.structured_output.findings
        if (a.status !== \"SUCCESS\" || !Array.isArray(f)) { console.error(\"no findings in the answer: \" + (a.error || a.status)); process.exit(1) }
        fs.writeFileSync(process.argv[2], JSON.stringify({ findings: f }) + \"\\n\")
      " "$run/answer.json" "$out" 2>> "$run/log" || code=1
    fi
    echo "$code" > "$run/status"
  ' _ "$run" "$AGY" "$dir" "$HERE/findings.schema.json" "$out" "$timeout" "$MODEL" "$SANDBOX" \
    < /dev/null > /dev/null 2>&1 &

  echo "$run"
}

cmd_wait() {
  local run="${1:-}"; shift || true
  local max=540
  while [ $# -gt 0 ]; do
    case "$1" in
      --max) max="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$run" ] && [ -d "$run" ] || { echo "no such run: $run" >&2; exit 64; }

  local deadline=$((SECONDS + max))
  while [ ! -f "$run/status" ]; do
    [ "$SECONDS" -ge "$deadline" ] && { echo "still running: $run" >&2; exit 4; }
    sleep "$POLL"
  done

  if [ -f "$run/timed_out" ]; then
    echo "gemini timed out; log: $run/log" >&2
    exit 3
  fi
  local code out
  code="$(cat "$run/status")"
  out="$(cat "$run/out_path")"
  if [ "$code" = "0" ] && [ -s "$out" ]; then
    cat "$out"
    exit 0
  fi
  echo "gemini failed (exit $code); log: $run/log" >&2
  tail -n 5 "$run/log" >&2
  exit 1
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  wait) shift; cmd_wait "$@" ;;
  *) usage ;;
esac
