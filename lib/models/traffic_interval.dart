part of 'router_models.dart';

/// One collector scan, never a contribution to session or hourly totals.
class TrafficInterval {
  const TrafficInterval._(
    this.id,
    this.end,
    this.expires,
    this.duration,
    this.limited,
    this._byMac,
  );

  final String id;
  final DateTime end, expires;
  final Duration duration;
  final bool limited;
  final Map<String, List<ClientActivity>> _byMac;

  static TrafficInterval? tryParse(Object? value, {required DateTime now}) {
    final json = _map(value);
    final id = json['id'];
    final rows = json['rows'];
    final start = _counter(json['start']);
    final end = _counter(json['end']);
    final expiry = _counter(json['expires']);
    final ms = _counter(json['interval_ms']);
    final current = now.millisecondsSinceEpoch ~/ 1000;
    if (json['schema'] != 1 ||
        json['source'] != 'conntrack' ||
        !const {'limited', 'observed'}.contains(json['coverage']) ||
        id is! String ||
        id.isEmpty ||
        rows is! List ||
        rows.length > 49 ||
        start == null ||
        start == 0 ||
        end == null ||
        start >= end ||
        end > current ||
        expiry == null ||
        current >= expiry ||
        expiry > 8640000000000 ||
        ms == null ||
        ms == 0 ||
        ((end - start) * 1000 - ms).abs() > 2000 ||
        (_counter(json['sample_mono_ms']) ?? 0) == 0) {
      return null;
    }

    final byMac = <String, List<ClientActivity>>{};
    var up = 0, down = 0;
    for (final raw in rows) {
      final row = _map(raw);
      final rx = _counter(row['down']);
      final tx = _counter(row['up']);
      if (rx == null || tx == null) return null;
      up += tx;
      down += rx;
      // Anonymous and remainder bytes reconcile the scan but have no owner.
      final mac = row['mac'];
      if (mac is! String ||
          rx + tx == 0 ||
          const {'unconfirmed', 'overflow'}.contains(row['evidence'])) {
        continue;
      }
      String? label(String key) {
        final text = row[key];
        return text is String && text.trim().isNotEmpty ? text.trim() : null;
      }

      (byMac[mac.toLowerCase()] ??= []).add(
        ClientActivity(
          application: label('application'),
          site: label('site'),
          protocol: label('protocol'),
          down: rx,
          up: tx,
        ),
      );
    }
    if (_counter(json['down']) != down || _counter(json['up']) != up) {
      return null;
    }
    return TrafficInterval._(
      id,
      DateTime.fromMillisecondsSinceEpoch(end * 1000),
      DateTime.fromMillisecondsSinceEpoch(expiry * 1000),
      Duration(milliseconds: ms),
      json['coverage'] == 'limited',
      byMac,
    );
  }

  List<ClientActivity> forDevice(List<String> addresses) {
    // A display group can contain several devices with the same hostname.
    if (addresses.length != 1) return const [];
    final mac = addresses.single.toLowerCase();
    if (!RegExp(r'^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$').hasMatch(mac) ||
        mac == '00:00:00:00:00:00' ||
        int.parse(mac.substring(0, 2), radix: 16).isOdd) {
      return const [];
    }
    return _byMac[mac] ?? const [];
  }
}

class ClientActivity {
  const ClientActivity({
    this.application,
    this.site,
    this.protocol,
    required this.down,
    required this.up,
  });
  final String? application, site, protocol;
  final int down, up;
}
