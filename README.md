<div align="center">

# claude-statusline-burnrate

**Stop opening `/usage`. It's all right there.**

![bash](https://img.shields.io/badge/bash-3.2%2B-4EAA25?logo=gnubash&logoColor=white)
![deps](https://img.shields.io/badge/deps-jq-blue)
![platform](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)
![license](https://img.shields.io/badge/license-MIT-green)

![every stat explained](assets/infographic-clean.png)

</div>

Real server-side `rate_limits` — the same numbers `/usage` shows — answers what you actually want: **am I ok, and how hard can I push?** Pure bash + jq. No node, no daemons, no estimates. On Fable it also shows Fable's own weekly cap, and the context meter counts tokens (`52k`) rather than a percentage.

The pacing math counts awake hours, so the trend doesn't fall "behind" every night while you sleep.

## Install

Needs `jq` and Claude Code v2.1+. The rest is optional:

| For | Needs |
|---|---|
| Fable's own weekly cap | `curl`, and Claude Code's login token (macOS keychain, else `~/.claude/.credentials.json`) |
| Quotas under Antigravity (`agy`) | `python3` and the `agy` CLI |
| Clickable segments | macOS, the Rex terminal and a clone of this repo ([below](#clickable-segments-macos--rex)) |

**Easiest** — you already have an AI open. Paste this into Claude Code:

```text
Install the status line from github.com/basedpolymer/claude-statusline-burnrate: download
https://raw.githubusercontent.com/basedpolymer/claude-statusline-burnrate/main/statusline.sh
to ~/.claude/statusline.sh, chmod +x it, then set statusLine to
{"type":"command","command":"~/.claude/statusline.sh"} in ~/.claude/settings.json
without touching my other settings.
```

**By hand** — two commands:

```bash
curl -fsSL https://raw.githubusercontent.com/basedpolymer/claude-statusline-burnrate/main/statusline.sh -o ~/.claude/statusline.sh
chmod +x ~/.claude/statusline.sh
```

Then add to `~/.claude/settings.json`:

```json
{
  "statusLine": { "type": "command", "command": "~/.claude/statusline.sh" }
}
```

Open a new session. That's it.

## Try it first

```bash
git clone https://github.com/basedpolymer/claude-statusline-burnrate && cd claude-statusline-burnrate
./demo.sh          # the four states below, fake data
./demo.sh --live   # animated
```

![states](assets/states.png)

## Tweak

| Variable | Default | |
|---|---|---|
| `SL_DAY_START` | `2` | Hour your day flips (2 = 2am) |
| `SL_SLEEP_HOURS` | `6` | Hours after that spent asleep — zero-weight in the pacing math |
| `SL_FABLE_QUOTA` | `1` | While on Fable, show its own weekly cap after the effort (`🦊 Fable 5.2 high 87%`). The payload doesn't carry it, so it comes from the usage endpoint, using Claude Code's own login token; `0` turns this off |
| `SL_FABLE_TTL` | `120` | Seconds between two reads of that endpoint, done in the background |
| `SL_CLICK` | `1` | Clickable segments (see below); `0` turns them off |
| `SL_GRADIENT` | `25` | Weight in % of the rainbow that sweeps the whole line and tints every colored item (dim separators take twice as much); `0` turns it off. Needs perl |
| `SL_AGY_BIN` | `agy` on the `PATH`, else `~/.local/bin/agy` | Antigravity CLI: when the payload has no `rate_limits` (Antigravity, Gemini models), the 5h and weekly meters come from its `/usage`, read in the background |
| `SL_AGY_TTL` | `180` | Seconds between two of those reads |

### Clickable segments (macOS + Rex)

In a Rex pane, segments are links that type a slash command into that pane's Claude Code: model → `/model`, effort → `/effort`, 🧠 context → `/context`, weekly and 5h meters → `/usage`, 🔭/🔬 → `/focus` (focus view on/off: only your prompt, the summary and the reply; set `SL_FOCUS=0` to hide it). From a clone of this repo, run `tools/click/install.sh` once: it builds `~/Applications/Claude Slash.app`, the handler of the `ccslash://` links. Any page can fire such a link, so the handler only accepts that closed list of commands. It types `/command ` with a trailing space, which closes Claude Code's suggestion menu: Return then runs that command, never another suggestion. Outside Rex the line stays plain text.

Colors, thresholds, mascots, live meter icons (battery, moon, clock), animal of the day: each is a short `case` block in ~500 lines of commented bash. `tools/make-images.sh` rebuilds the images above. Make it yours.

---

A ⭐ helps the next dev find it before a rate-limit panic.

MIT
