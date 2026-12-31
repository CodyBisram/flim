# FLIM: App Store Connect listing

Copy-paste-ready metadata + a screenshot plan + reviewer notes. Tweak the voice to taste.

---

## Name & subtitle

Decided for 1.3 and NEVER APPLIED: App Store Connect still carried
`FLIM: Disposable Film Camera` on 2026-08-20 (verified against the live listing via the API),
because the rename is an owner-only ASC step and it slipped. Apply it with the 1.4.2 submission;
name and subtitle only ship with a version, so this is the moment.

| Field | Value | Chars |
|---|---|---|
| App name | `FLIM: Disposable Camera` | 23 / 30 |
| Subtitle | `Shoot film with your friends` | 28 / 30 |

Why dropping `Film` from the name is right, restated from the 1.3 decision below: FLIM and Film
two words apart reads as a typo, Apple does not fuzzy-match the pun, `film` stays fully indexed
from the subtitle, and the keyword field was already deduplicated assuming this name. FLIM also
now ranks first for the query `FLIM` regardless, so the brand token is doing its work without
help.

The App Store name is not the home screen name. `CFBundleDisplayName` is `FLIM` on both the app
and the widget target, so the icon stays four characters no matter how long this field gets.

### The version to switch to when signups open

`film` sits in the subtitle today. Whether moving it into the name would rank it any higher is
genuinely unsettled: Apple does not publish the relative weight of the name and the subtitle, and
ASO practitioners disagree, with a common view being that the name leads slightly and a credible
view being that the two are equivalent. If they are equivalent, moving `film` buys nothing at all
and the question answers itself.

Either way it was not done for 1.3, for two reasons that do not depend on the weighting.
`FLIM: Disposable Film Camera` puts FLIM and Film two words apart, which reads as a typo (Apple does
not fuzzy-match them, so the pun buys nothing and only costs clarity). And while the app is
invite-only, someone who finds it by searching a broad term downloads it, hits an invite wall, and
leaves. Ranking for discovery terms optimises a funnel that is deliberately closed.

When the invite list opens, the pair below is worth revisiting. Its real gain is not `film`, it is
`shared` and `rolls`, which we rank for nowhere today:

| Field | Value | Chars |
|---|---|---|
| App name | `FLIM: Disposable Film Camera` | 28 / 30 |
| Subtitle | `Shared rolls with your friends` | 30 / 30 |

Both fields are metadata, editable on any submission, so this costs nothing to defer.

## Promotional text (170 char max, editable anytime without review)
> JOINUS window, 2026-12-17 to 2026-12-20: No invite yet? Enter code JOINUS through Sunday. Start a roll for the trip or the night out. Everyone shoots into it, and twelve hours later the roll reveals at once. (166 chars. The code stops working at the end of Sunday Dec 20 ET: switch back to the line below on Monday Dec 21.)
>
> Standing: Start a roll for the birthday, the trip, the night out. Everyone shoots into it, nobody sees a frame, and twelve hours later the whole roll reveals at once. (156 chars, from 2026-10-15)
>
> Superseded, 1.5.1 window: Chapters: on the first of the month, the month you shared arrives on your page. It plays like a reveal and ends on the month in numbers. Every past month is there. (162 chars, for the 1.5.1 window)
>
> Superseded, 1.5 window: The reveal lost its timer: page a developed roll at your own speed. Invites are finite now, three each, and you earn one back when the friend you brought in shoots theirs. (169 chars, for the 1.5 window)
>
> Superseded, 1.4.2 window: New: badges for how you shoot, a Darkroom widget, a widget that resurfaces last month's frames, and a one-tap shutter on your Lock Screen. (135 chars)
>
> Evergreen, switch back anytime: Shoot together, wait together, see them together. FLIM is a disposable camera for your group. No filters to pick, no likes to chase, no feed to fall into.
>
> Previous (also fine, evergreen): Shoot on film, wait for it to develop, and share the moment with the people who actually matter. No likes to chase. No feed to doomscroll. Just your people.

## Description

Updated 2026-10-15 for 1.6.3: the opening now leads with shared rolls and says up front that FLIM is invite-only (see "Why the opening changed for 1.6.3" below). Previously updated 2026-09-13 for 1.5.3. 4000 char max.

> **PASTE ONLY THE INDENTED BLOCK BELOW.**

    FLIM is a disposable camera you share with your friends.

    Start a roll for the birthday, the trip, the night out, and everyone shoots into it. Nobody sees a frame until the whole roll reveals at once, twelve hours after it started, not even the person who took it. The waiting is what makes the reveal worth showing up for. Shots you take for yourself land in your Darkroom right away.

    FLIM is invite-only. You join with a code from a friend, so everyone you meet here is someone a friend chose to let in.

    Real film feel. Every photo gets FLIM's film look baked in at capture: warm color, fine grain where film puts it, and the soft red glow real film gives a bright window or a streetlight. No filters. No sliders. One look, applied the moment you shoot, the same for everyone. Share a photo and it goes out with the orange date stamp burned in, as a print, a story, or the full frame. Every roll you are in is yours to save, all of it.

    Rolls for your people. Start a shared roll with up to 50 friends and shoot into it together. Everyone's photos land in the same place, and the whole roll develops at once. Trips, parties, nights out, all revealed together. Watch a roll fill up as its reveal gets closer, with a countdown on your lock screen, then play it back one shot at a time. Near-identical shots stack, a frame that came out black or blurred is marked so the call is yours, and once you have watched a reveal it stays watched on any phone you sign into. Join with an invite code, comment on each other's photos, react with emojis. When the reveal ends, start another with the same group in one tap; everyone gets an invitation they can decline. A roll's code even gets a friend who is not on FLIM yet in, with the roll ready to shoot into.

    Chapters. On the first of every month, the month you shared arrives on your page as a cover. It plays like a reveal, fifteen frames picked on your phone, and ends on the month in numbers: your most reacted shot, your biggest fan, the hour you shoot at. You decide which numbers other people see. Every past month is already there, and any month can be shared as a contact sheet.

    A feed that's yours. Follow friends, see what they post, react and comment. Your photographs are seen by the people who follow you, and nobody else. Mention someone with @ to bring them into it. FLIM is invite-only, so everyone you see is someone a friend chose to let in. The friend who invited you is named before you join, and you follow them from the start. Find friends by who you already know: people who follow you, people in your rolls, the people your inviter brought in. No public like counts. No algorithm deciding what you look at. No strangers.

    FEATURES
    • One film look, applied at capture, no post-processing
    • Twelve hour development window, with a roll's shots revealing together
    • Shared rolls with up to 50 members, joined by invite code
    • A reveal that plays your roll back one shot at a time, with a lock screen countdown
    • Chapters: every month you shared, as a playable recap with the month in numbers
    • Exports with the date stamp burned in: print, story, or full frame
    • A private feed from the people you follow, and friend suggestions that say why
    • Reactions, comments, and @mentions on photos and posts
    • Photo tagging you can edit any time, and you can untag yourself from anything
    • Blocking and reporting, reviewed within 24 hours
    • One daily notification rounding up what friends posted, instead of one per photo
    • Email sign-in with a one time code, invite only
    • Dynamic Type up to the largest accessibility sizes, VoiceOver labels throughout

    You need an invite to join. If you do not have a code yet, ask the friend who sent you here.

### Why the opening changed for 1.6.3

Two changes, made 2026-10-15 after an outside growth review (Superapp) read the listing the way a
stranger does.

The shared roll now opens the description. Before, the opening led with the personal Darkroom and
the rolls paragraph came third, yet the roll is the thing no other camera app does, and it is the
benefit the review found the App Store's written reviews support. Birthdays, trips and
nights out name the occasions people start a roll for.

Invite-only moved up from the bottom, which reverses the 1.2 cut below on purpose. That cut was about
a call to action ("Grab an invite") taking the best spot on the page. This is different: App Store
search brought 10 of 30 first-time downloads between 2026-09-14 and 2026-10-09 (docs/asc), and
every one of those people needs an invite before they can sign in. Saying so before they tap Get is
cheaper than losing them after. The closing line ("You need an invite to join") stays.

### Why this differs from the 1.2 description

Three deliberate cuts, kept here so nobody restores them by accident.

"Every reveal feels like a little surprise waiting to happen" told the reader what to feel, and
"little surprise" undersold the mechanic the whole app is built on. Replaced with the fact stated
plainly: nobody sees them early, **not even the person who took them**. That had never been said
anywhere in the copy and it does the persuading on its own.

"Just one beautiful look that works for every moment" went the same way. Beautiful is the reader's
call, and "works for every moment" is filler. What replaced it, grain through the midtones where
film puts it, is lifted from our own 1.2 release notes and is the most convincing sentence written
about the look so far.

"Grab an invite from a friend and start shooting" moved from the end of the opening paragraph to
the very bottom. It is a logistics note, and it was occupying the strongest real estate on the page.

## Keywords (100 char max, comma-separated, no spaces)

`photo,retro,vintage,analog,rolls,develop,instant,private,social,grain,polaroid,album,35mm,lofi,dump`

99 chars. Rewritten for 1.3 because the name and subtitle changed.

The rule that drives this list: **Apple indexes the app name, the subtitle, and the keyword field
together and deduplicates across all three.** A word already in the name or subtitle is dead weight
here. The previous list carried `disposable`, `camera`, `film` and `friends`, all four of which now
appear in the name or the subtitle, so roughly 31 characters of a 100 character budget were buying
ranking we already had. Removing them freed room for `polaroid`, `album`, `35mm`, `lofi` and `dump`.

This holds regardless of how the name and subtitle are weighted relative to each other, which Apple
does not publish and which practitioners disagree about. Deduplication is the part that is not in
dispute.

`dump` looks odd alone. Apple builds combinations across indexed terms, so `photo` plus `dump`
covers "photo dump", which is how the people this app is for actually describe it. The same
mechanism means `film` in the subtitle plus `camera` in the name already covers "film camera"
without either word appearing here.

Two rules if this is edited again: never repeat a word across name, subtitle and keywords, and do
not add plurals of words already present. Apple handles both.

## What's New (version 1.7.16), draft 2026-12-30, build TBD (523 expected)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Fixed a freeze some people hit when adding a caption to a post. Thank you to everyone who told us.

    New here? People you know stays in your feed until you've added six friends, and adding one brings up the next.

    Fixes. A photo that didn't load has a retry button you can see on Paper. The zoom control steps aside when the camera isn't available.

### Ship notes (internal, do NOT paste)

Not build 520, 521 or 522. 521 keeps People you know working after a failed load, and drops someone
you block from it. 522 points the camera at a roll you join from the Invited card on the Rolls
tab. The build after 522 puts someone who signs up by typing a roll's code into that roll. No server change has to land first. No new data collection, so the App
Privacy label is unchanged.

After submitting: `gh workflow run asc-watch.yml -f version=1.7.16`. When it is live:
`update app_release_gate set latest_version = '1.7.16';`

## What's New (version 1.7.15), build 517, live 2026-12-21

Shipped with the 1.7.14 text below, unchanged. Build 517 is 1.7.14 plus the freeze detector
(26adfeb): every crash, hang and freeze report now carries the app's recent events. ASC version
1.7.14 was never released on its own; 1.7.15 replaced it in review. Approved and live
2026-12-21 16:43Z. Gate: `update app_release_gate set latest_version = '1.7.15';`

## What's New (version 1.7.14), build 516, approved 2026-12-20

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    The Darkroom tells you when older shots stop loading, with a Try again button, instead of spinning forever.

    Fixes. If a shot you're viewing gets deleted, the next one opens at normal zoom. Better reporting to help us track down a freeze some people hit while adding a caption.

### Ship notes (internal, do NOT paste)

Submit build 516: it adds screen names to the camera diagnostic on top of build 515 (f0b77c6),
which was checked on the owner's phone 2026-12-20 (camera, a Darkroom post with a caption). No
server change has to land first.

After submitting: `gh workflow run asc-watch.yml -f version=1.7.14`. When it is live:
`update app_release_gate set latest_version = '1.7.14';`

## What's New (version 1.7.13), build 513, draft 2026-12-17

Leads with the highlights reel, the change people in big rolls asked for (the Epcot and
Jollywood rolls, 295 and 205 frames, that nobody finished).

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Big rolls get a highlights reel. When a roll comes back with more than 30 shots, the reveal plays the best 30 from across the day, with at least one from everyone who shot. Tap See all to go to the whole roll whenever you like.

    Reaching the last frame of a reveal now counts as watching it, so the Rolls dot clears on its own.

    The feed loads faster when you open the app.

    Fixes. Someone who asked to be friends shows Add back on their page. The comment bar sits flush with the keyboard. Roll photos no longer have a date stamp over the frame.

### Ship notes (internal, do NOT paste)

Submit build 513 (9a7a19d; the two commits after it are data files only). CI's Build & test and
Deploy to TestFlight both passed on it. No server change has to land first: the one 1.7.13-era
migration (2026-12-15_cron_edge_timeouts.sql) only affects the edge-timeout count. No new data
collection, so the App Privacy label is unchanged. The review account (applereview) is intact.
After submitting: `gh workflow run asc-watch.yml -f version=1.7.13`. When it is live:
`update app_release_gate set latest_version = '1.7.13';`

## What's New (version 1.6.3), build TBD, updated 2026-10-21

Leads with reacting from a notification, since it is what every member will notice first (updated
2026-10-21; first paragraph reworded and approved 2026-10-23, when a reaction began opening its
post); then the invite wall, the
first thing a new person meets, then Spotlight.

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    React right from a notification. Press and hold the noon roundup, or a notification that you've been tagged, to see the photo, then tap ❤️, 🔥 or 😂 to react and jump straight to the post.

    Replies stay with the comment they answer. Reply to someone and yours sits right under their comment, and they'll know you replied.

    No code yet? Ask a friend for one right from the sign-in screen, or join the waitlist and we'll write to you when there's a spot.

    When someone joins with your invite, you'll hear about it, and you can follow them back straight from the notification.

    Spotlight is easier to keep up with. Each week's picks stay at the top of your feed until you've had a look, you get a reminder before the week closes, and if your frame is chosen you can share it to your story.

    New here? FLIM nudges you to say hi to the friend who invited you.

    The daily roundup of your friends' posts now arrives at noon your time, wherever you are.

    New notification sound.

    Fixes. Posting from the sort deck always posts the photo you picked. Signing out warns you if shots are still waiting to upload. A sign-in code you've typed survives losing signal. Plus smaller fixes across rolls, recaps, the camera and the feed.

### Ship notes (internal, do NOT paste)

Submit the build that carries the notification service extension (not 437 or 438, which lack the
reactions the first paragraph describes). Before the first push of it, run
`bundle exec fastlane certificates` locally once: it registers the App ID
com.flim.app.NotificationService and adds its profile to the certs repo; without that, CI's
archive fails. Deploy send-daily-digest and send-social-push before or after, either order:
a build without the extension shows the same pushes with no photo and no buttons. Before submitting: add Name to the App Privacy label (the waitlist
asks for a first name) and sign in once with the review account on 437. After submitting, start
the review watch: `gh workflow run asc-watch.yml -f version=1.6.3`. When it is live:
`update app_release_gate set latest_version = '1.6.3';`

## What's New (version 1.6.2), draft 2026-09-30, build TBD (421 expected)

Submit after 1.6.1 is live. Leads with what a person can see (badges, offline, the iOS 26 look);
the rating prompt is never mentioned (Apple's card speaks for itself, and the app's own voice
does not talk about ratings).

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Three new badges. Recruiter, for when three people you invited are still shooting a month later. Feedback, when something you told us changed FLIM. Bug Catcher, when you found a bug and it got fixed. The team at FLIM gives you the last two.

    FLIM works without a connection. Open it in the subway or on a plane and you land in your own account with the camera ready; your shots queue and go up on their own when you're back online, and the feed, Darkroom and rolls fill in without a relaunch.

    Posts you have read stay read. The feed no longer marks a day as new after you have looked at it, and a post you open from a notification or Activity counts as seen.

    A cleaner look. On iOS 26, sheets, buttons, toasts and the tab bar use the system's glass. On every phone, the buttons at the top of the screen are the same size and shape, and the Feed tab has a new icon.

    Fixes. The Darkroom opens on your latest shots and never calls a month empty when it isn't. New notifications show as a red dot. Every notice in the app is one consistent capsule with its own feel. Flip camera has a clearer icon. Invite links opened while you're already signed in say so instead of doing nothing.

**Promotional text for the 1.6.2 window** (165 / 170; editable any time without review):

    Three new badges, a camera that works without a connection, and a feed that remembers what you've seen. Plus Spotlight: put up one frame a week for the team at FLIM.

### Ship notes (internal, do NOT paste)

Submit build 428 (503fa86). After submitting, start the review
watch: `gh workflow run asc-watch.yml -f version=1.6.2`. When it is live:
`update app_release_gate set latest_version = '1.6.2';`. Hold hand-given badge awards for people
still on 1.6.0 or 1.6.1 until they update (an unknown badge lit "New badge to see" on those builds).

## What's New (version 1.6.1), build 418, 2026-09-29

1.6.0 (build 413) went live 2026-09-29. Most people are updating straight from 1.5.3, so this leads
with Spotlight again, now with the end-of-sort sheet, then the flash fix and the 1.6.1 polish.

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Spotlight. Each week, put up one frame you shot that week, and the team at FLIM chooses a few to show everyone as a short strip in the feed. When you finish sorting, FLIM offers the frames you just posted that can go up: choose one and put it up, or swap it for the one that's already up. You can also press and hold any of this week's posts in your feed, on your page or in your Darkroom. Only the team at FLIM sees what you put up. If yours is chosen, you get a notification, a Spotlight badge, and the frame on your page for everyone to see.

    Flash photos look right again. Shots with the flash in a dark room come out brighter and cleaner, with what's close to you actually lit.

    The camera is quieter: a small spinner while a shot uploads, then how many you have to sort.

    When something can't load or send, FLIM says so: comments, reactions, a comment that didn't post, and your shots to sort when you're offline. On a bad connection, your follows, reactions and tags stay put instead of disappearing.

    Fixes. A flash photo taken while the last one is still processing is always kept. The camera turns off when you leave it and starts again every time you come back. Pull to refresh brings in everything new, including a new Spotlight. Bigger tap targets in sorting and the reveal. Clearer words throughout: "posted" instead of "shared", Take a shot, Start a roll.

### Ship notes (internal, do NOT paste)

Submit build 418 (1543227 plus the docs after it). After submitting, start the review watch:
`gh workflow run asc-watch.yml -f version=1.6.1`. When it is live:
`update app_release_gate set latest_version = '1.6.1';`

## What's New (version 1.6.0), draft 2026-09-26, revised for the resubmission

Revised the same night: the 1.6.0 submission is being swapped for a new build (the per-card
feed, the notification sounds, offline notification taps, long press to put a frame up for Spotlight from the feed, your page, the
Darkroom and rolls, and the shot-this-week rule). The build number goes here once it exists.

1.5.4 never went to the App Store, so this covers everything a person can see since 378: the 1.5.4
draft below, folded in and updated, plus Spotlight and the invite loop. Submit build 407 (fa71b86: the one-time "Spotlight is new." line
without the account-switch flash, new accounts' first-visit lines working for accounts up to three
days old, and the sign-in code boxes and delete-account hold button back to their real size).

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Spotlight. Each week, put up one frame you shot that week: press and hold it in your feed, on your page or in your Darkroom, and choose Put it up for Spotlight. Only the team at FLIM sees what you put up. When the week closes, the team chooses a few and shows them to everyone as a short strip in the feed. If yours is chosen, you get a notification, a Spotlight badge, and the frame on your page for everyone to see. You can take a frame down until the week closes, and take a chosen one out whenever you like.

    Your invites come back. When a friend you invited takes their first photo, FLIM tells you, and that invite is yours to give again. The link you send names you, so they know who it's from.

    Your feed remembers what you've seen, on any phone. Each day's card says how many of its shots are new, and once you've looked at the card, they're seen. When a friend adds more, that day comes back to the top. A dot on the Feed tab means something new, and a dot on Rolls means a roll of yours has developed.

    FLIM has its own sounds: one when a roll develops, one for reactions, comments and follows, and one when your frame is in Spotlight.

    A quiet feed shows you three people you know, and why: they follow you, they're in your rolls, or you came in the same door. Follow them from right there. Joining with a code from a post or a link opens Find friends first.

    A comment in Activity opens the photograph it's about, ready for your reply, and a push about your invites opens your invites.

    Sorting says what it does. Keep private, Post to page and Delete each say where the shot goes, and the share sheet says who your post reaches.

    The camera tells you where a shot is: saved on this phone, uploading, waiting for a connection, or in the Darkroom. If a call or another app takes the camera, it says so and why. It asks for permission the first time you open it, and if you've turned it off, it shows you where the switch is.

    Report and block where it happens: press and hold a comment, or use the menu in a roll's viewer.

    Fixes. A notification you tap without a connection opens once you're back online. Shots taken offline before this update still upload after it. The white specks in dark parts of feed photos are gone. Chapters follow your time zone. Shoot into this roll always points the camera at that roll, and a roll notification opens the roll every time. Switching accounts on one phone carries nothing from one account to the other.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.6 window** (170 char max, editable anytime without review):
> Spotlight is here. Each week, put up your best frame, and the team at FLIM chooses a few to show everyone.

**Privacy label.** Crash Data and Product Interaction, both linked to the user, matching
Flim/PrivacyInfo.xcprivacy since e4d2831 (crash reports carry the signed-in user's id).

**Before the first Spotlight publish.** 1.6 live on the App Store, then
`app_release_gate.latest_version` set to 1.6.0 so 1.5.3 gets the nudge. 1.5.3 cannot show the
strip, and its profile grid shows a published frame to strangers without the comment gate.

**Description delta.** Optional: one sentence on Spotlight. Screenshots unchanged.

## What's New (version 1.5.4), draft 2026-09-17

Twenty-two commits since 378; the copy below covers the seven a person can see.

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Your feed remembers what you've seen. Reinstall FLIM, or sign in on a new phone, and the shots you already reached stay reached. The count at the top of the feed is what's left for the week, it counts down as you read, and tapping it takes you to the newest day you haven't seen yet.

    A comment in Activity opens the photograph it's about, ready for your reply. One tap back and you're on Activity again.

    Joining with a code from a post or a link? FLIM says so plainly, and opens Find friends first, so your first minute is about finding the people you know.

    A feed with almost nobody in it shows you three people you know, and why: they follow you, they're in your rolls, or you came in the same door. Follow them from right there.

    A dot on the Feed tab when there's something you haven't seen, and on Rolls when a roll of yours has developed. A dot, not a number.

    A push about your invites lands on your invites. Tap it and the sheet with your code is already open.

    Sorting says what it does. The three choices read Keep private, Post to page and Delete, with one line under them saying where each one goes. Posting confirms who can see it. The share sheet says who your post reaches: your followers, how many that is today, and anyone you tagged.

    The camera tells you where a shot is. Saved on this phone, uploading, queued until you're back online, or uploaded and waiting in the Darkroom. The camera asks for its permission the first time you open it, and if you've turned it off, the screen says where the switch is and offers the feed instead.

    Fixes. Shoot into this roll always points the camera at that roll. Tapping a roll notification after you had opened and closed that roll works again. A roll whose only shots came out black or blurred says so instead of saying they were deleted. A burst's frames stay grouped even if the first upload fails and retries. The one-line introductions on each screen stay put until you've read them. Switching accounts on one phone no longer shows the other account's roll invitations.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.5.4 window** (170 char max, editable anytime without review):
> Your feed remembers what you've seen, on any phone. The count at the top is the whole week; tap it to jump to the newest day you haven't seen.

**What was deliberately left out.** The server side of the seen-marks (post_seen, the backfill),
the rendition repair job, the edge-failure ledger, the nightly routines moving to the Pi, the
campaigns, the primer's new sentence (a code arrival reads it once; not a feature), the digest
run lock and the comment-like audience gate (server, no user story), setAccent's epoch guard.

**The look did not change in 1.5.4.**

**Screenshots.** Unchanged from 1.5.3 (the owner reshot them 2026-09-13).

**Description delta.** None needed; the description already says the feed is the people you
follow and that your page is for the people who follow you.

## RELEASED: 1.5.3 went live 2026-09-15 21:13 UTC (build 378, 0e7991f), submitted 2026-09-14

The train is closed. `app_release_gate.latest_version` was set to 1.5.3 the same evening, which
arms the update nudge for everyone still on 1.5.2 (28 of 34 active clients at the time). The next
candidate is the `v2` branch (batch 1 of the redesign), provisional version 1.5.4.

## What's New (version 1.5.3), as shipped

Fifty-odd commits since 365; the copy below covers the nine a person can see. Two audits' worth of
transition fixes are folded into "Steadier" rather than listed.

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Start another with this group. When a roll's reveal ends, one tap starts the next one and invites everyone who was in it. They get a card on their Rolls tab with a Not this time button, so nobody is pulled into a roll they did not choose. Rename it before the first photo if you like.

    A roll's code gets a friend in. Someone who is not on FLIM yet can join straight from a roll link: they sign up, the roll's creator is named as who invited them, and they land on the roll ready to shoot into it.

    Your page is for the people who follow you. Anyone on FLIM can find you and follow; your photographs appear to them after that, not before. Being tagged in a photo lets you see that photo either way. The share sheet says this where you post.

    A shot is safe the instant you take it. It is written to this phone before it waits its turn to upload, and it finishes uploading even if you lock the phone right after. If the phone could not keep a shot, FLIM says so until it is safe.

    Rolls tell you where they stand. While a roll develops you see who is in it and the exact time it opens. Joining a roll ends on Shoot into it; creating one ends on Take the first photo. Save all in a roll really means all of it.

    Posting says where it went. A Posted notice with a View button appears in the sort deck, and the app lands where you asked, not where it guessed.

    Bigger type, bigger targets. Every button is at least 44 points, the largest accessibility text sizes are supported, colour swatches say their name to VoiceOver, and the faintest text is brighter.

    Steadier. Sorting cannot skip a card when you tap fast. Search says when it is loading, found nothing, or could not reach FLIM. Activity marks a reply as read only once it has actually shown it to you, and pulls to refresh. Following someone shows their photos the moment it goes through, and unfollowing hides them at once. A comment that mentions you only arrives if you can open the post it is on.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.5.3 window** (170 char max, editable anytime without review):
> Start another roll with the same group from the end of a reveal. A roll's code gets a friend into FLIM. Your page is for the people who follow you.

**What was deliberately left out.** The capture queue's manifest and recovery plan, the write
boundary and deletion order, the account binding on retry, the push delivery ledger and lease
tokens, the schema bootstrap, the nightly routines, the rendition repair job, the funnels and the
reciprocal-pairs number, ShareBreadcrumbs. None of it has a user story. "Your page is for the
people who follow you" is a server-side change that reached every installed client on
2026-09-13, so 1.5.2 users already live under it; it is in this copy because the app now SAYS
so (empty page state, share sheet line) and because the store description promises it.

**The look did not change in 1.5.3.** Grain stays reverted.

**Screenshots.** The owner reshot the set on 2026-09-13 (onboarding, invite, feed, camera,
chapters, month in numbers, rolls). The designed-panel brief (`docs/APP_STORE_PREVIEWS_BRIEF.md`)
stays for a later set.

**Description delta** (see the Description section): the Rolls paragraph gains "Start another
with this group" and the roll-code sign-up; FEATURES gains the accessibility line. Nothing removed.

## RELEASED: 1.5.2 went live 2026-09-11 (build 365, 7404f4c)

The train is closed. `MARKETING_VERSION` is 1.5.3 on both targets as of the commit that records
this, so the next CI upload starts the 1.5.3 train; `app_release_gate.latest_version` was set to
1.5.2 the same day, which arms the update nudge for everyone still on 1.5.1.

## What's New (version 1.5.2), as shipped

Thirty-six commits since 347; the copy below covers the eleven a person can see.

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Your first day. Sign-up is one screen: your code, your email, and you are in. The person who invited you is named before you join, and you follow them from the start. Your first shot arrives in the Darkroom at print size, each screen introduces itself in one line the first time you open it, and FLIM asks about notifications at the moment a roll gives it a time to tell you.

    Find friends says why. People who follow you, people in your rolls, the person who invited you, the people they invited, friends of friends. No strangers to pad the list. Search finds display names, and Invite a friend is the first row.

    Steadier and quicker. A reaction never loses a tap, even two in a row. Pulling to refresh mid-scroll wins over the page loading below it. Every image is downloaded once, no matter how many places show it, and the cache tidies itself as it grows.

    Rolls remember. Once you have watched a reveal it stays watched, on any phone you sign into. Your accent colour follows your account. Photos that never finished uploading try again on their own, without a tap.

    Sharper sorting. Near-identical shots group tighter, and a frame that came out black or blurred is marked Missed so the call is yours. Chapter covers pick from the same scores.

    Sharing from a chapter works again. Every roll you are in is yours to save, all of it; a friend's page stays theirs. The reaction picker now carries every emoji your iPhone can draw, including flags, joined emoji and the newest faces.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.5.2 window** (170 char max, editable anytime without review):
> Join in one screen, with the friend who invited you already followed. Find friends by who you know. Reactions never miss a tap. Reveals stay watched.

**What was deliberately left out.** The trust batch (auth-user gate, discussion policies,
creator-only roll inserts, cron secrets, push run locks, invite rate layers, the crash table
grants), the owner-identity pin, the profiles view and everything else that is security or
integrity work with no user story. The invite-tree function behind Find friends is described by
its effect only. The emoji fix says "every emoji your iPhone can draw" rather than explaining that
the app used to ask the font. The chapter share line does not explain the presentation bug.
Founding 100 counting people rather than the review account is not user-visible copy.

**The look did not change in 1.5.2.** Grain stays reverted; flash falloff and its edge fix
shipped in 1.5.1. No screenshot shows a rendered difference.

**Screenshots.** The first-run flow changed (one screen, invite preview), so the invite and
onboarding captures need reshooting on the release candidate; the feed, camera, chapters, month
in numbers and rolls captures from 345 are still current. The designed-panel brief
(`docs/APP_STORE_PREVIEWS_BRIEF.md`) is for the set after this one unless Claude Design comes
back in time.

## RELEASED: 1.5.1 went live 2026-09-06 (build 347), 22:51 UTC

The train is closed. `MARKETING_VERSION` is 1.5.2 on both targets as of the commit that records
this, so the next CI upload starts the 1.5.2 train; `app_release_gate.latest_version` was set to
1.5.1 the same evening, which arms the update nudge for everyone still on 1.5.0.

## What's New (version 1.5.1), as shipped

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Chapters. On the first of every month, the month you just shared arrives on your page as a cover. Open it and it plays like a reveal: fifteen frames chosen on your phone for the ones worth seeing, then the month in numbers. Your most reacted shot, your biggest fan, the hour you shoot at, the day you shot the most, your longest streak, the people you filled rolls with. You choose which of those numbers other people see. Every past month is already there, and you can share any month as a contact sheet.

    Rolls got steadier. The reveal no longer steps back a frame while you scroll. A roll's photographs open in the order they were taken, and a viewer that used to stop at a hundred now holds the whole roll. A burst of near identical shots stacks into one frame in the grid, tap to fan it open, and the reveal plays the sharpest of them with a note about the rest. When a roll develops, everyone in it hears about it, not only the people who did not shoot. A roll that has already developed no longer takes new members.

    Notifications land where they say. A comment on a roll photograph opens that photograph with the thread. A reaction opens the photograph. The daily digest opens the top of the feed and counts only what arrived since you last opened the app, so it stops promising you things you have already seen. Everything that reaches your phone as a push now also appears in your activity, including the threads you joined but did not start.

    A photograph shared into a chapter opens as the post it is, with its reactions and its thread. The viewer's reactions row never shows the count from the frame you just left. And if the app ever asked you to retry an upload that had already gone through, it will stop asking on its own.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.5.1 window** (170 char max, editable anytime without review):

> Chapters: on the first of the month, the month you shared arrives on your page. It plays like a reveal and ends on the month in numbers. Every past month is there. (162 chars)

**What was deliberately left out of the copy.** The rename feature was removed (nothing to say
about a thing that is gone). The cross-account cache guard, the profiles view flip, the owner
identity pin and the join refusal's server side are all security or integrity work with no user
story; none is mentioned. Burst detection runs Vision on device and nothing about the image leaves
the phone; the copy says "chosen on your phone" and "near identical shots" and no more, because
the mechanism is not the point. The "you choose which numbers other people see" line is load
bearing for App Review: it names the control.

**The look did not change in 1.5.1.** Flash falloff shipped in this train (dec7b57) and grain was
tried and reverted the same week; the rendered look is byte identical to 1.5.0 except for flash
frames, which now carry real falloff, and since build 346 no longer carry a light border along
the frame edge (the flash map's own resampling artefact, see PENDING.md 2026-09-05). No screen
changed between 345 and 347 except a `×N` mark on burst frames in the reveal, so screenshots
shot on 345 are current.

**MARKETING_VERSION was 1.5.1 on BOTH targets in `project.yml`** from f8d1dd8 (2026-08-31) until the
release, and is 1.5.2 since 2026-09-06; the
release candidate is build 347; 345 and 346 are superseded (flash edge fix, then the burst mark
moving off the credit line so the reveal's reaction row holds still). Releasing closes the train, so the first upload after
approval must carry 1.5.2 (or 1.6) or ASC rejects it with "Invalid Pre-Release Train".

After the release goes READY_FOR_SALE, arm the update nudge (the field is `latest_version`, NOT
`minimum_version`):

    update app_release_gate set latest_version = '1.5.1';

`minimum_version` stays 0.0.0.

**Release option:** choose "Manually release" at submission.

**Reviewer path:** confirm `ReviewerSignInSheet` still works against build 347 before submitting.

**App Privacy:** unchanged. Vision runs on device; the two new photo columns (`burst_group`,
`sharpness`) are derived integers inside the already declared Photos data type; the chapter stats
are aggregates of data already visible on the profile. No new data type, no tracking.

## What's New (version 1.5)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    The reveal is yours now. The timer is gone. When a roll develops you page through it at your own speed, and every frame still develops in front of you the first time you reach it. A strip along the bottom holds the whole roll at a glance, so you can jump to any frame and come back. Nothing moves on without you.

    Rolls got a screen worth opening. The roll you are shooting into sits at the top with its own countdown, the ones ready to open are gathered under it, and everything you have already seen keeps its place in an album below. Shooting into a roll takes one tap from anywhere on the page.

    The Darkroom got bigger. Your photographs are three across now and roughly twice the size, laid out as film: rows of frames on a perforated strip that ends where your shots end. Your profile and every roll read the same way.

    Every photograph shows its whole frame. Grids used to crop a quarter off the top and bottom of every shot to make it square. They do not any more, so what you framed is what you see, everywhere in the app.

    The feed stops taking things away. It used to clear itself as you read it. Now a week of your friends' photographs stays where you left it.

    Invites are real. Everyone has three. When someone you brought in takes their first photo, that invite comes back to you. Your page says how many you are holding, and the invite screen shows them as frames on a strip, with the spent ones marked by who they went to.

    And underneath: every word on screen answers to your text size, sharing a photo now says plainly whether it is going to your page or leaving the app, and covers and avatars stop flashing a letter at a photograph your phone already had.

### Ship notes (internal, do NOT paste)

**Promotional text for the 1.5 window** (170 char max, editable anytime without review):

> The reveal lost its timer: page a developed roll at your own speed. Invites are finite now, three each, and you earn one back when the friend you brought in shoots theirs. (169 chars)

**What was deliberately left out of the copy.** The security fix (any signed-in user could claim
the owner's email and reach the admin surface) is not mentioned: it was never exploited, disclosing
the shape of it in release notes helps nobody, and Apple does not require it. The invite-quota
mechanics beyond "three each and you earn one back" are also out, because the earn-back rule
(inviter only, on the invitee's FIRST PHOTO) is more detail than a release note should carry and
is stated in the app itself.

**Chapters was NOT in 1.5.** It was backlogged 2026-08-29 and shipped in 1.5.1 (see that
section above). Kept here so the 1.5 notes stay a true record of that release.

**The look did not change in 1.5.** If flash falloff and grain land before submission, this
section needs a paragraph and the screenshots need reshooting, because renditions are never
rewritten and the store screenshots would otherwise show a look the build no longer produces.

**MARKETING_VERSION must be 1.5.0 on BOTH targets in `project.yml`** before the submitted build is
made. Releasing closes the train, so the first upload after approval must carry the next bump or
ASC rejects it with "Invalid Pre-Release Train".

After the release goes READY_FOR_SALE, arm the update nudge (the field is `latest_version`, NOT
`minimum_version`):

    update app_release_gate set latest_version = '1.5.0';

`minimum_version` stays 0.0.0. Raising it above a build someone is still running hard-blocks that
install with no client-side recovery.

**Release option:** choose "Manually release" at submission, so the release moment is predictable
and the update nudge can be armed the same hour.

**Screenshots need reshooting for this train.** The Darkroom is three across, every grid is 3:4
rather than square, the Rolls screen was rebuilt, and the reveal has no progress bar. Existing
screenshots show none of that. `05-roll-invite-code.png` in particular now misrepresents the
invite mechanic, which is finite and shown as a film strip.

**Reviewer path:** FLIM is invite-only, so confirm `ReviewerSignInSheet` still works against the
current build before submitting. A reviewer who cannot get in is an automatic rejection.

## What's New (version 1.4.2)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Badges. FLIM now keeps a record of how you shoot: your first light, the rolls you filled, the reveals you opened first, the people you brought in. Stamps come in founding, gold, silver, bronze and accent, struck like medals, and they only ever show what actually happened. Tap one on any profile and the page itself tells you what it means, and how to earn it if you have not. You pick which four lead on your page, or let your rarest four speak for themselves. New ones develop in when you come look. They never interrupt you.

    Widgets. A Darkroom widget counts the prints waiting on you and shows the roll developing right now. Look Back resurfaces a frame from a year, a month, or a week ago. A shutter on your Lock Screen opens the camera in one tap and quietly shows when a roll is ready. The developing countdown on your Lock Screen got restruck to match.

    Reactions got smarter. The quick row under a photo now offers six emoji, and up to three are guessed on your phone from what is actually in the photograph. Searching the full picker works the way you type: "laugh", "lol" and "bday" all find what you meant. And a reaction you pick lands at the front of the row, where you can see it arrive.

    And the usual sweep underneath: the feed loads lighter, the sort deck opens faster, and a deleted roll no longer counts down anywhere.

### Ship notes (internal, do NOT paste)

The badge push was built, shipped, and removed inside this train: badges are discovered, not
announced. The dot on the Home avatar and the "new badges to see" pill are the whole announcement
path, and `send-social-push` no longer flips `earned_badges.push_sent`.

After the release goes READY_FOR_SALE, arm the update nudge (this is the "minimum version" step,
and the field to touch is `latest_version`, NOT `minimum_version`):

    update app_release_gate set latest_version = '1.4.2';

`minimum_version` stays 0.0.0. Raising it above any build someone is still running hard-blocks
that install with no client-side recovery; the nudge from `latest_version` is the whole intent.

Name change ships with this submission: `FLIM: Disposable Camera` (see Name & subtitle above).
Keywords and subtitle unchanged, both already assume the new name's deduplication.

Check the App Privacy section while in there: it must list Crash Data (Diagnostics) and Product
Interaction (Usage Data), both linked to identity, to match what the privacy page now discloses
(crash reports since late July, the firsts and day counts). Review cross-checks the policy URL
against the labels, and the page was updated 2026-08-20.

Release option: choose it AT submission, on the version page, before Apple ever sees it.
"Automatically release this version" ships the moment review approves. "Manually release" holds
an approved build until the owner presses Release, which is the right choice here: it makes the
release moment predictable, so the update nudge can be armed the same hour.

## What's New (version 1.4.1)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    If you never saw the prompt asking about notifications, FLIM now asks again. Some people were never asked at all, which meant they quietly got nothing, and the only way out was deleting the app and reinstalling it. Your Profile also shows whether notifications are actually on, with a way to turn them on, instead of a switch that looked on either way.

    The keyboard goes away when you tap off it, or swipe the feed down. Before this there was no way to put it away at all once you started a comment.

    Replying says who you are replying to, right above where you type, with a way to call it off. Cancelling drops the reply and keeps what you had written.

    Tap a comment to open the thread.

    Deleting a photo you had posted now clears the post from your feed straight away instead of leaving a card behind for the next refresh.

    Tidier comments on each card, and a few small things sitting where they should.

### Ship notes (internal, do NOT paste)

Version gate shipped in this build (`app_release_gate`), but it can only ever act on 1.4.1 and
later: 1.4 has no code that reads it. It cannot be used to pull anyone up to 1.4.1.

The notification fix is the reason to get this out. 11 of 27 accounts had no push token, and its
one-time recovery only reaches an install once that install is running 1.4.1.

## What's New (version 1.4)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    Tapping a notification now opens the thing it is about. The post, the comment, the profile, the roll that just developed. It used to put you on the camera every time, whatever it said.

    Reply to a comment right under it, instead of starting a new one at the bottom. And you will know when someone likes what you wrote.

    The reaction bar suggests an emoji or two based on what is actually in the photo, next to the usual heart and fire. Behind the plus, the picker now holds every emoji your phone can draw instead of a fixed handful.

    Add a caption or tag people while you are sorting, instead of posting first and going back for it afterwards. Tagging now leads with the people you are most likely to pick, so it is usually one tap.

    Edit a caption anywhere your photo lives, not just from the feed.

    Sorting deals your oldest shot first, so a session plays back in the order you took it.

    Profiles say "Follows you" when someone already does, and the button says "Follow back" rather than pretending you found them first.

    A reaction to a photo you are tagged in now reaches you, and shows up in Activity, the same as a reaction to one you took.

    Your Darkroom marks the shots you have already shared, so you can tell developed from developed and posted without opening each one.

    Underneath: pull to refresh no longer interrupts itself, cover photos are no longer washed out, rolls you can no longer shoot into stop cluttering the camera, the small controls are easier to hit, and an edit or a delete that quietly failed now says so instead of looking like it worked.

### Ship notes (internal, do NOT paste)

- The notification line is first because it is the biggest behavioural change: every tap used to
  land on the camera, and one of those notifications is "your roll developed", which was sending
  people away from the reveal at the exact moment they were told to go and see it.
- Say nothing about activation instrumentation, device token pruning, the render probe, caches, or
  schema work. None of it is a user-facing feature and the analytics line in particular belongs in
  the privacy label, not the release notes.
- "photos no longer go missing" is claimable and was claimed in 1.3 as well, because a different
  cause was fixed each time. 1.3 fixed a capture killed between upload and row insert. 1.4 fixed
  the retry queue deleting the image it was holding. Keep it vague in public copy.
- Do NOT re-claim Dynamic Type, tooltips, or anything from 1.1 and 1.2's notes.
- No em dashes in any user-facing copy.

## What's New (version 1.3)

> **PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    FLIM now runs on a lot more iPhones. If it would not install on someone's phone before, it probably will now.

    Sharing a photo from the full screen view actually shares it. That button has never worked until now.

    Tapping someone's name opens their profile the same way from everywhere in the app, with a way back out. Before, opening a profile from inside a roll could leave you on a screen with no exit.

    Double tap a photo to like it, the same gesture wherever there is something to react to.

    A shot that misses its roll because the roll finished developing now lands in your deck instead of getting stuck. Activity reads as sentences rather than breaking into a second column.

    Underneath: photos no longer go missing if the app closes while one is uploading, and a long list of fixes to how photos load, save, and hold their place.

### Ship notes (internal, do NOT paste)

- The headline is the deployment target dropping from iOS 26.0 to 18.0 (`1a38bd1`). It needed zero
  source changes because the iOS 26 calls were already behind availability checks with working
  fallbacks. It is first in the notes because it is the only line that changes who can install the
  app at all.
- Do NOT re-claim Dynamic Type. 1.2 already said "text now follows your device's text size
  setting". 1.3 widened it, which is not worth a second mention.
- The share button claim is honest and worth making. It never worked in any shipped build: it
  looked the image up by signed URL while `CachedImage` stores under `cacheKey|maxPixel`, so the
  lookup could not hit and the button silently did nothing. Fixed in `59ce50e`.
- "Photos no longer go missing" covers two real defects, both fixed this cycle: a capture killed
  between its upload and its row insert left bytes with no photo (`c8083d6`), and the retry queue
  could delete the image it was holding because `save` and `prune` were unsynchronised
  (`5dfd0e4`). Claimable, but keep it vague in public copy; naming the mechanism invites the
  question of how long it was there.
- Not mentioned on purpose: blocked accounts could still fetch photo bytes with a cached path until
  `58af639`. It is a security fix and the right move is to ship it quietly, not to advertise that
  the hole existed.
- No em dashes in any user-facing copy.

## What's New (version 1.2)

> **⚠️ PASTE ONLY THE INDENTED BLOCK BELOW.** Everything under "Ship notes" is internal.

    A better reveal, a warmer film look, and a profile picture you can frame yourself.

    Rolls now show how close they are to developing, and whichever develops soonest sits at the top. On the camera, a roll about to close tells you how long you have left to shoot into it.

    The reveal plays slower, so each photo has room to land, with a bar that fills as it goes. Press and hold to stop on one you like. The first photo appears straight away instead of making you wait for it.

    A warmer film look. Bright windows and streetlights now bleed a soft red glow the way real film does, and grain sits where film puts it: through the midtones, not across a clear sky.

    Choose exactly which part of a photo becomes your profile picture. Sorting your shots now shows the whole frame, so nothing hides past the edges.

    Tag people any time, not just as you post, and remove yourself from any photo you are tagged in. Mention friends in comments with @. Other people's reactions now appear while you are still looking. One notification a day rounds up what your friends posted, instead of one for every photo, and your notifications are grouped by when they happened.

    Text now follows your device's text size setting. Plus a fix for a crash in the lock screen countdown, and a long list of smaller fixes to how photos load, open, and hold their place.

### Ship notes (internal, do NOT paste)

- The lock screen crash IS claimable this time. It was symbolicated from our own crash reports
  (`RollRevealLiveActivity.swift:31`, a ClosedRange built from `Date()...revealAt` that trapped the
  moment the reveal passed) and fixed in `c08b68d`. This supersedes the earlier note that said not
  to claim a crash fix, which was written when the only crash on record was unidentified.
- The one crash still unexplained is from 31 July and predates dSYM archiving. Do not reference it.
- 1.1's notes advertised "a few helpful tips along the way". Those tooltips are GONE in 1.2.
  Nothing above references them; do not reuse 1.1's paragraph.
- No em dashes in any user-facing copy.

## What's New (version 1.1)

> A smoother, more polished FLIM: a redesigned camera, a truer film look, and easier ways to catch up with your friends.
>
> Redesigned camera viewfinder: bigger, centered, and faster to shoot with, plus a few helpful tips along the way. Recalibrated film look, closer to real film than ever. Smoother, more reliable rolls: no more hiccups scrolling through a developed roll. Redesigned notifications: tap straight through to the photo, comment, or profile you're looking for. Better suggestions for who to follow. A round of reliability fixes under the hood.

## What's New (version 1.0)

> FLIM is live. Shoot on film, wait for it to develop, and share with your closest friends.
> 
> Features: One signature film look baked in at capture. Shared rolls that develop together after 12 hours. A private feed from the friends you follow. Reactions, comments, and tagging. Blocking and reporting with 24h review. Email OTP sign-in, invite-only access.

## Category
- **Primary:** Photo & Video
- **Secondary:** Social Networking

## Age rating questionnaire

FLIM includes user-generated content (photos, comments, tags, reactions). Apple's questionnaire will probe moderation.

**Questions likely to appear:**

| Question | Answer | Note |
|----------|--------|------|
| Does the app include user-generated content? | **Yes** | Photos, comments, reactions, tags, user profiles. |
| Can users report or block other users? | **Yes** | Full bidirectional blocking + photo/user reporting (auto-hide at 2+ reports, manual review within 24h). |
| Is there a content moderation policy? | **Yes** | Reported content auto-hides; human review within 24h; users can delete their own content instantly; deletion cascades to photos, comments, reactions. |
| Are usernames and profile pictures moderated? | **Yes** | Profile setup (username, display name) is gated behind invite-only access; photos pass through moderation on report. |

**Expected rating outcomes:**
- **Path 1 (Preferred):** **12+** if Apple accepts the moderation controls + auto-hide + 24h review as sufficient (common for invite-only closed-network apps with UGC).
- **Path 2 (Fallback):** **17+** if Apple requires a blanket UGC rating regardless of moderation. This is defensible for a social photo app.

**Recommendation:** Answer the questionnaire truthfully (all "Yes" above), emphasizing that moderation is built-in, automatic, and swift. Mention invite-only status (limits exposure). If Apple asks for a higher rating, accept it. 12+ vs. 17+ is not a material sales difference for a closed-network app, and overstating moderation will get rejected on review.

## Support & marketing URLs
- **Support URL:** `https://flim-app.com/support`
- **Marketing URL:** `https://flim-app.com`
- **Privacy Policy URL:** `https://flim-app.com/privacy`

---

## App Privacy ("nutrition label") worksheet

**Data collected & linked to the user:**

### Contact Info
- **Email address**: sign-in + account recovery. Not used for marketing or third-party sharing. Readable by the user only (column-level grants hide it from other users).

### User Content
- **Photos**: user-captured images, uploaded to encrypted private Storage. Accessible only to the
  user and roll members / followers (RLS-enforced). As of 1.2 a photo chosen from the device
  library can also be used as a profile picture or cover. That goes through `PhotosPicker`, the
  out-of-process system picker, so the app receives only the single image the user picked and
  needs no photo-library permission (hence no `NSPhotoLibraryUsageDescription`). The cropped
  result is uploaded like any other user content.
- **Comments, reactions, tags**: social interactions on photos and posts. Stored per social item (post/photo).

### Identifiers
- **Device ID (APNs push token)**: for push notifications (roll reveals, social activity). Ephemeral; rotates when the OS issues a new one.

### Usage Data
- **Product Interaction**, **linked to identity**, purpose **App Functionality** and **Analytics**.
  `activation_events` records one row per person per milestone: first launch, first shot, roll
  created, roll joined, invite sent, invite redeemed, post shared, reveal watched. It is written by
  the app, stored in our own Supabase project, and readable only by the owner. It records that
  something happened once, never a frequency, never content.
- This said "None collected" until 1.4 and that was true then. The instrumentation shipped in 1.4,
  so the label had to change with it. Declaring nothing while a shipped build collects something is
  the mismatch Apple actually penalises.
- **Tracking stays NO.** It is first party, never shared with a data broker, and never used for
  cross-app or cross-site advertising, so no ATT prompt is required. Over-declaring this as
  Tracking would be its own error.

### Diagnostics
- **Crash Data / Performance Data**: on-device crash, hang, and CPU-exception diagnostics via
  MetricKit (Apple's own framework, not a third-party SDK), uploaded to our own Supabase project
  so they're visible without physically connecting the affected device to Xcode. Linked to the
  account only when the device happens to be signed in at the time (nullable otherwise); not
  used for tracking, advertising, or any purpose beyond fixing bugs. Not readable through the
  app or its API by any user, including the account it's linked to, owner-only, via the
  Supabase Dashboard. As of 1.2 each diagnostic also carries the app build number, the OS
  version, the device MODEL (e.g. "iPhone17,1", a hardware class, not a device identifier) and
  the time the diagnostic window closed. All four exist to make a crash actionable: which build
  to symbolicate against, and whether a crash is widespread or one device. Still no analytics,
  no advertising identifier, and nothing that identifies a device across installs.

### Tracking / Analytics
- **No tracking.** No advertising, no third-party tracking, no data broker, nothing that follows
  anyone across apps or sites, so the ASC Tracking toggle stays off and no ATT prompt is needed.
- **First-party product analytics only**, the milestone rows described under Usage Data above.
  Deliberately kept in our own database rather than sent to an analytics vendor, because the App
  Store description promises no algorithm and no strangers and shipping behaviour to a third party
  to measure retention would contradict that for the sake of charts.
- One-way social graph (follows) is optional; blocking is bidirectional and RLS-enforced.

**Not collected:** Location, contacts, browsing history, purchases, health data, search history, financial information, precise location.

**Time zone (1.6.2, owner decision 2026-10-01):** the phone's IANA time zone setting is stored on
`client_versions.timezone` (linked to the account, overwritten each launch) to answer "roughly
where are people", and since 2026-10-12 to send the daily digest at noon on the person's clock. Treated as a device setting, not Location: it is not read through location
services and is not derived from the IP address, so the App Privacy label stays "Location: not
collected". Disclosed on the privacy page (web/privacy.html, "Your app version and your phone's
time zone setting"). Revisit if Apple's review or guidance says otherwise.

**Privacy controls in-app:** Users can block others (bidirectional), report photos/posts/users for moderation review, delete their own photos, and delete their account (cascades to all their content).

---

## Screenshots

Five primary screenshots, in recommended App Store upload order (the first 2-3 appear prominently in search). **Reshoot on build 345**; the 1.5.0 set shows a square Darkroom, the old Rolls list, and a progress-bar reveal, none of which exist now.

1. **Feed.** A friend's post with the film look, the six-emoji reaction row, and the comment field. Caption: *"A feed that's just your friends."*

2. **Camera.** The live viewfinder with the roll pill showing a developing roll's countdown. Caption: *"Shoot like a disposable."*

3. **Chapters.** Your profile with the Chapters shelf between the actions and the film-strip grid, one cover tagged RECAP. Caption: *"Every month you shared, kept."*

4. **The month in numbers.** The closing card: most reacted with its thumb, biggest fan, golden hour, streak, longest gap. Caption: *"The month in numbers."*

5. **Rolls.** The Rolls screen with a developing roll at the top and its countdown, ready rolls gathered under it, the album below. Caption: *"Rolls for your people."*

**Spare:** the reveal mid-play with the film strip, and a roll grid with a burst stack showing its count.

Use the seeded demo content (`-seedDemo`), never a real account's photographs, and confirm no
recognizable face appears without consent.

### Before uploading

These are 6.9" device captures (1320x2868 pixels) ready for App Store Connect.

**Important:** Screenshots 03 and 04 contain recognizable faces of real people. Confirm you have consent to publish them, or swap them for faceless alternatives before uploading.

---

## Reviewer notes (App Store Connect → App Review Information)

> ## App Review sign-in (implemented, needs one manual step)
>
> FLIM is invite-only and signs in with an emailed code, so a reviewer has no inbox and no invite
> and would otherwise dead-end on the email screen. **Apple reviews every update, not just the
> first.** 1.0 solved this with a hardcoded code that was stripped after approval.
>
> 1.2 replaces it: entering **`review@flim-app.com`** on the email screen opens a password sheet
> instead of mailing a code. Every other address keeps the invite check and the emailed code,
> unchanged.
>
> The **address** is in the binary, because it is what the gate compares against, and an address is
> not a credential. The **password** is not: it lives in Supabase Auth and in the App Review
> Information box below. Revoking access means changing that password, no app update required.
>
> ### ⚠️ Do this before submitting (once)
>
> 1. Supabase Dashboard → **Authentication → Users → Add user**
> 2. Email `review@flim-app.com`, set a strong password, tick **Auto Confirm User**
> 3. Install the build, enter that address, sign in with the password, and **set a username**
>    so the reviewer lands in the app rather than on the username screen
> 4. Follow a test account and create a roll with a few photos, so the app is not empty
> 5. Paste the password into App Review Information, in the Sign-in block below
>
> Steps 3 and 4 matter: without them a reviewer signs in successfully and sees an empty app,
> which reads as broken. Do not skip step 3, the reviewer should never have to invent a username.

> **FLIM is invite-only.** To demo the app:
>
> **Sign-in:** Enter `review@flim-app.com` on the first screen and tap **Send Code**. A password prompt appears
> (this account signs in by password rather than the emailed code the app normally uses).
> Password: **_______________** ← paste before submitting.
>
> **What to check:**
> - **Camera:** Tap the shutter to take a photo. Personal shots develop immediately and appear in the Darkroom; shots taken into a shared roll develop together 12 hours after the roll was created.
> - **Darkroom:** View your developed photos in the grid. Tap to view full-screen.
> - **Rolls:** Create a new roll or join an existing one using an invite code.
> - **Feed:** Browse posts from other users in the feed; like, comment, and react with emojis.
> - **Safety:** Tap ••• on any photo or post to **Report** or **Block** the user. Both actions are reachable from the UI. Reported content is auto-hidden after 2 reports and reviewed within 24 hours. Blocking is bidirectional.
> - **Notifications:** Grant notification permission to see push notifications when photos develop (local fallback works without APNs credentials).
>
> **Account access:** The reviewer account has full functionality. Photos uploaded by the reviewer are visible in the Darkroom and deletable via the ••• menu. The account can be created/deleted between review cycles; accounts older than 30 days with no posts are auto-deleted.

**Setup before submission:** see the numbered list in the App Review sign-in block above. The
auth check for review@flim-app.com is already shipped; what remains is creating the Supabase user,
setting a username on it, seeding a little content, and pasting the password into App Review
Information.

**History:** 1.0 shipped a fixed-code branch in `AuthService` gated on `review@flim-app.com`,
where the code `482915` was itself in the binary and extractable with `strings`. It was removed
after approval. 1.2's replacement keeps the same address and the same "email plus password" shape
a reviewer expects, but the password is server-side, so the shipped binary contains no usable
credential. If the 1.0-era Supabase user still exists, reset its password rather than deleting it,
so the address stays stable across submissions.
