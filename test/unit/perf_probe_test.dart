import 'package:ermchat/util/log.dart';
import 'package:ermchat/util/perf_probe.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    debugLogEnabled = false;
    PerfProbe.resetForTest();
  });

  testWidgets('histogram splits total spans at the ms boundaries', (tester) async {
    const spans = [7999, 8000, 15999, 16000, 32999, 33000, 49999, 50000];
    final buckets = [for (final span in spans) PerfProbe.histogramBucket(span)];

    expect(buckets, [0, 1, 1, 2, 2, 3, 3, 4], reason: '8, 16, 33, 50 ms edges');
  });

  testWidgets('recordSpanForTest fills histogram, frames and worst', (tester) async {
    PerfProbe.startCapture();
    PerfProbe.recordSpanForTest(7999, atUs: 1000);
    PerfProbe.recordSpanForTest(8000, atUs: 2000);
    PerfProbe.recordSpanForTest(15999, atUs: 3000);
    PerfProbe.recordSpanForTest(16000, atUs: 4000);
    PerfProbe.recordSpanForTest(32999, atUs: 5000);
    PerfProbe.recordSpanForTest(33000, atUs: 6000);
    PerfProbe.recordSpanForTest(49999, atUs: 7000);
    PerfProbe.recordSpanForTest(50000, atUs: 8000);
    PerfProbe.recordSpanForTest(100, atUs: 9000);

    final snap = PerfProbe.snapshot();
    expect(snap.histogram, [2, 2, 2, 2, 1], reason: 'one per bucket edge pair');
    expect(snap.totalFrames, 9, reason: 'every recorded span counts once');
    expect(snap.worstUs, 50000, reason: 'largest span wins');
    expect(snap.worstAtUs, 8000, reason: 'worst keeps its recorded time');
    PerfProbe.stopCapture();
  });

  testWidgets('markBoot keeps the first mark for a repeated name', (tester) async {
    PerfProbe.markBoot('main');
    final first = PerfProbe.snapshot().bootMarks.single.value;

    await tester.pump(const Duration(milliseconds: 50));
    PerfProbe.markBoot('main');

    final marks = PerfProbe.snapshot().bootMarks;
    expect(marks, hasLength(1), reason: 'duplicate name is dropped');
    expect(marks.single.key, 'main');
    expect(marks.single.value, first, reason: 'first value survives');
  });

  testWidgets('indefinite capture stays enabled after a long pump', (tester) async {
    PerfProbe.startCapture();
    await tester.pump(const Duration(seconds: 25));

    expect(PerfProbe.enabled, isTrue, reason: 'no duration means no auto stop');
    expect(PerfProbe.enabledState.value, isTrue);
    PerfProbe.stopCapture();
  });

  testWidgets('timed capture auto-stops after its duration', (tester) async {
    PerfProbe.startCapture(duration: const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 3));

    expect(PerfProbe.enabled, isFalse, reason: 'timer stops the capture');
    expect(PerfProbe.enabledState.value, isFalse);
  });

  testWidgets('stopCapture after two starts leaves no active ticker', (tester) async {
    PerfProbe.startCapture();
    await tester.pump(const Duration(milliseconds: 100));
    PerfProbe.startCapture();
    await tester.pump(const Duration(milliseconds: 100));
    PerfProbe.recordSpanForTest(1000, atUs: 500);
    PerfProbe.stopCapture();

    expect(PerfProbe.enabled, isFalse);
    expect(PerfProbe.enabledState.value, isFalse);
    final stopped = PerfProbe.snapshot();

    await tester.pump(const Duration(seconds: 25));
    final after = PerfProbe.snapshot();
    expect(after.histogram, stopped.histogram, reason: 'no tick after stop');
    expect(after.frames, stopped.frames, reason: 'no frames counted after stop');
    expect(PerfProbe.enabled, isFalse);
  });
}
