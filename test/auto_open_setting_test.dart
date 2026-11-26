import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/widgets/auto_open_setting.dart';

void main() {
  const channel = MethodChannel('com.nightfire/usb');

  testWidgets('reads and changes the open-on-plug-in setting', (tester) async {
    var enabled = true;
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      if (call.method == 'setAutoOpen') enabled = call.arguments as bool;
      return enabled;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: AutoOpenSetting(supported: true))),
    );
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('auto-open'));
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(calls.last.method, 'setAutoOpen');
    expect(calls.last.arguments, isFalse);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
  });

  testWidgets('is hidden where it is not supported', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: AutoOpenSetting(supported: false))),
    );
    expect(find.byKey(const ValueKey('auto-open')), findsNothing);
  });
}
