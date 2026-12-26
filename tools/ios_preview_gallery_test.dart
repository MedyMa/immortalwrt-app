import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immortalwrt_app/main.dart';

void main() {
  for (final mode in Brightness.values) {
    testWidgets('preview gallery ${mode.name}', (tester) async {
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.platformBrightnessTestValue = mode;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      var tab = 0;
      final frames = <int>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.medyma.immortalwrt/preview'),
        (call) async {
          final request = {
            'tab': tab,
            'appearance': mode.name,
            'nonce': 'page-$tab',
          };
          if (call.method == 'configuration') return request;
          expect(call.method, 'ready');
          expect(call.arguments, request);
          frames.add(tab);
          return null;
        },
      );
      await tester.pumpWidget(const ImmortalWrtApp());
      for (; tab < 7; tab++) {
        for (var i = 0; i < 40 && frames.length <= tab; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(frames, List.generate(tab + 1, (i) => i));
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  }
}
