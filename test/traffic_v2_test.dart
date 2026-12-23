import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/services/router_api.dart';

// Synthetic counters run through luci-app-traffic 2.0.1 live.sh, get_live,
// get_series, get_hourly_chunk (decoded), and window.publish.
void main() {
  final fixture =
      jsonDecode(File('test/fixtures/traffic-v2.json').readAsStringSync())
          as Map;
  Map<String, dynamic> sample(String key) => Map.from(fixture[key] as Map);
  final now = DateTime(2026, 10, 2, 13, 30);
  final observed = DateTime.fromMillisecondsSinceEpoch(111000);
  const owner = '02:00:00:00:00:01';

  test('Traffic 1.1.7-r2 keeps raw hourly archive and legacy meter', () {
    final old =
        jsonDecode(File('test/fixtures/traffic-1.1.7.json').readAsStringSync())
            as Map;
    final time = DateTime.fromMillisecondsSinceEpoch(1800000001000);
    final wan = LiveRate.fromJson(old['wan'], now: time);
    expect(wan.ready, isTrue);
    expect(wan.packetsUp, isNull);
    expect(wan.downBytesPerSecond, 2048);
    final fallback = LiveRate.fromJson({
      ...old['wan'] as Map,
      'source': 'nft',
    }, now: time);
    expect(fallback.legacySource, 'nft');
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

  test(
    'WAN age includes round trip, repeated samples do not renew the timer',
    () {
      final json = sample('live');
      final first = LiveRate.fromJson(
        json,
        now: now,
        elapsed: const Duration(milliseconds: 200),
      );
      expect(first.ready, isTrue);
      expect((first.downBytesPerSecond, first.upBytesPerSecond), (2048, 512));
      expect((first.packetsDown, first.packetsUp), (10, 2));
      expect(first.expiresAt, now.add(const Duration(milliseconds: 4700)));
      final replay = LiveRate.fromJson(
        json,
        now: now.add(const Duration(seconds: 5)),
        previous: first,
      );
      expect(replay.ready, isFalse);
      expect(
        LiveRate.fromJson(
          json,
          now: now,
          elapsed: const Duration(milliseconds: 4900),
        ).ready,
        isFalse,
      );
      for (final changes in [
        {'ready': 0},
        {'age_ms': 5000},
        {'age_ms': -1},
        {'dt': 2.6},
        {'bps_up': -1},
        {'source': 'conntrack'},
      ]) {
        expect(
          LiveRate.fromJson({...json, ...changes}, now: now).ready,
          isFalse,
        );
      }
    },
  );

  test('legacy samples expire by timestamp and preserve measured zeroes', () {
    final legacy = {
      'at': now.millisecondsSinceEpoch ~/ 1000,
      'ready': 1,
      'bps_down': 0,
      'bps_up': 0,
    };
    final rate = LiveRate.fromJson(legacy, now: now);
    expect(rate.ready, isTrue);
    expect(rate.packetsDown, isNull);
    expect(
      LiveRate.fromJson(legacy, now: now.add(const Duration(seconds: 5))).ready,
      isFalse,
    );
  });

  test(
    'only a confirmed unique MAC sees its rows, anonymous traffic is not reassigned',
    () {
      final scan = TrafficInterval.tryParse(sample('interval'), now: observed)!;
      expect(scan.duration, const Duration(seconds: 10));
      expect(scan.forDevice([]), isEmpty);
      expect(scan.forDevice([owner, '02:00:00:00:00:02']), isEmpty);
      expect(scan.forDevice(['02:00:00:00:00:02']), isEmpty);
      final item = scan.forDevice([owner]).single;
      expect(
        (item.application, item.site, item.protocol),
        ('GitHub', 'github.com', 'TCP'),
      );
      expect((item.down, item.up), (300, 100));
    },
  );

  test(
    'reject stale, inconsistent or missing windows, retain limited coverage',
    () {
      final raw = sample('interval');
      for (final changes in [
        {'schema': 2},
        {'coverage': 'unavailable'},
        {'down': 300},
        {'start': 111},
        {'interval_ms': 1},
        {'expires': 111},
        {'source': 'ppe'},
        {'rows': []},
      ]) {
        expect(
          TrafficInterval.tryParse({...raw, ...changes}, now: observed),
          isNull,
        );
      }
      expect(
        TrafficInterval.tryParse({
          ...raw,
          'coverage': 'limited',
        }, now: observed)?.limited,
        isTrue,
      );
    },
  );

  test(
    'getWindow is device only, replaces snapshots and fails independently',
    () async {
      final methods = <String>[];
      var code = 0;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        clock: () => observed,
        client: MockClient((request) async {
          final args = jsonDecode(request.body)['params'] as List;
          final method = args[2] as String;
          methods.add(method);
          final result = switch (method) {
            'login' => [
              0,
              {'ubus_rpc_session': 'test'},
            ],
            'getWindow' => [code, sample('interval')],
            'getLive' => [0, sample('live')],
            _ => [0, {}],
          };
          return http.Response(jsonEncode({'result': result}), 200);
        }),
      );
      addTearDown(api.close);
      await api.login('test', 'dummy');
      final original = await api.fetch(section: RouterSection.devices);
      final replay = await api.fetch(
        section: RouterSection.devices,
        previous: original,
      );
      expect(replay.trafficInterval!.forDevice([owner]).single.down, 300);
      for (final denied in [4, 6]) {
        code = denied;
        final unavailable = await api.fetch(
          section: RouterSection.devices,
          previous: replay,
        );
        expect(unavailable.trafficInterval, isNull);
        expect(unavailable.summary, isNotNull);
        expect(unavailable.devicesError, isNull);
      }
      methods.clear();
      final live = await api.fetch(
        section: RouterSection.live,
        previous: original,
      );
      expect(live.live!.ready, isTrue);
      expect(methods, ['getLive']);
    },
  );
}
