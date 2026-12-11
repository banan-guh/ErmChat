# ErmChat App Store Connect package

Version v0.10.18. Prepared 2026-12-10. Everything below is written to paste into App Store Connect in order. Field limits are Apple's: name 30, subtitle 30, promotional text 170, description 4000, keywords 100, What's New and review notes 4000.

Character counts are shown next to each field and count the text only, not the fence or the count itself. Anything marked TODO needs a human decision before submission.

## At a glance

| Field | Value | Count |
| --- | --- | --- |
| Version | 0.10.18 | |
| Primary language | English (U.S.) | |
| App name | ErmChat: chat for Twitch | 24 / 30 |
| Subtitle | a month of chat history | 23 / 30 |
| Promotional text | see below | 145 / 170 |
| Description | see below | 2173 / 4000 |
| Keywords | see below | 91 / 100 |
| What's New | see below | 207 / 4000 |
| Primary category | Social Networking | |
| Secondary category | Entertainment | |
| Age rating | 16+ current, 17+ legacy | |
| Price | free | |
| Support URL | https://ermchat.com | |
| Privacy policy URL | https://banan-guh.github.io/ErmChat/ | |
| Marketing URL | https://ermchat.com | |
| Copyright | 2026 <developer legal name> | TODO |

TODO: confirm the Twitch trademark position for "chat for Twitch" in the name. It is nominative use, but Twitch's brand guidelines may still object. Fallback name: `ErmChat` (7).
TODO: fill the copyright line with the developer's legal name or entity. Apple expects a year and name, for example `2026 banan-guh`.

## 1. Name, subtitle, promotional text

Name, 24 / 30:

```store:name
ErmChat: chat for Twitch
```

Alternates:

- `ErmChat` (7)
- `ErmChat: Twitch chat` (20)

Subtitle, 23 / 30:

```store:subtitle
a month of chat history
```

Alternates:

- `chat that keeps history` (23)
- `emotes, vods and mod tools` (26)

Promotional text, 145 / 170. This can change without a new review, so use it for the current release:

```store:promotional text
free, open source twitch chat. a month of chat history, vods with chat replay, 7tv bttv ffz emotes. no ads, no tracking. read without logging in.
```

Alternate, 108 / 170:

`free twitch chat with a month of history, vod replay and 7tv emotes. open source, no account needed to read.`

TODO: pick the name and subtitle. If the Twitch name is rejected, keep the subtitle and keywords doing the discovery work.

## 2. Description

```store:description
ErmChat is a free, open source Twitch chat client for iPhone and iPad. Read chat without logging in, or sign in with an existing Twitch account to take part.

what it does

- chat archive: up to 30 days of chat per channel, saved locally on your device. Scroll back, jump to a day with the calendar, and pin the days you want to keep.
- VOD chat replay: watch a past stream with its chat playing along, when chat was recorded.
- emotes: Twitch, 7TV, BTTV and FFZ, plus third party badges and 7TV name paints. A local emote cache stops them downloading again, and data saver cuts usage on mobile data.
- mod view: AutoMod queue, unban requests, blocked terms, warnings and suspicious users. Broadcasters also get Channel Points redemptions, polls, predictions, raids and markers.
- stream player with picture in picture, so chat stays open while the video floats over other apps.
- threads: save a reply thread and return to it later, as long as its newest message is still in the archive or you pin it.
- split links: chatters add spaces to links to slip past filters. ErmChat joins them back together.
- mentions, whispers, highlights and pings, with customizable alerts and a shared chat spotlight.
- user cards: tap a name in chat to mention, whisper, block or report that user.
- layouts and themes: move buttons around or pick a preset, with true black, accent colors, timestamp formats and a compact layout for small screens.
- accessibility: text to speech, font size, line highlighting and emote freeze.
- image uploads: pick or paste an image, with EXIF stripped, and share the link in chat. Uploads go to the image host you choose.
- multiple channels in swipeable tabs, multiple accounts, settings export and import, and background mention notifications.

no account needed to read

Read any channel's chat without signing in. There is no ErmChat account, no sign up form, and nothing to set up before you start reading. Log in with a Twitch account only when you want to send messages, upload media or use mod tools.

No ads, no tracking, no analytics. The app is free and open source under the MIT license. ErmChat is not affiliated with or endorsed by Twitch.
```

Count: 2173 / 4000.

TODO: confirm "background mention notifications" wording matches what iOS actually does. The relay covers background mentions, local notifications cover the foreground (see section 5).

## 3. Keywords and What's New

Keywords, 91 / 100. Comma separated, no spaces. These avoid words already in the name and subtitle:

```store:keywords
irc,emotes,7tv,bttv,ffz,vod,moderation,archive,streaming,client,tabs,themes,replay,streamer
```

If the name changes to plain `ErmChat`, add `twitch,chat` and drop the weakest terms to stay under 100.

What's New, 207 / 4000:

```store:whats-new
Fixed a freeze when emotes loaded.
Emotes load faster and use less data.
Fixed a regression where saved chat history did not load.
Added app icon color options, including monochrome.
General usability fixes.
```

Sources, all from CHANGELOG.md: fix emote freeze; optimize emote performance; fixed archive regression; added theme icon color / monochrome; general ux fixes.

TODO: confirm version bump to 0.10.18. `pubspec.yaml` still says 0.10.17+433.
TODO: confirm whether the icon color / monochrome change is user visible on iOS. If it is Android only, drop that line from the iOS What's New.

## 4. Category and age rating

### Categories

| Slot | Choice | Reason |
| --- | --- | --- |
| Primary | Social Networking | The core loop is chat: mentions, whispers, blocks, reports, multiple accounts. |
| Secondary | Entertainment | It is a companion to live streams, VOD replay, emotes and channel events. |

Alternatives: Entertainment primary and Social Networking secondary, if the reviewer weights live video over chat. Note that an Entertainment category can trigger a Korean (GRAC) regional rating.

TODO: confirm the final primary and secondary category. Social Networking primary is the recommendation.

### Age rating questionnaire

Apple's current questionnaire uses None / Infrequent or Mild / Frequent or Intense, plus yes/no for capabilities. Answers below are written to enter directly.

| Question | Answer | Why |
| --- | --- | --- |
| Cartoon or fantasy violence | None | No authored violent content; emotes are decorative. |
| Realistic violence | None | No authored violence; any stream content is third party. |
| Prolonged graphic or sadistic realistic violence | None | Would make the app Unrated if present. |
| Sexual content or nudity | None | No authored sexual content; chat and stream are third party. |
| Profanity or crude humor | Frequent or Intense | Twitch chat routinely contains mature language. |
| Mature or suggestive themes | Frequent or Intense | Unfiltered Twitch chat and stream content regularly carry mature themes. |
| Horror or fear themes | None | No authored horror content. |
| Medical or treatment information | None | No health or wellness content. |
| Alcohol, tobacco or drug use or references | None | No authored references. |
| Gambling | No | No gambling. Channel predictions are Twitch side and award channel points, not money or prizes. |
| Contests | No | No ErmChat contests or sweepstakes. |
| Unrestricted web access | No | The player WebView allows only player.twitch.tv main-frame URLs. Other links open in Safari, outside the app. |
| User-generated content | Yes | Live Twitch chat, plus user image and video uploads. |
| Messaging or chat | Yes | Chat, mentions and whispers are core. |
| Advertising | No | No ad SDK and no ads. |
| In-app purchases | No | Free app, no purchases. |
| Social media capability (if shown) | No | No feed, no amplification, no discovery surface of ErmChat's own. |
| Parental controls | No | No parental control features. |
| Age assurance | No | No age checks. |
| Shared location (Nov 2026 descriptor, if shown) | No | No location permission or sharing. |
| Dating and relationships (Nov 2026 descriptor, if shown) | No | No dating or relationship features. |

### Resulting rating

- Current scheme (iOS 26 and later): **16+**. Driven by frequent mature or suggestive themes in unfiltered Twitch chat and stream content. Apple added 13+, 16+ and 18+ in July 2025. Frequent profanity alone would be 13+.
- Legacy scheme (earlier iOS): **17+**. The old scale had 4+, 9+, 12+ and 17+; a 16+ app maps to 17+ on older displays.

This is the conservative call. The stream player is restricted to Twitch's player host, so unrestricted web access is not the driver. A literal reading of only authored content could land at 12+ legacy, but the app presents unfiltered Twitch chat and live streams, so do not claim lower.

TODO: confirm the final tier in App Store Connect. Apple calculates the rating from the questionnaire and allows overriding it higher; regional rules can also raise it (France, Brazil, Korea).

### UGC moderation

Guideline 1.2 needs a way to filter objectionable content and a way to report it. Both exist:

- Block calls Twitch's block API after a confirmation dialog and also hides that user's messages locally. Unblock with the `/unblock` command in chat.
- Report opens the Twitch report page for that user in the system browser.
- Mod view gives channel moderators and broadcasters AutoMod queue, bans, timeouts, blocked terms and warnings.

ErmChat has no public feed, profile or sign-up of its own. All content belongs to Twitch.

TODO: Apple sometimes wants reporting to stay in the app rather than hand off to a browser. If Guideline 1.2 is cited, add an in-app report sheet or an explicit confirmation step before opening Twitch's report page.

## 5. Privacy nutrition label

Recommended position: **Data Collected, Linked to You, Not Used to Track You.** The reason is the optional iOS mention push relay, not analytics.

The relay is developer run (`ermchat-notify`, endpoint in `lib/push_config.dart`). When the user turns on mention push in Settings and is logged in, the app POSTs to `/register` with a Bearer token for the Twitch account and a body containing the APNs device token, display name, joined channel names, ping rules (keyword and user patterns), blocked sender logins and the mute deadline. The relay holds the token, watches those channels and sends mention pushes. It is off by default until the user enables it; local notifications still work with push off.

The privacy policy at https://banan-guh.github.io/ErmChat/ already describes exactly this, including the token, device token, rules and blocked logins. Last updated November 24, 2026, checked December 10, 2026. That page satisfies the policy URL requirement.

Twitch itself is separate: OAuth and messages go to Twitch as the third party service the user chooses. Image uploads go to the image host the user picks (kappa.lol by default) and only the link is posted to chat. The table is about what the developer collects, which includes the relay.

### Data types

| Category | Answer | Why |
| --- | --- | --- |
| Contact Info | Data Not Collected | No ErmChat account, no email or phone collected. |
| Health | Data Not Collected | No health access. |
| Financial | Data Not Collected | No payments in app. |
| Location | Data Not Collected | No location permission or API. |
| Sensitive Info | Data Not Collected | No sensitive categories requested. |
| Contacts | Data Not Collected | No contacts access. |
| User Content | Collected, Linked, App Functionality, Not Tracking | Mention text inside delivered pushes passes through the relay. The app does not upload the chat archive. Push only. |
| Browsing History | Data Not Collected | Stream playback is user chosen and not reported to the developer. |
| Search History | Data Not Collected | No search tracking. |
| Identifiers | Collected, Linked, App Functionality, Not Tracking | Device ID is the APNs token. User ID is the Twitch account identity carried by the access token sent on register. Push only. |
| Purchases | Data Not Collected | No in app purchases. |
| Usage Data | Data Not Collected | No analytics SDK, no usage upload. |
| Diagnostics | Data Not Collected | No crash SDK. Bug reports are user initiated and optional; see the note below. |
| Other Data | Collected, Linked, App Functionality, Not Tracking | Display name, channel list, ping rules, blocked names, mute deadline. Push only. |

No analytics, crash or ads SDK ships in the app. Dependencies are HTTP, WebSocket, storage, SQLite, WebView, image picker, TTS, notifications, battery, connectivity and cache manager.

### What stays on device

Chat archive (up to 30 days, SQLite), emote cache, cached images, settings, drafts, threads and blocked users. Twitch OAuth tokens are in the iOS Keychain while stored on device.

### Permissions

- Camera: take photos or videos to upload and share in chat. User initiated only.
- Microphone: record video with sound for uploads. User initiated only.
- Photo library: pick images or videos to upload. User initiated only.
- Notifications: local alerts, plus optional remote mention pushes, requested at runtime.
- No location, contacts, health, Bluetooth, tracking, advertising or analytics permission keys.

### Tracking and ATT

- Tracking: No. Relay data is used only to deliver the mentions the user asked for, not for cross app advertising.
- ATT prompt needed: No.

### Bug reports

The in-app report form is user initiated and sends nothing until the user taps send. If "Include diagnostics" is on, the report includes app version, device, settings and a recent performance log, and is posted publicly to GitHub or Discord with the user's Twitch username. Apple generally treats user initiated support contact as outside the nutrition label, but the diagnostics attachment is a judgment call.

TODO: decide whether to declare Diagnostics (and User Content) for sent bug reports. Recommendation: leave Data Not Collected for Diagnostics, and make "Include diagnostics" default off.

TODO: decide whether to keep the push relay. If it is removed or disabled for the first release, the whole label can honestly become Data Not Collected. The tradeoff is losing background mention pushes on iOS.

## 6. Notes for Review

Paste into the App Review Information notes field. 2747 characters, under Apple's 4000 limit.

```store:review-notes
ErmChat is a free, open source (MIT) third party chat client for Twitch on iPhone and iPad. It is not affiliated with or endorsed by Twitch. Anyone can read chat without an account. Sending messages requires an existing Twitch login. There is no ErmChat account and no sign up form; multiple Twitch accounts are supported.

No account creation. Tapping Log in opens Twitch's own OAuth page in a WKWebView. The resulting token is stored in the iOS Keychain. Reviewers can browse and read chat anonymously without signing in at all.

Guideline 4.8 does not apply. ErmChat is a client for a single third party service, Twitch. Users sign in with their existing Twitch credentials, and read only use needs no login. There is no ErmChat membership to join, so Sign in with Apple is not offered; the only login is Twitch's own OAuth.

Stream playback. The player is a WKWebView loading Twitch's embedded player, with picture in picture support. The app does not download, capture or re-stream Twitch content. VODs use the same player, with chat replay from the local archive.

UGC moderation (Guideline 1.2). Tap any username or avatar in a chat message to open that user's card. Tap Block to block the user on Twitch after a confirmation dialog; their messages also hide locally. Tap Report to open that user's Twitch report page in the system browser. Unblock with the /unblock command in chat. Moderators and broadcasters can tap the chevron in the button row above chat and choose Mod view (shield icon). It appears only for channels the signed in account moderates, and contains the AutoMod queue, bans and timeouts, blocked terms, warnings and suspicious users. Chat content belongs to Twitch and its users.

Permissions. Camera, microphone and photo library access are used only when the user chooses to attach an image or video to a chat message. Notifications are optional and cover mentions; they are requested at runtime. No location, contacts, health or Bluetooth access is used.

No tracking, ads or purchases. No tracking, no ads, no analytics, no in app purchases, no loot boxes, no external purchase links. The chat archive, settings, drafts and blocked users stay on the device. Network traffic goes to Twitch, emote providers, image CDNs, the image upload host the user picks, and, only if the user enables iOS mention push, a small notification relay described in the privacy policy. Bug reports go to GitHub or Discord only when the user chooses.

Other notes. Chat content is Twitch's, delivered from Twitch servers; the developer runs no chat server. ErmChat has no public feed, profile or social graph of its own. Export compliance: the app uses only standard HTTPS/TLS provided by iOS.

Review contact: kuhwalri.contact@gmail.com
```

TODO: confirm the contact email before submitting.
TODO: fill the App Review contact fields: first name, last name, phone and email. Email: kuhwalri.contact@gmail.com.
TODO: supply a demo Twitch account with mod rights if the reviewer should test Mod view. See section 7.
TODO: confirm whether to ask the reviewer to test mod tools, or leave them out of scope.

## 7. Demo account and export compliance

### Demo account

Reading chat works without login. Sending, whispers, uploads and mod tools need an existing Twitch account. There is no ErmChat account.

In App Review Information, answer "Sign-in required?" with **Yes**, because the interesting features need Twitch. Reading works without it, so say so in the notes.

Paste into the demo account fields:

```text
Demo account user name: <username>
Demo account password: <password>
```

Put the fallback in the review notes: `2FA is disabled for the demo account. Backup account: <username> / <password>.`

Review steps:

1. Launch the app and skip login. Browse a public channel and the archive.
2. Go to Settings > Account > Log in, and sign in with the demo Twitch account.
3. Open a channel, send a chat message, and upload a photo from the library.
4. Tap a username in chat, then try Block and Report. Report opens the Twitch report page in the system browser.
5. If the demo account is a channel mod, open Mod view and check the AutoMod queue.

If Twitch blocks the login with a captcha, 2FA or new device verification, use the backup account. If both fail, attach a screen recording of a logged in session.

TODO: create a real Twitch demo account, confirm it can log in from a clean device, and confirm mod status in at least one test channel.
TODO: change or revoke the demo password after review.
TODO: confirm the reviewer will not need to complete Twitch 2FA. A TOTP secret in the notes is the fallback.

### Export compliance

`ITSAppUsesNonExemptEncryption` is already `false` in `ios/Runner/Info.plist`.

App Store Connect answers:

- Does your app use encryption? Yes. Standard HTTPS through the OS for Twitch IRC, EventSub, API, OAuth, emote APIs and image CDNs.
- Does it use non-exempt encryption? No. Exempt under the standard OS provided TLS exemption. No custom crypto, no VPN, no end to end encryption of its own.

One line justification for the review form:

`App uses only standard OS provided HTTPS/TLS for network traffic and contains no non-exempt encryption.`

TODO: confirm with the account owner whether the annual self-classification report is required. For a mass market app that only uses OS TLS, it normally is not.

## 8. Screenshots

Required sizes:

- iPhone 6.9 inch: 1320 x 2868 px, portrait.
- iPad 13 inch: 2064 x 2752 px, portrait.
- PNG or JPEG, flat, no alpha channel, sRGB.
- 3 to 10 shots per device size. The first shot carries the most weight.

### The six scenes

| # | Scene | Caption (max about 30 chars) | Status |
| --- | --- | --- | --- |
| 1 | Chat with a sub notice | Chat with subs and emotes | exists, Android fastlane `screenshot1.jpeg` |
| 2 | Chat with the stream open | Chat alongside the stream | exists, Android fastlane `screenshot2.jpeg` |
| 3 | Deleted message and a timeout | See deletions and timeouts | exists, Android fastlane `screenshot3.jpeg` |
| 4 | Emote settings | Tune emotes and data saver | exists, Android fastlane `screenshot4.jpeg` |
| 5 | Chat archive with calendar scrollback | Scroll 30 days of chat | needs capture |
| 6 | Mod view with AutoMod queue | Moderate with AutoMod queue | needs capture |

What each shot must show:

1. Chat timeline with a subscription notice, badges, emotes, channel tabs, message box.
2. Embedded player above or beside live chat, viewer or status line, message box.
3. A deleted message notice, a timeout notice, slow mode footer.
4. Emote settings with fetch level, data saver, cache size, animation toggles.
5. Archive view with the calendar open and older messages loaded, realistic timestamps.
6. Mod view with AutoMod queue entries, allow or deny actions, blocked terms or warnings.

### Practical rules

- Real chat, not an empty or staged timeline.
- No real usernames or private info. Blur or fake names.
- Keep the chat benign. The existing scene 3 has a suggestive line and mild profanity; do not ship it as is.
- No copyrighted stream frame unless cleared. Use your own channel or a consented stream.
- No Android status bar, no debug banners, no placeholder text.
- Same account and theme across the set. Dark theme reads better.
- Clean install, notification badge off, charged battery, full Wi-Fi, 24 hour clock, fixed font size, no unread markers.

### iPad set

Apple accepts separate iPad shots. Recommended four shot iPad subset: 1, 2, 5 and 6. Emote settings can be left out on iPad.

### File names

`01-chat-sub-notice-1320x2868.png` through `06-mod-automod-1320x2868.png`, and the same names with `-2064x2752.png` for iPad.

Verify with `sips -g pixelWidth -g pixelHeight <file>` or Python: `from PIL import Image; print(Image.open('<file>').size)`. Confirm no alpha and an sRGB profile.

TODO: recapture all six at Apple sizes. The four existing shots are Android sized, contain real usernames, and the first has mild profanity in chat.
TODO: capture scene 5 on iOS. README calls the archive flaky on iOS, so confirm it is populated before shooting.
TODO: scene 6 needs a mod or broadcaster account and a channel with queue content.
TODO: confirm the iPad subset.

## 9. Before you submit

- [ ] Version bump to 0.10.18. `pubspec.yaml` is 0.10.17+433.
- [ ] Build number above the last TestFlight build.
- [ ] Name and subtitle chosen, Twitch trademark risk checked.
- [ ] Description and What's New proofread against this release.
- [ ] Keywords deduplicated against the final name and subtitle, under 100.
- [ ] Category confirmed: Social Networking, Entertainment.
- [ ] Age rating questionnaire answered, 16+ current / 17+ legacy.
- [ ] Privacy answers match the final push decision (section 5 TODO).
- [ ] Privacy policy URL live and current: https://banan-guh.github.io/ErmChat/
- [ ] Support and marketing URLs: https://ermchat.com
- [ ] Review contact email confirmed. Apple also asks for a contact name and phone number.
- [ ] Copyright line filled with the legal name and year.
- [ ] Demo Twitch account created, tested from a clean device, then revoked after review.
- [ ] Six screenshots captured at 1320x2868 and 2064x2752.
- [ ] Export compliance answered, `ITSAppUsesNonExemptEncryption` still false.
- [ ] No in-app purchases, no ads, no tracking, no account deletion flow needed because there is no ErmChat account.

## Open TODOs, collected

1. Twitch trademark position for the app name.
2. Category and age tier confirmation.
3. Keep or remove the iOS push relay. This decides whether the privacy label is Collected or Not Collected.
4. Whether to declare Diagnostics for optional bug reports.
5. Demo Twitch account and 2FA handling.
6. Screenshot recapture and the iPad subset.
7. Version bump and the icon color line in What's New.
8. Review contact email, contact name and phone.
9. Copyright line and developer legal name.
10. In-app report fallback if Apple cites Guideline 1.2 for the browser handoff.
