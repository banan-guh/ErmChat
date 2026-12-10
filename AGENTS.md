# ermchat

Twitch chat app. See [TODO.md](TODO.md) for the (sometimes stale) roadmap.

## Commands

```
flutter run
flutter test
flutter analyze
dart format <files>
```

## Big picture

`lib/providers` is the composition root. Transports (`lib/irc`, `lib/eventsub`, `lib/archive`) feed decoders, decoders feed the pipeline (`lib/services`), the pipeline mutates the chat kernel (`lib/chat`), and the UI (`lib/screens`, `lib/widgets`, `lib/chrome`, `lib/composer`, `lib/panels`, `lib/sheets`) reads kernel state and provider-owned objects. Shared leaves are `lib/models`, `lib/util`, `lib/client` and `lib/emotes`.

## Architecture rules

- One writer per state.
- One source per fact.
- Dependencies point one way.
- Shared objects come from providers, including process singletons.
- No global bus, typed notifiers only.

`test/architecture/architecture_test.dart` enforces the import direction. Fix a failure at the source: no re-export shims, wrapper files or new carve-outs, and never weaken the test.

## Tests

- Test quiet, rare or expensive bugs. Loud bugs need no test.
- Real payloads, existing tables, `reason:` on the failing case, fake time.
- Do not test rendering, labels, prefs saves, pixel sizes, copy text or third-party libraries.
- Layout: `test/chat`, `test/data`, `test/unit`, `test/widgets`, `test/leak`, `test/architecture`.

## Perf

- The device bench is the in-app probe, not a build. `lib/util/perf_probe.dart` collects frame timings via `SchedulerBinding.addTimingsCallback` and logs one `[perf]` line per 10s window plus a final summary: fps, build/raster/span avg/p95/max, jank against the refresh budget, frame histogram, worst and peak frame, cpu, rss, timer fires and creations (1 in 64 records its call site), ingested messages, and the gauges `imgBytes`, `imgEntries`, `rss`. Boot marks from `main` ride the capture start line. `lib/widgets/perf_overlay.dart` shows it on screen while a capture runs.
- Start a capture in Dev settings > Performance (`lib/screens/settings/performance_screen.dart`), or over adb (this brings the app to the front, it does not install anything):
  ```
  adb shell am start -n io.github.bananguh.ErmChat/.MainActivity --es perf start --ei perfSeconds 30
  adb shell am start -n io.github.bananguh.ErmChat/.MainActivity --es perf stop
  ```
  `perfSeconds 0` runs until stop. `--ei paintFps N` sets the painted-name frame rate for the session.
- `[perf]` lines always land in the App log (Dev settings > App log), copy the summary from there. They also reach logcat when the build forwards debug output.
- CPU paths are benched on the desktop from `bench/`: `dart run bench/<name>.dart` where the import graph allows, else `flutter test bench/<name>.dart`. Numbers are relative to the same machine and each bench header states what it cannot measure.

## Commits

Read this section before every commit.

- Never commit unless explicitly instructed.
- Never push unless explicitly instructed.
- Format `<type>: <summary>`. Types: fix, refactor, feat, chore, style, perf, ci.
- The summary is a short jab saying what changed, not the goal or the why. Target 4 words, hard max 8. Lowercase, imperative, no trailing period.
- Body defaults to none. Only a few plain words when the subject cannot fit. No bullets, essays or play-by-play.
- Version bumps are exactly `Version v0.X.Y`. Reverts are plain `git revert` output. Merges stay git-default.
- Never: emoji, em-dashes, scopes, ticket refs.

Good: `fix: recents filled bad aliases`. Bad: `feat: add media upload with EXIF stripping so users can share screenshots safely`.

## Style

- NO em-dashes or semicolons in new code comments or documentation. Avoid non-ASCII unless necessary.
- TODO.md entries are one concise line: what, not how.
- Subtitles and hints fit one line at the narrowest dialog or sheet width. Drop detail instead of wrapping.
- Comments are present tense and never narrate the change. Review any comment over 3 lines.
- Replies give the finding first, then the evidence. No runway ("now the real question", "so what this means"), no structure announcements ("four reasons, all structural"), no self-qualifiers ("honestly", "to be fair"). The facts carry their own weight.
- Smallest change in the code that already owns the behavior. No new files, helpers, abstractions or dependencies for a one-off. No edits outside your task folded into a commit.
- Never build an APK or IPA, and never install to the user's phone, unless explicitly instructed. No exception for tests, benches or perf.
- Perf is measured by the in-app meters on the user's daily build. The user triggers captures, the agent reads results back over adb (logcat, App log).
- If the surrounding architecture is badly made, point it out, but do not fold a refactor into the task.

## Subagents

Spawn one when the search is open-ended and multi-round, when only a broad answer matters, or when several independent lookups can run at once. Search directly when you know the file or symbol. Write a detailed self-contained prompt, state whether it is research-only or writes code, batch independent spawns, and spot-check findings against real files. Subagents never commit and never run destructive commands.

## Good practice

Do local, reversible edits the user clearly asks for. If intent is unclear, ask. Get permission only for remote, destructive or expensive actions.

Run anything over 10 seconds in the background and keep working. Most calls take under a second.

`flutter test` prints one line per test and ends with `MM:SS +N: All tests passed!` or `Some tests failed.` Keep it out of context: pipe through `tail -20`, grep `\[E\]` or `failed` for errors, and read `tail -1` for the time.

For deep searches, long sleeps or heavy actions, find a cheaper path first. Size the timeout to the job: 5-10 seconds for a fast command, about 90 seconds for a test, never a blanket 5 minutes.

Before claiming done: `dart format` the changed files (never `.`), `flutter analyze`, and run the tests that cover the change. Do not run `flutter run` unless the user explicitly asks. `flutter test` takes about a minute. Minimal diffs, match surrounding style, no drive-by refactors. Keep TODO.md markers current (`x` finished, `+` finished untested, `-` skip, `*` pay attention).

## Notes

- `flutter_lints` only. The build codegen is `flutter gen-l10n` (run by pub get, test, build), output is gitignored.
- User-facing text lives in `lib/l10n/app_en.arb` and reads through `context.l10n`; translations arrive as other `app_<locale>.arb` files. Usernames, emotes, chat text and Twitch's own notices stay untranslated.
