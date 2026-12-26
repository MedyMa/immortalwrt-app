import 'dart:math' as math;
import 'dart:typed_data';

import 'router_models.dart';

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
  );

  final DateTime start;
  final DateTime end;
  final Duration? offset;
  final List<String> ticks;
  final List<Float64List> download;
  final List<Float64List> upload;

  static TrafficPlot? fromSeries(TrafficSeries? series) {
    if (series == null || series.interval <= 0) return null;
    final points = <TrafficPoint>[];
    var peak = 0.0;
    for (final p in series.points) {
      if (points.isNotEmpty && !p.at.isAfter(points.last.at)) continue;
      points.add(p);
      peak = math.max(peak, math.max(p.downBytesPerSecond, p.upBytesPerSecond));
    }
    if (points.isEmpty) return null;

    // The lines are interval averages. Scaling by the independent instantaneous
    // peak would flatten them. 1 Mbps is 1,000,000 bits per second.
    const bytesPerMbps = 125000;
    final target = peak / bytesPerMbps / 4;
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
    final gapLimit = series.interval * 2.5 * Duration.microsecondsPerSecond;
    final x = <double>[];
    final down = <double>[];
    final up = <double>[];
    final downloads = <Float64List>[];
    final uploads = <Float64List>[];

    void flush() {
      downloads.add(_curve(x, down));
      uploads.add(_curve(x, up));
      x.clear();
      down.clear();
      up.clear();
    }

    final maxBytes = step * 4 * bytesPerMbps;
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      if (i > 0 &&
          p.at.difference(points[i - 1].at).inMicroseconds > gapLimit) {
        flush();
      }
      x.add(span > 0 ? p.at.difference(start).inMicroseconds / span : 0.5);
      down.add(1 - p.downBytesPerSecond / maxBytes);
      up.add(1 - p.upBytesPerSecond / maxBytes);
    }
    flush();
    return TrafficPlot._(
      start,
      end,
      series.routerUtcOffset,
      ticks,
      downloads,
      uploads,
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
