#!/bin/sh
# headless.sh: runs one subagent's task as a headless Claude Code run (claude -p)
# billed to the Anthropic API key in the Keychain item headless_key names
# (~/.claude/usage-guard.conf), not to the subscription. guard.sh sends a
# subagent launch here once the weekly window passes its limit.
#   headless.sh --brief FILE --log FILE [--model M] [--cwd DIR] [--tools LIST]
# The whole run streams to the log as stream-json. The run is stopped at once
# if its first event shows any credential but the key, so it can never fall
# back to the subscription. Ends by printing the result, cost and session id.
# shellcheck source=config.sh
. "$(dirname "$0")/config.sh"
brief="" log="" model=sonnet dir=$(pwd) tools="Bash,Read,Edit,Write,Grep,Glob"
while [ $# -gt 0 ]; do
  case "$1" in
    --brief) brief=$2; shift 2 ;;
    --log) log=$2; shift 2 ;;
    --model) model=$2; shift 2 ;;
    --cwd) dir=$2; shift 2 ;;
    --tools) tools=$2; shift 2 ;;
    *) echo "headless.sh: unknown option $1" >&2; exit 64 ;;
  esac
done
[ -r "$brief" ] && [ -n "$log" ] || { echo "headless.sh: --brief <readable file> and --log <file> are required" >&2; exit 64; }
key=$(conf_get headless_key "")
[ -n "$key" ] || { echo "headless.sh: no headless_key in $conf" >&2; exit 78; }
read_key() {
  if command -v security >/dev/null 2>&1; then security find-generic-password -s "$key" -w 2>/dev/null
  else secret-tool lookup service "$key" 2>/dev/null; fi
}
[ -n "$(read_key)" ] || { echo "headless.sh: the Keychain item $key holds no key" >&2; exit 78; }
cd "$dir" || exit 66
# The key goes into the child's environment only, never onto a command line.
ANTHROPIC_API_KEY=$(read_key) USAGE_GUARD_HEADLESS=1 \
  claude -p "$(cat "$brief")" --model "$model" --permission-mode acceptEdits \
  --allowedTools "$tools" --output-format stream-json --verbose > "$log" 2>&1 &
pid=$!
# Bound: the first event (init) arrives within seconds; give it 120.
i=0
while [ $i -lt 120 ] && kill -0 "$pid" 2>/dev/null; do
  src=$(grep -m1 '"subtype":"init"' "$log" 2>/dev/null | jq -r '.apiKeySource // empty' 2>/dev/null)
  [ -n "$src" ] && break
  sleep 1; i=$((i + 1))
done
if [ -n "$src" ] && [ "$src" != ANTHROPIC_API_KEY ]; then
  kill "$pid" 2>/dev/null
  echo "headless.sh: stopped: the run authenticated with $src, not the API key" >&2; exit 77
fi
wait "$pid"; rc=$?
echo "exit $rc"
# The log mixes notices with the JSON events, so pick out the result line first.
grep '"type":"result"' "$log" | tail -1 | jq -r '"result: \(if .is_error then "error" else "ok" end) · cost $\(.total_cost_usd) · \(.num_turns) turns · \((.duration_ms/60000*10|floor)/10) min · session \(.session_id)\n\(.result // "" | .[-1500:])"' 2>/dev/null
exit "$rc"
