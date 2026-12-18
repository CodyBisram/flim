# Pending

What is queued, blocked, or waiting on the owner. Only open items live here: when something
ships, delete its entry. The record of what was done is git history (the long version of this
file, with every entry from 1.5 through 1.6.3, is at commit 7f44060).

`docs/BACKLOG.md` is a different thing: the `/backlog-burn` ledger for mechanical cleanup only.

Statuses: `queued`, `in progress`, `blocked: <what on>`, `owner`.

Rewritten 2026-12-18, the day 1.7.13 (build 513) went live.

## Owner

- **owner, Mon 2026-12-21:** switch the App Store promotional text back to the standing line in
  `docs/APP_STORE.md`. The JOINUS line stops being true at the end of Sunday Dec 20 ET.
- **owner:** revoke the older Supabase personal access tokens in the dashboard (the one from the
  1.7 release day was due to go after that release). The current one was pasted into a session
  on 2026-12-18; rotate it when convenient.
- **owner, decision:** the photo pager's share button. You asked for it to go and for "Save to
  camera roll" in the three-dots menu instead. Two facts held it: the feed's "Save to Camera
  Roll" opens the share sheet rather than saving, and removing the button leaves the share
  export print unreachable. Options: keep the print reachable from the menu, park the print, or
  change the pager only. `blocked: owner`
- **owner:** app icon layers with dark and tinted variants, and the brand mark. Need Icon
  Composer and the source art. `owner`

## On device, from 1.7.13

1. Cold open the Feed on a slow connection (or Low Data Mode): the cards come in without the
   long skeleton wait.
2. Have a second account send you a friend request, then open their page: it reads "Add back",
   not "Add friend", on the first look after a fresh launch.

## 1.7.14, in progress

- **Darkroom "Bringing in older shots" can spin forever.** The library backfill stops quietly
  when a page read fails, leaves the library incomplete, and the row keeps saying it is
  bringing in older shots after the work has stopped. Needs a failed state with Retry, and a
  resume on reconnect. `in progress`
- **State-ordering sweep.** Look for the same-update `onChange` ordering class that bit the
  feed card (several values changing in one update, handlers reading each other's half-applied
  state) in the photo pager, the roll reveal and the Darkroom; and for services that write
  state after an `await` without checking the account is still the same. `in progress`

## Queued

From the 1.7 release audit (2026-11-16). Re-checked 2026-12-18 where noted; the rest are
unverified since.

- Folding continuity: the Darkroom clears its selected photo on fold, Rolls returns to the list,
  month boxes stay full screen. Pick one rule: content opened on purpose survives a fold.
- A failed image's retry glyph is white at 50% on Paper and is an unlabeled tap gesture. Make
  it a labeled Retry button with real contrast.
- Inactive tab labels: about 4.3:1 on Paper, 4.5:1 on Slate against the actual tab background.
  Raise the contrast, Paper first.
- Camera, permission denied: the zoom pills still sit under "Back to Feed". Hide camera
  controls in the denied and error states. (Re-checked 2026-12-18: the zoom overlay has no
  permission guard.)
- Release SQL scenario tests select booleans and roll back, so a false assertion does not fail
  the job. Fail on any false or null.

Older, still wanted:

- A visual token pass (type, radii, spacing, colors, motion, haptics), reviewed on screenshots.
- The roll contact sheet: "Save all" hands the share sheet loose JPEGs. One print with the
  roll's frames, its name and date. The Chapters "Share as a contact sheet" stub waits on the
  same layout.
- Naming: shots, frames or something else. Copy says "shot" for now.

## Known, no action

- `flim-mark-developed` runs every 5 minutes (read off production 2026-12-18). Record it in
  the next migration that touches cron.

## Parked on purpose

Re-proposing one of these without new information wastes a cycle.

- R2 migration: behind the weekly tripwire, which has not fired.
- Save-all bounded parallelism: needs a measurement on a real large roll.
- Swift 6 language mode: the strict-concurrency count is tracked by CI so it cannot grow quietly.
- Home-screen photo widget.
- Contact-sheet roll rows, and a contact-sheet restyle of the Darkroom grid.
- Shadow grain and flash falloff: both tried and reverted on device.
- The account-delete page's "save all N photos first" offer: needs a full-library export path.
- Notification asks for founders without a device token: owner chose to leave them (2026-12-17).

## Decided: no

- Home merge (Feed and Activity together).
- Roll renaming, and the inline-editable roll title.
