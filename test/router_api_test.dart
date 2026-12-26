import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/services/router_api.dart';
import 'package:immortalwrt_app/services/router_background.dart';
import 'package:immortalwrt_app/services/router_session.dart';

void main() {
  test('slow response cleanup does not mask an HTTP login failure', () async {
    final cleanup = Completer<void>();
    final body = StreamController<List<int>>(onCancel: () => cleanup.future);
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient.streaming((request, stream) async {
        await stream.drain<void>();
        return http.StreamedResponse(body.stream, 401);
      }),
    );
    addTearDown(api.close);
    await expectLater(
      api.login('u', 'p'),
      throwsA(isA<RouterLoginException>()),
    );
    expect(body.hasListener, isFalse);
    cleanup.completeError(StateError('late cleanup failure'));
    await body.close();
  });

  test(
    'scheduled reads omit detail, keep only a scoped recent brief',
    () async {
      final methods = <String>[];
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final method =
              (jsonDecode(request.body)['params'] as List)[2] as String;
          methods.add(method);
          final result = switch (method) {
            'login' => {'ubus_rpc_session': 'test-token'},
            'info' => {
              'uptime': 123,
              'memory': {'total': 100, 'available': 20},
            },
            'getSummary' => {
              'iface': {'down': 121, 'up': 32},
              'clients': [
                {'ip': '192.168.2.5', 'bytes': 34},
              ],
              'apps': [
                {'name': 'private-app', 'bytes': 12},
              ],
            },
            'getWirelessStatus' => {
              'radios': [
                {'name': 'r1', 'ssid': 'private-wifi', 'up': true},
              ],
            },
            _ => throw StateError('unexpected method'),
          };
          return http.Response(
            jsonEncode({
              'result': [0, result],
            }),
            200,
          );
        }),
      );
      await api.login('user', 'pw');
      final data = await api.fetch(section: RouterSection.background);
      api.close();
      expect(
        methods,
        unorderedEquals(['login', 'info', 'getSummary', 'getWirelessStatus']),
      );
      expect(data.summary!.clients, isEmpty);
      expect(data.summary!.apps, isEmpty);
      final raw = RouterBackground.encodeBrief('a', data);
      expect(raw, isNot(contains('private-')));
      expect(raw, isNot(contains('192.168.2.5')));
      expect(raw, isNot(contains('test-token')));
      final now = data.fetchedAt;
      final cached = RouterBackground.decodeBrief('a', raw, now)!;
      expect(cached.memory!.usedPercent, 80);
      expect(cached.radios.single.up, isTrue);
      expect(cached.summary!.headlineDown, 121);
      expect(cached.live, isNull);
      expect(RouterBackground.decodeBrief('b', raw, now), isNull);
      expect(
        RouterBackground.decodeBrief(
          'a',
          raw,
          now.add(const Duration(minutes: 46)),
        ),
        isNull,
      );
      expect(
        RouterBackground.decodeBrief(
          'a',
          raw,
          now.subtract(const Duration(minutes: 1)),
        ),
        isNull,
      );
    },
  );

  test(
    'cancelling during credential lookup suppresses the old login',
    () async {
      final credentials = Completer<RouterCredentials>();
      final requested = Completer<void>();
      var calls = 0;
      var now = DateTime.utc(2026);
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        clock: () => now,
        client: MockClient((request) async {
          calls++;
          return http.Response(
            '{"result":[0,{"ubus_rpc_session":"s","timeout":1}]}',
            200,
          );
        }),
      );
      await api.login('user', 'pw');
      now = now.add(const Duration(seconds: 2));
      final session = RouterSession(api, () {
        requested.complete();
        return credentials.future;
      });
      final pending = session.fetch(RouterSection.live);
      await requested.future;
      api.cancelPending(resetNetwork: true);
      credentials.complete(const RouterCredentials('user', 'pw'));
      await expectLater(pending, throwsA(isA<RouterApiException>()));
      expect(calls, 1);
      api.close();
    },
  );
  test(
    'startup snapshots are unavailable until counters are measured',
    () async {
      var summary = <String, dynamic>{
        'collected_at': 0,
        'rounds': 0,
        'interval': 0,
        'totals': {'down': 0, 'up': 0},
      };
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final params = (jsonDecode(request.body) as Map)['params'] as List;
          final data = switch (params[2]) {
            'login' => {'ubus_rpc_session': 's'},
            'getSummary' => summary,
            _ => {},
          };
          return http.Response(
            jsonEncode({
              'result': [0, data],
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await api.login('u', 'p');
      Future<RouterSnapshot> read([RouterSnapshot? previous]) =>
          api.fetch(section: RouterSection.devices, previous: previous);
      expect((await read()).summary, isNull);
      summary = {...summary, 'collected_at': 1800000000, 'interval': 10};
      expect((await read()).summary, isNull);
      summary['rounds'] = 1;
      final idle = await read();
      expect(idle.summary?.headlineDown, 0);
      summary['totals'] = {'down': -1, 'up': 20};
      expect((await read(idle)).summary, isNull);
      summary['iface'] = {'down': 90, 'up': 12};
      final valid = await read();
      expect(valid.summary?.headlineDown, 90);
      summary = {};
      expect((await read(valid)).summary, isNull);
    },
  );

  for (final broken in [false, true]) {
    test(
      'history chunks preserve UTF-8 and reject missing bytes: $broken',
      () async {
        final name = List.filled(10000, '网站').join();
        final at = DateTime.now().toIso8601String().substring(0, 13);
        final bytes = utf8.encode(
          jsonEncode({
            'hours': [
              {
                'hour': at,
                'apps': [
                  {'name': name, 'down': 1024, 'up': 0},
                ],
                'iface': {'down': 2048, 'up': 0},
                'clients': [],
              },
            ],
          }),
        );
        var chunks = 0;
        final api = RouterApi(
          Uri.parse('https://router.example.com'),
          client: MockClient((request) async {
            final p = (jsonDecode(request.body) as Map)['params'] as List;
            Map<String, dynamic> data = {};
            if (p[2] == 'login') data = {'ubus_rpc_session': 's'};
            if (p[2] == 'getHourlyChunk') {
              chunks++;
              final args = p[3] as Map;
              final offset = args['offset'] as int;
              final end = (offset + 32768).clamp(0, bytes.length);
              data = {
                'cursor': 'token',
                'offset': offset,
                'next': broken ? end + 1 : end,
                'total': bytes.length,
                'done': end == bytes.length,
                'data': base64Encode(bytes.sublist(offset, end)),
              };
            }
            return http.Response(
              jsonEncode({
                'result': [0, data],
              }),
              200,
            );
          }),
        );
        await api.login('root', 'p');
        final snapshot = await api.fetch(section: RouterSection.traffic);
        if (broken) {
          expect(snapshot.windowError, contains('分块'));
        } else {
          expect(chunks, greaterThan(1));
          expect(snapshot.windowError, isNull);
          expect(snapshot.trafficWindow!.apps.single.name, name);
          expect(snapshot.trafficWindow!.headlineDown, 2048);
        }
      },
    );
  }
  test(
    'own addresses are device-only and discarded after optional read denial',
    () async {
      var denied = false;
      final methods = <String>[];
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final p = (jsonDecode(request.body) as Map)['params'] as List;
          methods.add('${p[1]}.${p[2]}');
          if (p[2] == 'login') {
            return http.Response(
              '{"result":[0,{"ubus_rpc_session":"s"}]}',
              200,
            );
          }
          if (p[2] == 'getSummary') {
            return http.Response(
              '{"result":[0,{"totals":{"down":8,"up":2}}]}',
              200,
            );
          }
          if (p[1] == 'network.interface') {
            return http.Response(
              jsonEncode({
                'result': denied
                    ? [6]
                    : [
                        0,
                        {
                          'interface': [
                            {
                              'up': true,
                              'ipv6-address': [
                                {'address': 'fdc8:64ed:f962:10::1'},
                              ],
                            },
                          ],
                        },
                      ],
              }),
              200,
            );
          }
          return http.Response('{"result":[0,{}]}', 200);
        }),
      );
      await api.login('u', 'p');
      final devices = await api.fetch(section: RouterSection.devices);
      expect(devices.localAddresses, ['fdc8:64ed:f962:10::1']);
      methods.clear();
      final live = await api.fetch(
        section: RouterSection.live,
        previous: devices,
      );
      expect(methods, ['luci.traffic.getLive']);
      expect(live.localAddresses, devices.localAddresses);
      denied = true;
      final failed = await api.fetch(
        section: RouterSection.devices,
        previous: live,
      );
      expect(failed.localAddresses, isEmpty);
      expect(failed.localAddressesError, isNotNull);
      expect(failed.summary, isNotNull);
    },
  );
  test(
    'device hints parse MAC groups and discard stale mappings on failure',
    () async {
      var denied = false;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final p = (jsonDecode(request.body) as Map)['params'] as List;
          if (p[2] == 'login') {
            return http.Response(
              '{"result":[0,{"ubus_rpc_session":"s"}]}',
              200,
            );
          }
          if (p[2] == 'getSummary') {
            return http.Response(
              '{"result":[0,{"totals":{"down":8,"up":2}}]}',
              200,
            );
          }
          if (p[2] == 'getHostHints') {
            return http.Response(
              jsonEncode({
                'result': denied
                    ? [6]
                    : [
                        0,
                        {
                          '02:11:22:33:44:55': {
                            'name': 'phone',
                            'ipaddrs': ['192.168.2.114'],
                            'ip6addrs': ['fd00::1'],
                          },
                        },
                      ],
              }),
              200,
            );
          }
          return http.Response('{"result":[0,{}]}', 200);
        }),
      );
      await api.login('u', 'p');
      final first = await api.fetch(section: RouterSection.devices);
      expect(first.hostHints.single.addresses, ['192.168.2.114', 'fd00::1']);
      final live = await api.fetch(
        section: RouterSection.live,
        previous: first,
      );
      expect(live.hostHints, first.hostHints);
      denied = true;
      final failed = await api.fetch(
        section: RouterSection.devices,
        previous: live,
      );
      expect(failed.hostHints, isEmpty);
      expect(failed.hostHintsError, isNotNull);
      expect(failed.summary, isNotNull);
    },
  );

  test(
    'metrics temperatures persist through live and clear on fresh missing values',
    () async {
      var withTemperature = true;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final p = (jsonDecode(request.body) as Map)['params'] as List;
          if (p[2] == 'login') {
            return http.Response(
              '{"result":[0,{"ubus_rpc_session":"s"}]}',
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'result': [
                0,
                p[2] == 'getSystemMetrics' && withTemperature
                    ? {
                        'temperatures': [
                          {
                            'kind': 'cpu',
                            'name': 'cpu-thermal',
                            'celsius': '52',
                            'sampled_at':
                                '${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
                          },
                        ],
                      }
                    : {},
              ],
            }),
            200,
          );
        }),
      );
      await api.login('u', 'p');
      final first = await api.fetch(section: RouterSection.overview);
      expect(first.temperatures.single.celsius, 52);
      final live = await api.fetch(
        section: RouterSection.live,
        previous: first,
      );
      expect(live.temperatures.single.celsius, 52);
      withTemperature = false;
      final missing = await api.fetch(
        section: RouterSection.overview,
        previous: live,
      );
      expect(missing.temperatures, isEmpty);
      api.close();
    },
  );
  test(
    'overview reads turboacc PPE only on full refresh and scopes its errors',
    () async {
      final methods = <String>[];
      var deny = false;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final p = (jsonDecode(request.body) as Map)['params'] as List;
          methods.add('${p[1]}.${p[2]}');
          if (p[2] == 'login') {
            return http.Response(
              '{"result":[0,{"ubus_rpc_session":"s"}]}',
              200,
            );
          }
          if (p[1] == 'luci.turboacc') {
            return http.Response(
              deny
                  ? '{"result":[6]}'
                  : '{"result":[0,{"HNAT_ENABLED":"1","PPE_NUM":"2","BIND_PPE0":"1024","ALL_PPE0":"8192","BIND_PPE1":"0","ALL_PPE1":"8192"}]}',
              200,
            );
          }
          return http.Response('{"result":[0,{}]}', 200);
        }),
      );
      await api.login('u', 'p');
      final first = await api.fetch(section: RouterSection.overview);
      expect(methods, contains('luci.turboacc.getMTKPPEStat'));
      expect(first.hnatEnabled, isTrue);
      expect(first.ppeTables.first.usedPercent, 12.5);
      expect(first.ppeTables.last.usedPercent, 0);
      methods.clear();
      final live = await api.fetch(
        section: RouterSection.live,
        previous: first,
      );
      expect(live.hnatEnabled, isTrue);
      expect(live.ppeTables.first.bound, 1024);
      expect(methods, ['luci.traffic.getLive']);
      deny = true;
      final denied = await api.fetch(
        section: RouterSection.overview,
        previous: first,
      );
      expect(denied.trafficError, isNull);
      expect(denied.ppeError, contains('权限'));
      expect(denied.ppeTables.first.bound, 1024);
      api.close();
    },
  );
  test('ubus login then read-only methods use the returned session', () async {
    final methods = <String>[];
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final params = body['params'] as List<dynamic>;
      methods.add('${params[1]}.${params[2]}');
      if (params[2] == 'login') {
        expect(params[0], '00000000000000000000000000000000');
        return http.Response(
          jsonEncode({
            'result': [
              0,
              {'ubus_rpc_session': 'session-token'},
            ],
          }),
          200,
        );
      }
      expect(params[0], 'session-token');
      if (params[2] == 'getSummary') {
        return http.Response(
          jsonEncode({
            'result': [
              0,
              {
                'totals': {'down': 42, 'up': 8},
              },
            ],
          }),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'result': [0, {}],
        }),
        200,
      );
    });
    final api = RouterApi(Uri.parse('http://192.168.2.1'), client: client);
    await api.login('mobile', 'secret');
    final snapshot = await api.fetch();
    expect(snapshot.summary?.headlineDown, 42);
    expect(
      methods,
      containsAll([
        'session.login',
        'luci.traffic.getSummary',
        'luci.traffic.getLive',
        'luci.traffic.getSeries',
        'router.status.getWirelessStatus',
        'system.info',
      ]),
    );
    expect(methods, isNot(contains('luci.traffic.resetStats')));
  });

  test('missing Wi-Fi ubus method does not discard traffic data', () async {
    final api = RouterApi(
      Uri.parse('http://192.168.2.1'),
      client: MockClient((request) async {
        final params = (jsonDecode(request.body) as Map)['params'] as List;
        if (params[2] == 'login') {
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
        if (params[2] == 'getWirelessStatus') {
          return http.Response(
            jsonEncode({
              'result': [4],
            }),
            200,
          );
        }
        if (params[2] == 'getSummary') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {
                  'totals': {'down': 8, 'up': 1},
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [0, {}],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final snapshot = await api.fetch();
    expect(snapshot.summary?.headlineDown, 8);
    expect(snapshot.wifiError, isNotNull);
  });

  test('HTTP is limited to private local endpoints', () {
    expect(
      () => RouterApi.validateUrl('http://example.com'),
      throwsFormatException,
    );
    expect(
      () => RouterApi.validateUrl('http://192.168.2.2'),
      throwsFormatException,
    );
    expect(() => RouterApi.validateUrl('http://192.168.2.1'), returnsNormally);
    expect(
      () => RouterApi.validateUrl('https://router.example.com'),
      returnsNormally,
    );
  });

  test('section fetch requests only data needed by visible page', () async {
    final methods = <String>[];
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final params = (jsonDecode(request.body) as Map)['params'] as List;
        methods.add('${params[1]}.${params[2]}');
        if (params[2] == 'login') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {'ubus_rpc_session': 's'},
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [0, {}],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    await api.fetch(section: RouterSection.wifi);
    expect(methods, [
      'session.login',
      'router.status.getWirelessStatus',
      'router.status.getWirelessHistory',
    ]);
    methods.clear();
    await api.fetch(section: RouterSection.devices);
    expect(
      methods,
      containsAll([
        'luci.traffic.getSummary',
        'luci-rpc.getDHCPLeases',
        'luci-rpc.getHostHints',
        'network.interface.dump',
      ]),
    );
    expect(methods, hasLength(4));
  });

  test('expired session is distinguishable from missing method', () async {
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final params = (jsonDecode(request.body) as Map)['params'] as List;
        if (params[2] == 'login') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {'ubus_rpc_session': 's'},
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [6],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    expect(
      () => api.fetch(section: RouterSection.wifi),
      throwsA(isA<RouterSessionExpiredException>()),
    );
  });

  test('series failure is shown independently of summary', () async {
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final params = (jsonDecode(request.body) as Map)['params'] as List;
        if (params[2] == 'login') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {'ubus_rpc_session': 's'},
              ],
            }),
            200,
          );
        }
        if (params[2] == 'getHourlyChunk') {
          return http.Response(
            jsonEncode({
              'result': [4],
            }),
            200,
          );
        }
        if (params[2] == 'getSeries') {
          return http.Response(
            jsonEncode({
              'result': [4],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [0, {}],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final snapshot = await api.fetch(section: RouterSection.traffic);
    expect(snapshot.seriesError, contains('getSeries'));
    expect(snapshot.trafficError, isNull);
  });

  test('DNS failure has its own message', () async {
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient(
        (request) async => throw const SocketException('DNS failed'),
      ),
    );
    expect(
      () => api.login('u', 'p'),
      throwsA(predicate((error) => '$error'.contains('DNS'))),
    );
  });

  test('TLS handshake and HTTP rejection have distinct messages', () async {
    final tls = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient(
        (request) async => throw const HandshakeException('bad certificate'),
      ),
    );
    await expectLater(
      tls.login('u', 'p'),
      throwsA(predicate((error) => '$error'.contains('TLS 证书'))),
    );

    final rejected = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async => http.Response('Forbidden', 403)),
    );
    await expectLater(
      rejected.login('u', 'p'),
      throwsA(predicate((error) => '$error'.contains('HTTP 403'))),
    );
  });

  test('failed current section keeps previously successful data', () async {
    var deny = false;
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final params = (jsonDecode(request.body) as Map)['params'] as List;
        if (params[2] == 'login') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {'ubus_rpc_session': 's'},
              ],
            }),
            200,
          );
        }
        if (params[2] == 'getHourlyChunk') {
          return http.Response(
            jsonEncode({
              'result': [4],
            }),
            200,
          );
        }
        if (params[2] == 'getSeries' && deny) {
          return http.Response(
            jsonEncode({
              'result': [4],
            }),
            200,
          );
        }
        if (params[2] == 'getSeries') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {
                  'interval': 10,
                  'points': [
                    [1720000000, 1000, 200],
                  ],
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [0, {}],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final first = await api.fetch(section: RouterSection.traffic);
    deny = true;
    final second = await api.fetch(
      section: RouterSection.traffic,
      previous: first,
    );
    expect(second.series?.points.length, 1);
    expect(second.seriesError, isNotNull);
  });

  test(
    'overview reads counters and SFP without fetching traffic series',
    () async {
      final methods = <String>[];
      var metricReads = 0;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final params = (jsonDecode(request.body) as Map)['params'] as List;
          methods.add('${params[1]}.${params[2]}');
          final method = params[2];
          final data = switch (method) {
            'login' => {'ubus_rpc_session': 's'},
            'getSystemMetrics' => {
              'cpu': metricReads++ == 0
                  ? {'total': 100, 'idle': 50}
                  : {'total': 200, 'idle': 80},
            },
            'getStatuses' => {
              'modules': [
                {
                  'interface': 'eth2',
                  'module_slot': 'SFP2',
                  'link_up': true,
                  'speed': '10000Mb/s',
                },
              ],
            },
            'info' => {
              'memory': {'total': 1000, 'available': 300},
            },
            _ => <String, dynamic>{},
          };
          return http.Response(
            jsonEncode({
              'result': [0, data],
            }),
            200,
          );
        }),
      );
      await api.login('u', 'p');
      final first = await api.fetch(section: RouterSection.overview);
      expect(methods, isNot(contains('luci.traffic.getSeries')));
      expect(methods, contains('luci-rpc.getHostHints'));
      expect(methods, contains('luci-rpc.getDHCPLeases'));
      expect(methods, contains('network.interface.dump'));
      expect(first.memory?.usedPercent, 70);
      expect(first.cpuUsagePercent, 70);
      expect(first.sfpPorts.single.speedMbps, 10000);
      final second = await api.fetch(
        section: RouterSection.overview,
        previous: first,
      );
      expect(second.cpuUsagePercent, isNull);
    },
  );

  test(
    'Wi-Fi uses sanitized status and preserves a readable method error',
    () async {
      final methods = <String>[];
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        client: MockClient((request) async {
          final params = (jsonDecode(request.body) as Map)['params'] as List;
          methods.add('${params[1]}.${params[2]}');
          if (params[2] == 'login') {
            return http.Response(
              jsonEncode({
                'result': [
                  0,
                  {'ubus_rpc_session': 's'},
                ],
              }),
              200,
            );
          }
          if (params[2] == 'getWirelessStatus') {
            return http.Response(
              jsonEncode({
                'result': [
                  0,
                  {
                    'radios': [
                      {
                        'name': 'MT7990_2',
                        'up': true,
                        'band': '6g',
                        'channel': 37,
                      },
                    ],
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'error': {'message': 'Unsupported call'},
            }),
            200,
          );
        }),
      );
      await api.login('u', 'p');
      final snapshot = await api.fetch(section: RouterSection.wifi);
      expect(methods, [
        'session.login',
        'router.status.getWirelessStatus',
        'router.status.getWirelessHistory',
      ]);
      expect(snapshot.radios.single.band, '6g');
    },
  );

  test('an interrupted response is a retryable network error', () async {
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient(
        (request) async => throw const HttpException('stream closed'),
      ),
    );
    addTearDown(api.close);
    await expectLater(
      api.login('u', 'p'),
      throwsA(isA<RouterNetworkException>()),
    );
  });

  test(
    'Wi-Fi history follows the next router sample and allows a manual refresh',
    () async {
      var now = DateTime.fromMillisecondsSinceEpoch(1720000050000);
      var reads = 0;
      final api = RouterApi(
        Uri.parse('https://router.example.com'),
        clock: () => now,
        client: MockClient((request) async {
          final method =
              ((jsonDecode(request.body) as Map)['params'] as List)[2];
          if (method == 'getWirelessHistory') reads++;
          final result = switch (method) {
            'login' => {'ubus_rpc_session': 's'},
            'getWirelessHistory' => {
              'interval': 300,
              'points': [
                [1720000000 + (reads - 1) * 60, 'wifi1', 100, 200, 6, 16],
              ],
            },
            _ => <String, dynamic>{},
          };
          return http.Response(
            jsonEncode({
              'result': [0, result],
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await api.login('u', 'p');
      var snapshot = await api.fetch(section: RouterSection.wifi);
      now = now.add(const Duration(seconds: 5));
      snapshot = await api.fetch(
        section: RouterSection.wifi,
        previous: snapshot,
      );
      expect(reads, 1);
      now = now.add(const Duration(seconds: 10));
      snapshot = await api.fetch(
        section: RouterSection.wifi,
        previous: snapshot,
      );
      expect(reads, 2);
      await api.fetch(section: RouterSection.wifiRefresh, previous: snapshot);
      expect(reads, 3);
    },
  );

  test('Wi-Fi history is retained between adjacent status polls', () async {
    final methods = <String>[];
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final method =
            ((jsonDecode(request.body) as Map)['params'] as List)[2] as String;
        methods.add(method);
        final data = switch (method) {
          'login' => {'ubus_rpc_session': 's'},
          'getWirelessHistory' => {
            'interval': 60,
            'points': [
              [1720000000, 'MT7990_1_2', 100, 200, 6, 16],
            ],
          },
          _ => <String, dynamic>{},
        };
        return http.Response(
          jsonEncode({
            'result': [0, data],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final first = await api.fetch(section: RouterSection.wifi);
    final second = await api.fetch(
      section: RouterSection.wifi,
      previous: first,
    );
    expect(
      methods,
      unorderedEquals([
        'login',
        'getWirelessStatus',
        'getWirelessHistory',
        'getWirelessStatus',
      ]),
    );
    expect(second.wifiHistory?.points.single.txFailurePercent, 6);
  });

  test('Wi-Fi method failure keeps the router connected', () async {
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final method = ((jsonDecode(request.body) as Map)['params'] as List)[2];
        if (method == 'login') {
          return http.Response(
            jsonEncode({
              'result': [
                0,
                {'ubus_rpc_session': 's'},
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'result': [4],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final previous = RouterSnapshot(fetchedAt: DateTime.now());
    final snapshot = await api.fetch(
      section: RouterSection.wifi,
      previous: previous,
    );
    expect(snapshot.wifiError, contains('rpcd-mod-router-status'));
  });

  test('CPU sampling survives a visit to another page', () async {
    var metricReads = 0;
    final api = RouterApi(
      Uri.parse('https://router.example.com'),
      client: MockClient((request) async {
        final method = ((jsonDecode(request.body) as Map)['params'] as List)[2];
        final data = switch (method) {
          'login' => {'ubus_rpc_session': 's'},
          'getSystemMetrics' => {
            'cpu': switch (metricReads++) {
              0 => {'total': 100, 'idle': 50},
              1 => {'total': 200, 'idle': 80},
              _ => {'total': 300, 'idle': 110},
            },
          },
          _ => <String, dynamic>{},
        };
        return http.Response(
          jsonEncode({
            'result': [0, data],
          }),
          200,
        );
      }),
    );
    await api.login('u', 'p');
    final first = await api.fetch(section: RouterSection.overview);
    final devices = await api.fetch(
      section: RouterSection.devices,
      previous: first,
    );
    final second = await api.fetch(
      section: RouterSection.overview,
      previous: devices,
    );
    expect(second.cpuUsagePercent, 70);
  });
}
