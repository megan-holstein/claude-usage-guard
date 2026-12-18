#!/bin/sh
# Status line: shows the plan's usage and records the JSON for guard.sh.
#   pro, max: `max · 5h NN% (resets Mon 1:00 AM) · 7d NN% (resets Mon 1:00 AM)`
#   ultra:    `ultra · 7d NN% (resets Mon 1:00 AM) · day N/7 · today NN% of
#             NN% budget used`, the last two in percent of the week; yellow at daily_warn and red at the
#             daily limit or at 100% (over budget), whichever comes first,
#             each a percentage of the day's budget. With daily=off the red
#             still shows at 100%.
# On ultra it also records the week's usage when each day begins, and its own
# latest reading (config.sh).
# While the user's bypass is open it appends `· guard open until HH:MM`.
# Claude Code sends no rate_limits until a session's first API response, so a
# new window keeps the figure the last reading recorded (from any session; the
# windows are account-wide) and shows that instead of `?`. A window that has
# reset since is ignored, here and in pace.jq.
input=$(cat)
# record_context: writes this session's context-window reading to
# ~/.cache/claude-context/<session_id>.json (CONTEXT_GAUGE_DIR overrides the
# folder), one line of JSON, for hooks that tell the session how full its
# window is. Claude Code gives that figure to the status line alone. A failure
# here never reaches the status line.
record_context() {
  _dir=${CONTEXT_GAUGE_DIR:-$HOME/.cache/claude-context}
  _r=$(printf '%s' "$input" | jq -r '
    select((.session_id | type) == "string" and (.session_id | test("^[A-Za-z0-9_-]+$")))
    | .session_id,
      ({used_percentage: .context_window.used_percentage,
        context_window_size: .context_window.context_window_size,
        total_input_tokens: .context_window.total_input_tokens,
        at: (now | floor)} | tojson)') || return 0
  _sid=${_r%%"
"*} _json=${_r#*"
"}
  [ -n "$_sid" ] && [ "$_sid" != "$_json" ] || return 0
  mkdir -p "$_dir" && printf '%s\n' "$_json" > "$_dir/$_sid.json.$$" && mv "$_dir/$_sid.json.$$" "$_dir/$_sid.json"
}
( record_context ) >/dev/null 2>&1 || true
f="$HOME/.claude/usage-guard.json"
fresh=0
if printf '%s' "$input" | jq -e '.rate_limits | type == "object"' >/dev/null 2>&1; then
  printf '%s' "$input" > "$f" && fresh=1
fi
# shellcheck source=config.sh
. "$(dirname "$0")/config.sh"
# open_note: the bypass suffix, or nothing while the guard is closed.
open_note() { _b=$(bypass_ends); [ -n "$_b" ] && printf ' · guard open until %s' "$(fmt_epoch "$_b" %H:%M)"; return 0; }
pct() { jq -r --argjson now "$(date +%s)" ".rate_limits.$1 | select((.resets_at // 0) > \$now) | .used_percentage // empty | floor" "$f" 2>/dev/null; }
# resets <window>: ` (resets Mon 1:00 AM)`, the window's next reset in local
# time with no leading zero on the hour, or nothing when no reading of a window
# still running is recorded.
resets() {
  _r=$(jq -r --argjson now "$(date +%s)" ".rate_limits.$1.resets_at | numbers | select(. > \$now) | floor" "$f" 2>/dev/null)
  [ -n "$_r" ] || return 0
  _t=$(fmt_epoch "$_r" '%a %I:%M %p') || return 0
  printf ' (resets %s)' "$(printf '%s' "$_t" | sed 's/ 0/ /')"
}
if [ "$plan" != ultra ]; then
  h5=$(pct five_hour) d7=$(pct seven_day)
  printf '%s · 5h %s%%%s · 7d %s%%%s%s' "$plan" "${h5:-?}" "$(resets five_hour)" "${d7:-?}" "$(resets seven_day)" "$(open_note)"
  exit 0
fi
p=$(pace "$f" '"\(.day_start) \(.used) \(.day) \(.today|floor) \(.budget|round) \(.spent|round) \(.baseline)"')
[ -n "$p" ] || { printf 'ultra · 7d ?%s' "$(open_note)"; exit 0; }
# shellcheck disable=SC2086  # split the space-separated fields on purpose
set -- $p
day_start=$1 used=$2 day=$3 today=$4 budget=$5 spent=$6 baseline=$7
_bd=0; [ -r "$daystate" ] && read -r _bd _ < "$daystate"
if [ "$_bd" != "$day_start" ]; then
  printf '%s %s\n' "$day_start" "$baseline" > "$daystate.$$" && mv "$daystate.$$" "$daystate"
fi
# Only a fresh reading moves the last-reading time; a recorded one is already there.
[ "$fresh" = 1 ] && { printf '%s %s\n' "$(date +%s)" "$used" > "$lastread.$$" && mv "$lastread.$$" "$lastread"; }
warn=$(conf_get daily_warn 75) red=$(conf_get daily 90) color=""
# Red marks an over-budget day even when the daily guard is off or set above 100.
{ [ "$red" = off ] || [ "$red" -gt 100 ]; } && red=100
[ "$warn" != off ] && [ "$today" -ge "$warn" ] && color='\033[33m'
[ "$today" -ge "$red" ] && color='\033[31m'
if [ "$budget" -gt 0 ]; then msg="today ${spent}% of ${budget}% budget used"; else msg="no budget left today"; fi
# shellcheck disable=SC2059  # $color holds an escape sequence the format must interpret
printf "ultra · 7d %s%%%s · day %s/7 · ${color}%s" "${used%.*}" "$(resets seven_day)" "$day" "$msg"
[ -n "$color" ] && printf '\033[0m'
printf '%s' "$(open_note)"
exit 0
