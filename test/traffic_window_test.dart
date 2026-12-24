import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/services/router_api.dart';

void main() {
  for (final minutes in [480, -210, 345, 0]) {
    test(
      'hourly labels use router time (UTC offset $minutes min), rates use epoch',
      () async {
        final now = DateTime.utc(2026, 10, 2, 3, 30);
        final epoch = now.millisecondsSinceEpoch ~/ 1000;
        final wall = now.add(Duration(minutes: minutes));
        final hours = [
          for (final (age, bytes) in [(25, 700), (0, 120), (-1, 300)])
            {
              'hour': wall
                  .subtract(Duration(hours: age))
                  .toIso8601String()
                  .substring(0, 13),
              'iface': {'down': bytes, 'up': 0},
            },
        ];
        var localTime = epoch + minutes * 60 - 2;
        final api = RouterApi(
          Uri.parse('https://router.example.com'),
          clock: () => now,
          client: MockClient((request) async {
            final method = jsonDecode(request.body)['params'][2];
            final data = switch (method) {
              'login' => {'ubus_rpc_session': 's'},
              'info' => {'localtime': localTime},
              'getSystemMetrics' => {'sampled_at': '$epoch'},
              'getHourly' => {'hours': hours},
              'getSeries' => {
                'range': '24h',
                'interval': 60,
                'points': [
                  [epoch - 60, 120, 0],
                  [epoch - 90000, 600, 0],
                ],
              },
              _ => {},
            };
            return http.Response(
              jsonEncode({
                'result': method == 'getHourlyChunk' ? [4] : [0, data],
              }),
              200,
            );
          }),
        );
        addTearDown(api.close);
        await api.login('u', 'p');
        final overview = await api.fetch(section: RouterSection.overview);
        final history = await api.fetch(
          section: RouterSection.traffic,
          previous: overview,
        );
        expect(history.trafficWindow?.headlineDown, 120);
        expect(history.trafficWindow?.collectedAt, now);
        expect(history.series?.points.single.downBytesPerSecond, 2);
        // An implausible pair cannot overwrite a known router offset.
        for (final invalid in [epoch + 3600 + 90, epoch - 15 * 3600]) {
          localTime = invalid;
          await api.fetch(section: RouterSection.overview);
          final retry = await api.fetch(section: RouterSection.traffic);
          expect(retry.trafficWindow?.headlineDown, 120);
        }
      },
    );
  }

  test('24-hour aggregation excludes stale buckets and sorts apps', () {
    final result = TrafficSummary.fromHourly({
      'hours': [
        {
          'hour': '2026-10-01T12',
          'iface': {'down': 900, 'up': 0},
          'apps': [
            {'name': 'Old', 'down': 900},
          ],
        },
        {
          'hour': '2026-10-02T12',
          'iface': {'down': 100, 'up': 20},
          'apps': [
            {'name': 'A', 'down': 40, 'up': 10},
          ],
        },
        {
          'hour': '2026-10-02T13',
          'iface': {'down': 200, 'up': 30},
          'apps': [
            {'name': 'A', 'down': 60},
            {'name': 'B', 'down': 5},
          ],
        },
      ],
    }, now: DateTime(2026, 10, 2, 13, 30));
    expect(result.headlineDown, 300);
    expect(result.headlineUp, 50);
    expect(result.apps.map((a) => a.name), ['A', 'B']);
    expect(result.apps.first.bytes, 110);
  });
  test('partial WAN history is never labelled complete WAN totals', () {
    final result = TrafficSummary.fromHourly({
      'hours': [
        {
          'hour': '2026-10-02T12',
          'iface': {'down': 100, 'up': 20},
          'apps': [
            {'name': 'A', 'down': 40},
          ],
        },
        {
          'hour': '2026-10-02T13',
          'apps': [
            {'name': 'A', 'down': 60},
          ],
        },
      ],
    }, now: DateTime(2026, 10, 2, 13, 30));
    expect(result.hasWanTotals, false);
    expect(result.headlineDown, 100);
  });
  test(
    'Wi-Fi method denial does not imply disconnected valid session',
    () async {
      final calls = <String>[];
      final api = RouterApi(
        Uri.parse('http://192.168.2.1'),
        client: MockClient((request) async {
          final params = (jsonDecode(request.body) as Map)['params'] as List;
          final method = params[2] as String;
          calls.add(method);
          if (method == 'login') {
            return http.Response(
              jsonEncode({
                'result': [
                  0,
                  {'ubus_rpc_session': 'token'},
                ],
              }),
              200,
            );
          }
          if (method == 'info') {
            return http.Response('{"result":[0,{}]}', 200);
          }
          return http.Response(
            '{"error":{"code":-32002,"message":"Access denied"}}',
            200,
          );
        }),
      );
      await api.login('u', 'p');
      final snapshot = await api.fetch(
        section: RouterSection.wifi,
        previous: RouterSnapshot(fetchedAt: DateTime.now()),
      );
      expect(snapshot.wifiError, contains('权限'));
      expect(calls.where((m) => m == 'login').length, 1);
      expect(calls, contains('info'));
      api.close();
    },
  );
  test(
    'traffic uses 24-hour archive and live polling reads only rate',
    () async {
      final calls = <List>[];
      final api = RouterApi(
        Uri.parse('http://192.168.2.1'),
        client: MockClient((request) async {
          final params = (jsonDecode(request.body) as Map)['params'] as List;
          calls.add(params);
          if (params[2] == 'getHourlyChunk') {
            return http.Response(
              jsonEncode({
                'result': [4],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'result': [
                0,
                params[2] == 'login' ? {'ubus_rpc_session': 'token'} : {},
              ],
            }),
            200,
          );
        }),
      );
      await api.login('u', 'p');
      await api.fetch(section: RouterSection.traffic);
      expect(calls.where((p) => p[2] == 'getHourly').single[3], {'hours': 24});
      expect(calls.where((p) => p[2] == 'getSeries').single[3], {
        'range': '24h',
      });
      calls.clear();
      await api.fetch(section: RouterSection.live);
      expect(calls.map((p) => p[2]), ['getLive']);
      api.close();
    },
  );
  test(
    'Empty history clears the previous total, measured zero is valid',
    () async {
      final now = DateTime(2026, 10, 2, 13, 30);
      final end = now.millisecondsSinceEpoch ~/ 1000;
      final hours = [
        {
          'hour': '2026-10-02T13',
          'iface': {'down': 0, 'up': 0},
        },
      ];
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        clock: () => now,
        client: MockClient((request) async {
          final method = jsonDecode(request.body)['params'][2];
          final response = switch (method) {
            'login' => [
              0,
              {'ubus_rpc_session': 'test'},
            ],
            'getHourlyChunk' => [4],
            'getHourly' => [
              0,
              {'hours': hours},
            ],
            'getSeries' => [
              0,
              {
                'range': '24h',
                'interval': 60,
                'points': [
                  [end - 90000, 50000, 1000, 4000, 0, 1],
                  [end - 60, 0, 0, 0, 0, 0],
                ],
              },
            ],
            _ => throw StateError('Unexpected call $method'),
          };
          return http.Response(jsonEncode({'result': response}), 200);
        }),
      );
      addTearDown(api.close);
      await api.login('u', 'p');
      final idle = await api.fetch(section: RouterSection.traffic);
      expect(idle.trafficWindow!.hasWanTotals, isTrue);
      expect(idle.trafficWindow!.headlineDown, 0);
      expect(idle.series!.points, hasLength(1));
      expect(idle.series!.peakBytesPerSecond, 0);
      hours.clear();
      final empty = await api.fetch(
        section: RouterSection.traffic,
        previous: idle,
      );
      expect(empty.trafficWindow, isNull);
      expect(empty.windowError, isNull);
    },
  );
}
