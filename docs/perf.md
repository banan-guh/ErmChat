# Performance regression tests

Device-free guards for the chat hot path. They run on CI with the normal test
suite and need no emulator, no network and no release build.

## Run

```
flutter test --concurrency=1 test/perf
```

`--concurrency=1` keeps a shared dev box from starving itself; CI can use the
default.

One file:

```
flutter test test/perf/chat_single_insert_rebuild_test.dart
```

The suite uses fake time and fixed message rates. It prints one summary line
per scenario. `test/perf/perf_harness.dart` owns the shared rig; a test should
not build its own chat list unless it is testing a leaf widget.

## The harness

- `ChatRig` mounts a real `ChatView` with a real tile cache, scroll controller,
  notifiers and `MessageBuilder`, seeded with deterministic `TwitchMessage`s.
- `FrameRecorder` installs `SchedulerBinding.addTimingsCallback` and records
  build, raster and total span when the engine reports frame timings. It also
  records the wall time of each `tester.pump`.
- `PerfStats` reports p50, p95, mean and max. `expectGenerousBudget` fails only
  on a real regression: 250ms p95 when engine timings exist, 500ms p95 on the
  pump wall clock. A shared CI box is slower than a phone in profile mode, so
  the structural assertions carry the precision.

## What each file guards

Rebuild cost:
- `chat_single_insert_rebuild_test.dart` one insert reuses every cached tile.
- `chat_scrolled_up_insert_keeps_rows_test.dart` inserts while reading up keep
  the offset and row identity.
- `chat_unrelated_notifier_no_rebuild_test.dart` chrome state does not
  invalidate rows.
- `chat_tile_cache_cap_test.dart` cache stays bounded, newest row survives.
- `chat_evicted_entries_dropped_test.dart` evicted messages leave the cache.
- `chat_scroll_gate_keeps_tiles_test.dart` scrolling flips gates, not tiles.

Row gates:
- `row_gate_notifies_once_per_flip_test.dart` no notification churn when the
  viewport does not change.
- `row_gate_retained_margin_test.dart` visible and retained margins differ.
- `row_gate_disposed_detaches_test.dart` unmounted rows leave the gate set.
- `row_gate_ticker_mode_test.dart` offscreen rows freeze their tickers.

Decoded images:
- `image_cache_low_tier_eviction_test.dart` the byte cap evicts instead of
  accumulating.
- `image_cache_count_cap_test.dart` the entry cap binds for tiny emotes.
- `emote_capture_emote_budget_test.dart` the captured-frame LRU is bounded.
- `emote_static_decode_single_frame_test.dart` a still decodes one frame.
- `emote_chat_scale_target_test.dart` chat asks for its tier's scale, not the
  largest asset.

Paint and scheduling:
- `emote_frame_rate_idle_freeze_test.dart` idle paints freeze and wake once.
- `emote_frame_rate_idle_fps_test.dart` rate changes are edge triggered.
- `emote_shared_tick_test.dart` many emotes share one tick timer.

Ingest:
- `chat_receive_one_bump_test.dart` one message bumps the list once.
- `chat_receive_all_one_bump_test.dart` a burst bumps it once.
- `chat_unread_flip_once_test.dart` the unread dot notifies on the flip only.
- `chat_hidden_no_bump_test.dart` filtered rows cost no unread work.

## What it cannot see

- GPU work: shader compilation, texture uploads, raster thread stalls and
  Impeller backend behavior. Widget tests report no engine `FrameTiming`s at
  all; the printed build/raster lines are empty unless the same harness runs
  on a device or profile build.
- Real device memory pressure, thermal throttling, display refresh rate,
  platform channels and network latency. The RAM tier is chosen at boot from
  an Android method channel; the tests apply the tier's cache caps directly,
  so the choice of tier is not covered without a device.
- Scroll physics and fling feel, because the fake clock never runs a fling.
- Visual correctness: no test checks pixels, labels or copy.

For device numbers use `tool/perf_ab.sh` and `tool/perf_run.sh` (profile APK,
CPU per thread, `[perf]` lines from `PerfProbe`). The tests here answer "did
the shape of the work regress", not "is this phone fast".
