#!/usr/bin/env bash
# claude-statusline-burnrate — a Claude Code status line that does the
# weekly-limit math: real rate_limits data, today's share of the week,
# sustainable burn rate, sleep-aware pacing. Every meter color-coded.
#
# Renders:  🦊 Model effort [Fable%] │ 🔋 wk% today%t pace%/d trend │ 🌑 ctx +add/-rem │ 🕛 5h% reset │ 🔬 │ pet
#   🎻/🖋️/🎋/🦊/♊️/⚡️/🧬 = mascot: Opus, Sonnet, Haiku, Fable, Gemini, Flash, GPT
#   │        = dim group separators: model │ weekly │ session │ 5h │ focus │ pet
#   🔋 wk%   = REAL weekly plan usage, straight from rate_limits.seven_day
#             (🔋 -> 🪫 at 70%)
#   🦊 … N%  = Fable's own weekly cap, after the effort, only while on Fable
#             (fetched from the usage endpoint: not in the payload)
#   today%t  = % of TODAY'S share of the weekly glide still available. The
#             ideal burn is a line from 0% at the weekly reset to 100% at the
#             next, drawn over AWAKE hours only: "days" run day-start to
#             day-start (default 2am), and the first SL_SLEEP_HOURS after
#             day-start count for nothing (18h awake = 1 day by default).
#             Today's share = the line's rise between day-start and the coming
#             one (14.3 on a full day); %t = (line@tonight - wk%) / share.
#             100 = the whole share is ahead of you, 0 = you are exactly ON
#             tonight's checkpoint (done for today), negative red = past it,
#             eating tomorrow. Capped at 100 when running behind the line.
#             The weekly % arrives as an INTEGER (1 tick = 7 %t points), so a
#             sub-tick interpolator (see its section) smooths %t between ticks
#             using this session's live cost; re-anchored at every real tick.
#   pace%/d  = sustainable burn in weekly points: (100-wk%) / awake-days-left
#             (clamped >=1 so with <1 day left pace = all that remains). By
#             construction it is tomorrow's envelope if you stop now; constant
#             while you spend exactly at it. Fresh week = 100/7 = 14.3. One
#             decimal below 10, where rounding error starts to matter.
#   trend    = wk% vs the AWAKE-time burn target (% of the week's awake hours
#             elapsed — calendar time would fall ~3.6 pts "behind" every night
#             while asleep). Goal = land at 100% exactly when the week resets.
#             ▲+N red = ahead (will cap early), ▼-N cyan = behind (leaving
#             sub unused), ✓ = ±3.
#   🌑       = tokens in THIS chat's context window, e.g. 52k (resets on /clear
#             or compact); moon and color follow the % of the window
#   +add/-rem= lines changed this session (.cost), shown only once edits exist
#   🕛       = REAL 5-hour plan usage + time until its reset (the clock
#             shows the time elapsed in the window, 🕛 -> 🕔)
#   🔭/🔬    = focus view (/focus) on / off: the big picture only, or every
#             diff under the microscope. Click it to toggle (Rex)
#   pet      = animal of the day; mood = the worst of the meters above
#   Clickable: in a Rex pane, segments are OSC 8 links (see tools/click).
#   Gradient: a drifting rainbow tints the whole line (SL_GRADIENT %, 25).
#
# CADENCE: Claude Code runs this on every event (often while streaming) and,
# with "refreshInterval": N in the statusLine settings, every N seconds even
# when idle. Animations (rainbow drift, pet) advance one frame per render of
# THIS session: each session keeps its own frame counter.
#
# SPEED: every render costs time in every open session, so the script starts
# as few programs as possible (each costs ~5 ms on macOS): one jq pass reads
# the payload AND the clock (now, day-start, weekday), one awk does all the
# weekly math, one grep reads the focus flag, one perl draws the gradient.
# Helpers set the variable R instead of printing into $(...), which would
# fork a subshell each time. ~35 ms a render, against ~130 ms before.
#
# WHY read rate_limits directly: it is the true server-side plan usage. An
# earlier version estimated 5h burn with the `ccusage` npm tool against a p90
# "heavy-block" budget — a proxy that needed node + a background cache and read
# low because of outlier blocks. Once Claude Code exposed rate_limits (v2.1.x)
# that whole machinery was deleted. Its only hard dep is jq; awk, grep and perl
# ship with macOS and Linux; curl (Fable's cap) and python3 (Antigravity) are
# optional. Per-field gotchas are commented at their code sites.

# Numbers with a dot whatever the user's locale: under a French LC_NUMERIC,
# printf '%.0f' 24.6 is "invalid number". Only LC_NUMERIC: LC_ALL=C would make
# ${#s} count bytes and split the model name's characters for the rainbow.
# LC_ALL overrides every LC_*, so it moves down to LANG first.
if [ -n "$LC_ALL" ]; then export LANG="$LC_ALL"; unset LC_ALL; fi
export LC_NUMERIC=C

# ---- tunables ---------------------------------------------------------------
SL_DAY_START="${SL_DAY_START:-2}"      # your "day" flips at this hour (2 = 2am)
SL_SLEEP_HOURS="${SL_SLEEP_HOURS:-6}"  # hours after day-start that count as sleep
case "$SL_DAY_START" in ''|*[!0-9]*) SL_DAY_START=2 ;; esac
case "$SL_SLEEP_HOURS" in ''|*[!0-9]*) SL_SLEEP_HOURS=6 ;; esac
slp=$(( SL_SLEEP_HOURS * 3600 ))       # sleep seconds per day
aday=$(( 86400 - slp ))                # awake seconds per day

CACHE="$HOME/.claude/.cache"; [ -d "$CACHE" ] || mkdir -p "$CACHE" 2>/dev/null

# ---- one jq pass: payload + clock -------------------------------------------
# Every field joined by US (0x1f) and read with IFS=$'\x1f'. NOT tab: tab is
# IFS-whitespace, so `read` would collapse empty fields and misalign everything
# after a missing value (no rate_limits on older CC, no effort...).
# jq also gives the clock, so no `date` is started: now, today's day-start
# (local time, SL_DAY_START o'clock) and the weekday (1 = Monday).
# Also accepts Antigravity's quotas (.quota) and its effort in the model name.
j=$(jq -r --argjson dsh "$SL_DAY_START" '
  def num: if type == "number" then . else null end;
  def rnd: if . == null then "" else (. + 0.5 | floor | tostring) end;
  def str: if . == null then "" else tostring end;
  def is_gemini: (.model.display_name // .model.id // "" | test("gemini"; "i"));
  def is_agy_host: (.product == "antigravity" or .quota != null or (.model.display_name // "" | test("gemini"; "i")));
  def q_5h: if is_gemini then .quota["gemini-5h"] else .quota["3p-5h"] end;
  def q_wk: if is_gemini then .quota["gemini-weekly"] else .quota["3p-weekly"] end;
  now as $now | ($now | localtime) as $lt
  | (.context_window // {}) as $cw
  | ($cw.context_window_size | num) as $sz
  | ($cw.used_percentage | num) as $up
  # total_input_tokens = the tokens of the context window right now (input +
  # cache creation + cache read of the last call). used_percentage is that
  # divided by the window and ROUNDED to an integer, so tokens rebuilt from it
  # move in 2k steps (200k window) or 10k steps (1M). Use the exact count, but
  # only when it agrees with the % (older versions summed the whole session).
  | ($cw.total_input_tokens | num) as $tit
  | (if $up != null then $up
     elif $sz != null and $sz > 0 and $tit != null and $tit <= $sz then $tit / $sz * 100
     elif $sz != null and $sz > 0 and ($cw.used_tokens | num) != null then ($cw.used_tokens | num) / $sz * 100
     else null end) as $pct
  | (if $sz == null or $sz <= 0 or $pct == null then null
     elif $tit != null and $tit > 0 and ($tit / $sz * 100 - $pct | fabs) <= 1 then $tit
     else $pct * $sz / 100 end) as $tok
  | [ (.workspace.project_dir // .workspace.current_dir // .cwd // ""),
      (.model.display_name // .model.id // ""),
      ($pct | rnd),
      ($tok | rnd),
      (.rate_limits.five_hour.used_percentage // (if q_5h.remaining_fraction != null then ((1 - q_5h.remaining_fraction) * 100) else null end) | str),
      (.rate_limits.five_hour.resets_at       // (if q_5h.reset_in_seconds != null then ($now + q_5h.reset_in_seconds | floor) else null end) | str),
      (.rate_limits.seven_day.used_percentage // (if q_wk.remaining_fraction != null then ((1 - q_wk.remaining_fraction) * 100) else null end) | str),
      (.rate_limits.seven_day.resets_at       // (if q_wk.reset_in_seconds != null then ($now + q_wk.reset_in_seconds | floor) else null end) | str),
      (.effort.level // .model.effort // "" | str),
      (.cost.total_lines_added   // 0 | str),
      (.cost.total_lines_removed // 0 | str),
      (.session_id // "" | str),
      (.cost.total_cost_usd | str),
      (if is_agy_host then "1" else "0" end),
      ($now | floor | tostring),
      (($now | floor) - ($lt[3] * 3600 + $lt[4] * 60 + ($lt[5] | floor)) + $dsh * 3600 | tostring),
      ($now | strflocaltime("%u")),
      (.model.display_name // .model.id // "" | ascii_downcase) ] | join("\u001f")' 2>/dev/null)
if [ -z "$j" ]; then  # no jq, or a payload it cannot read: say so, never a blank line
  printf '\e[2m🤖 status line: jq missing or bad payload\e[0m'; exit 0
fi
IFS=$'\x1f' read -r dir model pc ctok r5 r5reset r7 r7reset eff ladd lrem sid cost is_agy now anchor dow mlc <<< "$j"

agyq=""
[ "$is_agy" = "1" ] && agyq=1

# ---- Antigravity quotas, when the payload has no rate_limits -----------------
# Only when the host IS Antigravity (or SL_AGY=1): under Claude Code the
# payload also lacks rate_limits at times (a session's first renders, API-key
# logins), and running `agy` there is wasted, or worse: without its login
# (another HOME), `agy` opens a Google sign-in page in the browser.
# A "stamp" file holds the time of the last fetch: reading it is a builtin,
# where comparing a file's mtime would start `stat` at every render.
if { [ -z "$r5" ] || [ -z "$r7" ]; } && { [ "$is_agy" = "1" ] || [ "${SL_AGY:-0}" = "1" ]; }; then
  AGY="${SL_AGY_BIN:-$(command -v agy 2>/dev/null || echo "$HOME/.local/bin/agy")}"
  if [ -x "$AGY" ] && command -v python3 >/dev/null 2>&1; then
    QCACHE="$CACHE/agy-quota.cache"
    last=0; read -r last 2>/dev/null < "$QCACHE.stamp"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ $(( now - last )) -ge "${SL_AGY_TTL:-180}" ]; then
      printf '%s' "$now" > "$QCACHE.stamp" 2>/dev/null   # claims the refresh: one fetch per TTL
      (
        out=$("$AGY" -p "/usage" 2>/dev/null)
        if [ -n "$out" ]; then
          python3 -c '
import sys, re, datetime
text = sys.stdin.read()
for is_gemini, tag in [(True, "gemini"), (False, "other")]:
    prefix = "Gemini Models" if is_gemini else "Claude and GPT models"
    r5 = ""; r5reset = ""; r7 = ""; r7reset = ""
    for line in text.splitlines():
        if not line.startswith(prefix): continue
        m_wk = re.search(r"Weekly Limit Remaining\s+(\d+)%\s+(\S+)", line)
        if m_wk:
            r7 = str(100 - int(m_wk.group(1)))
            r7reset = str(int(datetime.datetime.fromisoformat(m_wk.group(2).replace("Z", "+00:00")).timestamp()))
        m_5h = re.search(r"Five Hour Limit Remaining\s+(\d+)%\s+(\S+)", line)
        if m_5h:
            r5 = str(100 - int(m_5h.group(1)))
            r5reset = str(int(datetime.datetime.fromisoformat(m_5h.group(2).replace("Z", "+00:00")).timestamp()))
    print(tag, *[v or "-" for v in (r5, r5reset, r7, r7reset)])
' <<< "$out" > "$QCACHE.tmp" 2>/dev/null && mv -f "$QCACHE.tmp" "$QCACHE" 2>/dev/null
        fi
      ) >/dev/null 2>&1 &
    fi
    if [ -f "$QCACHE" ]; then
      model_type="other"; case "$mlc" in *gemini*) model_type="gemini" ;; esac
      while read -r tag qr5 qr5reset qr7 qr7reset; do
        if [ "$tag" = "$model_type" ]; then
          agyq=1
          [ -z "$r5" ] && [ "$qr5" != "-" ] && r5="$qr5"
          [ -z "$r5reset" ] && [ "$qr5reset" != "-" ] && r5reset="$qr5reset"
          [ -z "$r7" ] && [ "$qr7" != "-" ] && r7="$qr7"
          [ -z "$r7reset" ] && [ "$qr7reset" != "-" ] && r7reset="$qr7reset"
        fi
      done < "$QCACHE"
    fi
  fi
fi

if [ -z "$eff" ]; then
  case "$mlc" in
    *\(low\)*)    eff="low" ;;
    *\(medium\)*) eff="medium" ;;
    *\(high\)*)   eff="high" ;;
    *\(xhigh\)*|*\(max\)*) eff="xhigh" ;;
  esac
fi
model="${model%% (*}"

# ---- Fable's own weekly quota ------------------------------------------------
# Fable has a separate weekly cap on top of the plan's, but the status-line
# payload only carries five_hour and seven_day. The cap lives in the usage
# endpoint (/api/oauth/usage) as a limits[] row: kind "weekly_scoped",
# scope.model.display_name "Fable". While the model is Fable, fetch it in the
# background with Claude Code's own OAuth token (macOS keychain, else
# ~/.claude/.credentials.json), cache it SL_FABLE_TTL seconds (default 120),
# and show what the cache holds. SL_FABLE_QUOTA=0 turns it off.
fq=""
case "$mlc" in *fable*)
  if [ "${SL_FABLE_QUOTA:-1}" != "0" ] && [ -z "$agyq" ]; then
    FCACHE="$CACHE/fable-quota.cache"
    last=0; read -r last 2>/dev/null < "$FCACHE.stamp"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ $(( now - last )) -ge "${SL_FABLE_TTL:-120}" ] && command -v curl >/dev/null 2>&1; then
      printf '%s' "$now" > "$FCACHE.stamp" 2>/dev/null   # claims the refresh: one fetch per TTL
      (
        creds=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null \
                || cat "$HOME/.claude/.credentials.json" 2>/dev/null)
        tok=$(printf '%s' "$creds" | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null)
        [ -n "$tok" ] || exit 0
        # The header goes through stdin (-H @-), not argv: any local process
        # can read another one's arguments with ps.
        printf 'Authorization: Bearer %s\n' "$tok" \
        | curl -s -m 8 -H @- -H "anthropic-beta: oauth-2025-04-20" https://api.anthropic.com/api/oauth/usage 2>/dev/null \
        | jq -r 'first(.limits[]? | select(.kind == "weekly_scoped"
                   and (.scope.model.display_name // "" | test("^fable"; "i"))))
                 | [(.percent_precise // .percent), (.resets_at // "" | sub("(\\.[0-9]+)?(\\+00:00|Z)$"; "Z") | fromdateiso8601? // "")]
                 | map(tostring) | join(" ")' > "$FCACHE.tmp" 2>/dev/null \
        && [ -s "$FCACHE.tmp" ] && mv -f "$FCACHE.tmp" "$FCACHE"
        rm -f "$FCACHE.tmp"
      ) >/dev/null 2>&1 &
    fi
    if [ -s "$FCACHE" ]; then
      fqv=""; fqr=""; read -r fqv fqr < "$FCACHE"
      # Ignore a value from a week that has already reset.
      case "$fqv" in ''|*[!0-9.]*) : ;; *)
        case "$fqr" in ''|*[!0-9]*) fqr="" ;; esac
        if [ -z "$fqr" ] || [ "$fqr" -gt "$now" ]; then printf -v fq '%.0f' "$fqv"; fi ;;
      esac
    fi
  fi ;;
esac

DIM=$'\e[2m'; GRN=$'\e[32m'; YEL=$'\e[33m'; ORG=$'\e[38;5;208m'; RED=$'\e[31m'; CYAN=$'\e[36m'; RST=$'\e[0m'; esc=$'\e'

# ---- this session's state: frame counter + sub-tick anchor -----------------
# One small file per session ($CACHE/sl-s-<session id>): "frame u cost rate".
# Per session, not shared: with several sessions open, a shared file made each
# one re-anchor the others at every render (the %t never moved between ticks)
# and their renders all advanced one frame counter (the pet skipped frames).
# Read and written with builtins only. A new session sweeps state files left
# for a week by sessions that ended (and the shared sl-frame / sl-tick of
# earlier versions).
case "$sid" in ''|*[!A-Za-z0-9_-]*) skey="nosid" ;; *) skey="$sid" ;; esac
SF="$CACHE/sl-s-$skey"
fn=""; tu=""; tc=""; tk=""
if [ -f "$SF" ]; then
  read -r fn tu tc tk 2>/dev/null < "$SF"
else
  find "$CACHE" -maxdepth 1 \( -name 'sl-s-*' -mtime +7 -o -name sl-frame -o -name sl-tick \) -delete 2>/dev/null
fi
case "$fn" in ''|*[!0-9]*) fn=0 ;; esac
fn=$(( fn + 1 ))
gk=""; read -r gk 2>/dev/null < "$CACHE/sl-rate"   # $ per weekly point, learnt by all sessions

# Icons that change with the value they show. Every helper below sets R
# rather than printing: $(helper) would fork a subshell (~1 ms each, ~25 a render).
moon() {  # context: the moon fills up, 🌑 empty -> 🌕 full
  local M=("🌑" "🌒" "🌓" "🌔" "🌕") v=$1; [ "$v" -gt 100 ] && v=100; [ "$v" -lt 0 ] && v=0
  R="${M[$(( (v + 12) / 25 ))]}"
}
batt() {  # week: full battery while there is room, flat from 70%
  if [ "$1" -ge 70 ]; then R='🪫'; else R='🔋'; fi
}
clock() {  # 5h: clock of the time elapsed in the window, by half hours (🕛 start -> 🕔 end)
  local C=("🕛" "🕧" "🕐" "🕜" "🕑" "🕝" "🕒" "🕞" "🕓" "🕟" "🕔") el k
  case "$1" in ''|*[!0-9]*) R='🕛'; return ;; esac
  el=$(( 18000 - ($1 - now) )); [ "$el" -lt 0 ] && el=0
  k=$(( (el + 900) / 1800 )); [ "$k" -gt 10 ] && k=10
  R="${C[$k]}"
}

# ---- per-model hue family + per-effort color --------------------------------
# Each model gets its own rainbow: Opus = warm reds/golds, Sonnet = blues,
# Fable = purples/magentas, Haiku = greens, unknown = full rainbow.
case "$mlc" in
  *opus*)   MHUES=(196 202 208 214 220 226 214 208); memoji="🎻" ;;  # opus = a musical work
  *sonnet*) MHUES=(21 27 33 39 45 51 45 39);         memoji="🖋️" ;;  # sonnet = quill
  *fable*)  MHUES=(93 99 135 141 177 201 171 135);   memoji="🦊" ;;  # fable = La Fontaine's fox
  *haiku*)  MHUES=(22 28 34 40 46 82 118 46);        memoji="🎋" ;;  # haiku = bamboo
  *flash*)  MHUES=(32 33 68 74 75 111 75 68);        memoji="⚡️" ;;
  *gpt*)    MHUES=(34 40 46 82 118 82 46 40);        memoji="🧬" ;;
  *gemini*) MHUES=(27 33 39 69 75 99 135 141);       memoji="♊️" ;;
  *)        MHUES=(196 208 226 46 51 33 201 129);    memoji="🤖" ;;
esac
case "$eff" in  # effort tier gets its own color, cool -> hot
  low)       effc=$'\e[38;5;245m' ;;  # grey
  medium)    effc=$'\e[38;5;39m'  ;;  # blue
  high)      effc=$'\e[38;5;214m' ;;  # amber
  xhigh|max) effc=$'\e[38;5;196m' ;;  # red
  *)         effc="$DIM" ;;
esac

rainbow() {  # color each char of $1 with the model's hue family, drifting per frame
  local s="$1" o="" i h n=${#MHUES[@]}
  for (( i=0; i<${#s}; i++ )); do
    h=${MHUES[$(( (i + fn) % n ))]}
    o="${o}${esc}[38;5;${h}m${s:$i:1}"
  done
  R="${o}${RST}"
}

ctxcol() {  # context %: green<20, yellow<40, orange<60, red>=60
  if   [ "$1" -ge 60 ]; then R="$RED"
  elif [ "$1" -ge 40 ]; then R="$ORG"
  elif [ "$1" -ge 20 ]; then R="$YEL"
  else                       R="$GRN"; fi
}
plancol() { # 5h & weekly plan %: green<30, yellow<50, orange<70, red>=70
  if   [ "$1" -ge 70 ]; then R="$RED"
  elif [ "$1" -ge 50 ]; then R="$ORG"
  elif [ "$1" -ge 30 ]; then R="$YEL"
  else                       R="$GRN"; fi
}
todaycol() { # today's envelope: the displayed value IS the fraction of today's
  # allowance still unspent (100 -> 0), so color thresholds read off it directly.
  if   [ "$1" -ge 50 ]; then R="$GRN"   # most of today still ahead
  elif [ "$1" -ge 25 ]; then R="$YEL"   # over half spent
  elif [ "$1" -ge 10 ]; then R="$ORG"   # nearly tapped
  else                       R="$RED"; fi # envelope spent/overdrawn
}
pacecol() { # sustainable %/day vs the ~14%/day even-burn baseline (100%÷7d).
  # Higher pace = more runway left per day = cooler; a low pace means you've
  # overspent and are forced to slow down, so it warms toward red.
  if   [ "$1" -ge 12 ]; then R="$GRN"   # at/above even burn: healthy
  elif [ "$1" -ge 8  ]; then R="$YEL"   # rationing needed
  elif [ "$1" -ge 5  ]; then R="$ORG"   # tight
  else                       R="$RED"; fi # forced hard slowdown
}
# Clickable segments: in a Rex pane, wrap a segment in an OSC 8 link
# ccslash://<command>/<pane uuid>; the "Claude Slash" app (tools/click/install.sh)
# types /<command> into that pane. Elsewhere (no REX_BLOCK) text stays plain.
# SL_CLICK=0 turns it off.
slink() {  # slink <command> <text>
  if [ -n "$REX_BLOCK" ] && [ "${SL_CLICK:-1}" != "0" ]; then
    R="${esc}]8;;ccslash://$1/${REX_BLOCK#block:}${esc}\\$2${esc}]8;;${esc}\\"
  else
    R="$2"
  fi
}
reset_str() {  # unix ts -> "1h41m" / "12m" time remaining
  local rem
  case "$1" in ''|*[!0-9]*) R=""; return ;; esac
  rem=$(( ($1 - now) / 60 )); [ "$rem" -lt 0 ] && rem=0
  if [ "$rem" -ge 60 ]; then R="$(( rem/60 ))h$(( rem%60 ))m"; else R="${rem}m"; fi
}

# ---- context ----------------------------------------------------------------
# Tokens (52k) rather than %; color and moon follow the %. Falls back to the %
# when the payload has no context_window_size.
ctx=""
if [ -n "$pc" ]; then
  cval="${pc}%"
  case "$ctok" in ''|*[!0-9]*) : ;; *)
    if   [ "$ctok" -ge 999500 ]; then m=$(( (ctok + 50000) / 100000 )); cval="$(( m / 10 )).$(( m % 10 ))M"
    elif [ "$ctok" -ge 1000 ];   then cval="$(( (ctok + 500) / 1000 ))k"
    else                              cval="$ctok"; fi ;;
  esac
  ctxcol "$pc"; c="$R"; moon "$pc"
  slink context "${c}${R} ${cval}${RST}"; ctx="$R"
fi

# ---- 5-hour plan usage (real, from rate_limits) ---------------------------
burn=""; p5=""
if [ -n "$r5" ]; then
  printf -v p5 '%.0f' "$r5" 2>/dev/null
  case "$p5" in ''|*[!0-9-]*) p5="" ;; esac
fi
if [ -n "$p5" ]; then
  plancol "$p5"; c="$R"; clock "$r5reset"
  burn="${c}${R} ${p5}%${RST}"
  reset_str "$r5reset"; [ -n "$R" ] && burn="${burn} ${DIM}${R}${RST}"
  slink usage "$burn"; burn="$R"
fi

# ---- weekly (7-day) plan: sub-tick interpolation + glide gauge + pace + trend
# SUB-TICK INTERPOLATION. The payload's weekly used% is an INTEGER, so %t would
# only move in 7-point jumps (1 wk-pt = 7% of a 14.3-pt daily share). Between
# ticks, estimate the fraction of the next point already burned from THIS
# session's live cost (total_cost_usd, penny precision), divided by a
# dollars-per-weekly-point rate that self-calibrates: each tick landing inside
# one session yields a measured $-delta sample, folded in by EMA (seeded $4.50,
# clamped 1..20) and shared by all sessions ($CACHE/sl-rate).
# Anchored to ground truth at EVERY tick, so drift is bounded by one point.
# Blind spots (other sessions, other machines, claude.ai) only make it
# UNDER-estimate — shows a touch more left than reality until the next tick.
#
# AWAKE-TIME MODEL. The day runs day-start->day-start and the first
# SL_SLEEP_HOURS after day-start are sleep, so ALL the budget math counts AWAKE
# seconds only. awake(a,b) walks day by day; sleep = the first `slp` seconds of
# each such day.
# Today gauge %t: the ideal burn is a LINE over the week's awake hours, 0% at
# the last reset -> 100% at the next (a reset that lands inside sleep => the
# line really ends at the surrounding day-start). Tonight's checkpoint = the
# line's value at the coming day-start; today's share = its rise since the
# last one (14.3 on a full day).
#   %t = (checkpoint - used) / share * 100
# 100 = the whole share ahead, 0 = exactly ON tonight's checkpoint, negative
# red = past it (eating tomorrow); capped at 100 when behind the line.
# pace = (100-used) / awake-days-left = sustainable %/day from this moment
# (clamped >=1 day: with <1 day left, spendable = all that remains).
# trend = used% minus the same line at NOW: ahead/behind in weekly points.
# Positive = burning faster than the even awake-glide (caps early);
# negative = slower (would end the week with unused credits).
# Everything but the interpolation derives from the live payload, so every
# machine shows the identical number. One awk does it all.
week=""; today=""; pace=""; trend=""; p7=""
if [ -n "$r7" ]; then
  printf -v p7 '%.0f' "$r7" 2>/dev/null
  case "$p7" in ''|*[!0-9-]*) p7="" ;; esac
fi
if [ -n "$p7" ]; then
  plancol "$p7"; c="$R"; batt "$p7"
  week="${c}${R} ${p7}%${RST}"
  # start of the current day: anchor (today's day-start) lies in the future
  # before day-start o'clock -> step back one day
  ds=$anchor; [ "$now" -lt "$anchor" ] && ds=$(( anchor - 86400 ))
  case "$r7reset" in ''|*[!0-9]*) r7reset=0 ;; esac
  hc=0; case "$cost" in ''|*[!0-9.]*) : ;; *) hc=1 ;; esac
  tv=$(awk -v used="$r7" -v c="$cost" -v hc="$hc" -v tu="$tu" -v tc="$tc" -v tk="$tk" -v gk="$gk" \
           -v ds="$ds" -v reset="$r7reset" -v now="$now" -v A="$anchor" -v slp="$slp" -v aday="$aday" '
    function awake(a, b,   s, t, x, de, se, as) {  # awake seconds in [a,b)
      s = 0; t = a
      while (t < b) {
        x = (t - A) % 86400; if (x < 0) x += 86400  # position in the day
        de = t + (86400 - x)                        # next day-start
        se = (b < de) ? b : de                      # end of this segment
        as = t + ((x < slp) ? slp - x : 0)          # asleep? skip to wake
        if (as < se) s += se - as
        t = de
      }
      return s
    }
    BEGIN{
      # -- sub-tick: A = re-anchor, C = re-anchor after calibrating, F = fraction
      kind = "N"; fr = 0
      k = tk + 0; if (k < 1 || k > 20) { k = gk + 0; if (k < 1 || k > 20) k = 4.5 }
      if (hc) {
        if (tu == "" || used + 0 != tu + 0 || c + 0 < tc + 0) {
          # tick / first render / weekly reset / cost restarted: re-anchor here.
          # Calibrate only on a clean +1 tick, sane $ range.
          kind = "A"
          if (tu != "" && used + 0 == tu + 1 && c - tc > 0.5 && c - tc < 40) { k = 0.5*k + 0.5*(c - tc); kind = "C" }
          tu = used; tc = c
        } else {
          fr = (c - tc) / k; if (fr < 0) fr = 0; if (fr > 0.95) fr = 0.95
          kind = "F"
        }
      }
      fv = "NA"; pv = "NA"; dfv = "NA"
      ws = reset - 604800
      aw = (reset > now && A > 0) ? awake(ws, reset) : 0
      if (aw > 0) {
        rem = 100 - used; if (rem < 0) rem = 0
        d = awake(now, reset) / aday; if (d < 1) d = 1  # awake-days left
        pr = rem / d
        pv = (pr < 10) ? sprintf("%.1f", pr) : sprintf("%.0f", pr)
        de = ds + 86400; if (de > reset) de = reset   # day ends: next day-start/reset
        d0 = ds; if (d0 < ws) d0 = ws                 # day start clamped to week
        ckpt  = awake(ws, de) / aw * 100              # the line at tonight
        share = ckpt - awake(ws, d0) / aw * 100       # todays slice of the line
        if (share > 0.1) {
          # used + fr: integer weekly % plus the sub-tick interpolation, so
          # %t moves ~1 point per ~$0.65 instead of 7-point jumps per tick
          f = (ckpt - (used + fr)) / share * 100
          if (f > 100) f = 100                        # behind the line: capped
          fv = sprintf("%.0f", f)
        }
        # trend: same line evaluated at NOW (awake-aware — calendar time would
        # fall ~3.6 pts "behind" every night while asleep)
        e = awake(ws, now) / aw * 100
        if (e < 0) e = 0; if (e > 100) e = 100
        dfv = sprintf("%.0f", used - e)
      }
      printf "%s %s %.4f %.2f %s %s %s\n", kind, (tu == "" ? "-" : tu), tc, k, fv, pv, dfv
    }' 2>/dev/null)
  kind=""; ntu=""; ntc=""; ntk=""; tfrac=""; pv=""; df=""
  read -r kind ntu ntc ntk tfrac pv df <<< "$tv"
  case "$kind" in
    A|C) tu="$ntu"; tc="$ntc"; tk="$ntk"
         [ "$kind" = "C" ] && printf '%s\n' "$ntk" > "$CACHE/sl-rate" 2>/dev/null ;;
  esac
  case "$tfrac" in ''|NA|*[!0-9-]*) : ;; *) todaycol "$tfrac"; today="${R}${tfrac}%t${RST}" ;; esac
  # pacecol needs an integer: strip any decimal before comparing
  case "$pv" in ''|NA|*[!0-9.]*) : ;; *) pacecol "${pv%.*}"; pace="${R}${pv}%/d${RST}" ;; esac
  case "$df" in ''|NA|*[!0-9-]*) : ;; *)
    if   [ "$df" -ge 3 ];  then trend="${RED}▲+${df}${RST}"   # overspending
    elif [ "$df" -le -3 ]; then trend="${CYAN}▼${df}${RST}"   # underspending
    else                        trend="${GRN}✓${RST}"          # on track ±3
    fi ;;
  esac
fi
printf '%s %s %s %s\n' "$fn" "$tu" "$tc" "$tk" > "$SF" 2>/dev/null

# ---- lines changed this session (only if there were edits) ----------------
lines=""
if [ "${ladd:-0}" -gt 0 ] 2>/dev/null || [ "${lrem:-0}" -gt 0 ] 2>/dev/null; then
  lines="${GRN}+${ladd}${RST}/${RED}-${lrem}${RST}"
fi

# ---- companion pet (animated; reacts to the worst meter) ------------------
# Frames advance once per render of this session, so the pet is lively while
# Claude is working. Mood = worst of context / 5h / weekly / Fable usage.
stress=0
for v in "$pc" "$p5" "$p7" "$fq"; do
  case "$v" in ''|*[!0-9]*) : ;; *) [ "$v" -gt "$stress" ] && stress="$v" ;; esac
done
# 8 frames; the effect char is always present, so every single render visibly moves.
i=$(( fn % 8 ))
# Animal of the day (Mon -> Sun); the effects around it tell its mood.
ANIMALS=("🐱" "🦔" "🐼" "🦉" "🐧" "🐢" "🐙")
case "$dow" in [1-7]) : ;; *) dow=1 ;; esac
animal="${ANIMALS[$(( dow - 1 ))]}"
if   [ "$stress" -ge 70 ]; then a=("🔥" "💢" "💥" "🔥" "💢" "💥" "🔥" "💢")   # panic
elif [ "$stress" -ge 50 ]; then a=("💦" "°" "💦" "∘" "💦" "°" "💦" "∘")       # stressed
elif [ "$stress" -ge 30 ]; then a=("·" "‥" "…" "‥" "·" "‥" "…" "‥")           # alert
else                            a=("♪" "♫" "♬" "♪" "♫" "♬" "♫" "♪")           # calm
fi
pet="${animal}${DIM}${a[$i]}${RST}"

# ---- focus view (/focus): 🔭 on = only prompt, summary, reply; 🔬 off ------
# Claude Code's rule: a "viewMode" in the settings decides ("focus" = on), the
# most specific file winning (user < project < local); without one, /focus's
# own flag "briefTranscript" in ~/.claude.json. Neither is in the payload.
# One grep reads them all, in that order: the last viewMode it prints wins.
focus=""
if [ "${SL_FOCUS:-1}" != "0" ]; then
  cfgdir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  files=("$cfgdir/settings.json")
  [ -n "$dir" ] && files+=("$dir/.claude/settings.json" "$dir/.claude/settings.local.json")
  files+=("${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json")
  # The answer is cached per session (the files depend on its project) and
  # read again only once one of them is not strictly older than the cache
  # (`-nt` is a builtin: no stat). Strictly: a file written in the same second
  # as the cache is re-read at the next render.
  FOC="$SF.focus"; fo=""
  if [ -f "$FOC" ]; then
    fo=x
    # the folders too: deleting a settings file changes only its folder's date
    for f in "${files[@]}" "$cfgdir" ${dir:+"$dir/.claude"}; do [ -e "$f" ] && ! [ "$FOC" -nt "$f" ] && { fo=""; break; }; done
    [ -n "$fo" ] && { fo=""; read -r fo 2>/dev/null < "$FOC"; }
  fi
  case "$fo" in on|off) : ;; *)
    vm=""; bt=""
    while IFS= read -r l; do
      case "$l" in
        *viewMode*) l="${l##*:}"; l="${l//[[:space:]\"]/}"; vm="$l" ;;
        *briefTranscript*true*) bt=1 ;;
      esac
    done <<< "$(grep -hsoE '"viewMode"[[:space:]]*:[[:space:]]*"[A-Za-z]*"|"briefTranscript"[[:space:]]*:[[:space:]]*true' "${files[@]}" 2>/dev/null)"
    if [ "$vm" = "focus" ] || { [ -z "$vm" ] && [ -n "$bt" ]; }; then fo=on; else fo=off; fi
    printf '%s\n' "$fo" > "$FOC" 2>/dev/null ;;
  esac
  if [ "$fo" = on ]; then slink focus "🔭"; else slink focus "🔬"; fi
  focus="$R"
fi

# ---- assemble: logical groups joined by dim │ separators -------------------
#   🦊 Model effort │ 🔋 wk today pace trend │ 🌑 ctx +/-lines │ 🕛 5h reset │ 🔬 │ pet
# Group 1 = model, 2 = weekly plan, 3 = this session, 4 = 5h window.
# Empty groups vanish along with their separator, so the line never shows a
# dangling │ when a data source is missing (old CC version, no edits yet...).
SEP=" ${DIM}│${RST} "
g1=""
if [ -n "$model" ]; then
  rainbow "$model"; slink model "${memoji} ${R}"; g1="$R"
  [ -n "$eff" ] && { slink effort "${effc}${eff}${RST}"; g1="${g1} ${R}"; }
fi
# Fable's own weekly cap, right after the effort: the model's 🦊 already names it
if [ -n "$fq" ]; then plancol "$fq"; slink usage "${R}${fq}%${RST}"; g1="${g1:+${g1} }${R}"; fi
g2="${week}"
[ -n "$today" ] && g2="${g2:+${g2} }${today}"
[ -n "$pace" ]  && g2="${g2:+${g2} }${pace}"
[ -n "$trend" ] && g2="${g2:+${g2} }${trend}"
[ -n "$g2" ] && { slink usage "$g2"; g2="$R"; }
g3="${ctx}"
[ -n "$lines" ] && g3="${g3:+${g3} }${lines}"
g4="${burn}"
out=""
for g in "$g1" "$g2" "$g3" "$g4" "$focus" "$pet"; do
  [ -n "$g" ] && out="${out:+${out}${SEP}}${g}"
done

# ---- whole-line gradient ----------------------------------------------------
# A rainbow sweeps the whole line, drifting one step per render, and is mixed
# into every colored character at SL_GRADIENT % (default 25): each meter keeps
# its own color, tinted by where it sits on the line. Dim text (separators, the
# pet's mood) takes the gradient at twice that weight and stays dim; text with
# no color of its own is left alone (it must work on light and dark themes).
# OSC 8 links pass through. Needs perl (always on macOS); SL_GRADIENT=0 = off.
SL_GRADIENT="${SL_GRADIENT:-25}"
if [ "$SL_GRADIENT" != "0" ] && [ -n "$out" ]; then
  g=$(printf '%s' "$out" | SL_G="$SL_GRADIENT" SL_FN="$fn" perl -CS -e '
    use strict; use warnings;
    my $w = ($ENV{SL_G} // 25) / 100; $w = 1 if $w > 1; $w = 0 if $w < 0;
    my $wd = $w * 2 > 1 ? 1 : $w * 2;
    my $fn = $ENV{SL_FN} // 0;
    local $/; my $s = <STDIN>; $s = "" unless defined $s;
    my @tok;
    while ($s =~ /\G(\e\][^\e\a]*(?:\e\\|\a)|\e\[[0-9;]*m|\X)/gcs) { push @tok, $1 }
    my $n = grep { !/^\e/ } @tok; $n ||= 1;
    my @c16 = ([0,0,0],[230,80,75],[90,200,110],[225,190,70],[70,130,230],[200,100,210],[70,195,210],[200,200,200],
               [127,127,127],[255,95,95],[95,255,95],[255,255,95],[95,135,255],[255,95,255],[95,255,255],[255,255,255]);
    sub c256 { my $c = shift; return $c16[$c] if $c < 16;
      if ($c < 232) { $c -= 16; my @v = (0,95,135,175,215,255); return [$v[int($c/36)], $v[int($c/6)%6], $v[$c%6]] }
      my $g = 8 + 10 * ($c - 232); return [$g,$g,$g] }
    sub grad { my $h = shift; $h -= 360 * int($h / 360); $h += 360 if $h < 0;
      my ($sat, $val) = (0.75, 1.0); my $c = $val * $sat; my $x = $c * (1 - abs((($h / 60) % 2) + ($h / 60 - int($h / 60)) - 1)); my $m = $val - $c;
      my @r = $h < 60 ? ($c,$x,0) : $h < 120 ? ($x,$c,0) : $h < 180 ? (0,$c,$x) : $h < 240 ? (0,$x,$c) : $h < 300 ? ($x,0,$c) : ($c,0,$x);
      return [map { int(($_ + $m) * 255 + 0.5) } @r] }
    my ($fg, $dim, $set, $i) = (undef, 0, 0, 0); my $o = "";
    for my $t (@tok) {
      if ($t =~ /^\e\]/) { $o .= $t; next }
      if ($t =~ /^\e\[([0-9;]*)m$/) {
        $o .= $t; my @p = split /;/, $1; @p = (0) unless @p;
        while (@p) { my $q = shift @p; $q = 0 if $q eq "";
          if    ($q == 0)  { ($fg, $dim, $set) = (undef, 0, 0) }
          elsif ($q == 2)  { $dim = 1 } elsif ($q == 22) { $dim = 0 }
          elsif ($q >= 30 && $q <= 37) { $fg = $c16[$q - 30] }
          elsif ($q >= 90 && $q <= 97) { $fg = $c16[$q - 82] }
          elsif ($q == 39) { $fg = undef }
          elsif ($q == 38 && @p && $p[0] == 5) { shift @p; $fg = c256(shift(@p) // 7) }
          elsif ($q == 38 && @p && $p[0] == 2) { shift @p; $fg = [map { shift(@p) // 0 } 1..3] } }
        next }
      my $g = grad(300 * $i / $n + 15 * $fn); $i++;
      if ($t =~ /^\s$/) { $o .= $t; next }
      my $a = defined $fg ? $w : $dim ? $wd : -1;
      if ($a < 0) { if ($set) { $o .= "\e[39m"; $set = 0 } $o .= $t; next }
      my $base = defined $fg ? $fg : [140,140,140];
      my @m = map { int($base->[$_] * (1 - $a) + $g->[$_] * $a + 0.5) } 0..2;
      $o .= "\e[38;2;$m[0];$m[1];$m[2]m$t"; $set = 1 }
    print $o;' 2>/dev/null) && [ -n "$g" ] && out="$g"
fi
printf '%s' "$out"
