#!/bin/bash
# Called by "Claude Slash.app" with a ccslash:// URL clicked in the status line:
#   ccslash://<command>/<rex-block-uuid>
# Types /<command> + Return into that Rex pane, i.e. into its Claude Code prompt.
# Any web page can fire a ccslash:// link, so only a closed list of read-only
# commands (plus the /focus view toggle) is accepted, and the pane id must be a bare UUID.
url="$1"
rest="${url#ccslash://}"
cmd="${rest%%/*}"
uuid="${rest#*/}"; uuid="${uuid%%[/?#]*}"

case "$cmd" in
  context|model|usage|cost|status|effort|diff|focus) : ;;
  *) exit 1 ;;
esac
[[ "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || exit 1

REX="${REX_BIN:-$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex}"
[ -x "$REX" ] || REX=$(command -v rex) || exit 1

# Trailing space: it closes Claude Code's autocomplete menu, so Return sends
# the typed command itself. Without it, Return takes the highlighted
# suggestion, and a mouse event can move that highlight: typing /usage then
# ran /team-onboarding, whose description contains "usage".
"$REX" send -b "block:$uuid" "/$cmd " && "$REX" send-key -b "block:$uuid" enter
