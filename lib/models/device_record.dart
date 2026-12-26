import 'dart:io';

import 'router_models.dart';

// Preserve the display address but compare binary identities. IPv4-mapped
// aliases share a counter with IPv4. Link-local zones can identify distinct
// neighbours and are never used to bridge two different scopes.
({String key, String ip})? _address(String value) {
  final plain = value.trim().split('/').first;
  final parts = plain.split('%');
  if (parts.length > 2 || parts.last.isEmpty) return null;
  final parsed = InternetAddress.tryParse(parts.first);
  if (parsed == null) return null;
  var raw = parsed.rawAddress;
  if (raw.length == 16 &&
      raw[10] == 255 &&
      raw[11] == 255 &&
      raw.take(10).every((b) => b == 0)) {
    raw = raw.sublist(12);
  }
  if (raw.length == 4) {
    if (parts.length != 1 ||
        raw.first == 0 ||
        raw.first == 127 ||
        raw.first >= 224) {
      return null;
    }
    final ip = raw.join('.');
    return (key: ip, ip: ip);
  }
  if (parsed.isLoopback || parsed.isMulticast || raw.every((b) => b == 0)) {
    return null;
  }
  final zone = parsed.isLinkLocal && parts.length == 2 ? '%${parts.last}' : '';
  return (key: '${raw.join(':')}$zone', ip: '${parts.first}$zone');
}

final _macPattern = RegExp(r'^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$');

String? _macKey(String value) {
  final mac = value.trim().toLowerCase().replaceAll('-', ':');
  if (!_macPattern.hasMatch(mac) ||
      mac == '00:00:00:00:00:00' ||
      (int.parse(mac.substring(0, 2), radix: 16) & 1) != 0) {
    return null;
  }
  return mac;
}

String? _deviceName(String value) {
  final name = value.trim();
  if (name.isEmpty ||
      const {
        '*',
        'unknown',
        'unnamed',
        'unknown device',
        'unnamed device',
        '未命名设备',
      }.contains(name.toLowerCase()) ||
      InternetAddress.tryParse(name.split('/').first.split('%').first) !=
          null ||
      _macPattern.hasMatch(name.toLowerCase().replaceAll('-', ':'))) {
    return null;
  }
  return name;
}

class DeviceRecord {
  const DeviceRecord({
    required this.name,
    required this.addresses,
    required this.mac,
    required this.bytes,
    required this.hasLease,
    required this.hasTraffic,
    required this.hasHint,
  });
  final String name;
  final List<String> addresses;
  final String mac;
  final int? bytes;
  final bool hasLease, hasTraffic, hasHint;
  String get ip => ipv4.firstOrNull ?? addresses.first;
  Iterable<String> get ipv4 => addresses.where((a) => !a.contains(':'));
  Iterable<String> get ipv6 => addresses.where((a) => a.contains(':'));

  List<String> get macAddresses => mac.isEmpty ? const [] : [mac];

  static List<DeviceRecord> fromSnapshot(RouterSnapshot snapshot) {
    final excluded = <String>{};
    if (snapshot.localAddressesError == null) {
      for (final ip in [
        ...snapshot.localAddresses,
        ...snapshot.broadcastAddresses,
      ]) {
        final address = _address(ip);
        if (address != null) excluded.add(address.key);
      }
    }
    final endpoints = <String, _Endpoint>{};
    _Endpoint? endpoint(String value) {
      final address = _address(value);
      if (address == null || excluded.contains(address.key)) return null;
      return endpoints.putIfAbsent(address.key, () => _Endpoint(address.ip));
    }

    // Reconcile one snapshot at a time. Failed optional reads must never
    // attach old owners or counters to a newly assigned address.
    final leases = <int, Set<_Endpoint>>{};
    if (snapshot.devicesError == null) {
      for (final lease in snapshot.dhcpDevices) {
        final e = endpoint(lease.ip);
        if (e == null) continue;
        e.hasLease = true;
        if (lease.name != lease.ip) e.leaseName ??= _deviceName(lease.name);
        final mac = _macKey(lease.mac);
        if (mac != null) e.owners.add(mac);
        final index = lease.leaseIndex;
        if (index != null) {
          (leases[index] ??= {}).add(e);
          e.leases.add(index);
        }
      }
    }
    if (snapshot.trafficError == null) {
      for (final client
          in snapshot.summary?.clients ?? const <TrafficClient>[]) {
        final e = endpoint(client.ip);
        if (e == null || client.bytes < 0) continue;
        // Duplicate textual forms are snapshots of one cumulative counter.
        if (e.bytes == null || client.bytes > e.bytes!) e.bytes = client.bytes;
        if (client.name != client.ip) {
          e.trafficName ??= _deviceName(client.name);
        }
      }
    }
    final hintNames = <String, String>{};
    if (snapshot.hostHintsError == null) {
      for (final hint in snapshot.hostHints) {
        final mac = _macKey(hint.mac);
        if (mac == null) continue;
        final name = _deviceName(hint.name);
        if (name != null) hintNames[mac] = name;
        for (final ip in hint.addresses) {
          final e = endpoint(ip);
          if (e == null) continue;
          e.owners.add(mac);
          e.hasHint = true;
        }
      }
    }

    // A single multi-address lease can connect otherwise anonymous addresses
    // to one known MAC. Never chain ownership through overlapping leases.
    for (final group in leases.entries) {
      final members = group.value;
      if (members.any((e) => e.leases.length != 1)) continue;
      final owners = members.expand((e) => e.owners).toSet();
      if (owners.length > 1) continue;
      for (final e in members) {
        if (owners.isEmpty) {
          e.leaseGroup = group.key;
        } else {
          e.owners.add(owners.single);
        }
      }
    }

    // One canonical IP is consumed by exactly one row. Conflicts stay
    // independent. Names, model labels and prefixes are never identity keys.
    final records = <String, _RecordBuilder>{};
    for (final entry in endpoints.entries) {
      final e = entry.value;
      final owner = e.owners.length == 1 ? e.owners.single : null;
      final key = owner != null
          ? 'mac:$owner'
          : e.leaseGroup != null
          ? 'lease:${e.leaseGroup}'
          : 'ip:${entry.key}';
      if (!e.hasLease && e.bytes == null && !records.containsKey(key)) continue;
      records
          .putIfAbsent(
            key,
            () => _RecordBuilder(
              owner ?? '',
              owner == null ? null : hintNames[owner],
            ),
          )
          .add(e);
    }
    return records.values.map((b) => b.build()).toList();
  }
}

class _Endpoint {
  _Endpoint(this.ip);
  final String ip;
  final owners = <String>{};
  final leases = <int>{};
  int? leaseGroup;
  String? leaseName, trafficName;
  bool hasLease = false, hasHint = false;
  int? bytes;
}

class _RecordBuilder {
  _RecordBuilder(this.mac, this.hintName);
  final String mac;
  final String? hintName;
  final addresses = <String>[];
  String? leaseName, trafficName;
  int? bytes;
  bool hasLease = false, hasHint = false;

  void add(_Endpoint e) {
    addresses.add(e.ip);
    if (e.owners.length <= 1) {
      leaseName ??= e.leaseName;
      trafficName ??= e.trafficName;
      hasHint |= e.hasHint;
    }
    hasLease |= e.hasLease;
    if (e.bytes != null) bytes = (bytes ?? 0) + e.bytes!;
  }

  DeviceRecord build() => DeviceRecord(
    name: leaseName ?? hintName ?? trafficName ?? '',
    addresses: List.unmodifiable(addresses),
    mac: mac,
    bytes: bytes,
    hasLease: hasLease,
    hasTraffic: bytes != null,
    hasHint: hasHint || (leaseName == null && hintName != null),
  );
}
