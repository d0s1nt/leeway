# Changelog

## Unreleased

- Antigravity names the models under each group's bars ("Models: Claude Opus
  5.5, Claude Sonnet 5.5"), since every model in a group shares its limits. Hover
  for the full list. Agents get it as `group_models`.
- Releases can be signed with a Developer ID and notarized by Apple, so Leeway
  opens normally on first launch with no Open Anyway step. The release workflow
  does this when the repository has the signing secrets, and otherwise ad-hoc
  signs as before. A notarized release must pass macOS's own download check
  before it's published, and its Homebrew cask drops the Open Anyway note.
- The release notes' install step now describes Open Anyway, not right-click >
  Open, which macOS 15 no longer offers.

## 1.4.2

- When a tool would be full well before it resets at the pace so far, an orange
  line under its bar says when: "At this pace, full in 2h 59m (Sat 5 Dec at
  16:23)". It used to be only in the hover text. It waits until a quarter of the
  window has gone, and isn't shown on old figures.
- Grok and Grok Bot, sharing one allowance, are one section ("Grok · Grok Bot")
  instead of two identical ones. Each keeps its own section if they stop sharing
  or Grok's check fails.
- Limit Alerts send one notification for a shared allowance, naming both tools,
  instead of one from each.
- Muse: its full allowance is labelled "Weekly" (or "Usage window" for a short
  one), not "Subscription", and keeps its weekly history. The plan no longer says
  "No subscription" from a flag Muse's sign-in doesn't keep current. A new "no
  allowance" reply from Muse gets a plain note.
- Bought usage. Claude's extra usage shows as a spend row against its monthly
  limit, in your account's currency (or a note when it has no limit). Codex credits
  and Grok and Grok Bot prepaid balances count too. A tool that's full but has
  bought usage left says "paying · 120 credits left" (or the amount spent) and
  counts as usable, rather than "full".
- A tool that's full with nothing bought shows "Need it sooner? Buy more usage" in
  its section, opening the vendor's own page (Claude, Codex, Grok, Grok Bot).
- Agents see `paid_balance`, and spend rows carry `spend_amount`, `cap_amount` and
  `currency`. `spend_usd` and `cap_usd` now appear only for USD amounts.

## 1.4.1

- Grok: works again with the unified Grok CLI (2.0 and later, signed in through
  Cursor), which replaced the call Leeway asked for usage and left the row saying
  the sign-in had expired. Leeway now asks for the same figures the CLI's /usage
  screen shows, with no sign-in step; older CLIs still work as before. The row shows
  your plan (for example "Ultra") and says when on-demand use has no cap.
- Grok and Grok Bot now share one allowance. When both report the same reset, both
  rows show the newer figure, so Grok Bot's no longer waits for the app to be
  opened, and the menu bar's average and fullest count that allowance once. Agents
  see `shared_with: "grok"` on Grok Bot.
- A full allowance with uncapped on-demand use counts as "paying on-demand", not
  full. Agents see `on_demand_uncapped`.
- Grok Bot shows the unified plan's name when it has one.
- An agent asking for a tool Leeway doesn't know is now told every valid name,
  Antigravity included.

## 1.4.0

- Settings › Menu Bar Shows: the next tool to use (as before), the fullest tool, the
  average of every tool's figure, one tool you choose, or every tool. The average
  names any full tool beside it ("· 1 full"), since an average would hide it.
  Hovering the menu bar says which tool the figure is and why. It replaces the
  Compact Menu Bar setting, which is kept as the choice between one figure and
  every tool.
- Antigravity's second group is labelled "Claude/GPT" rather than "Claude", so it
  isn't mistaken for your Claude plan; hovering a row names its model group.
- Before a tool's first week has finished, one line at the bottom of the menu says
  when past weeks appear, rather than a "shown from" row under each tool.

## 1.3.0

- Antigravity: weekly and 5-hour limits for its Gemini models and for its Claude
  and GPT models, from the Antigravity CLI's own `agy -p /usage` (no model call, no
  conversation, and Leeway doesn't read its sign-in). Checked at most every 15
  minutes, since it starts the CLI. A 5-hour limit shows once something's used in
  it. The tool counts as usable while either group has room.

- Settings › Tools: a tick for each AI tool. Untick one and Leeway stops checking it
  altogether: it doesn't read the tool's sign-in or ask its service, leaves it out
  of the menu and the menu bar, sends no alerts for it, and tells agents it's
  turned off (status `turned_off`) rather than giving figures.

## 1.2.2

- Past weeks show from the start: until a week has finished, the row under each
  allowance says when the first one will show, rather than being missing.
- Codex's weeks from before Leeway was installed are filled in once from Codex's
  own logs (`~/.codex/sessions`: only the percentages and reset times are kept).
  They're marked as from the logs in the tooltip and for agents.
- With a single past week, the row says what it reached rather than what it
  "usually" reaches.
- Fixed: when an allowance was reset early (Codex does after a plan change), the
  old week was merged into the new one and lost. It's now kept, ending where the
  new week began.

## 1.2.1

- Fixed: usage history could record a new week at 100% when, right after the
  reset, the vendor still sent last week's figure with the new week's reset time
  (seen with Codex). A clear drop within a period now replaces the recorded figure.
- Muse's row is labelled "Subscription" rather than a cut-off "Subscription win…".
  Any label too long for its column is shown whole in the row's tooltip.

## 1.2.0

- Usage history: under each weekly allowance, how high it got in each of the last
  six weeks, this week so far, and what it usually reaches (daily and monthly
  allowances by day or month). Recorded only on this Mac while Leeway runs, as
  percentages and dates; Settings › Usage History turns it off and deletes it.
- For agents: a third MCP tool, `get_usage_history`, with up to 26 periods per
  allowance and the average peak; `--history` prints the same.
- Homebrew: `brew install --cask d0s1nt/leeway/leeway` after tapping and trusting
  the tap (see Install). Each release updates the cask.
- Build: GitHub Actions are pinned to exact commits (checkout 7.0.1, build
  provenance 4.2.2, on Node 24), and Dependabot proposes updates monthly.

## 1.1.0

Codex, Muse Code, Grok Build and Claude Code reviewed 1.0.0 independently; every
bug below was confirmed in the code first.

- Old figures are shown as old: a grey "55% used · 2h old" instead of an orange
  "stale", and they're never preferred over current figures as the menu bar's pick or
  `best_available`'s choice. When the menu bar's pick is old, it says "· old".
- Grok Bot: while the app is closed or its reading has expired, clicking the row
  opens Grok Bot, which updates it.
- The arrow keys reach rows that open something, and Return opens them.
- On a first run, Leeway says what the keychain prompt is before macOS shows it. It
  keeps Claude Code's sign-in in memory for up to an hour, so it asks the keychain far
  less often, and an unanswered prompt holds up a timed refresh for 20 seconds rather
  than five minutes.
- "resetting…" instead of "back in now" in the minutes around a reset.
- Warning text is a darker orange in light mode, so it's readable at small sizes.
  Large on-demand amounts are shortened ("$1.2k/$5k") rather than overlapping the
  percentage.
- Refresh Now is greyed out while offline, and starting offline no longer shows an
  error on every row.
- For agents: while the menu bar app runs, the MCP server and `--json` answer from
  its figures and never fetch or save their own, so they can't overwrite its figures
  with an error or race it for a single-use sign-in. Agent processes never renew
  sign-ins. New `figures_current`; `best_available` has `schema_version`, names
  unknown providers in `unknown_providers`, and treats a filter of the wrong type as an
  error. Figures over a week old are no longer dropped (Grok Bot's can be that old).
- Fixed: Muse lost its figures and plan whenever Meta reported no usage; they're now
  kept, marked as old.
- Fixed: Muse showed "New window since Mon 2 Nov" because Leeway read the example
  sentence in its own source code, which Muse had read while reviewing it, as a
  real refusal. Only real refusals count now.
- Fixed: a full 5-hour window was hidden behind "paying" when the weekly allowance
  was also full, and "back in" could give the wrong time when both were full.
- Fixed: a plain-text rate-limit reply from Claude skipped the 15-minute backoff; a
  Claude sign-in with no expiry date always read as expired; an unrecognised Grok
  reply read as 0% used; an unreadable Grok Bot reading wiped its figures; a Codex
  limit with no stated length was called "0-day".
- Fixed: Limit Alerts could fire at launch for changes made while Leeway was closed.
- Fixed: Connect AI Tools froze the menu while it ran each tool's command.
- Fixed: Claude's "couldn't save the renewed sign-in" warning was overwritten by its
  usage breakdown, and Grok Bot could show an empty note row.
- Fixed: with Renew Expired Sign-ins off, Gemini renewed its sign-in on every refresh.
- Privacy: Muse's failure text and hints and Claude's renewal errors are masked like
  other vendor text; debug output no longer prints free text such as error
  descriptions; a rewritten credential file is always readable by you only, even if
  it wasn't before; the saved figures file is never readable by others, even while
  being written. The secret scan now names the image it finds something in.
- The Renew Expired Sign-ins description now says it covers Gemini too.

## 1.0.0

The first stable release. As with 0.3.0, Claude Code, Muse Code and Grok Build each
reviewed the app independently; every bug below was confirmed in the code first.

- A full limit on one model (Claude's weekly Opus or Fable limit, one Gemini model)
  no longer marks the whole tool as full, since other models still work.
- A tool whose sign-in has expired, or that keeps failing, is never the menu bar's
  pick, and agents are told it isn't usable now.
- An on-demand cap that's used up while the included allowance still has room is
  drawn in grey, with a note that the tool stops once the allowance runs out.
- "setup needed" when a signed-in tool needs a step from you (Gemini on a Workspace
  account), as distinct from "no figures yet".
- Grok Bot's row says when the Grok Bot app last checked, and only once that's over
  15 minutes ago, so it no longer reads like a failed refresh.
- Offline, one line says so instead of an error on every row, and Leeway refreshes as
  soon as the network is back.
- Turning on Limit Alerts says where macOS put its permission request and confirms
  with a notification once alerts are allowed.
- VoiceOver can open the links on provider and setup rows, and hears the same state
  the screen shows (full, paying, stale, setup needed, reset) plus the pace.
- Times and dates follow the Mac's language and 12- or 24-hour clock settings.
- For agents: `schema_version`, `error_kind`, `needs_setup`, `per_model` and
  `assumed_reset`, and ages that are worked out when asked rather than when saved.
- Fixed: a tool rate-limited before it ever showed figures was never asked again
  until Leeway restarted.
- Fixed: an unexpected empty reply from Codex, Grok or Muse wiped the last good
  figures (0.3.0 fixed this for Claude and Gemini only).
- Fixed: Muse could show an old "quota exhausted" reset time.
- Fixed: `~/.gemini/.env` lines with `export`, spaces around `=` or a trailing
  comment were ignored, and a Gemini CLI installed after Leeway started was never used
  to renew Gemini's sign-in.
- Fixed: Grok's agent refusing to start was reported as an expired sign-in.
- Fixed: errors and "reset" states were forgotten across a restart.
- Fixed: Check for Updates could offer a test build as the latest release.
- Privacy: the Setup Check report and `--print` no longer include the account email;
  debug output no longer shows account ids and goes to standard error; vendor error
  text has anything like an email or token removed; renewed Codex and Gemini
  credential files are never readable by other users, even briefly; a renewed Claude
  sign-in is passed to the keychain without appearing in the process list.

## 0.3.0

Ideas and bug reports for this release came from asking Claude Code, Muse Code and
Grok Build to review the app independently; the changes below are the ones they
agreed on.

- Knows when a tool can't take work, not just its weekly figure. A full 5-hour window
  or allowance shows "full · back in 2h" in red, and the menu bar never suggests that
  tool. If every tool is full, the menu bar says when the first one is back.
- On-demand spending is shown in dollars. When the included allowance is used up but
  on-demand money remains, the header says "paying · $32 of $80".
- A pace marker on each bar shows how much of the window's time has gone. Hover a
  row to see whether, at this rate, it runs out before it resets.
- Limit Alerts (Settings, off by default): local notifications when a tool passes
  90%, fills up, comes back, or starts spending on-demand money.
- Agents get more to decide with: `usable_now`, `blocked_until`, `paid_only`,
  on-demand dollars, pace and projected run-out, and the age of the figures.
  `best_available` puts tools that can take work now first. A live fetch from
  `--mcp` or `--json` is saved for the next agent, and a keychain prompt nobody
  answers can't hang an agent for more than 15 seconds.
- Honest about old figures: an expired sign-in keeps its warning and the menu bar
  "!" even while older figures are shown; figures restored after a restart are
  marked stale; figures whose reset time has passed show as reset; refreshes after
  the Mac wakes.
- Full menu bar mode says "used" or "left", like compact mode.
- Setup instructions are no longer cut off.
- Fixed: a Codex 5-hour window could become Codex's headline figure.
- Fixed: renewing a Codex or Gemini sign-in could leave its credential file
  readable by other users on the Mac.
- Fixed: the Gemini sign-in renewal didn't encode its form, and the search for the
  Gemini CLI's client details could wander outside the CLI's own folder.
- Fixed: a denied or cancelled keychain prompt made Claude look not set up, and an
  unexpected empty reply from Claude or Gemini wiped the last good figures.
- Fixed: with Show Remaining on, a tool at 100% drew as an empty grey bar.
- Fixed: a rate limit on the very first fetch didn't trigger the 15-minute backoff.
- Fixed: `--mcp` and `--json` could crash if the reader closed the pipe early.
- Fixed: Muse's figures could depend on the order of fields in its reply.

## 0.2.1

- The menu bar now agrees with the dropdown: its bars fill by what's used, and its
  figure says "used", unless Show Remaining is on, in which case both count down
  what's left. Before, the menu bar always showed what was left while the dropdown
  showed what was used, so the two looked contradictory.
- The "used" or "left" label in the menu bar is easier to read.

## 0.2.0

First release intended for anyone to install, under a new name: **Leeway** (previously LLM Usage).

- AI agents can query usage: a built-in MCP server (`--mcp`) with `get_usage` and
  `best_available`, a Connect AI Tools menu item, `--json` output, and a snapshot
  file. Agents never see the account email or tokens. Verified with Grok's own MCP
  diagnostics.
- Disk image with drag-to-Applications, alongside the zip. Releases are built by
  GitHub Actions from the tagged commit, with a signed build provenance attestation
  and checksums.
- Runs on Intel as well as Apple Silicon, tested on both in CI.
- Redesigned dropdown: fixed columns so figures never collide, coloured percentages
  near a limit, shorter notes, account shown on hover, tools awaiting setup listed
  last, and settings gathered into a Settings submenu.
- New menu bar item: a bar per tool showing what's left, then the tool with the most
  leeway. It used to show only the most-used tool, which was useless once that tool
  was exhausted.
- Restarts begin from the last saved figures instead of an empty menu.
- App icon, an About window, and a manual Check for Updates.
- VoiceOver reads every row of the dropdown.
- Finds command-line tools through your login shell's PATH (zsh, bash or fish) and
  the usual install folders, without hanging if a shell profile is slow.
- Launch at Login refuses to point at a temporary or disk-image copy of the app, and
  follows the app if you move it.
- A self-test covers every provider's response parsing with synthetic data.
- The placement log is written only when something changes.
- Fixed: `--login` crashed when run from a terminal.

## 0.1.1

- Show Remaining switch: numbers and bars count down what's left.
- Codex shows ChatGPT's own plan names.
- Secret scan for files, history and release builds.

## 0.1.0

- First public preview.
