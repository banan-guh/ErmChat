# TODO
(x: finished, +: finished, didn't test, -: skip, *: pay attention)

## High Priority

- [ ] **Refresh store screenshots** - fastlane listing shots are stale; regenerate with real chat captures.

## Features (competitor survey, Oct 2026)

Picked for a mobile chat client from Chatterino, DankChat, Chatsen, Frosty, Limerino, Xtra, Twire and others.

- [ ] **Emote favorites** - star emotes so they pin to the top of the picker, separate from recents. (Chatterino, Chatty, Limerino)
- [ ] **Haptic / sound on mention in-app** - notifications only fire in the background, so fast chats bury pings while the app is open. Per-highlight sound optional. (Chatterino, Chatty, DankChat, Limerino)
- [ ] **Hide bots and `!command` lines** - filter toggle, big help in busy channels on a small screen.
- [ ] **Local nicknames + user notes** - set from the user card; notes mostly for mods. (Chatterino, Chatty)
- [ ] **Pronouns** - show from the community pronoun service in the user card / chat. (Chatterino, Chatty)
- [ ] **Followed + live quick-join** - list followed channels that are live, one tap to join. Helix `streams/followed` with the existing token. Most mobile-native gap; 1.0 headliner candidate.
- [ ] **Link previews** - title + thumbnail cards for links. Opt-in: fetching previews hits the linked site from the user's IP.
- [ ] **Translations** - Weblate is live; expand locale coverage for F-Droid reach.
- [ ] **Accessibility** - TalkBack / VoiceOver labels and actions; reduce-motion.
- [ ] **Live notifications for followed channels** - needs background polling on Android and a push server on iOS.
- [ ] **Merged feed** - all channels in one list with channel tags. Niche on a phone.
- [ ] **Stream title / category edit** - for streamers using ermchat as a mod tool.

Skipped from the survey: emoji picker (the keyboard has one), follow/unfollow (Twitch's write API is decommissioned), prediction betting, poll voting, auto-claim (private API only), revealing deleted messages, desktop-only tools (file logging, keyboard mod mode, JSON themes, filter languages), video-app features (VOD downloads, casting, multiview, native quality player). Also skipped: bits cheermotes (bits tag highlight only), native audio-only + background audio (unofficial GQL/usher API, fails safe to WebView), sleep timer (paired with audio-only), channel-point redeems UI (no reward name on IRC), rate-limit toggle (enforced without one), TestFlight 500s (left as is, CI retries), emotes-as-text fallback, DankChat-style text selection.

## History archive

- [*] **Archive is always on** - every install writes history now; still opt-out and off by default on iOS, finish before tagging a release.
- [ ] **Restore order** - batch all channels in one isolate; selected channel already restores first.
- [ ] **Archive stall surfacing** - a stuck open looks like an empty archive; recovery and logging already land, no user-visible state.
- [ ] **Threads and mentions from history** - open any thread or mention from the archive.
- [ ] **Streams screen** - waveform cards per stream, opened from stream rows and the rail bubble.
- [ ] **VOD view** - embed `video=` with archive chat replay, incl. clips with synced read-only chat.
- [ ] **Message memory diet** - flags int, int timestamps, shared UserState.
- [ ] **Per-account WebView profiles** - one profile per account, sign-out fallback on old WebViews.

## Medium Priority

- [ ] **7TV delta rebuild cost** - each live event rebuilds the channel's merged set.
- [ ] **TTS native startup cost** - flutter_tts binds Android's engine during plugin attachment even while TTS is off.

## Bugs

- [ ] **Archive scroll jumps** - exact restore below markers and heavily folded slivers remain.
- [ ] **Reconcile open archive streams** - a channel never polled again can stay live forever.
- [ ] **Emote errors don't retry** - failed decode/load shows `Icons.broken_image` or stuck band until rebuild. Need bounded auto-retry in `_EmoteImageCompleter._load`. Fix before 1.0.

## Research / Open Ends

- [ ] **Beta channel** - not needed at current user count. When it is: `b<build>` tags go to Play beta + TestFlight + GitHub pre-release; `v<version>` tags only build the GitHub/F-Droid APKs, and stores promote that build by hand. F-Droid's `^v.*$` already ignores `b` tags.

## Low Priority / Future

- [*] **OS notifications + background** - Android and iOS basic mention push implemented, iOS hardening pending.
- [*] **Mod View history** - investigate feasibility of history of mod actions
- [ ] **Mod View: Channel Points reward CRUD** - create/edit/delete UI plus new TwitchApi write verbs. Read-only hardening already landed (cost/age rows, refund confirm, foreign 403 copy, pause notice).
- [ ] **iOS mention push hardening** - server durability, filter parity, privacy redaction, whisper support.
- [ ] **Notification tuning** - quiet hours, per-channel mutes, sender cooldowns, collapse sub train bursts.
- [ ] **Home screen widget / Live Activity** - track last watched channel.
- [ ] **Configurable user-card history limit** - setting for how many recent messages the user card shows.
- [ ] **Mod view half pane** - open the mod view as a draggable half pane over chat, sharing the user card's detent mechanics.
- [ ] **Stream player battery saver** - currently streams drink battery like no other.
- [ ] **Batch 7TV bulk set updates** - a large set import emits one chat row per emote.
- [ ] **Extra search feats** - words to filter search

## Old backlog (Sep 18, unverified; some may already be fixed)

- [ ] **Emote resilience** - low-res placeholder while the tier goes Low to High.
- [ ] **Visual nits** - tab strip stretch, double Connected on iOS, timestamp gutter width, reply colon on empty preview.
- [ ] **UX consistency** - one slider contract, one empty state, one error with Retry, welcome copy, InkWell audit, More menu Close, macro Save errors.
- [ ] **Races** - notification double-init plus stale map, player and sheet controller swaps, subscribe-then-part.
- [ ] **Mod View triage** - 52 cataloged issues.
- [ ] **Structural (far future)** - split connection/channel/emote managers and mod_view per tab; one tile cache owner and tile config for main, thread, mentions and history; single panel shell.

## SMALL bugs

- borders flicker white when tabbing in -
- ios: tapping "replying to" highlights only that block, not the whole row
- emotes too eager to diff - lingering issue, rarer now
- integrate ermchat-server better (retry)

- troubleshoot lag on copy - first pass couldn't find
- empty input bar after update?? could not repro, weird bug. after this, nothing
- closing the keyboard nudges the chat up a few px, rare, no repro yet

- input bar in threads/glass


ideas:
- anti-typo
- anti-typo (manual) - swipe to send
- auto-clap
