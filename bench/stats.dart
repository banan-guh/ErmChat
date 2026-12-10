/// Small timing collector shared by the benches.
library;

/// Samples of one operation, in microseconds.
class Stats {
  final List<int> _us = [];

  void addMicros(int us) => _us.add(us);

  void addMillis(num ms) => _us.add((ms * 1000).round());

  int get length => _us.length;

  bool get isEmpty => _us.isEmpty;

  double get meanUs => _us.isEmpty ? 0 : _us.reduce((a, b) => a + b) / _us.length;

  /// Nearest-rank p95: the value below which 95 percent of samples fall.
  double get p95Us {
    if (_us.isEmpty) return 0;
    final sorted = [..._us]..sort();
    final i = (sorted.length * 0.95).ceil() - 1;
    return sorted[i.clamp(0, sorted.length - 1)].toDouble();
  }

  void printLine(String group, String op, {String unit = 'ms', String extra = ''}) {
    final scale = unit == 'ms' ? 1000 : 1;
    final mean = (meanUs / scale).toStringAsFixed(unit == 'ms' ? 3 : 0);
    final p95 = (p95Us / scale).toStringAsFixed(unit == 'ms' ? 3 : 0);
    // ignore: avoid_print
    print('$group $op n=$length mean=$mean$unit p95=$p95$unit${extra.isEmpty ? '' : ' $extra'}');
  }
}

/// What a run can and cannot say, printed by every bench.
void printGroupHeader(String group, String run) {
  // ignore: avoid_print
  print('group=$group run="$run" host=dart-vm-jit');
}
