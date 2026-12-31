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
- **owner:** the Supabase access token was replaced 2026-12-27, and the new one was pasted into a
  session. Rotate it when convenient, and revoke any older ones still in the dashboard.
- **owner, decision:** the photo pager's share button. You asked for it to go and for "Save to
  camera roll" in the three-dots menu instead. Two facts held it: the feed's "Save to Camera
  Roll" opens the share sheet rather than saving, and removing the button leaves the share
  export print unreachable. Options: keep the print reachable from the menu, park the print, or
  change the pager only. `blocked: owner`
- **owner:** app icon layers with dark and tinted variants, and the brand mark. Need Icon
  Composer and the source art. `owner`

## 1.7.16, on TestFlight, not submitted

- **The app froze for nine seconds when the keyboard came up on Post** (1.7.15 freeze reports from
  two people, Dec 23 and 25; most likely the Dec 19 caption report too). The keyboard left the
  hidden camera less height than width, it took that for the open Duo and built a new viewfinder.
  The camera now judges the full display, as the tabs do.

On device, on a 6.1 inch phone:
1. Camera tab, open your newest shot bottom right, Post, tap the caption, type, close the
   keyboard. No freeze at any point. Try it with the emoji keyboard too, which is taller.
2. Back on the camera: the viewfinder is live and takes a photo.
3. The Duo, open and closed: the camera looks as it did.

## Also in 1.7.16, from build 520

- **People you know stays longer.** It left the Feed at three follows; now it stays until six, and
  adding someone brings the next person up. The Darkroom's "Find people you know" line follows
  the same rule.
- The zoom control is gone from the camera when access is off or something else has the camera.
- A photo that failed to load has a retry you can see on Paper and VoiceOver can name.
- Database scenario tests fail on any false check, and CI runs the two that hold today.

On device:
1. An account following fewer than six people: the row shows three people, Add one, the next
   appears; it goes at six.
   From the build after 520: open the app in airplane mode, reconnect, leave the Feed and come
   back, and the row appears. Block someone in the row and they leave it.
2. Paper, airplane mode, scroll to photos not loaded before: the retry arrow is easy to see, and
   tapping it back online loads the photo without opening anything.
3. From the build after 521: have a friend use "Start another with this group" on a finished roll,
   tap Join on the Invited card in the Rolls tab, then open the camera. It shows that roll's name,
   not Personal.
4. From the build after 522: signed out, type an open roll's code with a new email and sign up. The
   join sheet opens by itself and says you joined that roll.

## Also in 1.7.16, from the build after 523

- **A freeze report says what the app was stuck on.** The main thread's call stack is read about 1,
  3 and 8 seconds into a freeze and sent with the report, also when the app is closed during it.
  Prompted by an 11.8 second freeze on the Feed (Dec 29) that could not be explained.

On device: use the camera, Feed and a roll for a few minutes. Nothing feels different. The next
freeze anyone has shows "stuck in" in its detail on the admin page.

## On device, from 1.7.13

1. Cold open the Feed on a slow connection (or Low Data Mode): the cards come in without the
   long skeleton wait.
2. Have a second account send you a friend request, then open their page: it reads "Add back",
   not "Add friend", on the first look after a fresh launch.

## On device, from 1.7.15

1. Darkroom with a long library, airplane mode on during the first open after install (or
   after signing in): the bottom row reads "Couldn't bring in older shots." with Try again,
   not a spinner. Turn the network back on: it carries on by itself.
2. In a roll with a friend, open one of their shots in the roll and zoom in; have them delete
   it. When the roll catches up (its 60-second check), the next shot shows at normal zoom. On
   the Duo, the same with the docked Darkroom viewer after a pull to refresh.

## Queued

From the 1.7 release audit (2026-11-16). Re-checked 2026-12-18 where noted; the rest are
unverified since.

- Folding continuity: the Darkroom clears its selected photo on fold, Rolls returns to the list,
  month boxes stay full screen. Pick one rule: content opened on purpose survives a fold.
- Inactive tab labels: about 4.3:1 on Paper, 4.5:1 on Slate against the actual tab background.
  Raise the contrast, Paper first.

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
