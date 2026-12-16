import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/main.dart';
import 'package:nightfire_controller/settings/battery_settings.dart';
import 'package:nightfire_controller/transport/radio_transport.dart';
import 'package:nightfire_controller/widgets/settings_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'module_diagnostics_test.dart' show FieldRadio;
import 'script_picker_lifecycle_test.dart' show moveTo;

const radioBoard = RadioDevice('radio', 'Nightfire Radio', isRadio: true);
const fieldBoard = RadioDevice('module', 'Nightfire Field');

class PluggedRadio extends FieldRadio {
  List<RadioDevice> plugged = [];
  final connected = <String>[];

  @override
  Future<List<RadioDevice>> devices() async => plugged;
  @override
  Future<void> connect(String id) async => connected.add(id);
}

void main() {
  late PluggedRadio radio;
  late StreamController<void> attached;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    radio = PluggedRadio();
    attached = StreamController<void>.broadcast();
  });
  tearDown(() => attached.close());

  Future<void> open(WidgetTester tester) async {
    moveTo(tester, AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        home: RadioPage(
          transport: radio,
          radioAttached: attached.stream,
          releaseRadioWhenPaused: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> plugIn(WidgetTester tester) async {
    attached.add(null);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  Future<void> close(WidgetTester tester) async {
    moveTo(tester, AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  testWidgets('connects when the radio is plugged in, not to a module', (
    tester,
  ) async {
    radio.plugged = [fieldBoard];
    await open(tester);
    expect(radio.connected, isEmpty);
    radio.plugged = [fieldBoard, radioBoard];
    await plugIn(tester);
    expect(radio.connected, ['radio']);
    expect(find.textContaining('Radio connected'), findsOneWidget);
    await close(tester);
  });

  testWidgets('connects at start; Disconnect holds until the next plug-in', (
    tester,
  ) async {
    radio.plugged = [radioBoard];
    await open(tester);
    expect(radio.connected, ['radio']);
    await tester.tap(find.text('Radio'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disconnect'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    moveTo(tester, AppLifecycleState.paused);
    moveTo(tester, AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(radio.connected, ['radio']);
    await plugIn(tester);
    expect(radio.connected, ['radio', 'radio']);
    await close(tester);
  });

  testWidgets('waits for the app to be in front', (tester) async {
    await open(tester);
    moveTo(tester, AppLifecycleState.paused);
    radio.plugged = [radioBoard];
    await plugIn(tester);
    expect(radio.connected, isEmpty);
    moveTo(tester, AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(radio.connected, ['radio']);
    await close(tester);
  });

  testWidgets('leaves the choice to the operator with two radios', (
    tester,
  ) async {
    radio.plugged = [
      radioBoard,
      const RadioDevice('spare', 'Nightfire Radio', isRadio: true),
    ];
    await open(tester);
    expect(radio.connected, isEmpty);
    await close(tester);
  });

  testWidgets('turned off it only lists the radio', (tester) async {
    SharedPreferences.setMockInitialValues({
      RadioSession.autoConnectKey: false,
    });
    await open(tester);
    radio.plugged = [radioBoard];
    await plugIn(tester);
    expect(radio.connected, isEmpty);
    await tester.tap(find.text('Radio'));
    await tester.pumpAndSettle();
    expect(find.text('Nightfire Radio'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the Settings switch is saved', (tester) async {
    final session = RadioSession(radio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BatterySettingsScope(
            settings: BatterySettings(),
            child: ListenableBuilder(
              listenable: session,
              builder: (context, _) => ListView(
                children: [
                  SettingsPanel(session: session, showAutoConnect: true),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final toggle = find.byKey(const ValueKey('auto-connect'));
    await tester.ensureVisible(toggle);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(session.autoConnect, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(RadioSession.autoConnectKey), isFalse);
    session.dispose();
  });
}
