import 'package:flutter_test/flutter_test.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/models/device_record.dart';

void main() {
  test('failed own-address refresh cannot exclude a reassigned client', () {
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        localAddressesError: 'denied',
        localAddresses: const ['fd00::1'],
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': 'fd00::1', 'bytes': 100},
          ],
        }),
      ),
    );
    expect(rows, hasLength(1));
    expect(rows.single.bytes, 100);
  });
  test(
    'router own addresses are excluded exactly without hiding delegated clients',
    () {
      final local = RouterAddresses.parseAll({
        'interface': [
          {
            'up': true,
            'ipv4-address': [
              {'address': '192.168.2.1'},
            ],
            'ipv6-address': [
              {'address': 'fdc8:64ed:f962:10::1'},
            ],
            'ipv6-prefix-assignment': [
              {
                'address': 'fdc8:64ed:f962:11::',
                'local-address': {'address': 'fdc8:64ed:f962:11::1'},
              },
            ],
            'inactive': {
              'ipv6-address': [
                {'address': 'fdc8:64ed:f962::d1c'},
              ],
            },
          },
          {
            'up': false,
            'ipv6-address': [
              {'address': 'fdc8:64ed:f962:4::'},
            ],
          },
        ],
      });
      expect(local, [
        '192.168.2.1',
        'fdc8:64ed:f962:10::1',
        'fdc8:64ed:f962:11::1',
      ]);
      final rows = DeviceRecord.fromSnapshot(
        RouterSnapshot(
          fetchedAt: DateTime.now(),
          localAddresses: local,
          hostHints: const [
            HostHint(
              mac: '16:E5:78:5C:98:86',
              name: 'ImmortalWrt',
              addresses: ['192.168.2.1'],
            ),
          ],
          dhcpDevices: const [
            DhcpDevice(
              ip: '192.168.2.1',
              name: 'self',
              mac: '16:E5:78:5C:98:86',
            ),
          ],
          summary: TrafficSummary.fromJson({
            'clients': [
              {'ip': '192.168.2.1', 'bytes': 5},
              {'ip': 'fdc8:64ed:f962:0010:0000:0000:0000:0001', 'bytes': 7247},
              {'ip': 'fdc8:64ed:f962:0011:0000:0000:0000:0001', 'bytes': 184},
              {'ip': 'fdc8:64ed:f962:10::2', 'bytes': 10},
              {'ip': 'fdc8:64ed:f962:4::', 'bytes': 20},
              {'ip': 'fdc8:64ed:f962::d1c', 'bytes': 30},
            ],
          }),
        ),
      );
      expect(rows, hasLength(3));
      expect(rows.map((r) => r.bytes).reduce((a, b) => a! + b!), 60);
    },
  );
  test('MT7988 AX9000 DHCPv4 DHCPv6 and host hints form one MAC record', () {
    const routerMac = '64:64:4A:5A:75:25';
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        dhcpDevices: DhcpDevice.parseAll({
          'dhcp_leases': [
            {
              'hostname': 'XiaoQiang',
              'macaddr': routerMac,
              'ipaddr': '192.168.2.138',
            },
          ],
          'dhcp6_leases': [
            {
              'hostname': 'XiaoQiang',
              'macaddr': routerMac,
              'ip6addr': 'fdc8:64ed:f962::d1c',
              'ip6addrs': ['fdc8:64ed:f962::d1c/128'],
            },
            {
              'hostname': 'XiaoQiang',
              'macaddr': routerMac,
              'ip6addr': 'fdc8:64ed:f962:4::',
              'ip6addrs': ['fdc8:64ed:f962:4::/62'],
            },
          ],
        }),
        hostHints: HostHint.parseAll({
          routerMac: {
            'name': 'XiaoQiang.lan',
            'ipaddrs': ['192.168.2.138'],
            'ip6addrs': [
              'fdc8:64ed:f962::d1c',
              'fdc8:64ed:f962:4::',
              'fe80::6664:4aff:fe5a:7525',
            ],
          },
        }),
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': '192.168.2.138', 'bytes': 100},
            {'ip': 'fdc8:64ed:f962:0000:0000:0000:0000:0d1c', 'bytes': 200},
            {'ip': 'fdc8:64ed:f962:0004:0000:0000:0000:0000', 'bytes': 300},
          ],
        }),
      ),
    );
    expect(rows, hasLength(1));
    expect(rows.single.mac, routerMac.toLowerCase());
    expect(rows.single.addresses, hasLength(4));
    expect(rows.single.bytes, 600);
  });
  test(
    'stale DHCP cannot merge freshly reported traffic after a read failure',
    () {
      final rows = DeviceRecord.fromSnapshot(
        RouterSnapshot(
          fetchedAt: DateTime.now(),
          devicesError: 'denied',
          dhcpDevices: const [
            DhcpDevice(
              ip: '192.168.2.112',
              name: 'old phone',
              mac: '02:11:22:33:44:55',
            ),
            DhcpDevice(
              ip: 'fd00::1',
              name: 'old phone',
              mac: '02:11:22:33:44:55',
            ),
          ],
          summary: TrafficSummary.fromJson({
            'clients': [
              {'ip': '192.168.2.112', 'bytes': 100},
              {'ip': 'fd00::1', 'bytes': 200},
            ],
          }),
        ),
      );
      expect(rows, hasLength(2));
      expect(rows.every((row) => row.mac.isEmpty), isTrue);
    },
  );

  const mac = '02:11:22:33:44:55';
  const v6 = '240e:1234::1';
  test(
    'a MAC-only hint can name an existing device but cannot create a new one',
    () {
      final rows = DeviceRecord.fromSnapshot(
        RouterSnapshot(
          fetchedAt: DateTime.now(),
          dhcpDevices: const [DhcpDevice(ip: v6, name: '*', mac: mac)],
          hostHints: const [
            HostHint(mac: mac, name: 'Studio', addresses: []),
            HostHint(
              mac: '02:11:22:33:44:66',
              name: 'Studio',
              addresses: ['fd00::42'],
            ),
          ],
        ),
      );
      expect(rows.single.name, 'Studio');
      expect(rows.single.addresses, [v6]);
      expect(rows.single.hasHint, isTrue);
    },
  );
  test('MAC evidence merges dual stack and adds each IP traffic once', () {
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        dhcpDevices: const [
          DhcpDevice(ip: '192.168.2.112', name: 'MZYtekiiPhone', mac: mac),
        ],
        hostHints: const [
          HostHint(mac: mac, name: '', addresses: ['192.168.2.112', v6]),
        ],
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': '192.168.2.112', 'bytes': 100},
            {'ip': v6, 'bytes': 200},
            {'ip': '240e:1234:0:0:0:0:0:1', 'bytes': 200},
          ],
        }),
      ),
    );
    expect(rows, hasLength(1));
    expect(rows.single.addresses, hasLength(2));
    expect(rows.single.bytes, 300);
    expect(rows.single.name, 'MZYtekiiPhone');
  });
  test('same hostname or IPv6 prefix is never enough to merge', () {
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': '240e:1234::1', 'name': 'phone', 'bytes': 20},
            {'ip': '240e:1234::2', 'name': 'phone', 'bytes': 30},
          ],
        }),
      ),
    );
    expect(rows, hasLength(2));
  });
  test('conflicting owners do not attribute IPv6 traffic to either device', () {
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        dhcpDevices: const [
          DhcpDevice(ip: '192.168.2.1', name: 'one', mac: mac),
          DhcpDevice(ip: '192.168.2.2', name: 'two', mac: '02:11:22:33:44:66'),
        ],
        hostHints: const [
          HostHint(mac: mac, name: '', addresses: [v6]),
          HostHint(mac: '02:11:22:33:44:66', name: '', addresses: [v6]),
        ],
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': v6, 'bytes': 50},
          ],
        }),
      ),
    );
    expect(rows, hasLength(3));
    expect(rows.where((r) => r.bytes == 50).single.mac, isEmpty);
  });
  test('DHCPv6 preserves explicit MAC and all assigned addresses', () {
    final leases = DhcpDevice.parseAll({
      'dhcp6_leases': [
        {
          'ip6addr': v6,
          'ip6addrs': [v6, 'fd00::1/128'],
          'macaddr': mac,
          'hostname': 'phone',
        },
        {'ip6addr': 'fd00::2', 'duid': '00030001021122334455'},
      ],
    });
    expect(leases.map((l) => l.ip), [v6, 'fd00::1', 'fd00::2']);
    expect(leases.last.mac, isEmpty);
  });

  test('same labels stay separate while aliases and broadcasts count once', () {
    final broadcasts = RouterAddresses.broadcasts({
      'interface': [
        {
          'up': true,
          'ipv4-address': [
            {'address': '192.168.2.1', 'mask': 24},
            {'address': '10.0.0.1/23'},
            {'address': '10.1.0.254', 'mask': 31},
          ],
        },
      ],
    });
    expect(broadcasts, ['192.168.2.255', '10.0.1.255']);
    final rows = DeviceRecord.fromSnapshot(
      RouterSnapshot(
        fetchedAt: DateTime.now(),
        broadcastAddresses: broadcasts,
        dhcpDevices: const [
          DhcpDevice(ip: '10.0.0.255', name: 'phone', mac: mac),
          DhcpDevice(ip: '10.1.0.255', name: 'phone', mac: '02:11:22:33:44:66'),
        ],
        summary: TrafficSummary.fromJson({
          'clients': [
            {'ip': '::ffff:10.0.0.255', 'bytes': 15},
            {'ip': '10.0.0.255', 'bytes': 20},
            {'ip': '10.1.0.255', 'bytes': 30},
            {'ip': '192.168.2.255', 'bytes': 100},
            {'ip': 'ff02::1', 'bytes': 100},
          ],
        }),
      ),
    );
    expect(rows.map((r) => r.bytes), [20, 30]);
    expect(rows.first.addresses, ['10.0.0.255']);
  });

  test(
    'conflicting owners cannot bridge a lease or duplicate its counters',
    () {
      final rows = DeviceRecord.fromSnapshot(
        RouterSnapshot(
          fetchedAt: DateTime.now(),
          dhcpDevices: DhcpDevice.parseAll({
            'dhcp6_leases': [
              {
                'ip6addrs': [v6, 'fd00::1'],
                'hostname': 'phone',
              },
            ],
          }),
          hostHints: const [
            HostHint(mac: mac, name: 'one', addresses: [v6]),
            HostHint(
              mac: '02:11:22:33:44:66',
              name: 'two',
              addresses: [v6, 'fd00::1'],
            ),
          ],
          summary: TrafficSummary.fromJson({
            'clients': [
              {'ip': v6, 'bytes': 42},
            ],
          }),
        ),
      );
      expect(rows, hasLength(2));
      expect(rows.first.mac, isEmpty);
      expect(rows.first.bytes, 42);
      expect(rows.last.bytes, isNull);
    },
  );

  test(
    'one DHCPv6 row can link addresses but failed counters cannot follow',
    () {
      final rows = DeviceRecord.fromSnapshot(
        RouterSnapshot(
          fetchedAt: DateTime.now(),
          trafficError: 'timeout',
          dhcpDevices: DhcpDevice.parseAll({
            'dhcp6_leases': [
              {
                'ip6addrs': [v6, 'fd00::1'],
              },
            ],
          }),
          hostHints: const [
            HostHint(mac: mac, name: 'phone', addresses: [v6]),
          ],
          summary: TrafficSummary.fromJson({
            'clients': [
              {'ip': v6, 'bytes': 42},
            ],
          }),
        ),
      );
      expect(rows.single.name, 'phone');
      expect(rows.single.addresses, [v6, 'fd00::1']);
      expect(rows.single.hasTraffic, isFalse);
    },
  );
}
