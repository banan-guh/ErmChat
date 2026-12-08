import 'dart:async';
import 'dart:collection';

import 'package:clock/clock.dart';

/// One shared deadline timer per zone for engine decode stalls. Registering
/// a stall costs map ops instead of a timer each, so bulk decodes never
/// stack wakeups into the same frame as their own completions.
class DecodeDeadlines {
  static final Map<Zone, DecodeDeadlineQueue> _queues = {};

  static Timer run(Duration delay, void Function() f) {
    final zone = Zone.current;
    return _queues.putIfAbsent(zone, () => DecodeDeadlineQueue(zone)).add(delay, f);
  }

  static void _drop(Zone zone) => _queues.remove(zone);
}

/// Decode deadlines sharing one timer, ordered by their exact due time.
class DecodeDeadlineQueue {
  DecodeDeadlineQueue(this.zone);

  final Zone zone;
  final SplayTreeMap<int, Set<DecodeDeadlineHandle>> _deadlines = SplayTreeMap<int, Set<DecodeDeadlineHandle>>();
  Timer? _timer;
  int _dueUs = 0;
  bool _firing = false;

  DecodeDeadlineHandle add(Duration delay, void Function() callback) {
    final dueUs = clock.now().add(delay).microsecondsSinceEpoch;
    final handle = DecodeDeadlineHandle(callback, this, dueUs);
    (_deadlines[dueUs] ??= <DecodeDeadlineHandle>{}).add(handle);
    if (!_firing && (_timer == null || dueUs < _dueUs)) _arm(dueUs);
    return handle;
  }

  void remove(DecodeDeadlineHandle handle) {
    final handles = _deadlines[handle._dueUs];
    if (handles == null || !handles.remove(handle) || handles.isNotEmpty) {
      return;
    }
    _deadlines.remove(handle._dueUs);
    if (_firing || _dueUs != handle._dueUs) return;
    _armNext();
  }

  void _armNext() {
    _timer?.cancel();
    _timer = null;
    if (_deadlines.isEmpty) {
      DecodeDeadlines._drop(zone);
      return;
    }
    _arm(_deadlines.firstKey()!);
  }

  void _arm(int dueUs) {
    _timer?.cancel();
    _dueUs = dueUs;
    zone.run(() {
      final nowUs = clock.now().microsecondsSinceEpoch;
      final waitUs = dueUs > nowUs ? dueUs - nowUs : 0;
      _timer = Timer(Duration(microseconds: waitUs), _fire);
    });
  }

  void _fire() {
    _timer = null;
    _firing = true;
    try {
      while (_deadlines.isNotEmpty && _deadlines.firstKey()! <= clock.now().microsecondsSinceEpoch) {
        final dueUs = _deadlines.firstKey()!;
        final handles = _deadlines.remove(dueUs)!.toList();
        for (final handle in handles) {
          try {
            handle._fire();
          } catch (error, stack) {
            zone.handleUncaughtError(error, stack);
          }
        }
      }
    } finally {
      _firing = false;
      _armNext();
    }
  }
}

/// One decode's slot in the shared deadline queue.
class DecodeDeadlineHandle implements Timer {
  DecodeDeadlineHandle(this._callback, this._queue, this._dueUs);

  void Function()? _callback;
  final DecodeDeadlineQueue _queue;
  final int _dueUs;

  void _fire() {
    final f = _callback;
    _callback = null;
    f?.call();
  }

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() {
    if (_callback == null) return;
    _callback = null;
    _queue.remove(this);
  }
}
