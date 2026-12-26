import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/router_models.dart';
import 'router_api.dart';

/// A scheduled job is a single read, independent of the interactive session.
/// Native schedulers own the deadline. Only an opaque generation and this
/// small, bounded status summary are added to secure storage.
class RouterBackground {
  RouterBackground(this.storage);
  final FlutterSecureStorage storage;
  static const channel = MethodChannel('com.medyma.immortalwrt/router-refresh');
  static const _scopeKey = 'router_refresh_id';
  static const _cacheKey = 'router_refresh_brief';
  RouterApi? _job;
  int _generation = 0;
  int get generation => _generation;
  bool _busy = false;

  void cancel() {
    _generation++;
    _job?.close();
    _job = null;
  }

  Future<void> enable(Uri uri) async {
    if (uri.scheme != 'https') {
      await disable();
      return;
    }
    try {
      if (await storage.read(key: _scopeKey) == null) {
        final random = Random.secure();
        await storage.write(
          key: _scopeKey,
          value: base64Url.encode(
            List.generate(16, (_) => random.nextInt(256)),
          ),
        );
      }
      await channel.invokeMethod<void>('schedule');
    } catch (_) {
      // Background refresh is optional (e.g. disabled in system settings).
    }
  }

  Future<void> disable() async {
    cancel();
    try {
      await channel.invokeMethod<void>('cancel');
    } catch (_) {
      // A missing scheduler must not prevent local revocation.
    }
    await Future.wait([
      storage.delete(key: _scopeKey),
      storage.delete(key: _cacheKey),
    ]);
  }

  Future<String> run() async {
    if (_busy) return 'skip';
    _busy = true;
    final generation = _generation;
    RouterApi? api;
    try {
      final scope = await storage.read(key: _scopeKey);
      if (generation != _generation) return 'skip';
      if (scope == null) return 'stop';
      final saved = await Future.wait([
        storage.read(key: 'router_url'),
        storage.read(key: 'router_username'),
        storage.read(key: 'router_password'),
      ]);
      if (saved.contains(null)) return 'stop';
      final uri = RouterApi.validateUrl(saved[0]!);
      // Never send credentials to an arbitrary Wi-Fi network's HTTP gateway.
      if (uri.scheme != 'https') return 'stop';
      if (scope != await storage.read(key: _scopeKey) ||
          generation != _generation) {
        return 'skip';
      }
      api = RouterApi(uri);
      _job = api;
      await api.login(saved[1]!, saved[2]!);
      final data = await api.fetch(section: RouterSection.background);
      if (scope != await storage.read(key: _scopeKey) ||
          generation != _generation) {
        return 'skip';
      }
      if (data.summary?.hasWanTotals != true &&
          data.uptimeSeconds == null &&
          data.memory == null &&
          data.radios.isEmpty) {
        return 'fail';
      }
      await storage.write(key: _cacheKey, value: encodeBrief(scope, data));
      return 'ok';
    } on RouterLoginException {
      return 'stop';
    } on RouterSessionExpiredException {
      return 'stop';
    } catch (_) {
      return 'fail';
    } finally {
      api?.close();
      _job = null;
      _busy = false;
    }
  }

  static String encodeBrief(String scope, RouterSnapshot data) {
    final summary = data.summary;
    return jsonEncode({
      'scope': scope,
      'at': data.fetchedAt.millisecondsSinceEpoch,
      'uptime': data.uptimeSeconds,
      if (data.memory case final memory?)
        'memory': {
          'total': memory.totalBytes,
          'available': memory.availableBytes,
        },
      if (summary != null && summary.hasWanTotals)
        'iface': {'down': summary.headlineDown, 'up': summary.headlineUp},
      if (data.wifiError == null && data.radios.isNotEmpty)
        'radios': [for (final radio in data.radios.take(8)) radio.up],
    });
  }

  static bool isRecent(DateTime at, DateTime now) =>
      !at.isAfter(now) && now.difference(at) <= const Duration(minutes: 45);

  static RouterSnapshot? decodeBrief(String scope, String raw, DateTime now) {
    if (raw.length > 2048) return null;
    final value = jsonDecode(raw);
    if (value is! Map<String, dynamic> || value['scope'] != scope) return null;
    final at = value['at'];
    if (at is! int || at <= 0 || at > now.millisecondsSinceEpoch) return null;
    final fetchedAt = DateTime.fromMillisecondsSinceEpoch(at);
    if (!isRecent(fetchedAt, now)) return null;
    final radios = value['radios'];
    return RouterSnapshot(
      fetchedAt: fetchedAt,
      memory: RouterMemory.fromSystemInfo(value),
      uptimeSeconds: value['uptime'] as int?,
      summary: TrafficSummary.tryFromSnapshot({'iface': value['iface']}),
      wifiError: radios is List ? null : '无无线摘要',
      radios: radios is List
          ? [
              for (final up in radios.whereType<bool>().take(8))
                WifiRadio(name: '', up: up, ssids: const [], clientCount: null),
            ]
          : const [],
    );
  }

  Future<RouterSnapshot?> read() async {
    try {
      final scope = await storage.read(key: _scopeKey);
      if (scope == null) return null;
      final raw = await storage.read(key: _cacheKey);
      return raw == null ? null : decodeBrief(scope, raw, DateTime.now());
    } catch (_) {
      return null;
    }
  }
}
