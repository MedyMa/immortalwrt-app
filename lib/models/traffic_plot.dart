import 'dart:math' as math;
import 'dart:typed_data';

import 'router_models.dart';

typedef _Sample = ({DateTime at, double? first, double? second});

/// Shared, resolution-independent geometry for UIKit and Flutter. A segment
/// starts with x/y followed by groups of two control points and an endpoint.
class TrafficPlot {
  TrafficPlot._(
    this.start,
    this.end,
    this.offset,
    this.ticks,
    this.download,
    this.upload,
    this.isQuality,
  );

  final DateTime start;
  final DateTime end;
  final Duration? offset;
  final List<String> ticks;
  // The same two paths carry TX FAL and RX CRC on the quality chart.
  final bool isQuality;
  final List<Float64List> download;
  final List<Float64List> upload;

  static TrafficPlot? fromSeries(TrafficSeries? series) {
    if (series == null || series.interval <= 0) return null;
    return _build(
      series.points.map(
        (p) =>
            (at: p.at, first: p.downBytesPerSecond, second: p.upBytesPerSecond),
      ),
      series.interval * 2.5,
      series.routerUtcOffset,
    );
  }

  static TrafficPlot? fromWifi(
    WifiHistory history,
    List<WifiPoint> points, {
    required bool quality,
  }) {
    if (history.interval <= 0) return null;
    return _build(
      points.map(
        (p) => (
          at: p.at,
          first: quality ? p.txFailurePercent : p.downBytesPerSecond,
          second: quality ? p.rxCrcPercent : p.upBytesPerSecond,
        ),
      ),
      history.interval * 1.5,
      history.routerUtcOffset,
      quality: quality,
    );
  }

  static TrafficPlot? _build(
    Iterable<_Sample> samples,
    double maxGapSeconds,
    Duration? offset, {
    bool quality = false,
  }) {
    final points = <_Sample>[];
    var peak = -1.0;
    for (final p in samples) {
      if (points.isNotEmpty && !p.at.isAfter(points.last.at)) continue;
      points.add(p);
      peak = math.max(peak, math.max(p.first ?? -1.0, p.second ?? -1.0));
    }
    if (peak < 0) return null;

    // Rates are already bytes/s, including the wireless history buckets.
    // The instantaneous Traffic peak is independent of these averages.
    final divisor = quality ? 1.0 : 125000.0;
    final target = (quality ? math.max(1.0, peak) : peak) / divisor / 4;
    final scale = target == 0
        ? 1.0
        : math.pow(10, (math.log(target) / math.ln10).floor()).toDouble();
    final step =
        [1.0, 2.0, 2.5, 5.0, 10.0].firstWhere(
          (v) => v * scale >= target * (1 - 1e-12),
          orElse: () => 10.0,
        ) *
        scale;
    final ticks = List.generate(5, (i) {
      final value = step * (4 - i);
      if (value == 0) return '0';
      if (value < 0.00000001) return value.toStringAsExponential(1);
      return value.toStringAsFixed(8).replaceFirst(RegExp(r'\.?0+$'), '');
    });

    final start = points.first.at;
    final end = points.last.at;
    final span = end.difference(start).inMicroseconds;
    final gapLimit = maxGapSeconds * Duration.microsecondsPerSecond;
    final ceiling = step * 4 * divisor;
    // Missing TX/RX observations break only their own line. Both axes keep
    // the band's full observed time span, including gaps and isolated dots.
    List<Float64List> runs(double? Function(_Sample) read) {
      final x = <double>[], y = <double>[];
      final paths = <Float64List>[];
      void flush() {
        if (x.isEmpty) return;
        paths.add(_curve(x, y));
        x.clear();
        y.clear();
      }

      for (var i = 0; i < points.length; i++) {
        final p = points[i];
        final value = read(p);
        if (value == null ||
            (i > 0 &&
                p.at.difference(points[i - 1].at).inMicroseconds > gapLimit)) {
          flush();
        }
        if (value == null) continue;
        x.add(span > 0 ? p.at.difference(start).inMicroseconds / span : 0.5);
        y.add(1 - value / ceiling);
      }
      flush();
      return paths;
    }

    return TrafficPlot._(
      start,
      end,
      offset,
      ticks,
      runs((p) => p.first),
      runs((p) => p.second),
      quality,
    );
  }

  // LuCI expands the available samples in the 24h tier and labels the
  // actual first and last timestamps, including when collection is delayed.
  String timeLabel(int i, int parts) {
    final span = end.difference(start);
    final t = start.add(span * (i / parts));
    final wall = offset == null ? t.toLocal() : t.toUtc().add(offset!);
    return '${wall.hour.toString().padLeft(2, '0')}:${wall.minute.toString().padLeft(2, '0')}';
  }

  // Match LuCI's monotone cubic tangents. Never overshoot at a spike or
  // interpolate through the missing intervals between separate runs.
  static Float64List _curve(List<double> x, List<double> y) {
    // Keep each run packed across the iOS channel, including a full day
    // of control points, without boxing every coordinate.
    final out = Float64List(2 + (x.length - 1) * 6);
    var at = 0;
    out[at++] = x.first;
    out[at++] = y.first;
    if (x.length == 1) return out;
    double slope(int i) => (y[i + 1] - y[i]) / (x[i + 1] - x[i]);
    var left = slope(0);
    for (var i = 1; i < x.length; i++) {
      final h = x[i] - x[i - 1];
      final a = slope(i - 1);
      var right = a;
      if (i < x.length - 1) {
        final b = slope(i);
        final next = x[i + 1] - x[i];
        right = a * b <= 0
            ? 0.0
            : 3 * (h + next) / ((2 * next + h) / a + (next + 2 * h) / b);
      }
      out[at++] = x[i - 1] + h / 3;
      out[at++] = y[i - 1] + left * h / 3;
      out[at++] = x[i] - h / 3;
      out[at++] = y[i] - right * h / 3;
      out[at++] = x[i];
      out[at++] = y[i];
      left = right;
    }
    return out;
  }
}
