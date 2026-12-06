import 'dart:async';

/// Shares one in-flight run per key; a later call joins it. The slot clears
/// when the run settles, so the next call starts fresh.
class Inflight<T> {
  final _runs = <String, Future<T>>{};

  /// Runs [body] under [key], or returns the run already in flight.
  Future<T> run(String key, Future<T> Function() body) {
    final running = _runs[key];
    if (running != null) return running;
    final future = body();
    _runs[key] = future;
    // A caller that drops the future must not report its error.
    future.whenComplete(() {
      if (identical(_runs[key], future)) _runs.remove(key);
    }).ignore();
    return future;
  }

  /// Drops [key]'s slot so the next call starts a new run; the dropped run
  /// keeps serving the callers already waiting on it.
  void forget(String key) => _runs.remove(key);
}
