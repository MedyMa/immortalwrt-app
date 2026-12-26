import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/models/traffic_plot.dart';

// Synthetic counters run through luci-app-traffic 2.0.1 live.sh, get_live,
// get_series and get_hourly_chunk (decoded).
void main() {
  final fixture =
      jsonDecode(File('test/fixtures/traffic-v2.json').readAsStringSync())
          as Map;
  Map<String, dynamic> sample(String key) => Map.from(fixture[key] as Map);
  final now = DateTime(2026, 10, 2, 13, 30);

  test('invalid hour labels cannot roll into valid reporting hours', () {
    final result = TrafficSummary.fromHourly({
      'hours': [
        for (final hour in ['2026-10-02T00', '2026-10-01T24', '2026-09-32T00'])
          {
            'hour': hour,
            'iface': {'down': 100, 'up': 50},
          },
      ],
    }, now: now);
    expect(result.bucketCount, 1);
    expect(result.headlineDown, 100);
  });

  test('invalid client counters do not create fake device traffic', () {
    final result = TrafficSummary.fromJson({
      'clients': [
        for (final bytes in [null, -1, 1.5, 1 << 53])
          {'ip': '192.0.2.1', 'bytes': bytes},
        {'ip': '192.0.2.2', 'bytes': 0},
      ],
    });
    expect(result.clients.single.ip, '192.0.2.2');
    expect(result.clients.single.bytes, 0);
  });

  test('Traffic 1.1.7-r2 keeps raw hourly archive and legacy meter', () {
    final old =
        jsonDecode(File('test/fixtures/traffic-1.1.7.json').readAsStringSync())
            as Map;
    final wan = LiveRate.fromJson(old['wan']);
    expect(wan.ready, isTrue);
    expect(wan.downBytesPerSecond, 2048);
    final fallback = LiveRate.fromJson({...old['wan'] as Map, 'source': 'nft'});
    expect(fallback.ready, isTrue);
    expect(TrafficSummary.fromHourly(old['hours'], now: now).headlineDown, 150);
    final chart = TrafficSeries.fromJson(old['series']);
    expect(chart.samplePeak, isNull);
    expect(chart.peakBytesPerSecond, 100);
  });

  test(
    'archive keeps WAN, attributed, client and tunnel counters separate',
    () {
      final s = TrafficSummary.fromHourly(sample('hours'), now: now);
      expect(s.bucketCount, 2);
      expect((s.headlineDown, s.headlineUp), (220, 80));
      expect((s.attributedDown, s.attributedUp), (120, 35));
      expect(s.unattributedBytes, 145);
      expect(s.clientBytes, 168);
      expect(s.clientCount, 2);
      expect(s.clients.first.bytes, 123);
      expect(s.routerBytes, 149);
      final app = s.apps.single;
      expect((app.name, app.bytes), ('GitHub', 155));
      expect(
        (app.peakClients, app.topClient, app.topBytes),
        (2, '192.0.2.1', 80),
      );
    },
  );

  test('partial or legacy history never borrows session totals', () {
    final s = TrafficSummary.fromHourly({
      'hours': [
        {
          'hour': '2026-10-02T12',
          'clients': [],
          'router': 123,
          'iface': {'down': 20, 'up': 11},
        },
        {
          'hour': '2026-10-02T13',
          'apps': [
            {'name': 'Video', 'down': 21},
          ],
          'iface': {'down': -1, 'up': 20},
        },
      ],
    }, now: now);
    expect(s.headlineDown, 21);
    expect(s.hasWanTotals, isFalse);
    expect(s.clientBytes, isNull);
    expect(s.routerBytes, isNull);
    expect(s.unattributedBytes, isNull);
    expect(s.apps.single.peakClients, isNull);
    expect(TrafficSummary.fromHourly({'hours': []}).bucketCount, 0);
  });

  test(
    'series plots interval averages and reports one-second samples in bytes/s',
    () {
      final s = TrafficSeries.fromJson(sample('series'));
      expect(s.points.single.downBytesPerSecond, 100);
      expect(s.points.single.upBytesPerSecond, 1);
      expect(s.peakBytesPerSecond, 2048);
      final old = TrafficSeries.fromJson({
        'interval': 60,
        'points': [
          [1800000000, 60, 120],
          [1800000060, 60, 180, 250, 20, 0],
          [1800000100, -1, 30, 5000, 1, 1],
        ],
      });
      expect(old.points, hasLength(2));
      expect(old.samplePeak, isNull);
      expect(old.peakBytesPerSecond, 3);
    },
  );

  test('A partial second-level sample cannot hide a faster minute', () {
    final end = now.millisecondsSinceEpoch ~/ 1000;
    final series = TrafficSeries.fromJson({
      'range': '24h',
      'interval': 60,
      'points': [
        [end - 86460, 300, 0, 12000, 0, 1],
        [end - 120, 60, 120, 200, 450, 5],
        [end - 60, 600, 60000, 9000, 0, 0],
        [end + 60, 150, 0, 24000, 0, 1],
      ],
    }, now: now);
    expect(series.points, hasLength(2));
    expect(series.samplePeak, 450);
    expect(series.peakBytesPerSecond, 1000);
  });

  test('Plot scales interval Mbps by timestamp without joining outages', () {
    const minuteAtOneMbps = 60 * 125000;
    final series = TrafficSeries.fromJson({
      'interval': 60,
      'points': [
        [1800000000, 0, 0],
        [
          1800000060,
          120 * minuteAtOneMbps,
          10 * minuteAtOneMbps,
          250000000,
          0,
          1,
        ],
        [1800000060, 0, 0],
        [1800000300, 0, 0],
      ],
    });
    final plot = TrafficPlot.fromSeries(series)!;
    expect(plot.ticks, ['200', '150', '100', '50', '0']);
    expect(plot.download, hasLength(2));
    expect(plot.download.first, hasLength(8));
    expect(plot.download.first[6], closeTo(0.2, 1e-9));
    expect(plot.download.first.last, closeTo(0.4, 1e-9));
    expect(plot.upload.first.last, closeTo(0.95, 1e-9));
    expect(plot.download.last, [1.0, 1.0]);
    expect(series.samplePeak, 250000000);
  });

  test('Day axis shows actual endpoint times across router midnight', () {
    final end = DateTime.utc(2026, 12, 26, 8, 30);
    final epoch = end.millisecondsSinceEpoch ~/ 1000;
    final plot = TrafficPlot.fromSeries(
      TrafficSeries.fromJson({
        'interval': 60,
        'points': [
          [epoch - 86340, 0, 0],
          [epoch, 0, 0],
        ],
      }, routerUtcOffset: const Duration(hours: 8)),
    )!;
    expect(plot.timeLabel(0, 4), '16:31');
    expect(plot.timeLabel(2, 4), '04:30');
    expect(plot.timeLabel(4, 4), '16:30');
  });

  test(
    'radio plots share observed span but break missing metrics separately',
    () {
      final end = DateTime.utc(2026, 12, 26, 8, 30);
      final t = end.millisecondsSinceEpoch ~/ 1000;
      final history = WifiHistory.fromJson({
        'interval': 300,
        'points': [
          [t - 90000, 'a', 0, 0, 0, 0],
          [t - 1200, 'b', 0, 0, 0, 0],
          [t, 'a', 0, 0, 2, 4],
          [t - 1200, 'a', 0, 125000, 1, 2], // AP TX is client download.
          [t - 900, 'a', 0, 0, 100, 100],
          [t - 900, 'a', 0, 0, null, 3],
          [t + 1, 'a', 0, 0, 100, 100],
        ],
      }, routerUtcOffset: const Duration(hours: 8));
      final points = history.forRadio('a', end);
      final quality = TrafficPlot.fromWifi(history, points, quality: true)!;
      final activity = TrafficPlot.fromWifi(history, points, quality: false)!;
      expect(quality.timeLabel(0, 4), '16:10');
      expect(quality.timeLabel(4, 4), '16:30');
      expect(quality.ticks.first, '4');
      expect(quality.download.map((run) => run.length), [2, 2]);
      expect(quality.upload.map((run) => run.length), [8, 2]);
      expect(activity.ticks.first, '1');
      expect(activity.download.first[1], 0);
      expect(activity.download.last.first, 1);
      expect(
        TrafficPlot.fromWifi(history, [
          points.first,
        ], quality: false)!.download.single.first,
        0.5,
      );
    },
  );

  test('Short history expands to the available window and uses both rates', () {
    final plot = TrafficPlot.fromSeries(
      TrafficSeries.fromJson({
        'range': '24h',
        'interval': 60,
        'points': [
          [1800000000, 60, 0],
          [1800000060, 0, 60 * 125000 * 1300],
        ],
      }),
    )!;
    expect(plot.ticks.first, '2000');
    expect(plot.upload.single.first, 0.0);
    expect(plot.upload.single[6], 1.0);
    expect(plot.upload.single.last, closeTo(0.35, 1e-9));
    expect(TrafficPlot.fromSeries(null), isNull);
  });

  test('Hour labels can repeat for archived and in-progress increments', () {
    final summary = TrafficSummary.fromHourly({
      'hours': [
        for (final (hour, bytes) in [(13, 300), (13, 45), (14, 5000)])
          {
            'hour': '2026-10-02T$hour',
            'iface': {'down': bytes, 'up': 0},
            'apps': [
              {'name': 'Video', 'down': bytes, 'up': 0},
            ],
          },
      ],
    }, now: now);
    expect(summary.headlineDown, 345);
    expect(summary.apps.single.bytes, 345);
  });

  test('Live rates follow router readiness and preserve measured zeroes', () {
    final json = sample('live');
    final rate = LiveRate.fromJson({...json, 'age_ms': 6000});
    expect(rate.ready, isTrue);
    expect((rate.downBytesPerSecond, rate.upBytesPerSecond), (2048, 512));
    expect(LiveRate.fromJson({...json, 'ready': 0}).ready, isFalse);
    expect(LiveRate.fromJson({...json, 'bps_down': null}).ready, isFalse);
    expect(LiveRate.fromJson({...json, 'bps_up': -1}).ready, isFalse);
    final idle = LiveRate.fromJson({...json, 'bps_down': 0, 'bps_up': 0});
    expect(idle.ready, isTrue);
    expect((idle.downBytesPerSecond, idle.upBytesPerSecond), (0, 0));
  });
}
