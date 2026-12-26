import 'dart:io' show InternetAddress, InternetAddressType;
import 'dart:math' as math;

import 'npu_status.dart';

export 'npu_status.dart';

int _number(Object? value) =>
    value is num ? value.toInt() : int.tryParse('$value') ?? 0;

// Parsers only read these maps. JSON already has string keys, so avoid
// duplicating every app, client and hourly record during a refresh.
Map<String, dynamic> _map(Object? value) => value is Map<String, dynamic>
    ? value
    : value is Map
    ? value.map((key, item) => MapEntry('$key', item))
    : const {};

List<dynamic> _list(Object? value) => value is List ? value : const [];

class TrafficClient {
  const TrafficClient({
    required this.ip,
    required this.name,
    required this.bytes,
  });
  final String ip;
  final String name;
  final int bytes;

  static TrafficClient? tryParse(Object? value) {
    final json = _map(value);
    final ip = json['ip'];
    final bytes = _counter(json['bytes']);
    if (ip is! String || ip.isEmpty || bytes == null) return null;
    final name = '${json['name'] ?? ''}';
    return TrafficClient(ip: ip, name: name.isEmpty ? ip : name, bytes: bytes);
  }
}

class DhcpDevice {
  const DhcpDevice({
    required this.ip,
    required this.name,
    required this.mac,
    this.leaseIndex,
  });
  final String ip;
  final String name;
  final String mac;
  // Only meaningful within one getDHCPLeases response. A DHCPv6 lease can
  // list several addresses without exposing a hardware address.
  final int? leaseIndex;

  static List<DhcpDevice> parseAll(Object? value) {
    final json = _map(value);
    final result = <DhcpDevice>[];
    for (final raw in [
      ..._list(json['dhcp_leases']),
      ..._list(json['dhcp6_leases']),
    ]) {
      final item = _map(raw);
      final addresses = <String>{
        if (item['ipaddr'] is String) item['ipaddr'] as String,
        if (item['ip6addr'] is String) item['ip6addr'] as String,
        ..._list(item['ip6addrs']).whereType<String>(),
      }.map((ip) => ip.split('/').first).where((ip) => ip.isNotEmpty).toSet();
      final leaseIndex = result.length;
      for (final ip in addresses) {
        final hostname = '${item['hostname'] ?? ''}';
        result.add(
          DhcpDevice(
            ip: ip,
            name: hostname.isEmpty || hostname == '*' ? ip : hostname,
            mac: '${item['macaddr'] ?? ''}',
            leaseIndex: addresses.length > 1 ? leaseIndex : null,
          ),
        );
      }
    }
    return result;
  }
}

/// Exact, currently assigned router addresses; delegated prefixes are not IPs.
abstract final class RouterAddresses {
  // Derive directed broadcasts from the actual connected subnets. A .255
  // address may be a client on a /23, and /31 and /32 have no broadcast.
  static List<String> broadcasts(Object? value) {
    final result = <String>{};
    for (final raw in _list(_map(value)['interface'])) {
      final item = _map(raw);
      if (item['up'] != true) continue;
      for (final entry in _list(item['ipv4-address'])) {
        final address = _map(entry);
        final parts = '${address['address']}'.split('/');
        final ip = InternetAddress.tryParse(parts.first);
        final prefix = int.tryParse(
          '${address['mask'] ?? (parts.length == 2 ? parts.last : '')}',
        );
        if (ip == null ||
            ip.type != InternetAddressType.IPv4 ||
            prefix == null ||
            prefix < 1 ||
            prefix > 30) {
          continue;
        }
        final hostBits = (1 << (32 - prefix)) - 1;
        final bytes = ip.rawAddress.toList();
        for (var i = 0; i < 4; i++) {
          bytes[3 - i] |= (hostBits >> (8 * i)) & 255;
        }
        result.add(bytes.join('.'));
      }
    }
    return result.toList();
  }

  static List<String> parseAll(Object? value) {
    final addresses = <String>{};
    void add(Object? value) {
      if (value is String && value.isNotEmpty) {
        addresses.add(value.split('/').first);
      }
    }

    for (final raw in _list(_map(value)['interface'])) {
      final item = _map(raw);
      if (item['up'] != true) continue;
      for (final key in ['ipv4-address', 'ipv6-address']) {
        for (final address in _list(item[key])) {
          add(_map(address)['address']);
        }
      }
      for (final prefix in _list(item['ipv6-prefix-assignment'])) {
        add(_map(_map(prefix)['local-address'])['address']);
      }
    }
    return addresses.toList();
  }
}

class HostHint {
  const HostHint({
    required this.mac,
    required this.name,
    required this.addresses,
  });
  final String mac;
  final String name;
  final List<String> addresses;
  static List<HostHint> parseAll(Object? value) =>
      _map(value).entries.map((entry) {
        final item = _map(entry.value);
        return HostHint(
          mac: entry.key,
          name: '${item['name'] ?? ''}',
          addresses: [
            ..._list(item['ipaddrs']),
            ..._list(item['ip6addrs']),
          ].whereType<String>().toList(),
        );
      }).toList();
}

int? _counter(Object? value) =>
    value is int && value >= 0 && value < 1 << 53 ? value : null;

bool _hasTotals(Map<String, dynamic> data) =>
    _counter(data['down']) != null && _counter(data['up']) != null;

class TrafficApp {
  const TrafficApp({
    required this.name,
    required this.down,
    required this.up,
    this.peakClients,
    this.topClient,
    this.topBytes,
  });
  // Hourly archives only retain the busiest client and count per hour.
  final int? peakClients;
  final String? topClient;
  final int? topBytes;
  final String name;
  final int down;
  final int up;
  int get bytes => down + up;

  factory TrafficApp.fromJson(Object? value) {
    final json = _map(value);
    final top = json['top'];
    final topBytes = _counter(json['top_bytes']);
    final validTop = top is String && top.isNotEmpty && topBytes != null;
    return TrafficApp(
      name: json['name'] is String ? json['name'] : '',
      down: _counter(json['down']) ?? 0,
      up: _counter(json['up']) ?? 0,
      peakClients: _counter(json['clients']),
      topClient: validTop ? top : null,
      topBytes: validTop ? topBytes : null,
    );
  }
}

class TrafficSummary {
  factory TrafficSummary.fromHourly(
    Object? value, {
    DateTime? now,
    Duration? routerUtcOffset,
  }) {
    final collected = now ?? DateTime.now();
    // Hour labels are router wall time. Compare wall times on the same scale
    // without applying the phone's time zone or DST rules to a router label.
    final end = collected.toUtc().add(
      routerUtcOffset ?? collected.timeZoneOffset,
    );
    final cutoff = end.subtract(const Duration(hours: 24));
    // A completed hour and the current partial hour may share a label.
    // The router reports separate increments, so keep both.
    final hours = _list(_map(value)['hours']).map(_map).where((hour) {
      final label = hour['hour'];
      if (label is! String || label.length != 13) return false;
      final at = DateTime.tryParse('$label:00:00Z');
      // DateTime.parse normalizes out-of-range components into another hour.
      return at != null &&
          at.toIso8601String().startsWith(label) &&
          !at.isBefore(cutoff) &&
          !at.isAfter(end);
    }).toList();
    final clients = <String, int>{};
    var completeClients = hours.isNotEmpty;
    int? routerBytes = hours.isEmpty ? null : 0;
    final apps = <String, TrafficApp>{};
    var wanDown = 0;
    var wanUp = 0;
    var attributedDown = 0;
    var attributedUp = 0;
    final completeWan =
        hours.isNotEmpty && hours.every((h) => _hasTotals(_map(h['iface'])));
    for (final hour in hours) {
      final iface = _map(hour['iface']);
      wanDown += _counter(iface['down']) ?? 0;
      wanUp += _counter(iface['up']) ?? 0;
      final router = _counter(hour['router']);
      routerBytes = routerBytes == null || router == null
          ? null
          : routerBytes + router;
      if (hour['clients'] is! List) completeClients = false;
      for (final raw in _list(hour['clients'])) {
        final client = _map(raw);
        final ip = client['ip'];
        final bytes = _counter(client['bytes']);
        if (ip is! String || ip.isEmpty || bytes == null) {
          completeClients = false;
          continue;
        }
        clients[ip] = (clients[ip] ?? 0) + bytes;
      }
      for (final raw in _list(hour['apps'])) {
        final app = TrafficApp.fromJson(raw);
        if (app.name.isEmpty || app.bytes == 0) continue;
        final old = apps[app.name];
        final best = old != null && (old.topBytes ?? -1) > (app.topBytes ?? -1)
            ? old
            : app;
        apps[app.name] = TrafficApp(
          peakClients: old?.peakClients == null
              ? app.peakClients
              : math.max(old!.peakClients!, app.peakClients ?? 0),
          topClient: best.topClient,
          topBytes: best.topBytes,
          name: app.name,
          down: app.down + (old?.down ?? 0),
          up: app.up + (old?.up ?? 0),
        );
        attributedDown += app.down;
        attributedUp += app.up;
      }
    }
    final ranked = [
      if (completeClients)
        for (final entry in clients.entries)
          TrafficClient(ip: entry.key, name: entry.key, bytes: entry.value),
    ]..sort((a, b) => b.bytes.compareTo(a.bytes));
    final sorted = apps.values.toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));
    return TrafficSummary(
      collectedAt: collected,
      version: '',
      headlineDown: completeWan ? wanDown : attributedDown,
      headlineUp: completeWan ? wanUp : attributedUp,
      headlineSource: completeWan ? 'WAN' : '已归属流量',
      hasWanTotals: completeWan,
      attributedDown: attributedDown,
      attributedUp: attributedUp,
      bucketCount: hours.length,
      clientCount: ranked.length,
      clients: ranked,
      clientBytes: completeClients
          ? clients.values.fold<int>(0, (a, b) => a + b)
          : null,
      routerBytes: routerBytes,
      apps: sorted,
    );
  }
  const TrafficSummary({
    required this.collectedAt,
    required this.version,
    required this.headlineDown,
    required this.headlineUp,
    required this.headlineSource,
    required this.hasWanTotals,
    required this.attributedDown,
    required this.attributedUp,
    required this.clientCount,
    required this.clients,
    required this.apps,
    this.clientBytes,
    this.routerBytes,
    this.bucketCount,
  });

  final DateTime? collectedAt;
  final String version;
  final int headlineDown;
  final int headlineUp;
  final String headlineSource;
  final bool hasWanTotals;
  final int attributedDown;
  final int attributedUp;
  final int clientCount;
  final List<TrafficClient> clients;
  final List<TrafficApp> apps;
  final int? clientBytes, routerBytes, bucketCount;
  int? get unattributedBytes {
    if (!hasWanTotals ||
        attributedDown > headlineDown ||
        attributedUp > headlineUp) {
      return null;
    }
    return headlineDown + headlineUp - attributedDown - attributedUp;
  }

  static TrafficSummary? tryFromSnapshot(Map<String, dynamic> json) {
    final summary = TrafficSummary.fromJson(json);
    // getSummary publishes a placeholder before the first collection round.
    // Older collectors can omit the timestamp and round count entirely.
    if (json.containsKey('collected_at') && summary.collectedAt == null) {
      return null;
    }
    if (!summary.hasWanTotals) {
      if (!_hasTotals(_map(json['totals']))) return null;
      if (json['rounds'] == 0 &&
          summary.attributedDown == 0 &&
          summary.attributedUp == 0) {
        return null;
      }
    }
    return summary;
  }

  factory TrafficSummary.fromJson(Object? value) {
    final json = _map(value);
    final totals = _map(json['totals']);
    final iface = _map(json['iface']);
    final hasWanTotals = _hasTotals(iface);
    final epoch = _counter(json['collected_at']) ?? 0;
    final down = _counter(totals['down']) ?? 0;
    final up = _counter(totals['up']) ?? 0;
    return TrafficSummary(
      collectedAt: epoch > 0 && epoch <= 8640000000000
          ? DateTime.fromMillisecondsSinceEpoch(epoch * 1000)
          : null,
      version: '${json['version'] ?? ''}',
      headlineDown: hasWanTotals ? iface['down'] as int : down,
      headlineUp: hasWanTotals ? iface['up'] as int : up,
      headlineSource: hasWanTotals ? '${iface['dev'] ?? 'WAN'}' : '已归属流量',
      hasWanTotals: hasWanTotals,
      attributedDown: down,
      attributedUp: up,
      clientCount: _counter(totals['client_count']) ?? 0,
      clientBytes: _counter(totals['client_bytes']),
      routerBytes: _counter(totals['router']),
      clients: _list(
        json['clients'],
      ).map(TrafficClient.tryParse).whereType<TrafficClient>().toList(),
      apps: _list(
        json['apps'],
      ).map(TrafficApp.fromJson).where((a) => a.name.isNotEmpty).toList(),
    );
  }
}

class LiveRate {
  const LiveRate({
    required this.ready,
    required this.downBytesPerSecond,
    required this.upBytesPerSecond,
    required this.at,
  });
  final bool ready;
  final int downBytesPerSecond;
  final int upBytesPerSecond;
  final DateTime? at;

  factory LiveRate.fromJson(Object? value) {
    final json = _map(value);
    final epoch = _counter(json['at']);
    final down = _counter(json['bps_down']);
    final up = _counter(json['bps_up']);
    return LiveRate(
      ready:
          (json['ready'] == true || json['ready'] == 1) &&
          down != null &&
          up != null,
      downBytesPerSecond: down ?? 0,
      upBytesPerSecond: up ?? 0,
      at: epoch != null && epoch > 0 && epoch <= 8640000000000
          ? DateTime.fromMillisecondsSinceEpoch(epoch * 1000)
          : null,
    );
  }
}

class TrafficPoint {
  const TrafficPoint({
    required this.at,
    required this.downBytesPerSecond,
    required this.upBytesPerSecond,
  });
  final DateTime at;
  final double downBytesPerSecond;
  final double upBytesPerSecond;
}

class TrafficSeries {
  const TrafficSeries({
    required this.interval,
    required this.points,
    this.samplePeak,
    this.routerUtcOffset,
  });
  final Duration? routerUtcOffset;
  // One-second bytes/s, unlike the integrated bytes in the first three fields.
  final int? samplePeak;
  final int interval;
  final List<TrafficPoint> points;

  /// Match LuCI when one-second samples cover only part of the chart.
  double get peakBytesPerSecond => points.fold<double>(
    samplePeak?.toDouble() ?? 0,
    (peak, point) => math.max(
      peak,
      math.max(point.downBytesPerSecond, point.upBytesPerSecond),
    ),
  );

  factory TrafficSeries.fromJson(
    Object? value, {
    DateTime? now,
    Duration? routerUtcOffset,
  }) {
    final json = _map(value);
    // getSeries returns the last 1440 minute buckets even across downtime.
    final end = now != null && json['range'] == '24h'
        ? now.millisecondsSinceEpoch ~/ 1000
        : null;
    final interval = _counter(json['interval']) ?? 0;
    final safeInterval = interval > 0 ? interval : 1;
    final points = <TrafficPoint>[];
    int? peak;
    for (final raw in _list(json['points'])) {
      if (raw is! List || raw.length < 3) continue;
      final epoch = _counter(raw[0]);
      final down = _counter(raw[1]);
      final up = _counter(raw[2]);
      if (epoch == null ||
          epoch == 0 ||
          epoch > 8640000000000 ||
          (end != null && (epoch > end || epoch + interval <= end - 86400)) ||
          down == null ||
          up == null ||
          interval <= 0) {
        continue;
      }
      if (raw.length >= 6 && (_counter(raw[5]) ?? 0) > 0) {
        final pk = _counter(raw[3]);
        final pu = _counter(raw[4]);
        if (pk != null && pu != null) {
          peak = math.max(peak ?? 0, math.max(pk, pu));
        }
      }
      points.add(
        TrafficPoint(
          at: DateTime.fromMillisecondsSinceEpoch(epoch * 1000),
          downBytesPerSecond: down / safeInterval,
          upBytesPerSecond: up / safeInterval,
        ),
      );
    }
    return TrafficSeries(
      interval: safeInterval,
      points: points,
      samplePeak: peak,
      routerUtcOffset: routerUtcOffset,
    );
  }
}

class WifiRadio {
  const WifiRadio({
    required this.name,
    required this.up,
    required this.ssids,
    required this.clientCount,
    this.band,
    this.channel,
    this.htmode,
    this.ifname,
    this.bssid,
  });
  final String name;
  final bool up;
  final List<String> ssids;
  final int? clientCount;

  /// Band as reported by the router (for example `5g`); null when the payload
  /// does not carry one, so the UI can say 未提供 instead of guessing.
  final String? band;

  /// Configured channel, or null when absent or set to `auto`.
  final int? channel;
  final String? htmode;
  final String? ifname;
  final String? bssid;
  int? get widthMHz {
    final match = RegExp(r'(20|40|80|160|320)$').firstMatch(htmode ?? '');
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  static List<WifiRadio> parseAll(Object? value) {
    final source = _map(value);
    if (source['radios'] is List) {
      return _list(source['radios'])
          .map((raw) {
            final radio = _map(raw);
            final channel = _number(radio['channel']);
            final ssid = '${radio['ssid'] ?? ''}';
            final band = '${radio['band'] ?? ''}';
            return WifiRadio(
              name: '${radio['name'] ?? ''}',
              up: radio['up'] == true,
              ssids: ssid.isEmpty ? const [] : [ssid],
              clientCount: null,
              band: band.isEmpty ? null : band,
              channel: channel > 0 ? channel : null,
              htmode: '${radio['htmode'] ?? ''}',
              ifname: '${radio['ifname'] ?? ''}',
              bssid: '${radio['bssid'] ?? ''}',
            );
          })
          .where((radio) => radio.name.isNotEmpty)
          .toList();
    }
    return source.entries.where((entry) => entry.value is Map).map((entry) {
      final radio = _map(entry.value);
      final settings = _map(radio['config']);
      final ssids = <String>[];
      for (final raw in _list(radio['interfaces'])) {
        final ifaceConfig = _map(_map(raw)['config']);
        final ssid = '${ifaceConfig['ssid'] ?? ''}';
        if (ssid.isNotEmpty) ssids.add(ssid);
      }
      final band = '${settings['band'] ?? radio['band'] ?? ''}';
      final channel = _number(settings['channel'] ?? radio['channel']);
      return WifiRadio(
        name: entry.key,
        up: radio['up'] == true,
        ssids: ssids,
        clientCount: null,
        band: band.isEmpty ? null : band,
        channel: channel > 0 ? channel : null,
        htmode: '${settings['htmode'] ?? ''}',
      );
    }).toList();
  }
}

class WifiPoint {
  const WifiPoint({
    required this.at,
    required this.radio,
    required this.downBytesPerSecond,
    required this.upBytesPerSecond,
    this.txFailurePercent,
    this.rxCrcPercent,
  });
  final DateTime at;
  final String radio;
  final double downBytesPerSecond;
  final double upBytesPerSecond;
  final double? txFailurePercent;
  final double? rxCrcPercent;

  bool isRecent(DateTime now) {
    final age = now.difference(at);
    return !age.isNegative && age < const Duration(minutes: 3);
  }
}

class WifiHistory {
  const WifiHistory({
    required this.interval,
    required this.points,
    this.routerUtcOffset,
  });
  final int interval;
  final List<WifiPoint> points;
  final Duration? routerUtcOffset;

  // Keep both charts on the same timeline. A repeated timestamp is one
  // observation for this radio, even if the router clock moved backwards.
  List<WifiPoint> forRadio(String radio, DateTime asOf) {
    final cutoff = asOf.subtract(const Duration(hours: 24));
    final samples = <int, WifiPoint>{};
    for (final p in points) {
      if (p.radio != radio || p.at.isBefore(cutoff) || p.at.isAfter(asOf)) {
        continue;
      }
      samples[p.at.microsecondsSinceEpoch] = p;
    }
    return samples.values.toList()..sort((a, b) => a.at.compareTo(b.at));
  }

  static double? _percent(Object? raw) {
    if (raw is! num || !raw.isFinite || raw < 0 || raw > 100) return null;
    return raw.toDouble();
  }

  factory WifiHistory.fromJson(Object? value, {Duration? routerUtcOffset}) {
    final json = _map(value);
    final interval = _number(json['interval']);
    final points = <WifiPoint>[];
    for (final raw in _list(json['points'])) {
      if (raw is! List || raw.length != 6) continue;
      final epoch = raw[0] is String
          ? int.tryParse(raw[0] as String) ?? 0
          : _counter(raw[0]) ?? 0;
      final radio = raw[1];
      // wifi-delta.awk emits AP RX (client upload), then TX (download).
      final up = raw[2];
      final down = raw[3];
      if (epoch <= 0 ||
          epoch > 8640000000000 ||
          radio is! String ||
          radio.isEmpty ||
          down is! num ||
          up is! num ||
          !down.isFinite ||
          !up.isFinite ||
          down < 0 ||
          up < 0) {
        continue;
      }
      points.add(
        WifiPoint(
          at: DateTime.fromMillisecondsSinceEpoch(epoch * 1000),
          radio: radio,
          downBytesPerSecond: down.toDouble(),
          upBytesPerSecond: up.toDouble(),
          txFailurePercent: _percent(raw[4]),
          rxCrcPercent: _percent(raw[5]),
        ),
      );
    }
    return WifiHistory(
      interval: interval > 0 ? interval : 60,
      points: points,
      routerUtcOffset: routerUtcOffset,
    );
  }
}

class RouterMemory {
  const RouterMemory({required this.totalBytes, required this.availableBytes});
  final int totalBytes;
  final int availableBytes;

  double get usedPercent =>
      (totalBytes - availableBytes).clamp(0, totalBytes) * 100 / totalBytes;

  static RouterMemory? fromSystemInfo(Object? value) {
    final memory = _map(_map(value)['memory']);
    if (!memory.containsKey('total') || !memory.containsKey('available')) {
      return null;
    }
    final total = _number(memory['total']);
    final available = _number(memory['available']);
    if (total <= 0 || available < 0 || available > total) return null;
    return RouterMemory(totalBytes: total, availableBytes: available);
  }
}

class CpuCounters {
  const CpuCounters({required this.total, required this.idle});
  final int total;
  final int idle;

  static CpuCounters? fromJson(Object? value) {
    final json = _map(value);
    final total = _number(json['total']);
    final idle = _number(json['idle']);
    if (total <= 0 || idle < 0 || idle > total) return null;
    return CpuCounters(total: total, idle: idle);
  }

  double? usageSince(CpuCounters? previous) {
    if (previous == null) return null;
    final elapsed = total - previous.total;
    final idleElapsed = idle - previous.idle;
    if (elapsed <= 0 || idleElapsed < 0 || idleElapsed > elapsed) return null;
    return (elapsed - idleElapsed) * 100 / elapsed;
  }
}

class SfpPort {
  const SfpPort({
    required this.interface,
    required this.slot,
    required this.linkUp,
    required this.speedMbps,
    this.temperatureCelsius,
  });
  final String interface;
  final String slot;
  final bool? linkUp;
  final int? speedMbps;
  final double? temperatureCelsius;

  static List<SfpPort> parseAll(Object? value) => _list(_map(value)['modules'])
      .map((raw) {
        final json = _map(raw);
        final speed = RegExp(
          r'^(\d+)\s*Mb/s$',
          caseSensitive: false,
        ).firstMatch('${json['speed'] ?? ''}');
        final temperature = RegExp(
          r'^(-?\d+(?:\.\d+)?)\s*(?:degrees\s*C|°C)\b',
          caseSensitive: false,
        ).firstMatch('${json['temperature'] ?? ''}');
        final celsius = double.tryParse(temperature?.group(1) ?? '');
        return SfpPort(
          interface: '${json['interface'] ?? ''}',
          slot: '${json['module_slot'] ?? ''}',
          linkUp: json['link_up'] is bool ? json['link_up'] as bool : null,
          speedMbps: speed == null ? null : int.tryParse(speed.group(1)!),
          temperatureCelsius:
              celsius != null && celsius >= -40 && celsius <= 150
              ? celsius
              : null,
        );
      })
      .where((port) => port.interface.isNotEmpty)
      .toList();
}

class PpeTable {
  const PpeTable({required this.index, this.bound, this.capacity});
  final int index;
  final int? bound;
  final int? capacity;

  double? get usedPercent =>
      bound == null || capacity == null || capacity! <= 0 || bound! > capacity!
      ? null
      : bound! * 100 / capacity!;

  static List<PpeTable> parseAll(Object? value) {
    final json = _map(value);
    final count = int.tryParse('${json['PPE_NUM']}');
    if (count == null || count <= 0 || count > 16) return const [];
    int? counter(Object? raw) {
      final n = int.tryParse('$raw');
      return n != null && n >= 0 ? n : null;
    }

    final versioned = (counter(json['STATS_VERSION']) ?? 0) >= 2;
    return List.generate(count, (i) {
      final flag = json['AVAILABLE_PPE$i'];
      if ((versioned || flag != null) && flag != true && counter(flag) != 1) {
        return PpeTable(index: i);
      }
      return PpeTable(
        index: i,
        bound: counter(json['BIND_PPE$i']),
        capacity: counter(json['ALL_PPE$i']),
      );
    });
  }
}

class RouterTemperature {
  const RouterTemperature({
    required this.kind,
    required this.name,
    required this.celsius,
    required this.sampledAt,
  });
  final String kind;
  final String name;
  final double celsius;
  final DateTime sampledAt;

  bool isFresh(DateTime now) {
    final age = now.difference(sampledAt);
    return age >= Duration.zero && age <= const Duration(seconds: 180);
  }

  static List<RouterTemperature> parseAll(
    Object? value, {
    int? serverEpoch,
    DateTime? receivedAt,
  }) {
    final readings = <RouterTemperature>[];
    for (final raw in _list(value)) {
      final json = _map(raw);
      final kind = '${json['kind'] ?? ''}';
      final celsius = double.tryParse('${json['celsius']}');
      final at = int.tryParse('${json['sampled_at']}');
      if (!const ['cpu', 'wifi', 'disk'].contains(kind) ||
          celsius == null ||
          !celsius.isFinite ||
          celsius < -20 ||
          celsius > 150 ||
          at == null ||
          at <= 0 ||
          at > 253402300799) {
        continue;
      }
      final sampled = DateTime.fromMillisecondsSinceEpoch(at * 1000);
      DateTime localSampled = sampled;
      if (serverEpoch != null) {
        final age = serverEpoch - at;
        if (age < 0 || age > 180) continue;
        localSampled = (receivedAt ?? DateTime.now()).subtract(
          Duration(seconds: age),
        );
      }
      readings.add(
        RouterTemperature(
          kind: kind,
          name: '${json['name'] ?? ''}',
          celsius: celsius,
          sampledAt: localSampled,
        ),
      );
    }
    return readings;
  }
}

class RouterSnapshot {
  const RouterSnapshot({
    required this.fetchedAt,
    this.summary,
    this.trafficWindow,
    this.windowError,
    this.live,
    this.series,
    this.radios = const [],
    this.wifiHistory,
    this.wifiHistoryFetchedAt,
    this.wifiHistoryError,
    this.dhcpDevices = const [],
    this.hostHints = const [],
    this.hostHintsError,
    this.localAddresses = const [],
    this.broadcastAddresses = const [],
    this.localAddressesError,
    this.uptimeSeconds,
    this.memory,
    this.cpuCounters,
    this.cpuUsagePercent,
    this.sfpPorts = const [],
    this.trafficError,
    this.liveError,
    this.liveUnavailable = false,
    this.seriesError,
    this.devicesError,
    this.systemError,
    this.wifiError,
    this.metricsError,
    this.sfpError,
    this.hnatEnabled,
    this.ppeTables = const [],
    this.ppeError,
    this.npu,
    this.npuError,
    this.npuFetchedAt,
    this.npuAttemptedAt,
    this.temperatures = const [],
  });
  final DateTime fetchedAt;
  final TrafficSummary? summary;
  final TrafficSummary? trafficWindow;
  final String? windowError;
  final LiveRate? live;
  final TrafficSeries? series;
  final List<WifiRadio> radios;
  final WifiHistory? wifiHistory;
  final DateTime? wifiHistoryFetchedAt;
  final String? wifiHistoryError;
  final List<DhcpDevice> dhcpDevices;
  final List<HostHint> hostHints;
  final String? hostHintsError;
  final List<String> localAddresses;
  final List<String> broadcastAddresses;
  final String? localAddressesError;
  final int? uptimeSeconds;
  final RouterMemory? memory;
  final CpuCounters? cpuCounters;
  final double? cpuUsagePercent;
  final List<SfpPort> sfpPorts;
  final String? trafficError;
  final String? liveError;
  final bool liveUnavailable;
  final String? seriesError;
  final String? devicesError;
  final String? systemError;
  final String? wifiError;
  final String? metricsError;
  final String? sfpError;
  final bool? hnatEnabled;
  final List<PpeTable> ppeTables;
  final String? ppeError;
  final NpuStatus? npu;
  final String? npuError;
  final DateTime? npuFetchedAt;
  final DateTime? npuAttemptedAt;
  final List<RouterTemperature> temperatures;
}

String formatBytes(num value) {
  var amount = value.toDouble();
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var index = 0;
  while (amount >= 1024 && index < units.length - 1) {
    amount /= 1024;
    index++;
  }
  return '${amount.toStringAsFixed(index == 0
      ? 0
      : amount >= 100
      ? 0
      : 1)} ${units[index]}';
}

String formatRate(num bytesPerSecond) => '${formatBytes(bytesPerSecond)}/s';
