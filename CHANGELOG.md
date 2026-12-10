# Changelog

## 1.12.0 — 2026-12-10

**The panel no longer grows in memory.** It read Claude's accessibility tree through .NET's UI
Automation wrapper (`System.Windows.Automation`), and that wrapper leaks native memory on every
query. A panel left running reached 1.4 GB after a day on one PC and 1.5 GB in four hours on
another. Measured in isolation, 1500 rounds of the panel's own query pattern grew a process from
71 to 181 MB, linearly, even with a full garbage collection every round.

- The panel now talks to Windows' own UI Automation interface (`IUIAutomation`, COM) through a
  small C# layer, `CkUia`. The same 1500 rounds through it stayed flat at 66–68 MB.
- Same queries as before: the composers by name, the panes and buttons with their names and
  rectangles fetched in one batch, the hit-test that checks nothing covers a composer, focus,
  and reading the composer's text back. Nothing changes in `buttons.json`.
- An element that goes away between the search that found it and the read of its name and
  rectangle (Claude's tree changes while a reply renders) is left out, as .NET's wrapper did,
  instead of ending that pass without panes. Measured live: 3 to 16 passes in 1000.
- Every interface method the panel calls is tested against a WPF window in a process of its own,
  and a test fails if the .NET wrapper is ever loaded again.
- Tests: 721 panel (27 new), 129 installer, 100 engine.

## 1.11.8 — 2026-11-05

**The panel logs how it stops.** On 2026-11-03 it stopped at 13:55 with nothing in its log and
nothing in the Windows Event Log, so there was no way to tell why.

- Start: "Panel started: v…, pid …".
- A normal close says why: "Close panel chosen in the menu", or the reason Windows gave
  (shutdown, Task Manager's End task). Then "Panel stopped".
- An unhandled error on the UI thread is logged and the panel keeps running, instead of showing
  Windows Forms' error dialog. The same error again within a minute is not logged again, and 5
  errors within a minute stop the panel cleanly, logged as the reason, because its state can no
  longer be trusted. An error on a background thread is logged before the panel stops. Windows
  ending the session is logged too.
- A panel that is killed or loses power cannot log anything. It keeps a small run marker,
  `%LOCALAPPDATA%\claude-buttons.running`, refreshed once a minute with its own last sign of
  life and swapped in whole, so a kill mid-write keeps the previous marker. The next start
  reports "The previous panel (pid …) stopped without closing… It was last alive at …". That
  time is the panel's own, never a line another process wrote to the log.
- The installer, when it stops a panel itself, logs "Panel stopped by the installer" and clears
  that panel's marker, so a reinstall is not reported as a crash. It only clears the marker of a
  process it really stopped. It holds the panel's mutex from before it stops anything until the
  marker is dealt with, so no other panel can start in between.
- Every writer to the log (the panel, its crash handlers, the installer) goes through one shared
  lock with full file sharing and a few retries. A writer that cannot get the lock within 2 s
  skips its line rather than risk mixing it into another one.

Tests: 694 panel (32 new), 129 installer (16 new), 100 engine.

## 1.11.7 — 2026-11-04

**Icons on the control row were smaller than the same icons on a side bar.** The row's buttons
are sized with the display scale, but the icon font inside them was not: at 150 % a 14 px icon
sat in a 48 px button, while a side bar that follows scaling drew 22 px icons in the same 48 px
button. The row looked as if it ignored the screen's magnification.

- The row's (and flyouts') icon font is now sized from the row's real button, so it keeps the
  same proportion at every display scale: 21.6 px at 150 % with button size 32.
- It is rebuilt on every monitor-scale change, not only when side bars follow scaling.
- `sideFollowScale` still affects the side bars only.

Tests: 662 panel (3 new), 113 installer, 100 engine.

## 1.11.6 — 2026-11-04

**The left side bar overlapped the input box; the right one stood clear of it.** Since 1.11.4 the
left bar anchors on the in-box "+", which sits as far inside the box as the right bar's anchor
(the mic): measured 15 px on both sides. Only the right bar was pushed out by `sideNudge`, so
at 150 % with `sideNudge` 35 the right bar stood 43 px from the box and the left one overlapped
it by 9 px.

- A left bar anchored on the in-box "+" now takes the same `sideNudge` as the right bar, so both
  stand the same distance from the box. A left bar anchored on the row below (older layouts,
  where that anchor lies outside the box) is unchanged.
- The nudge never pushes a left bar past the pane's left edge, measured or inferred, so it cannot
  reach into a neighbouring chat in a split view.
- The left anchor's "inside the box" flag is set where the "+" replaces the row's control, never
  by comparing positions: a row control that only shares the "+"'s X is not nudged.
- Side-bar placement moved into `Get-SideBarX` and the anchor choice into `Get-LeftAnchor`, so
  both are tested directly.

Tests: 659 panel (16 new), 113 installer, 100 engine.

## 1.11.5 — 2026-11-03

**A strip could sit behind other windows with no buttons in sight.** Strips are top-most windows,
so they draw over Claude. Measured today, the row strip still carried the top-most flag but sat
in the window order below Claude and Outlook, neither of them top-most. Windows counted it as
visible, so the panel never showed it again, and the user saw no buttons at all. What pushes a
strip out of the top-most band is not known.

- Twice a second, every shown strip (row, mirrors, side bars) is checked. If a normal window that
  overlaps it lies above it, the strip goes back to the top of the top-most band, without moving,
  resizing or taking focus. A strip that is already on top is left alone.
- The check runs after the tick has decided which strips to show, so a strip about to be hidden
  (its pane covered, a Claude dialog open) is never raised over the window covering it.
- If another program's top-most window (a screen-capture overlay, say) overlaps the strip from
  above, the repair waits, so the strip is not put over it. Click-through windows (layered and
  transparent) and the panel's own windows do not count.
- Logged as "A strip had fallen behind other windows; put it back on top".

Tests: 643 panel (13 new, using real windows parked off-screen), 113 installer, 100 engine.

## 1.11.4 — 2026-11-03

**Every strip and side bar hid after the app's November update.** The app moved every control on
the row below the input box to that row's right end (model picker, permissions, usage) and put
"+" inside the box on the input's own line. Measured: the Edit spans x=1685..2846, "+" sits at
1621 on its line, and the row below holds only Model (2515), Bypass permissions (2698) and Usage
(2928). The row strip docks after the row's left-hand cluster of controls, and that cluster was
also the only proof the panel had that no dialog covered the composer. With the cluster gone,
the panel concluded a dialog was open and hid the row strip and both side bars.

- A row that has controls but no left-hand cluster now counts as found. The strip docks at the
  box's left edge (the in-box "+"), at the row's own height. Those controls are looked for across
  the whole input box (from "+" to the mic), not just the Edit's span. The Edit stops short of the
  row's right end, so a read that missed the model picker would have hidden everything again. The
  search stays inside this pane's own bounds, so a neighbouring chat's controls cannot count.
- Because row controls show the row exists but not that nothing is over it, the panel also
  hit-tests the composer's centre: a Claude menu or popover drawn over the composer hides the
  strips. The panel's own windows never count as covering it. A failed hit-test leaves the strips
  visible rather than hiding everything.
- A row with no controls at all still means a dialog is up and hides everything, as before.
- The left-hand cluster must now **start at the box's left edge**. In a narrow split pane the
  right-hand group reaches into the part of the row that is searched, and taken as the cluster it
  would have docked the strip after the usage meter.
- The left side bar is placed from the box's measured left edge (the in-box "+"). It used the row
  below, which now starts at the model picker, so it fell back to the Edit's own edge and was
  drawn on top of "+". Positions use only buttons that were actually read. The blind search window
  still only widens a search. A Group composer and a layout with no in-box button behave exactly
  as before.

**Larger buttons, and side bars that can follow display scaling.** Side bars are sized in screen
pixels, the same on every monitor. On a 150% monitor the largest size, 32, therefore drew 32 px
next to the app's own 51 px buttons.

- ⋮ → **Button size** now goes up to 64 px. `btnSize` accepts 10–64.
- New: ⋮ → Button size → **Side bars follow display scaling** (`sideFollowScale`, off by default).
  With it on, the size is scaled like the app's own controls (32 at 150% draws 48 px), and it
  follows the window to a monitor with different scaling.
- A side button without an icon shows its two letters in a font scaled to the button. It used a
  fixed 11 pt, which looked lost on the larger sizes.
- Only the side bars change with that setting. The control row and the flyouts keep their own
  glyph size. A side button keeps its side-bar look after a confirm click, and so does a side
  group's flyout.

Tests: 630 panel (50 new), 113 installer, 100 engine. All pass. Four review rounds, ending with
approval from both reviewers. Every new guard fails the suite when reverted or mutated (26
mutants): the row fallback, the start-at-box-edge rule, docking at the box edge, the in-box
floor, the row search across the box, its floor and its ceiling, the composer hit-test, ignoring
other processes' windows, failing open, the left bar anchor, the Group exemption, the size
clamp, follow-scaling in sizing, in room and in fonts, the row font staying put, the side glyph
and text fonts, the side face after a confirm, and the flyout stem face.

## 1.11.3 — 2026-10-20

**The right side bar sat on top of the Stop and mic buttons.** The composer Edit now ends short of
the buttons inside the input box: measured, the Edit spans x=1675..2842 while Stop (2852..2903) and
the mic (2917..2968) sit to its right on the same line, inside a box that ends at 2983. The right
bar was anchored to the Edit's own right edge, so it was drawn over both. On 2026-10-14 the Edit
still ran to the mic's right edge, which is why 1.11.1 looked right on the right-hand side.

- The right-hand box edge is now the rightmost button on the composer's **own line** to its
  right — Stop and mic, not the less stable control row below. A Group composer is the box itself
  and keeps its own edge, as before. If no such button is read, the edge stays the composer's
  own: unlike the left side, where a fallback only widens a *search*, this value is where the bar
  is *drawn*, so it is not pushed outward blindly.
- The search is bounded by the composer's own **measured pane** (both axes). Beside another
  composer on the same row, a measured pane edge lying between the two decides outright. Only
  where none does is the boundary inferred: each button between the two Edits belongs to the
  Edit it is nearer to — Stop and mic hug the left one, "+" the right one — and the boundary lies
  between the two groups. Neither Edit's own edge is that boundary (a neighbour's "+" sits left
  of its Edit, its Stop and mic right of it, all in the gap), nor is the midpoint between the
  Edits (it falls inside the left box, whose right-hand buttons are far wider than the other's
  "+"), nor the middle of the widest gap (one read missing Stop moved it inside the box).
- The same boundary now bounds the LEFT search too. This layout puts a left neighbour's Stop and
  mic in the gap, where its old bound — that neighbour's Edit edge — let them pass as this box's
  edge.
- Side-bar **room** is measured from the box's edges rather than the composer element's. Measured
  from the Edit, the right margin was overstated by the width of the in-box buttons, so a bar
  could claim room that it then used to cover the box. Where pane rects are not measured, the
  column boundary is likewise taken between boxes rather than between Edits, which could leave a
  box with space a negative margin and hide its bar. And when only SOME panes are measured, the
  measured ones keep their edges: the fallback used to overwrite them too, so one neighbour
  missing from a read could hide or misclamp a bar beside a correctly measured edge.

Tests: 580 panel (37 new), 113 installer, 100 engine — all passing. Every new guard fails the
suite when reverted: the right edge wired back to the Edit, the Group check removed, the same-line
check removed, the inset or ceiling bound removed, the ceiling's pane or same-row check removed,
room measured from the Edit again, the box edge allowed inside the composer, a neighbour bound
taken from its Edit edge again on either side, ownership by nearer Edit removed, a measured pane
edge no longer taking precedence on either side or taking it when it does not separate the two,
the contradictory-read fallback removed, measured panes overwritten by the room fallback, buttons
off the line or only partly in the gap counted, and the room fallback back on Edit midpoints. A
no-op control passes.

**Known limits:** if one UIA read misses both in-box buttons, the right bar sits on the
composer's edge until the next read (1.5–5 s), as it did before this release. Where no measured
pane edge separates two side-by-side composers, a button nearer the *other* Edit — boxes touching
with no padding — is assigned to the wrong box. With a measured pane edge between them, the normal
case in the current app, the pane edge decides.

## 1.11.2 — 2026-10-15

**Shutdown-on-done could power the PC off a second time, or a day late.** Both found and fixed by
[@RasmusKD](https://github.com/RasmusKD) on his own branch after 1.11.0; his two commits are
merged under his name, and the follow-ups below build on them.

- **A resumed chat re-armed itself the morning after a fire** (Rasmus). The PC shut down
  overnight as asked; the next morning the user reopened the chat, typed, and the shutdown was
  primed again. The engine was not at fault — it clears the standing request before powering
  off. The skill told the agent, unconditionally, to "re-arm at the new true completion point"
  if the session continued, and a chat resumed the next day *is* a session continuing. The skill
  now says a request is fulfilled by one power-off, and before any re-arm the agent must run
  `toggle status` and may re-arm only if the arm did not fire and the standing request is still
  `ACTIVE` — from the engine's state, not from its memory of the conversation. Rasmus' version
  listed an aborted countdown as a reason to re-arm; that is dropped, because aborting the
  countdown is the user cancelling.
- **A per-chat arm had no age limit** (Rasmus). An arm written for "the next turn" that was not
  consumed until the user replied a day later fired then, in a session they believed was live.
  The July request-token binding does not cover this — it proves an arm belongs to the request on
  disk, not when it was made. Arms now expire after 12 hours, measured by **both** the wall clock
  and machine uptime, so setting the clock back cannot make an old arm look young, and most
  restarts end one. `toggle status` and `toggle on` also settle an expired arm before reporting or
  re-arming. If its authorising request is still current, they void it and clear the arm where
  possible; otherwise the arm stays a refused tombstone and that request is never reported
  `ACTIVE`. A different, newer verified request is kept `ACTIVE` and may be armed under.
  Without this settling, the skill's own status-then-re-arm step could have refreshed an old arm
  with a new timestamp.
- **Withdrawing consent is recorded before it is carried out.** Review kept finding cases where
  a file held open by antivirus or a backup survived its deletion and later read as live consent.
  A withdrawal now first writes the voided token to a small marker file, read back to prove it,
  then deletes. If a request cannot be proven void by a verified marker or a verified deletion, the
  engine writes and verifies a hold on the whole chat, which stays until a verified fresh
  `request-on`. If even the hold cannot be verified, the withdrawal reports failure instead of
  claiming success.
- **The engine reports only what it proved.** The fire path, `toggle off`, `request-off`, the
  corrupt-flag path and three failed-write paths no longer claim success they did not verify.
  `toggle off` always runs `shutdown -a`, and exits 1 if that fails.

Reviewed over eight rounds by gpt-5.6-sol (high); the last found nothing. Tests: 100 engine,
543 panel, 113 installer, all passing. 55 of 61 mutants fail the suite and the no-op controls
pass; of the six survivors, three are reachable only through a file-check error no test can
produce and three were judged equivalent by the reviewer.

**Known limits:** an arm made within a few minutes of boot can outlive a quick restart, because a
restart is detected through the two clocks rather than a boot id; it is still bounded by the 12-hour
ceiling. And a *standing request* with no arm still has no age limit — a 12-hour bound
would also refuse legitimate jobs that finish later than that, so it is left as is by choice. The
panel's power button does not yet ignore a request that has been voided; that needs a panel
change and comes separately. One test failed once early in development on a no-op control and
could not be reproduced in 30+ reruns, including under parallel load.

## 1.11.1 — 2026-10-14

**Every strip vanished after a Claude update.** Reported from a second machine by another
Claude session working for the same user, with the diagnosis already done: the app now exposes
the chat composer as an **Edit** control instead of a **Group** — same accessible name
(`Prompt`), different role. The panel's lookup AND-ed `ControlType = Group` into its query, so
it matched nothing, found no composer to dock to, and hid every strip. Reproduced here before
anything was changed: one element named `Prompt`, an Edit; the old condition matched 0.

It was silent. The log said `BOUNDS measured=0/1 rects=0 rooms=/` once a minute — **66,705
times** on this machine — and never why.

- The composer is now found by **name**, and its control type is filtered afterwards against a
  new knob, `uiaComposerType` (default `"Group,Edit"`, comma-separated; `"*"` accepts any type).
  The type is now self-healable from `buttons.json` the same way the name already was, so the
  next change of role does not have to wait for a release. A blank value, or one that parses to
  nothing, falls back to the default — never to "any", which a typo should not switch on.
- When the composer is found under its name but rejected for its type, the log now **says so**,
  names the type it saw, and points at the knob. Once per distinct type, not every tick.
- **Finding the composer was not enough.** With only the type fixed, the strips were seen once
  and then hid again. The Edit spans only the text line, which starts *after* the "+" button
  that now sits inside the input box; the control row below starts at the box edge. The row
  search was keyed to the composer element's own left edge, so it rejected every row button
  (measured: Edit at x=1696, "+" at 1640, the row's first control at 1643, tolerance 12 px),
  found no row to anchor to, and treated that as a dialog covering the chat. The box edge is now
  derived from the buttons inside the box on the composer's own line - and it does not depend on
  that "+" being in the tree, since one read without it would have hidden the strips again. The
  search is bounded by the composer's own pane (on both axes, so a staggered grid cannot lend it
  another row's edge) and by any composer beside it, so a neighbour's controls cannot anchor it.
  A Group composer IS the box, so for the old layout nothing changes.
- Editing `uiaComposerName` or `uiaComposerType` in `buttons.json` now takes effect on the next
  config reload instead of the next restart. Without that, following the new log line's advice
  did nothing until the panel was restarted. Found by both reviewers.
- The composer height floor drops from 20 to 12 px. The new Edit is a single line: 34 px here,
  23 px on the reporting machine — close enough to 20 that a lower monitor scale would have hid
  the strips again somewhere else. Width ≥ 200 remains the real guard against stray nodes.
- `uiaComposerType` ships in `buttons.default.json` and is in both READMEs' troubleshooting
  sections as the second knob to try after `uiaComposerName`.

Tests: 543 panel (60 new), 105 installer, engine — all passing. Every new guard was mutation-
checked and fails the suite when reverted: the `Group`-only query, `Edit` missing from the code or
shipped default, the knob missing from `buttons.default.json`, an allow-all filter, blank meaning
"any", a height floor past 23, the row anchor keyed to the element again or depending on the "+",
the pane bound or neighbour bound removed, the knobs read only at startup, the warning marked
sent before its write. A no-op control change passes.

**Known limit:** this fixes the change we have seen. If the app renames the composer *and*
changes its role at once, both knobs need setting, and the log line above only helps with the
second.

## 1.11.0 — 2026-07-20

**Your clipboard could end up in a chat.** Reported by
[@RasmusKD](https://github.com/RasmusKD), who watched an image from his own clipboard appear
attached to a conversation — alongside text from a button he had clicked earlier.

`Ctrl+V` is asynchronous: the app reads the clipboard whenever it gets round to it. The panel
waited up to 1.2 seconds for the paste to show up and then, having given up, put the user's
clipboard back. Under load the app's read happened *after* that — so the queued paste delivered
**the restored contents**, the user's own data, into the message box.

Refusing to send did not help. Nothing was submitted, but **the leak is the paste itself**: by
then the data had already been handed over. This is a real limit of fail-closed as a design, and
it took someone using the tool to find it.

**The clipboard is now held under a lease, with no deadline.** Time is not evidence that a read
has happened, so the restore waits for proof:

- **Confirmed** — the button's text was seen in the box, so the read demonstrably happened.
  Restore immediately.
- **Someone else took the clipboard** (you pressed Ctrl+C) — a pending paste can no longer
  deliver our data, and writing a stale backup over your new copy would be the same harm. The
  lease is dropped **without** restoring. This is also how you take your clipboard back: use it.
- **The app is gone** — the read can never happen. Restoring is safe.
- **A second click while a lease is open is refused**, so a first button's text can never be
  backed up as if it were yours.

If the app never reads it, the lease never releases — any deadline is the bug. What is held is
the button's own text, and what you lose is only automatic restoration; the panel says so, and
keeps saying so, rather than failing quietly. It is deliberately **not** written to disk: saving
it would put the very thing this protects — an image, a password — into a file that outlives the
only process able to put it back.

Also fixed, both reported by the same contributor and both confirmed present here:

- **A `/command` button often did nothing.** Text starting with `/` opens the app's command
  palette, and the first Enter picks the highlighted entry instead of sending — so the text
  landed and then just sat there. The panel now retries, but only on positive evidence that the
  first press did nothing: the box must still hold exactly what it held before, for the whole
  wait. Submitted, edited or unreadable means no retry, because a wrong retry sends twice.
- **The first click after switching to Claude often failed.** Focus was requested once, and a
  window still coming to the foreground can drop that request — so the panel waited for a change
  that was never coming. It now re-asks while it waits.

## 1.10.4 — 2026-07-20

Side-bar polish, all of it found by using the thing rather than by testing it.

- **Button size is now a menu.** Kebab → **Button size**, from 14 to 32 px, applying to the whole
  panel. It replaced four rounds of picking a number in code, each needing a rebuild, a reinstall
  and a look before anyone could say whether it was right. How big a button should be is not a
  question code can answer.
- **The icon now scales with the button.** The glyph font was a fixed 9pt and the button was
  described as "padding around the icon", so making a button smaller left the icon exactly as
  large. Three size changes moved only the frame; the thing being looked at never moved.
- **Buttons keep their size when the window moves between monitors.** Control sizing used the
  scale captured at startup while positioning followed the current monitor, so on a second screen
  of a different DPI the panel was the only thing on screen that changed size relative to the app.
  It now rebuilds at the new scale — and reads the size from the setting rather than a constant it
  had been left with.
- **Side bars no longer shrink to fit the margin.** A narrower pane drew smaller buttons; they now
  keep the panel's size, and the bar hides where there is no room for it. A missing bar is easier
  to understand than one whose buttons changed size since you last looked.
- **"Move to bar" takes the buttons with it.** It used to move only the kebab, leaving the buttons
  on the old bar — so the strip split in two and the only way back was to move each button by hand.
  Both halves are now written in one config change, so they cannot land separately.
- **Right-hand bars sit next to the chat.** They were anchored to the pane rectangle, which on a
  wide window is the window edge — out past anything else in that margin.
- **New settings for the last few pixels:** `sideNudge` and `sideNudgeY` move a right-hand bar
  outward and vertically. They exist because the chat's visual edge is not in the accessibility
  tree at all: every anchor that *can* be measured — the composer, the control row, the pane — sits
  somewhere inside the rounded container, so the final offset is a judgement the panel cannot make
  for itself. Right side only; the left needs no correction.

## 1.10.3 — 2026-07-20

Three defects an external review found in the release candidate, all fail-closed, all now
refused rather than sent.

- **A momentary read failure could send your unsent draft.** Verification reads the message box
  before pasting to know what was already there. That read can fail transiently — and the failure
  turned into an empty string, which every text "starts with", so the whole box was treated as
  freshly pasted. If your draft happened to resemble the button's text, it was confirmed and sent.
  An unreadable starting point is now reported as unverifiable and nothing is sent.
- **A closed pane could redirect a click into the surviving chat.** If a split pane closed while
  its strip was still on screen, the strip's own message box was gone, and the fallback that
  guesses at the nearest box had no way to reject a box belonging to a *different* chat. It now
  requires the box to sit within the strip's own horizontal span and within a bounded distance,
  and refuses with a warning rather than guessing.
- **Focus was not re-checked before Enter.** The panel focused the box, verified the paste, then
  pressed Enter — with nothing confirming focus was still there. If it had moved in between, Enter
  went elsewhere. Focus is re-verified immediately before the keystroke.

Also: the shutdown feature could power the machine off **after consent was withdrawn**. Arming
required a standing request, but only when arming — the shutdown itself never checked again, so
if the request was cancelled and clearing the arm failed, the next completed turn still powered
off. The arm is now bound to the specific request that authorised it and re-checked at the moment
it would fire. Two tests had encoded the old behaviour as correct and were rewritten.

And: the installer wrote `buttons.json` without the lock the panel uses, so installing while the
panel saved a change could lose buttons. It now takes the same lock.

## 1.10.2 — unreleased

**The panel could confirm a paste that never happened and submit your own draft.** Blocking
send-path fix. Found by an external review, then reproduced through the real verification code
before anything was changed.

Paste verification used to compare **aggregates** over the whole composer read-back: how many of
the button's words appeared anywhere in it, plus ceilings on its total length. An aggregate
cannot show that the new text in the box *came from the button*, and three cases proved it —
all three were confirmed and would have been sent:

| baseline (composer before) | button text | read-back after | old verdict |
|---|---|---|---|
| *(empty)* | `/review` | `xx/review` | confirmed — two foreign characters rode in under the rounding margin |
| *(empty)* | `send alpha beta gamma` | `send omega beta gamma` | confirmed — one substituted word of four sat inside the allowance |
| `review review` | `/review` | `review review` | confirmed — **nothing landed at all** |

The third is the serious one. The draft already contained the button's words, so coverage was
satisfied, and the draft's own length cleared the size floor. Nothing had been pasted, the check
passed anyway, and the panel then pressed Enter — submitting **the user's own unfinished text**.
No threshold fixes that, because the measurement never looked at what *changed*.

**Verification now judges the delta, not the total.** Where the paste appends, the composer's
prior contents are subtracted and only what the paste actually *added* is examined:

- every word in the delta must occur in the button's text, **in order** — rendering deletes
  words, it never invents or substitutes them, so an ordered subset is exactly what a genuine
  paste produces (this refuses cases 1 and 2);
- enough of the button's text must be present in the delta, with the same small allowance as
  before for what rendering eats;
- the same ordered-subset rule over punctuation, symbols and emoji;
- the delta may not be *larger* than the button's text in either character class.

An unchanged composer yields an empty delta, and an empty delta has zero coverage against an
allowance capped below 100%, so case 3 is now refused **by construction** rather than by a
threshold that could be tuned wrong again.

**An empty composer does not read as empty — it reads as its placeholder.** This is a property of
the Chromium composer, measured read-only through the accessibility tree against the running app:
an empty box reports `Type / for commands` followed by a newline — 20 characters — and the moment
a paste lands the placeholder is *gone*, replaced rather than appended to. A first cut of the
delta check above required the read-back to *begin with* the prior contents, which an empty
composer can therefore never satisfy: **every click into an empty composer was refused**, the
panel's single most common action. It was caught before release, on this machine, by clicking a
real button four times and reading the composer back each time.

The prefix requirement now **falls back** instead of refusing. If the read-back begins with the
prior contents, the delta is judged as above. If it does not — the prior contents are gone, which
is exactly what an empty composer's placeholder does — then the **entire** read-back must be
button-derived, under the same four rules. That is not a loosening: it is the identical standard,
and it is the one the empty case was always held to, since there the delta *is* the whole box.

Deliberately, the panel does **not** try to recognise the placeholder. Its wording is English
prose that any Claude update or a localised UI will change, and matching on it — hardcoded or as
a setting — would fail as a total loss of function rather than a degraded one. In the tree the
placeholder is also an ordinary text node with no distinguishing attributes, so there is nothing
structural to key on either. The fallback needs to know none of this.

A paste that never happened is still refused, and by construction rather than by threshold: when
nothing lands, the read-back *is* the prior contents — placeholder or draft alike — so it trivially
begins with them, the fallback is never reached, and the empty delta fails coverage as before. The
fallback is deliberately not attempted as a second chance when the delta is rejected, since that
would let case 3 back in.

One known limit above is narrower as a result: a paste that **replaces a selected draft** now
sends, and what is submitted is verified button-derived. A caret parked *mid*-draft is still
refused — the surviving draft words are not in the button's text.

Formatted buttons still send: the two ordered-subset rules permit deletion freely, which is all
markdown rendering does. The 12,752-character flagship button whose read-back is 12,259
characters is now a test fixture rather than a story, together with fenced blocks, bold, markdown
links whose URLs render away, collapsed blank lines, and one-word buttons.

**Known limits, stated plainly** (these replace the allowance table further down this file):

- **The paste must append, or replace everything.** Verification handles the text landing at the
  end of the composer, and the composer's prior contents being wholly replaced. It does not handle
  the two mixing: a caret parked in the *middle* of a draft leaves surviving draft words that are
  not in the button's text, and **the send is refused**. Nothing is sent and nothing is lost, but
  a legitimate click does nothing except show a warning. This is a real usability cost,
  deliberately taken: refusing is the safe direction, and it cannot be tested automatically
  because positioning a caret requires synthesising input.
- **An incomplete paste can still be sent.** The remaining tolerance is one-sided: content may be
  *missing* from the delta, never *added* to it. Up to `min(max(3, 2%·n), floor(n/4))` of the
  button's `n` words may be absent and the send still goes through — 0 words for a 2–3 word
  button, 1 for 4–11, 3 for 12–149, 2% above that — provided the delta still carries 60% of the
  button's alphanumeric characters. So a truncated paste of a long button can be submitted;
  a *substituted* or *injected* one can no longer be, which is the change that matters.
- **Content smuggled onto a ```` ``` ```` line in the read-back** is invisible to both ordered-subset
  rules, because fence info-strings are stripped before comparison. The length bounds are what
  catch it, and they are exact rather than proportional for exactly that reason.
- Verification still assumes the paste is the only change to the box while it is happening.

**Two guards were correct but nothing proved they stayed correct.** Both fixed in the same pass,
both verified by running the mutation first rather than reasoning about it:

- **Enter was not structurally dominated by a confirmed paste.** The test asserted that the line
  `$pasted = ($pasteState -eq 'Confirmed')` existed somewhere in the file. Moving the whole
  submit block above the fail-closed guard left that line untouched and passed all 332 tests
  while a mismatched paste pressed Enter anyway — the exact leak the guard exists to prevent.
  The submit now lives *inside* `if ($pasteState -ceq 'Confirmed')` and nowhere else, and the
  test locates the keystroke in the syntax tree and requires that enclosing condition verbatim,
  so it cannot be widened with `-or`, weakened to the case-insensitive `-eq`, or hopped over.
- **The wrong-chat guard could be widened.** The call-site check accepted any enclosing `if` as
  long as *some* variable in its condition had been assigned from the tested predicate, so
  `if ($canGuess -or $somethingElse)` passed while the predicate gated nothing. The condition
  must now *be* the predicate's result, alone.

All three are the same underlying mistake: asserting that a correct-looking line exists, instead
of asserting that the dangerous path cannot be reached.

**And the fixtures are now answerable to the app.** Three times running, a paste fixture has
described a composer the real app never produces — first an empty read-back, then a newline —
and each time a fully green suite certified a panel that could not send. The suite no longer
lets a fixture assert a shape: an empty composer is written as the token `<EMPTY>`, one measured
constant decides what that expands to, and three checks aimed at the *fixtures* rather than the
panel fail if the placeholder is ever redefined to whitespace, if any fixture hand-writes the old
newline baseline again, or — the one that would have caught this release — if the empty-composer
fixtures stop exercising the replaced-placeholder path and quietly revert to testing appends.

## 1.10.1 — 2026-07-19

Follow-up fixes to 1.10.0, from a review of the review.

- **A button edit could be silently discarded.** `Update-Config` waits 2s for the config lock
  and, on timeout, dropped the change with only a log line — no dialog, nothing on screen. The
  project's own test suite took that same lock and held it for over a second per run, so
  running the tests while the panel was up could make a pinned button, a colour change or a
  dissolved group simply not happen. The lock name is now configurable, with the shipped default
  unchanged, and the tests use their own.
- **A malformed config write could destroy every pinned button.** The guard checked only that a
  `buttons` key existed, so a value of `null`, a number or a string passed and was written over
  `buttons.json`. The panel then falls back to defaults, so it looks like a spontaneous reset
  rather than a failure. The value is now checked, not just the key.
- **Hovering a per-chat button in a group flyout hid the very thing that marks it per-chat.**
  The state ring and the accent were drawn on the same rectangle at the same width. The ring is
  now inset.

Also: two code comments described behaviour the code does not have, and one stated a cause that
turned out to be wrong when measured — adding a differently-cased group name does not produce an
unreadable file, it silently renames the existing group and discards its icon and label.

## 1.10.0 — 2026-07-19

**Side bars, groups, and per-kind colours.** Contributed by
[@RasmusKD](https://github.com/RasmusKD) in [#5](https://github.com/IncredibleFyrkat/claude-buttons/pull/5),
with fixes on top before merging.

- **Vertical side bars.** Buttons can move to a strip in the left or right pane margin, so a
  long row does not have to stay a long row. The kebab can move there too. Buttons reorder
  within a bar with move up/down.
- **Groups.** Several buttons collapse into one face on the bar; hovering opens a flyout with
  the members. A group carries its own icon and label. "Move to group" is a submenu of the
  groups that exist rather than a box you type a name into — a group shows as a glyph, so its
  name was not written anywhere on screen and a typo silently created a second group.
- **Per-kind colours.** Prompts, slash commands, groups and toggles can each take a colour.
  Kind is derived rather than stored, so a newly pinned slash command picks up the command
  colour automatically. The toggle ON state is deliberately not colourable: white on its fill
  is 5.11:1, and every palette entry lands at 1.97–2.44:1, so there is no choice that is not a
  contrast regression.
- **Reordering moves blocks, not entries.** Move left/right used to swap two adjacent array
  entries, which dragged one member out of a group and left the rest behind, or landed a plain
  button *inside* a group. A group is now one block sitting at its first member.
- **Icons are optically centred.** `DrawString` centres the font's metrics box — advance width
  plus full line height — not the ink. The download glyph sat exactly 1px high and the kebab
  dots a row low. Ink bounds are now measured once per glyph and cached.
- Group buttons could not be edited at all: the flyout covered the button, and "Set icon" and
  "Rename" wrote through a path that walks the buttons array, which a synthetic group face is
  never in. Both reported success and saved nothing.

Fixed before merging, found by review:

- **Buttons on a side bar could send to the wrong chat**, and usually did nothing at all. The
  pane resolver knew only the row strip and its mirrors, so a side-bar click fell through to a
  geometric guess whose own comment warns it "can select the neighbouring pane's composer".
  The guess is now refused from a side strip — the send is abandoned and says so.
- **`Update-Config` could destroy every pinned button.** Its guard rejected only `$null`, so a
  transform returning anything else wrote that over `buttons.json` — after which the panel
  falls back to defaults, so it reads as a spontaneous reset rather than as a failure.
- **The colour picker showed no colours.** Every swatch rendered grey, so you picked blind.
- **Hover and the toggle ON state were invisible inside the flyout** (1.04:1 and 2.69:1). Fixed
  with a state ring rather than a brighter fill — a fill bright enough to clear 3:1 against
  that surface would have dragged the icon on top of it below 4.5:1.
- **Dissolving a group** discarded its icon and label permanently, with no confirmation, from a
  menu item sitting next to "Remove this button". It confirms now.
- **Group names are case-insensitive, deliberately** — unlike button labels, which are
  case-sensitive because a label+text *is* the prompt that gets sent. A group name is a JSON
  key, and PowerShell's JSON reader throws on keys differing only in case, so a case-sensitive
  group name would let the panel write a config it could never read back.

**Config keys added:** `bar` and `group` on a button, plus `groups`, `colors` and `kebabBar` at
the top level. A config written by this version still loads and round-trips through 1.7.3
without losing them.

## 1.9.1 — 2026-07-19

**1.8.0 and 1.8.1 both shipped a panel that refused to send any formatted button. This is the
fix, and it is based on measurement rather than on a third guess about why.**

The composer **renders markdown**, and the accessibility layer exposes the rendered result, not
the source. Pasting a 12,752-character button and reading the box back gave 12,259 characters
that diverged at character 62:

```
payload : ...AI-agentpanel ```text Du skal gennemføre...
composer: ...AI-agentpanel Du skal gennemføre...
```

A fenced code block loses its backticks *and* its language word; bold loses its asterisks. So
the two strings differ in their characters, and no amount of whitespace normalisation can
reconcile them — which is exactly what 1.8.0 (exact equality) and 1.8.1 (collapsed whitespace)
each tried. Every button containing markdown was refused, every time.

Verification now compares **words and size** instead of characters:

- **Coverage** — the payload's words must appear in the read-back, in order. Rendering deletes a
  few (fence languages) but never invents or reorders any, so a small shortfall is allowed:
  three words, or 2%, whichever is larger, and never more than a quarter of the payload. (At a
  half, a two-word button tolerated one substituted word: "send nu" read back as "send bad" was
  confirmed and would have been submitted.)
- **Size** — the read-back must not be larger than baseline+payload by more than a rounding
  margin. Rendering only ever *deletes*, so any growth is content nobody pasted. Letters/digits
  and everything else (punctuation, symbols, emoji, whitespace) are bounded **separately**: with
  a single alphanumeric bound, a clipboard of pure punctuation was unbounded and rode in at any
  length.

Both must hold. Coverage alone is satisfied by "stale clipboard, then our text", because an
in-order walk skips the prefix; the size ceiling is what catches that.

Fenced code blocks are stripped from the button's text before any of this, because the renderer
consumes the whole ```` ```lang ```` line. Counting the language as a payload word charged one
missing word per fence, so a button with four or more fenced blocks was refused — the same
false refusal as 1.8.0, narrowed rather than removed.

Measured against the real 12,752-character paste: genuine paste confirmed; stale clipboard
instead, before, or after the payload all refused; half the payload refused; eleven stray
characters refused; ten substituted words refused.

> **Superseded in 1.10.2.** The allowances described above were measured over the *whole*
> read-back. That turned out to be unfixable by tuning — see the 1.10.2 entry at the top of this
> file for what replaced them and for the current known limits.

## 1.8.1 — 2026-07-19

**Fixes a defect introduced by 1.8.0: long markdown buttons refused to send.**

1.8.0 required the composer to read back character-for-character identical to what was pasted.
It does not, and never did. The composer is a tree of block elements, and the accessibility
layer joins consecutive blocks with a single newline — so a blank line *inside* a paragraph
survives the round-trip, but a blank line *between* a heading and its paragraph does not.
Reading a 482-line prompt back out of the live composer returned 480 lines.

The result was that any button containing markdown headings compared unequal, was treated as a
failed paste, and was never sent. The log line was `Paste did not land as expected; composer
left untouched and NOT sent`. Nothing was lost or leaked — the refusal is the safe direction —
but the button was unusable.

Comparison now collapses runs of whitespace on both sides. Stale clipboard content differs in
its characters rather than its spacing, so contamination is still caught; what is forgiven is
only the composer's own re-flowing of blank lines. A whitespace-only payload still collapses to
nothing and is still refused.

This was shipped because every test stubbed the composer reader and fed back an `observed`
value equal to the payload — a shape the real composer never produces. The tests now use the
measured shape, and reverting the comparator fails them.

## 1.8.0 — 2026-07-19

**A button can now refuse to send.** That is a deliberate, user-visible behaviour change, and
it is why this is a minor bump rather than a patch.

Reported by [@RasmusKD](https://github.com/RasmusKD) in #4, who also disclosed that his earlier
PR made it substantially more likely by cutting a post-paste wait from 300ms to 90ms.

- **A button could paste your clipboard instead of its own text.** `Ctrl+V` is asynchronous:
  the keystroke is queued and the app reads the clipboard some time later. The panel set the
  clipboard, sent `^v`, waited a fixed 90ms, then restored what you had copied — and if that
  restore won the race, the app pasted **your** clipboard. Wrong message, and whatever you had
  copied went into an AI conversation. A fixed delay cannot make this safe.
- **The panel now reads the message box back** through the accessibility tree and only restores
  your clipboard once it can see exactly its own text in there.
- **If it cannot confirm that, it sends nothing.** It does not type, does not press Enter, does
  not undo, does not clear. Whatever is in the box stays there, visible and unsent, and you
  decide. The old code typed the correct text whenever the paste could not be confirmed and
  then submitted — which is precisely what turned a detected problem into a sent one, because
  the right text landed underneath the contamination and both went out together.
- **Abandoned sends now say so in the panel** instead of only reaching the log, with a distinct
  message for each cause: nothing pasted, could not verify, did not land as expected, or the
  button has no text. Previously "I clicked and nothing happened" was indistinguishable from a
  successful send.
- **The keystroke encoder is gone.** It existed only to feed the typing fallback; with that
  removed it was dead code, so it was deleted rather than left in place untested. The panel now
  synthesises exactly two keystrokes, `^v` and `{ENTER}`. A test parses the script and fails if
  any other input-synthesis call is added, so a typing path cannot come back unnoticed. (The
  earlier claim that "no third keystroke can appear" was too strong: that test searched for one
  spelling of one API, and four other ways of sending a keystroke got past it.)

Known limitations, stated rather than buried:

- Verification assumes the paste appends at the end of the box. If your caret is in the middle
  of a draft, or text is selected, the result will not match and the send is refused.
- Verification polls on the UI thread, so a failed send can freeze the strip for up to 1.2s.
- The root cause is still open. The leading hypothesis is that a `Ctrl+V` from an *earlier*
  click is still pending inside the app and consumes the restored clipboard — which the panel's
  reentrancy guard does not prevent, because it only covers its own handler.

## 1.7.3 — 2026-07-19

**Security release.** Found by an independent auditor reviewing the published v1.7.2 with no
knowledge of the project — after four internal review rounds had taken the arming gate's
"two principals" design at face value. **If you use shutdown-on-done, upgrade.**

- **`MACHINE-ARMED` was a second key with no lock on it.** Arming required *either* a standing
  request *or* the machine switch — but the switch is a zero-byte file with no allow-rule and
  no content check. An agent that had read untrusted content could create it (it is not a
  shutdown command and does not read like one), and that alone re-opened the gate that
  withholding `request-on` from `permissions.allow` exists to close, because `on --this-turn`
  *is* pre-authorised. A standing request is now the only key.
  **Behaviour change:** an external/physical trigger must now write both the `MACHINE-ARMED`
  marker and a `<session>.request` file. That is what keeps the two sides in different hands.
- **The wake message no longer names the arm command.** It fires because a file exists — and
  that file may exist because of injected content — so spelling out the exact pre-authorised
  command turned the tool into an amplifier for the injection its gate exists to stop. It now
  describes the state and explicitly warns against arming a shutdown the user did not request.
- **Session ids are validated before becoming filenames.** `session_id` came from hook stdin
  and reached `rmSync(force, recursive)`, so `../../x` escaped the flag directory and could
  delete an arbitrary file or directory tree. No attacker channel was found (Claude Code mints
  UUIDs), but a hook that deletes derived paths should not depend on its caller.

Documentation, from the same outside review:

- **The install disclosure said "two permission allow-rules"; it grants eight.** Nothing
  improper is granted and the set is correctly scoped — but that sentence is what a cautious
  reader uses to decide whether to enable a feature that powers off their PC. It now states
  the real number, lists the four subcommands, and explains that `request-on` is deliberately
  withheld so the approval prompt *is* the consent.
- **`uiaComposerName` is now in the shipped default config.** The troubleshooting section calls
  it "the knob to try first" when the strip vanishes, and it was absent from
  `buttons.default.json` — so a user following the top recovery instruction would not find the
  key. The two genuinely dead knobs (`uiaPaneName`, `uiaSidebarName`) are no longer shipped.
- A new test guards the whole class: every knob in the default config must actually be read by
  the panel, and the documented first-resort recovery knob must be present in it.

152 tests (45 engine + 50 panel + 57 installer). The three security fixes were each verified to
fail against v1.7.2.

## 1.7.2 — 2026-07-18

**Safety release for the optional shutdown-on-done feature.** A ten-agent audit found five
ways the power-off path could fire when it should not, or report success without disarming.
If you use shutdown-on-done, upgrade. The button panel itself is unaffected by these bugs.

Every fix below ships with a regression test that was verified to **fail** against 1.7.1 —
17 of the 18 new engine tests do (the eighteenth guards an invariant 1.7.1 already held).

- **A corrupt arm flag no longer shuts the PC down.** `skip: 0` is the fire sentinel, and it
  was also the default when the flag could not be parsed — so a truncated, empty, or
  malformed flag powered the machine off. No attacker required: the flag was written
  non-atomically, and this tool cuts power mid-write by design. The engine now fails closed,
  consumes the bad flag, disarms, and says so. Flag writes are atomic (temp + rename).
- **A re-entered Stop hook no longer burns the grace turn.** Any hook returning
  `decision: "block"` re-runs Stop hooks within the same user-visible turn — including this
  engine's own MACHINE-ARMED wake. The skip counter decremented twice and fired one response
  early, which is precisely the mid-work shutdown `toggle on` promises not to do.
- **`toggle --off` no longer reports success while leaving the machine armed.** Dash-prefixed
  typos were filtered out as "flags" before the verb check and fell through to the status
  report: exit 0, no stderr, still armed. Unknown options and stray arguments now exit 1.
- **`request-off` now drops the arm it authorised.** The panel's power button watches
  `*.request`, so clearing only that marker made the button go dark while the chat stayed
  armed — the UI asserting "not armed" about a machine that was.
- **The arming gate now has two sides.** `toggle on` refuses without a standing `*.request`,
  but `request-on` creates that marker and both were pre-authorised in `settings.json` — so
  the gate was satisfiable by exactly the thing it was meant to stop, in two unattended
  commands with no prompt. `request-on` is no longer allow-listed: arming costs one approval,
  which the user is present to give. Disarming stays friction-free.
- **The skill no longer re-grants `toggle *`.** Its frontmatter reinstated the wildcard the
  installer deliberately removed, so the narrowing was only half-applied.
- **The test runner no longer reports success when it skipped the engine tests.** With Node
  absent it printed `ALL TESTS PASSED` having run none of the suite that guards the power-off
  path. It now fails closed (`CB_ALLOW_NO_NODE=1` to opt out deliberately).
- **The 1.7.1 modal-latch guard was itself evadable** — it checked the flag's setting side
  only, and passed against a mutant that deleted the clearing side, fully reintroducing the
  1.7.0 deadlock. Now guarded too. (Still a source-text proxy; a behavioural test needs the
  tick decomposed, which is tracked separately.)

### Data safety and the installer

- **`settings.json` is now written atomically and validated first.** It was rewritten with a
  plain `WriteAllText`, which truncates the target and then streams into it — on a file Claude
  Code also writes. A crash or a concurrent write could leave the user with no working Claude
  Code config. Writes now go to a temp file, must parse back, and are swapped in atomically.
- **A too-deeply-nested `settings.json` is refused rather than silently mangled.** PowerShell's
  `ConvertTo-Json` does not error past `-Depth`; it stringifies the over-deep node into
  `"@{k=v}"`, quietly destroying MCP server definitions while still emitting valid JSON. Depth
  raised to 100 *and* the result is rejected if it shows that stringification.
- **Install and uninstall pre-flight `settings.json`.** An invalid or locked file used to abort
  the run half-way — on uninstall that left the skills and engine deleted but the hooks still
  present and pointing at missing files. It now fails before anything is touched.
- **`/pin` and `/unpin` no longer edit `buttons.json` by hand.** The panel guards that file with
  a mutex and merges against a fresh read, but the skills did a plain read-modify-write — so a
  panel edit landing inside a skill's think-time was silently destroyed. Both now call
  `claude-buttons.ps1 -AddButton|-RemoveButton <file.json>`, which takes the same lock and the
  same merge path. Payloads are passed as a file, since a button's text can be a whole prompt.
- **`buttons.json` is written without a BOM**, as the installer's own comment always said it
  should be, and at depth 100 for the same reason as above.

### Accessibility and rendering

- **A lit toggle is now readable.** The active fill paired with the standard foreground measured
  **1.96:1** for an icon glyph — below AA, on the button whose lit state means "this PC is armed
  to power off". The fill is slightly darker and the label draws in white: **5.1:1** readable,
  **3.3:1** state cue. Both are now asserted by the test suite, so the README's contrast claim
  cannot drift away from the code again.
- **Fixed a GDI handle leak that could kill the panel.** In the layered-window push, the device
  contexts were acquired *before* the `try` that frees them, so every failed push leaked two
  handles — and pushes fail precisely when GDI is already under pressure, making it a death
  spiral toward the 10,000-handle ceiling. Failed pushes now also raise a real Win32 error
  instead of failing silently.

### Documentation

- **Two documented config knobs were dead code.** `uiaPaneName` and `uiaSidebarName` were
  parsed and never read again — and the troubleshooting section told users to edit them to
  recover from a Claude app update. Removed **from the documentation**; the parsing is kept so
  an existing `buttons.json` containing them still loads. Troubleshooting now leads with
  `uiaComposerName`, which is the knob that actually matters.
- **Corrected the contrast and target-size claims.** The stated contrast range did not cover the
  states it described; the target-size note claimed a WCAG failure the code does not commit
  (buttons are 27px, meeting SC 2.5.8).
- **Documented shift-click** (shipped in 1.7.1 with no README coverage) and the `vNudge` /
  `tipsOff` fields.
- **New CI-checked invariants** so this class of drift stops recurring: `CB_VERSION` must match
  the newest CHANGELOG heading, no documented config field may be dead code, and any
  interaction advertised in a tooltip must appear in both READMEs.

## 1.7.1 — 2026-07-18

Follow-up fixes from [@RasmusKD](https://github.com/RasmusKD) (PR #3). **Two of these are
regressions in 1.7.0 as shipped** — upgrade if you installed 1.7.0.

- **Strips could stay hidden forever after a Claude modal closed.** `composerLost` was part of
  the `$show` gate, and that gate's early `return` fires *before* `Update-UiaInfo` — the only
  place that clears the flag. So the first modal/menu that hid the strips kept them hidden until
  the panel was restarted. The hide now runs after the UIA read, mirrors stay alive, and the
  re-check pins to 400ms while hidden. A regression test now guards both source invariants.
- **The icon picker crashed on click.** The 1.7.0 fuzzy-search rewrite wrapped the grid builder
  in `.GetNewClosure()`, which rebinds `$script:` to the closure's own module scope, so
  `$script:iconDlg` / `$script:iconPick` were `$null` in the click handler. Rebuilt without
  closures, on the idiom the rest of the file uses.
- **Send could target the wrong pane.** The send path re-derived its composer by nearest-rect
  score, which in a tight grid can pick a neighbouring pane. Strips now focus the composer they
  are bound to; the geometric search remains a logged fallback for a dead element.
- **Clipboard privacy.** Button prompts were enrolled into Windows clipboard history (Win+V) and
  Cloud Clipboard sync — and restoring the previous clipboard does *not* remove the history
  entry. Payloads now carry `ExcludeClipboardContentFromMonitorProcessing`,
  `CanIncludeInClipboardHistory=0` and `CanUploadToCloudClipboard=0`, and the restore is skipped
  (and logged) if another app wrote to the clipboard mid-send.
- **Shift-click inserts without sending**, so a prompt can be extended before it goes. Toggles
  deliberately do not flip on a Shift-click (the command is parked, not executed).
- **A large pasted prompt no longer makes the strip vanish.** The composer's fixed 220px height
  ceiling stopped matching once the box grew; it now scales to 60% of the window height.
- **The strip tracks a growing composer live.** The dock point is stored relative to the composer
  so each tick can refresh geometry from one cached rectangle instead of redoing the tree walk.
- **`uiaComposerName`** is configurable in `buttons.json`, so an aria-label rename on Claude's
  side is self-healable without a code change.
- Toggles now flip *after* delivery rather than before, so a failed paste plus an aborted
  fallback can no longer leave a button lit with nothing sent.

## 1.7.0 — 2026-07-18

Incorporates the community rework from [@RasmusKD](https://github.com/RasmusKD) (PR #2) — thank you.
All four tiers were taken; the 1.6.x hardening (clipboard-restore, mutex handling, config
self-heal, accessibility names/roles) was preserved and the rework builds on top of it.

- **Composer-anchored docking (Tier 3).** The strip now docks to the chat's *composer* group
  in the Chromium accessibility tree rather than measuring the pane and scanning the button row.
  This naturally follows split/stacked panes and keeps the strip under the chat when an in-chat
  panel is open — the case 1.6.1 clamped for — without the width-heuristic.
- **Transparent layered strips (Tier 3).** Each strip is a per-pixel-alpha layered window
  (`UpdateLayeredWindow`) that sits directly on the bottom bar with no visible backing rectangle,
  so the buttons read as native chrome. The dot-grip is replaced by a **⋮ kebab menu**.
- **Reliable send (Tier 2).** Composer detection makes typing target the real prompt box;
  the send path was reworked to survive the app's focus model.
- **WinEvent-driven refresh (Tier 2).** Foreground/location changes drive redraws via
  WinEvent hooks instead of polling alone, cutting latency and idle wakeups.
- **Safe-gains bundle (Tier 1).** Expanded icon set (~134 Segoe Fluent glyphs), plus the
  smaller robustness fixes from the fork.
- **Engine + installer hardening carried forward.** Arm-requires-intent gate (a bare
  `toggle on` is refused without a standing request or fresh machine switch), per-chat disarm,
  absolute `shutdown.exe`, 12h machine-switch stale guard, smoke-test-gated install.
- **Tests:** 16 engine + 16 panel tests (adds the arm-gate, per-chat, unknown-verb, and
  Escape-SendKeys encoding cases); CI runs the suite + PSScriptAnalyzer on `windows-latest`.

## 1.6.1 — 2026-07-18

- **Strip no longer drifts when an in-chat panel is open.** Background tasks / preview panels
  live *inside* the same "… pane" accessibility group as the chat, so the pane's width spanned
  chat + panel and the strip was placed midway between them. `Measure-Pane` now clamps each
  pane's effective width to its "Chat messages" column (when one is present and a panel clearly
  occupies the right side), so the strip docks under the chat itself. The bottom button-row
  scan uses the clamped width too, keeping the vertical anchor on the chat's own buttons.
  The accessibility name is configurable via `uiaChatName` in `buttons.json` (default
  `"Chat messages"`).

## 1.6.0 — 2026-07-17

Final review band — accessibility + an actual test suite:

- **Accessibility**: owner-drawn buttons now expose an accessible role and name (label + scope +
  on/off state) and the grip announces as "Claude Buttons menu" (WCAG 4.1.2). Per-chat buttons get
  a brighter, thicker border and toggle-on buttons show a filled dot, so scope/state aren't
  color-only (1.4.11, 1.4.1). Keyboard-only limits and the native-size trade-off are documented.
- **Tests**: a real suite under `tests/` — 12 engine tests (`node --test`, exercising the whole
  shutdown-on-done state machine against a throwaway USERPROFILE, nothing shuts down), 10 panel
  config-lifecycle tests through `-SmokeTest`, and static parse checks. `tests\run-all.ps1` runs
  everything; a GitHub Actions workflow runs it on `windows-latest`.

## 1.5.1 — 2026-07-17

Fixes for regressions the adversarial verification panel found in the 1.4.3–1.5.0 changes:

- **Clipboard clobber fixed.** The long/multiline paste checked the foreground *after* it had
  already overwritten the clipboard, so an aborted paste discarded the user's clipboard. It now
  checks foreground before touching the clipboard and restores in a `finally`.
- **Toggle desync window closed.** The on/off flip now happens immediately before each actual
  send (after the per-path foreground re-check), so no abort can leave a non-`stateGlob` toggle
  showing the wrong state.
- **Abandoned-mutex handled.** `AbandonedMutexException` (a prior lock holder died) is now treated
  as "acquired" so the lock is released, instead of being leaked.
- **Config self-heal is time-bounded.** A transient startup lock still self-heals, but a
  permanently corrupt `buttons.json` no longer makes every tick re-read the file forever.
- **Machine-wide shutdown wake path** now emits a forward-slash script path so it matches the
  scoped allow-rules (was a latent slash mismatch).

## 1.5.0 — 2026-07-17

Technical-debt band from the 8-agent review — mostly performance:

- **The expensive UI Automation pass is skipped entirely while the panel is hidden.** The window
  find + foreground gate now runs before the UIA walk, so when Claude is backgrounded the panel
  does no accessibility-tree work at all (previously it kept polling ~every 1.5–5 s, burning
  battery for no visible benefit).
- **UIA reads are cached.** Pane/button geometry and names are fetched in one batched cross-process
  request (`CacheRequest`) instead of a round-trip per property.
- **A transient config-lock at startup now self-heals**: if `buttons.json` was momentarily locked
  and the panel fell back to defaults, it now reliably reloads the real file on the next tick.
- **Icon-picker resource leak fixed**: one shared tooltip instead of ~40, and the large icon font
  is disposed.
- Removed dead code (leftover scope-toggle localization strings).

Deliberately **not** done (documented as accepted debt): the full decomposition of the timer tick
and the ~40 script-scope globals into state objects, and per-button GUID ids. On a working
single-file tool these are high-churn/low-user-value refactors whose regression risk outweighs the
maintainability gain — the targeted fixes above capture the real wins.

## 1.4.4 — 2026-07-17

Second hardening band from the 8-agent review ("should fix before next release"):

- **Toggle no longer desyncs on an aborted send.** The on/off flip now happens *after* the
  foreground check, so a click that lands while Claude isn't foreground no longer leaves a
  non-`stateGlob` toggle stuck in the wrong state.
- **Clipboard fully preserved for long/multiline pastes.** The prior clipboard is now snapshotted
  across all formats (images, files, rich data) and restored — not just plain text.
- **Foreground re-checked immediately before each send/paste** (tighter TOCTOU window).
- **Config mutex only released when actually acquired** (a busy lock no longer risks releasing a
  mutex the panel doesn't own).
- **Docs:** README gains a full `buttons.json` config reference (top-level + per-button fields),
  the complete 42-icon list, `uiaPaneMatch` added to troubleshooting, and a keyboard/AT note. The
  Danish README is rewritten to match current behavior (it still described the superseded v1
  shutdown and omitted icons/toggles/multi-pane).

## 1.4.3 — 2026-07-17

Hardening from an 8-agent code review (the "must fix before wider distribution" set):

- **Corrupt buttons.json no longer kills the panel.** An unreadable/locked config now falls
  back to the shipped defaults (then an empty config), logs it, and keeps running instead of
  throwing — previously the hidden-launched panel just never appeared. The bad file is left
  untouched on disk.
- **`install.ps1 -Update` now refreshes the shutdown engine + skill** if the feature is already
  installed (it was silently left stale before).
- **settings.json is written without a BOM** (plain UTF-8) for maximum JSON-reader compatibility.
- **Shutdown allow-rules are scoped to the exact subcommands** the skill runs (request-on,
  request-off, on --this-turn, off, status) instead of a blanket `toggle *` wildcard.
- **Stale machine-wide switch is ignored.** The shutdown engine now ignores (and clears) a
  `MACHINE-ARMED` file older than 12 h, so a forgotten switch can't power off an unrelated
  session later. Shutdown fires and machine-wake events are logged to
  `~/.claude/shutdown-on-done/shutdown-on-done.log`; a leading BOM on the hook payload is stripped.
- **The install smoke test now gates**: install aborts (without launching) if the panel doesn't
  print `SMOKE-OK`.

## 1.4.2 — 2026-07-17

- **Dark scrollbars.** The multiline prompt editor and the icon grid showed a white classic
  scrollbar; they now use the dark Explorer scrollbar theme (`SetWindowTheme DarkMode_Explorer`).

## 1.4.1 — 2026-07-17

- **Dark dialogs.** The "type your own command" and rename flows used the plain white Windows
  `InputBox`. Replaced with a dark themed single-line dialog, and gave all dialogs (icon picker,
  prompt editor, input) a dark title bar via DWM. No more white boxes.

## 1.4.0 — 2026-07-17

- **Reworked the pin menu.** *Pin new button* now has two submenus — **Only this chat** and
  **Global (all chats)** — each holding the full command list. Pick scope and command in one
  motion; no more scope toggle that closed the menu and forced you to reopen it.
- **Fix: the panel vanished while pinning.** The old "keep menu open" trick reopened the menu
  as an unowned popup, which stole foreground from Claude and made the panel hide until you
  clicked back into the chat. That trick is gone, and the panel now stays visible whenever its
  own menu or a dialog is open. Pins now show up immediately.

## 1.3.4 — 2026-07-17

- **Fix: the icon picker did nothing (and could freeze the menu).** The grid's click handler
  used `.GetNewClosure()`, which captured `$this` as `$null`, so clicking any icon cleared the
  icon instead of setting it. The picker (and the text/prompt dialog) now also activate and come
  to the front, so they can't open behind another window and block the panel modally out of sight.

## 1.3.3 — 2026-07-17

- **Fix: strips reloaded on every pane while dragging a chat in/around.** Pane geometry and
  pane content are now tracked separately — moving or resizing panes only repositions the
  strips; buttons are rebuilt only when a pane is added/removed or a pane's chat changes. No
  more flicker across all panes during a drag.

## 1.3.2 — 2026-07-17

- **Fix: `/pin` wrote to the wrong file.** The panel rewrote the skills' path marker on every
  start — including `-SmokeTest` runs from a dev/repo folder — so a live install's marker could
  point at a non-existent buttons.json and pins silently went nowhere. The marker is now written
  only by the real running instance.
- **Visual icon picker**: *Set icon...* now shows a grid of the actual glyphs to click, instead
  of a text field of names.
- Fix: `Move left/right` used `$host`, clobbering PowerShell's automatic `$Host` variable.

## 1.3.1 — 2026-07-17

- **Fix multi-pane detection**: the app names split panes "Primary pane", "Secondary pane",
  "Tertiary pane"… — the panel only matched "Primary pane", so extra panes got no strip. Now
  matches every Group whose name ends with "pane" (configurable via `uiaPaneMatch`).

## 1.3.0 — 2026-07-17

- **Multi-pane support (side-by-side / grid view)**: the panel now detects every chat pane and
  shows a strip under each one. Global buttons appear in all panes simultaneously; per-chat
  buttons appear exactly under their own pane (matched by the pane's chat title). Toggle state,
  ordering and removal stay in sync across all strips; compact mode keys off the narrowest pane.

## 1.2.0 — 2026-07-17

- **Shutdown-on-done engine** (contributed by Rasmus) replaces the v1 Stop hook: the agent
  judges true completion (background tasks included) and arms the shutdown only as the final
  action of its final wrap-up. `/shutdown-on-done on|off|status`, machine-wide switch,
  `.request` markers for UI state, dry-run mode, 60 s grace. Installer migrates v1 installs.
- **Custom hover tooltips**: themed tip box (the built-in WinForms ToolTip is unreliable on a
  no-activate window) showing command, scope, behavior and an optional per-button `desc`.
- **Free placement**: *Position → Free placement* moves the strip with the mouse; one click
  drops it anywhere (anchored to the Claude window, persisted). *Auto* re-docks it.
- Default shutdown power button ships with the engine (stateGlob-backed, confirm-to-arm).

## 1.1.0 — 2026-07-17

- **Icon buttons** (`"icon": "mic"`): mic-sized round buttons using the built-in Segoe Fluent
  Icons font (Lucide-style names + raw hex codepoints).
- **Toggle buttons** (`"toggle": true`): mic-style on/off with `textOn`/`textOff`;
  filesystem-backed truth via `"stateGlob"`; confirm gates arming only (disarm is one click).
- **Long standard prompts**: multiline editor (*Other: type your own...* / *Edit text/prompt...*),
  atomic clipboard paste for text >80 chars or multiline, clipboard restored afterwards.
- New glyphs: broom, terminal, shield, copy, link.

## 1.0.0 — 2026-07-17

- Initial release: dockable button strip for the Claude desktop app (Windows), global and
  per-chat buttons, self-aligning via UI Automation, instant pin menu, two-click confirm,
  EN/DA UI, safe installer/uninstaller with opt-in shutdown feature.
