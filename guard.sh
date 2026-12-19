#!/bin/sh
# PreToolUse hook on the subagent-launching tools (Agent, Workflow): refuses a
# new subagent once a usage limit is reached. Nothing else is ever refused, so
# work in flight, an orchestrator's or a subagent's, finishes and lands instead
# of being stranded by a limit that stops everything at once.
# Reads the figure statusline.sh records; a figure whose window has already
# reset is stale and ignored.
# Which windows it enforces depends on the plan in ~/.claude/usage-guard.conf
# (config.sh): on pro and max the 5-hour and weekly windows; on ultra the weekly
# window and the day's budget (pace.jq), so a week's usage is paced across its
# seven days.
# On pro it also runs subagents one at a time (pro_sequential, on by default):
# a launch is refused while another subagent of the same session is running.
# shellcheck source=config.sh
. "$(dirname "$0")/config.sh"
f="$HOME/.claude/usage-guard.json"
now=$(date +%s)
input=$(cat)
tool=$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)
case "$tool" in Agent|Workflow) ;; *) exit 0 ;; esac
# A run headless.sh started bills an API key, not the subscription, so no
# usage limit applies to the subagents it launches.
[ "$USAGE_GUARD_HEADLESS" = 1 ] && exit 0
# One subagent at a time on pro. Claude Code keeps each subagent's transcript
# beside its session's, in <session>/subagents/agent-<id>.jsonl, with an
# agent-<id>.meta.json that gains "finished": true when the subagent ends. A
# subagent counts as running while its meta lacks that flag and its transcript
# changed in the last USAGE_GUARD_STALE_MIN minutes (default 20), so one that
# was killed before it could finish stops counting on its own.
if [ "$plan" = pro ] && [ "$(conf_get pro_sequential on)" != off ]; then
  tp=$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)
  sub="${tp%.jsonl}/subagents"
  if [ -n "$tp" ] && [ -d "$sub" ]; then
    stale=$(( ${USAGE_GUARD_STALE_MIN:-20} * 60 ))
    for m in "$sub"/agent-*.meta.json; do
      [ -f "$m" ] || continue
      [ "$(jq -r '.finished // false' "$m" 2>/dev/null)" = true ] && continue
      t="${m%.meta.json}.jsonl"
      mt=$(file_mtime "$t" 2>/dev/null || file_mtime "$m")
      [ $((now - ${mt:-0})) -lt "$stale" ] || continue
      d=$(jq -r '.description // "a subagent"' "$m" 2>/dev/null)
      echo "Usage guard: on the Pro plan subagents run one at a time, and \"${d}\" ($(basename "${m%.meta.json}")) is still running. Do not launch another now: wait for its completion notice, verify its work, then launch the next. Meanwhile, finish and verify what is already in flight. (pro_sequential=off in ~/.claude/usage-guard.conf turns this rule off; only the user sets it.)" >&2
      exit 2
    done
  fi
fi
[ -r "$f" ] || exit 0
over=""; over_w=""; opens="it resets"
case "$plan" in ultra) windows=seven_day ;; *) windows="five_hour seven_day" ;; esac
for w in $windows; do
  pct=$(jq -r ".rate_limits.$w.used_percentage // 0" "$f" 2>/dev/null)
  reset=$(jq -r ".rate_limits.$w.resets_at // 0" "$f" 2>/dev/null)
  [ "${reset%.*}" -gt "$now" ] 2>/dev/null || continue
  lim=$(conf_get "$w" 90)
  [ "$lim" = off ] && continue
  [ "${pct%.*}" -ge "$lim" ] 2>/dev/null && { over="${w} window is at ${pct}% (limit ${lim}%)"; over_reset=${reset%.*}; over_w=$w; }
done
dlim=$(conf_get daily 90)
if [ "$plan" = ultra ] && [ -z "$over" ] && [ "$dlim" != off ]; then
  p=$(pace "$f" '"\(.today|floor) \(.day) \(.budget*10|round/10) \(.day_ends)"')
  if [ -n "$p" ]; then
    # shellcheck disable=SC2086  # split the space-separated fields on purpose
    set -- $p
    [ "$1" -ge "$dlim" ] 2>/dev/null && {
      case "$3" in
        -*|0) over="day has no budget (limit ${dlim}%): day $2 of 7 began with the weekly window used up" ;;
        *) over="day's budget is ${1}% used (limit ${dlim}%): day $2 of 7 of the weekly window, whose budget today is ${3}% of the week" ;;
      esac
      over_reset=$4; opens="the next day's budget opens"
    }
  fi
fi
[ -n "$over" ] || exit 0
# Optional bypass: USAGE_GUARD_BYPASS=1 in the environment, or a flag file the
# user touched (config.sh, bypass_ends): usage-guard-bypass for 30 minutes,
# usage-guard-bypass-today for the rest of the day. Each flag expires on its
# own, so a forgotten one does not leave the guard open. Every bypassed call is
# logged. Only the user sets a flag; the refusal below hands the agent the
# commands to print for them.
if [ "$USAGE_GUARD_BYPASS" = 1 ] || [ -n "$(bypass_ends)" ]; then
  echo "$(date '+%F %T') bypassed: $over" >> "$HOME/.claude/usage-guard-bypass.log"
  exit 0
fi
# Past the weekly limit, with headless_key set, an Agent launch is redirected
# to a headless run billed to that API key instead of refused: the work goes
# on and the subscription's week is left alone. A task that needs this
# session (its browser or connector tools, or a fork of its conversation)
# opts out with a first prompt line `needs-session: <reason>` and meets the
# ordinary refusal below.
if [ "$over_w" = seven_day ] && [ "$tool" = Agent ] && headless_key_ok; then
  prompt=$(printf '%s' "$input" | jq -r '.tool_input.prompt // ""' 2>/dev/null)
  case "$prompt" in
    needs-session:*) ;;
    *)
      model=$(printf '%s' "$input" | jq -r '.tool_input.model // "sonnet"' 2>/dev/null)
      echo "$(date '+%F %T') redirected to headless: $over" >> "$HOME/.claude/usage-guard-headless.log"
      echo "Usage guard: the ${over}, so this subagent runs headless instead, billed to the API key in the Keychain item $(conf_get headless_key ""), not to the subscription. Do this now, without asking the user: write the prompt you gave this Agent call to a file in your scratchpad, unchanged except that it must stand alone (a headless run sees no conversation), then start it with the Bash tool, run_in_background true:
$ug_dir/headless.sh --brief <brief file> --log <log file> --model ${model} --cwd <the directory the task works in>
(--tools 'Bash,Read,Edit,Write,Grep,Glob' is the default; pass --tools to change it.) You are re-invoked when it exits; its last lines give the result, the cost and the session id, and the log holds the whole run. Verify its work as you would a subagent's. Launch further subagents the same way while the week stays past its limit. Only if this task needs this session itself (its browser or connector tools, or a fork of this conversation) retry the Agent call with the prompt's first line reading needs-session: <the reason>; the guard then treats it as over the limit." >&2
      exit 2 ;;
  esac
fi
reset_at=$(fmt_epoch "$over_reset" '%F %T' || echo unknown)
[ -n "$reset_at" ] || reset_at=unknown
wait_s=$((over_reset - now)); [ "$wait_s" -gt 0 ] || wait_s=0
echo "Usage guard: the ${over}; ${opens} at ${reset_at} (in ${wait_s}s). Launch no new subagent and start no new task until then. Everything else still runs: finish, verify, land and record the work already in flight, and resume a stopped subagent (SendMessage) if its task is unfinished. SET A TIMER FOR THE RESET: schedule a wakeup for ${reset_at} (ScheduleWakeup, chaining wakeups of up to 3600s until then, or a one-shot CronCreate), and when it fires retry the refused subagent and go on with the chain. Say where things stand, and end your reply with these two lines, verbatim, so the user can open the guard sooner if they are at their computer, the first for 30 minutes and the second for the rest of the day:
! touch ~/.claude/usage-guard-bypass
! touch ~/.claude/usage-guard-bypass-today" >&2
exit 2
