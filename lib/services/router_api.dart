import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models/router_models.dart';

class RouterApiException implements Exception {
  const RouterApiException(this.message);
  final String message;
  @override
  String toString() => message;
}

class RouterNetworkException extends RouterApiException {
  const RouterNetworkException(super.message);
}

class RouterLoginException extends RouterApiException {
  const RouterLoginException() : super('登录失败，请检查用户名和密码');
  RouterLoginException.http(int status) : super('路由器返回 HTTP $status');
}

class RouterPermissionException extends RouterApiException {
  const RouterPermissionException(String method)
    : super('没有读取 $method 的权限（ubus 代码 6）');
}

class RouterMethodUnavailableException extends RouterApiException {
  const RouterMethodUnavailableException(String object, String method)
    : super(
        object == 'router.status'
            ? '请安装或更新路由器独立状态组件 rpcd-mod-router-status'
            : '$object.$method 不可用',
      );
}

class RouterSessionExpiredException extends RouterApiException {
  const RouterSessionExpiredException() : super('登录会话已失效');
}

class RouterAccessDeniedException extends RouterApiException {
  const RouterAccessDeniedException() : super('账号无此页面的读取权限，请检查 ubus ACL');
}

enum RouterSection {
  all,
  overview,
  devices,
  wifi,
  wifiRefresh,
  traffic,
  live,
  background,
}

class _ReadSpec {
  const _ReadSpec(this.key, this.object, this.method, [this.args = const {}]);
  final String key;
  final String object;
  final String method;
  final Map<String, dynamic> args;
}

class _ReadResult {
  const _ReadResult(this.key, this.data, this.error);
  final String key;
  final Map<String, dynamic>? data;
  final RouterApiException? error;
}

class RouterApi {
  RouterApi(this.baseUrl, {http.Client? client, DateTime Function()? clock})
    : _client = client,
      _ownsClient = client == null,
      _clock = clock ?? DateTime.now {
    validateUrl(baseUrl.toString());
  }

  final Uri baseUrl;
  http.Client? _client;
  final bool _ownsClient;
  final _pending = <Completer<void>>{};
  bool _closed = false;
  int _generation = 0;
  int get generation => _generation;

  void _guard(int generation) {
    if (_closed || generation != _generation) {
      throw const RouterApiException('请求已取消');
    }
  }

  // Drop stale routes and sockets without throwing away a valid ubus session.
  void cancelPending({bool resetNetwork = false}) {
    _generation++;
    for (final request in _pending) {
      if (!request.isCompleted) request.complete();
    }
    _pending.clear();
    if (_ownsClient && resetNetwork) {
      _client?.close();
      _client = null;
    }
  }

  final DateTime Function() _clock;
  String? _session;
  DateTime? _lastSessionActivity;
  Duration? _sessionIdleTimeout;
  Duration? _routerUtcOffset;
  int _nextId = 1;

  static Uri validateUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        (uri.scheme != 'https' && uri.scheme != 'http')) {
      throw const FormatException('请输入路由器根地址，例如 http://192.168.2.1');
    }
    if (uri.scheme == 'http' && uri.host != '192.168.2.1') {
      throw const FormatException('HTTP 首版仅支持 192.168.2.1；其他地址请使用 HTTPS');
    }
    return uri;
  }

  Uri get _endpoint => baseUrl.replace(path: '/ubus');

  Future<Map<String, dynamic>> _call(
    String object,
    String method,
    Map<String, dynamic> args, {
    bool login = false,
  }) async {
    final token = login ? '00000000000000000000000000000000' : _session;
    if (token == null) throw const RouterApiException('尚未登录路由器');
    final generation = _generation;
    _guard(generation);
    final abort = Completer<void>();
    _pending.add(abort);
    Object? payload;
    try {
      final request =
          http.AbortableRequest('POST', _endpoint, abortTrigger: abort.future)
            ..followRedirects = false
            ..headers['Content-Type'] = 'application/json'
            ..body = jsonEncode({
              'jsonrpc': '2.0',
              'id': _nextId++,
              'method': 'call',
              'params': [token, object, method, args],
            });
      payload = await (_client ??= http.Client())
          .send(request)
          .then<Object?>((response) async {
            final status = response.statusCode;
            if (status != 200) {
              // The status already determines the error. Slow or failed body
              // cleanup must not delay retries or mask authentication errors.
              response.stream.listen(null).cancel().ignore();
              if (status == 401 || status == 403) {
                throw login
                    ? RouterLoginException.http(status)
                    : RouterPermissionException('$object.$method');
              }
              if (status >= 500 || status == 408) {
                throw RouterNetworkException('路由器返回 HTTP $status');
              }
              throw RouterApiException('路由器返回 HTTP $status');
            }
            // Also stream the legacy unchunked archive and large client tables.
            // Bound actual bytes, even when Content-Length is absent.
            var received = 0;
            return response.stream
                .map((chunk) {
                  _guard(generation);
                  received += chunk.length;
                  if (received > 64 * 1024 * 1024) {
                    throw const RouterApiException('路由器响应超过读取上限');
                  }
                  return chunk;
                })
                .transform(utf8.decoder.fuse(json.decoder))
                .single;
          })
          .timeout(const Duration(seconds: 8));
    } on FormatException {
      throw const RouterApiException('路由器返回了无效 JSON');
    } on TimeoutException {
      if (!abort.isCompleted) abort.complete();
      throw const RouterNetworkException('连接超时，请检查路由器或远程入口');
    } on HandshakeException {
      throw const RouterApiException('TLS 证书验证失败，请检查远程地址和证书');
    } on SocketException catch (error) {
      final dns =
          error.message.contains('host lookup') ||
          error.message.toLowerCase().contains('dns');
      throw RouterNetworkException(
        dns ? 'DNS 解析失败，请检查域名和网络' : '无法连接路由器，请检查地址和网络',
      );
    } on http.ClientException {
      throw const RouterNetworkException('网络请求失败，请检查远程入口');
    } on IOException {
      throw const RouterNetworkException('网络传输中断，请检查路由器或远程入口');
    } finally {
      _pending.remove(abort);
    }
    _guard(generation);
    if (payload is! Map || payload['result'] is! List) {
      final detail = payload is Map && payload['error'] is Map
          ? '${(payload['error'] as Map)['message'] ?? ''}'
          : '';
      if (detail.toLowerCase() == 'access denied') {
        if (login) throw const RouterLoginException();
        throw RouterPermissionException('$object.$method');
      }
      if (!login &&
          (detail.toLowerCase().contains('not found') ||
              detail.toLowerCase().contains('no such'))) {
        throw RouterMethodUnavailableException(object, method);
      }
      throw RouterApiException(
        detail.isEmpty ? '$object.$method 响应格式不正确' : '$object.$method：$detail',
      );
    }
    final result = payload['result'] as List;
    if (result.isEmpty || result[0] != 0) {
      if (result.isNotEmpty && result[0] == 6) {
        if (login) throw const RouterLoginException();
        throw RouterPermissionException('$object.$method');
      }
      if (!login && result.isNotEmpty && (result[0] == 3 || result[0] == 4)) {
        throw RouterMethodUnavailableException(object, method);
      }
      throw RouterApiException(
        'ubus 拒绝 $object.$method（代码 ${result.isEmpty ? '?' : result[0]}）',
      );
    }
    if (!login) _lastSessionActivity = _clock();
    if (result.length < 2 || result[1] is! Map) return {};
    return result[1] as Map<String, dynamic>;
  }

  Future<void> login(String username, String password) async {
    final generation = _generation;
    final result = await _call('session', 'login', {
      'username': username,
      'password': password,
    }, login: true);
    _guard(generation);
    final session = result['ubus_rpc_session'];
    if (session is! String || session.isEmpty) {
      throw const RouterLoginException();
    }
    _session = session;
    final timeout = result['timeout'];
    final seconds = timeout is int && timeout >= 0 ? timeout : 300;
    _sessionIdleTimeout = seconds == 0 ? null : Duration(seconds: seconds);
    _lastSessionActivity = _clock();
  }

  // procd reports localtime as epoch + UTC offset. Pair it with the concurrent
  // metrics sample, never the phone clock or a cached response.
  void _updateRouterOffset(Object? localTime, int? epoch) {
    if (localTime is! int || localTime <= 0 || epoch == null || epoch <= 0) {
      return;
    }
    final delta = localTime - epoch;
    // Round to the nearest quarter hour, allowing for RPC scheduling skew.
    const step = 15 * Duration.secondsPerMinute;
    final seconds = (delta / step).round() * step;
    if ((seconds - delta).abs() <= 30 &&
        seconds >= -12 * Duration.secondsPerHour &&
        seconds <= 14 * Duration.secondsPerHour) {
      _routerUtcOffset = Duration(seconds: seconds);
    }
  }

  Future<Map<String, dynamic>> _readHistory(int hours) async {
    var cursor = '';
    var offset = 0;
    int? total;
    final generation = _generation;
    // Let the fused UTF-8/JSON decoder carry partial characters across RPCs.
    // Never keep the entire encoded history alongside a second UTF-16 copy.
    Object? decoded;
    final decoder = utf8.decoder
        .fuse(json.decoder)
        .startChunkedConversion(
          ChunkedConversionSink<Object?>.withCallback((items) {
            if (items.length == 1) decoded = items.single;
          }),
        );
    while (true) {
      _guard(generation);
      Map<String, dynamic> part;
      try {
        part = await _call('luci.traffic', 'getHourlyChunk', {
          'hours': hours,
          'cursor': cursor,
          'offset': offset,
        });
      } on RouterApiException catch (error) {
        _guard(generation);
        if (offset == 0 &&
            (error is RouterMethodUnavailableException ||
                error is RouterPermissionException)) {
          final legacy = await _call('luci.traffic', 'getHourly', {
            'hours': hours,
          });
          if (legacy['error'] is String) {
            throw RouterApiException('历史读取失败：${legacy['error']}');
          }
          return legacy;
        }
        rethrow;
      }
      _guard(generation);
      if (part['error'] is String) {
        throw RouterApiException('历史分块读取失败：${part['error']}');
      }
      final nextCursor = part['cursor'];
      final length = part['total'];
      final encoded = part['data'];
      if (nextCursor is! String ||
          nextCursor.isEmpty ||
          (cursor.isNotEmpty && nextCursor != cursor) ||
          part['offset'] != offset ||
          length is! int ||
          length < 1 ||
          length > 67108864 ||
          (total != null && length != total) ||
          encoded is! String ||
          encoded.length > 43692 ||
          part['done'] is! bool) {
        throw const RouterApiException('历史分块响应无效');
      }
      try {
        final chunk = base64Decode(encoded);
        final end = offset + chunk.length;
        if (chunk.isEmpty ||
            chunk.length > 32768 ||
            part['next'] != end ||
            end > length ||
            part['done'] != (end == length) ||
            (part['done'] == false && chunk.length != 32768)) {
          throw const RouterApiException('历史分块数据不完整');
        }
        decoder.add(chunk);
        cursor = nextCursor;
        total = length;
        offset = end;
        if (part['done'] == true) {
          decoder.close();
          final result = decoded;
          if (result is! Map<String, dynamic> || result['hours'] is! List) {
            throw const RouterApiException('历史分块快照无效');
          }
          return result;
        }
      } on FormatException {
        throw const RouterApiException('历史分块编码无效');
      }
    }
  }

  bool _wifiHistoryDue(RouterSnapshot? previous) {
    if (previous == null) return true;
    final fetched = previous.wifiHistoryFetchedAt;
    if (fetched == null) return true;
    final now = _clock();
    final elapsed = now.difference(fetched);
    if (elapsed.isNegative || elapsed >= const Duration(minutes: 1)) {
      return true;
    }
    if (elapsed < const Duration(seconds: 15)) return false;
    if (previous.wifiHistoryError != null) return true;
    // The collector replaces the tail of the five-minute bucket every
    // minute. Schedule against the sample, not the time the tab was opened.
    DateTime? newest;
    for (final point in previous.wifiHistory?.points ?? const <WifiPoint>[]) {
      if (!point.at.isAfter(now) &&
          (newest == null || point.at.isAfter(newest))) {
        newest = point.at;
      }
    }
    if (newest == null) return true;
    final age = now.difference(newest);
    return age >= const Duration(seconds: 62) &&
        age <= const Duration(minutes: 3);
  }

  Future<RouterSnapshot> fetch({
    RouterSection section = RouterSection.all,
    RouterSnapshot? previous,
  }) async {
    final generation = _generation;
    _guard(generation);
    final lastActivity = _lastSessionActivity;
    final idleTimeout = _sessionIdleTimeout;
    if (lastActivity != null &&
        idleTimeout != null &&
        _clock().difference(lastActivity) >= idleTimeout) {
      throw const RouterSessionExpiredException();
    }
    const summary = _ReadSpec('summary', 'luci.traffic', 'getSummary');
    const live = _ReadSpec('live', 'luci.traffic', 'getLive');
    const series = _ReadSpec('series', 'luci.traffic', 'getSeries', {
      'range': '24h',
    });
    const window = _ReadSpec('window', 'luci.traffic', 'getHourly', {
      'hours': 24,
    });
    const wifi = _ReadSpec('wifi', 'router.status', 'getWirelessStatus');
    const wifiHistory = _ReadSpec(
      'wifiHistory',
      'router.status',
      'getWirelessHistory',
    );
    const system = _ReadSpec('system', 'system', 'info');
    const metrics = _ReadSpec('metrics', 'router.status', 'getSystemMetrics');
    const sfp = _ReadSpec('sfp', 'luci.sfp-status', 'getStatuses');
    const ppe = _ReadSpec('ppe', 'luci.turboacc', 'getMTKPPEStat');
    const npu = _ReadSpec('npu', 'router.status', 'getNpuUsage');
    final lastNpuAttempt = previous?.npuAttemptedAt ?? previous?.npuFetchedAt;
    final readNpu =
        lastNpuAttempt == null ||
        _clock().difference(lastNpuAttempt) >= const Duration(seconds: 30);
    const devices = _ReadSpec('devices', 'luci-rpc', 'getDHCPLeases');
    const hints = _ReadSpec('hostHints', 'luci-rpc', 'getHostHints');
    const interfaces = _ReadSpec('interfaces', 'network.interface', 'dump');
    final isWifi =
        section == RouterSection.wifi || section == RouterSection.wifiRefresh;
    final specs = switch (section) {
      RouterSection.overview => [
        summary,
        devices,
        hints,
        interfaces,
        live,
        wifi,
        system,
        metrics,
        sfp,
        ppe,
        if (readNpu) npu,
      ],
      RouterSection.devices => [summary, devices, hints, interfaces],
      RouterSection.wifi || RouterSection.wifiRefresh => [
        wifi,
        if (section == RouterSection.wifiRefresh || _wifiHistoryDue(previous))
          wifiHistory,
      ],
      RouterSection.traffic => [window, series],
      RouterSection.live => [live],
      RouterSection.background => [system, summary, wifi],
      RouterSection.all => [
        summary,
        live,
        series,
        wifi,
        system,
        metrics,
        sfp,
        ppe,
        if (readNpu) npu,
        devices,
        hints,
        interfaces,
      ],
    };
    CpuCounters? secondCpu;
    Future<_ReadResult> safe(_ReadSpec spec) async {
      try {
        final result =
            spec.object == 'luci.traffic' && spec.method == 'getHourly'
            ? await _readHistory(spec.args['hours'] as int)
            : await _call(spec.object, spec.method, spec.args);
        if (result['error'] is String) {
          throw RouterApiException(
            '${spec.object}.${spec.method}: ${result['error']}',
          );
        }
        if (spec.key == 'npu' &&
            NpuStatus.tryParse(result)?.utilizationPercent == null) {
          throw RouterApiException(
            result['coverage'] == 'provider_missing'
                ? '未安装 NPU 使用率组件 mtk-tops-accounting'
                : 'NPU 使用率暂时不可用',
          );
        }
        // Start the second CPU sample while the other overview RPCs are
        // still running instead of adding 350 ms plus an RTT to the slowest.
        if (spec.key == 'metrics' &&
            previous?.cpuCounters == null &&
            CpuCounters.fromJson(result['cpu']) != null) {
          await Future<void>.delayed(const Duration(milliseconds: 350));
          _guard(generation);
          try {
            final second = await _call(spec.object, spec.method, spec.args);
            secondCpu = CpuCounters.fromJson(second['cpu']);
          } on RouterApiException {
            // The first response still supplies temperatures and a baseline.
          }
        }
        return _ReadResult(spec.key, result, null);
      } on RouterApiException catch (error) {
        return _ReadResult(spec.key, null, error);
      }
    }

    final results = await Future.wait(specs.map(safe));
    _guard(generation);
    final byKey = {for (final item in results) item.key: item};
    final successes = results.where((item) => item.data != null).length;
    if (successes == 0) {
      if (results.every((item) => item.error is RouterPermissionException)) {
        try {
          await _call('system', 'info', const {});
        } on RouterPermissionException {
          throw const RouterSessionExpiredException();
        }
      }
      final failure = results.first.error;
      final methodUnavailable = results.every((item) {
        final error = item.error;
        return error != null &&
            (error is RouterPermissionException ||
                error is RouterMethodUnavailableException ||
                error.message.contains('ubus 拒绝') ||
                error.message.contains('独立状态组件') ||
                (isWifi && error.message.contains('响应格式不正确')));
      });
      if (!methodUnavailable) {
        throw failure ?? const RouterApiException('无法读取路由器状态');
      }
    }
    Map<String, dynamic>? data(String key) => byKey[key]?.data;
    String? error(String key) => byKey.containsKey(key)
        ? byKey[key]?.error?.message
        : switch (key) {
            'summary' => previous?.trafficError,
            'window' => previous?.windowError,
            'live' => previous?.liveError,
            'series' => previous?.seriesError,
            'wifi' => previous?.wifiError,
            'wifiHistory' => previous?.wifiHistoryError,
            'devices' => previous?.devicesError,
            'system' => previous?.systemError,
            'metrics' => previous?.metricsError,
            'sfp' => previous?.sfpError,
            'ppe' => previous?.ppeError,
            'npu' => previous?.npuError,
            _ => null,
          };
    final summaryData = data('summary');
    if (section == RouterSection.background) {
      summaryData?.remove('clients');
      summaryData?.remove('apps');
    }
    final liveData = data('live');
    final seriesData = data('series');
    final windowData = data('window');
    final systemData = data('system');
    final metricsData = data('metrics');
    final serverEpoch = int.tryParse('${metricsData?['sampled_at']}');
    _updateRouterOffset(systemData?['localtime'], serverEpoch);
    final historyTime = _clock();
    // A new traffic visit always reads a fresh window. Release the bulky app
    // list and curves once the next non-traffic page has actually loaded.
    final keepTraffic =
        section == RouterSection.traffic || section == RouterSection.live;
    final history = windowData == null
        ? keepTraffic
              ? previous?.trafficWindow
              : null
        : TrafficSummary.fromHourly(
            windowData,
            now: historyTime,
            routerUtcOffset: _routerUtcOffset,
          );
    final wifiData = data('wifi');
    final wifiHistoryData = data('wifiHistory');
    final sfpData = data('sfp');
    final firstCpu = metricsData == null
        ? null
        : CpuCounters.fromJson(metricsData['cpu']);
    final cpuCounters = secondCpu ?? firstCpu;
    final devicesData = data('devices');
    return RouterSnapshot(
      fetchedAt: DateTime.now(),
      summary: summaryData == null
          ? previous?.summary
          : TrafficSummary.tryFromSnapshot(summaryData),
      trafficWindow: history?.bucketCount == 0 ? null : history,
      windowError: error('window'),
      live: liveData == null ? previous?.live : LiveRate.fromJson(liveData),
      series: seriesData == null
          ? keepTraffic
                ? previous?.series
                : null
          : TrafficSeries.fromJson(
              seriesData,
              now: historyTime,
              routerUtcOffset: _routerUtcOffset,
            ),
      radios: wifiData == null
          ? previous?.radios ?? const []
          : WifiRadio.parseAll(wifiData),
      wifiHistory: wifiHistoryData == null
          ? previous?.wifiHistory
          : WifiHistory.fromJson(
              wifiHistoryData,
              routerUtcOffset: _routerUtcOffset,
            ),
      wifiHistoryFetchedAt: byKey.containsKey('wifiHistory')
          ? historyTime
          : previous?.wifiHistoryFetchedAt,
      wifiHistoryError: error('wifiHistory'),
      hostHints: byKey.containsKey('hostHints')
          ? HostHint.parseAll(data('hostHints'))
          : previous?.hostHints ?? const [],
      hostHintsError: byKey.containsKey('hostHints')
          ? error('hostHints')
          : previous?.hostHintsError,
      localAddresses: byKey.containsKey('interfaces')
          ? RouterAddresses.parseAll(data('interfaces'))
          : previous?.localAddresses ?? const [],
      broadcastAddresses: byKey.containsKey('interfaces')
          ? RouterAddresses.broadcasts(data('interfaces'))
          : previous?.broadcastAddresses ?? const [],
      localAddressesError: byKey.containsKey('interfaces')
          ? error('interfaces')
          : previous?.localAddressesError,
      dhcpDevices: devicesData == null
          ? previous?.dhcpDevices ?? const []
          : DhcpDevice.parseAll(devicesData),
      uptimeSeconds: systemData?['uptime'] is num
          ? (systemData!['uptime'] as num).toInt()
          : previous?.uptimeSeconds,
      memory: systemData == null
          ? previous?.memory
          : RouterMemory.fromSystemInfo(systemData),
      cpuCounters: byKey.containsKey('metrics')
          ? cpuCounters
          : previous?.cpuCounters,
      cpuUsagePercent: byKey.containsKey('metrics')
          ? cpuCounters?.usageSince(previous?.cpuCounters ?? firstCpu)
          : previous?.cpuUsagePercent,
      temperatures: byKey.containsKey('metrics')
          ? RouterTemperature.parseAll(
              metricsData?['temperatures'],
              serverEpoch: serverEpoch,
              receivedAt: DateTime.now(),
            )
          : previous?.temperatures ?? const [],
      sfpPorts: sfpData == null
          ? previous?.sfpPorts ?? const []
          : SfpPort.parseAll(sfpData),
      trafficError: error('summary'),
      liveError: error('live'),
      liveUnavailable: byKey.containsKey('live')
          ? byKey['live']?.error is RouterMethodUnavailableException ||
                byKey['live']?.error is RouterPermissionException
          : previous?.liveUnavailable ?? false,
      seriesError: error('series'),
      devicesError: error('devices'),
      systemError: error('system'),
      wifiError: error('wifi') == null
          ? null
          : byKey['wifi']?.error is RouterPermissionException
          ? '无线读取权限不足，请检查 router-status 只读权限'
          : error('wifi'),
      metricsError: error('metrics'),
      sfpError: error('sfp'),
      hnatEnabled: data('ppe') == null
          ? previous?.hnatEnabled
          : switch (data('ppe')?['HNAT_ENABLED']) {
              true || 1 || '1' => true,
              false || 0 || '0' => false,
              _ => null,
            },
      ppeTables: data('ppe') == null
          ? previous?.ppeTables ?? const []
          : PpeTable.parseAll(data('ppe')),
      ppeError: error('ppe'),
      npu: data('npu') == null
          ? previous?.npu
          : NpuStatus.tryParse(data('npu')),
      npuError: error('npu'),
      npuFetchedAt: data('npu') != null ? _clock() : previous?.npuFetchedAt,
      npuAttemptedAt: byKey.containsKey('npu')
          ? _clock()
          : previous?.npuAttemptedAt,
    );
  }

  void close() {
    if (_closed) return;
    _closed = true;
    cancelPending();
    _client?.close();
    _client = null;
  }
}
