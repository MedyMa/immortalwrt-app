import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immortalwrt_app/main.dart';
import 'package:immortalwrt_app/models/router_models.dart';
import 'package:immortalwrt_app/services/router_api.dart';

class _Storage extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => {
    'router_url': 'https://router.example.com',
    'router_username': 'test',
    'router_password': 'test',
  }[key];
}

class _NpuApi extends RouterApi {
  _NpuApi(this.milli, this.stale)
    : super(Uri.parse('https://router.example.com'));
  final int? milli;
  final bool stale;
  @override
  Future<void> login(String username, String password) async {}
  @override
  Future<RouterSnapshot> fetch({
    RouterSection section = RouterSection.all,
    RouterSnapshot? previous,
  }) async => RouterSnapshot(
    fetchedAt: DateTime.now(),
    npu: NpuStatus.tryParse({
      'schema': 1,
      'available': milli != null,
      'unit': 'mean_core_busy_percent',
      'coverage': 'complete',
      'core_count': 5,
      'percent_milli': milli,
    }),
    npuError: stale ? 'NPU 状态读取失败' : null,
  );
}

void main() {
  for (final dark in [false, true]) {
    for (final (milli, stale, expected) in const <(int?, bool, String)>[
      (null, false, '—'),
      (12400, true, '—'),
      (0, false, '0%'),
      (1, false, '<0.01%'),
      (9, false, '<0.01%'),
      (10, false, '0.01%'),
      (1005, false, '1.01%'),
      (12400, false, '12.40%'),
      (94994, false, '94.99%'),
      (94995, false, '<95.00%'),
      (94999, false, '<95.00%'),
      (95000, false, '95.00%'),
      (99995, false, '<100.00%'),
      (99999, false, '<100.00%'),
      (100000, false, '100.00%'),
    ]) {
      testWidgets('NPU row dark=$dark milli=$milli stale=$stale', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              brightness: dark ? Brightness.dark : Brightness.light,
            ),
            home: RouterHome(
              storage: _Storage(),
              apiFactory: (_) => _NpuApi(milli, stale),
            ),
          ),
        );
        await tester.pump();
        await tester.scrollUntilVisible(find.text('NPU 使用率'), 250);
        expect(find.text('NPU 使用率'), findsOneWidget);
        final row = find
            .ancestor(of: find.text('NPU 使用率'), matching: find.byType(Row))
            .first;
        expect(
          find.descendant(of: row, matching: find.text(expected)),
          findsOneWidget,
        );
        expect(find.text('NPU 使用状态'), findsNothing);
        expect(find.text('已就绪 · 待验证'), findsNothing);
        expect(find.text('收发已验证'), findsNothing);
        expect(find.text('已注册协议'), findsNothing);
        expect(find.text('参数已同步'), findsNothing);
        expect(find.text('暂无隧道记录'), findsNothing);
        expect(find.text('TOPS 隧道'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
