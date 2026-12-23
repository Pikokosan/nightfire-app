import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/controller/show_checklist.dart';
import 'package:nightfire_controller/controller/system_arm_status.dart';
import 'package:nightfire_controller/demo/demo_mode.dart';
import 'package:nightfire_controller/demo/demo_transport.dart';
import 'package:nightfire_controller/main.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/settings/battery_settings.dart';
import 'package:nightfire_controller/transport/radio_transport.dart';
import 'package:nightfire_controller/widgets/firmware_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'master_controller_test.dart' show MasterRadio;
import 'script_picker_lifecycle_test.dart' show moveTo;

/// Counts every use of the real radio.
class WatchedRadio extends MasterRadio {
  int scans = 0, connects = 0, writes = 0, disposed = 0;
  List<RadioDevice> plugged = const [
    RadioDevice('radio', 'Nightfire Radio', isRadio: true),
  ];
  @override
  Future<List<RadioDevice>> devices() async {
    scans++;
    return plugged;
  }

  @override
  Future<void> connect(String id) async {
    connects++;
    throw StateError('not wanted');
  }

  @override
  Future<void> write(bytes) {
    writes++;
    return super.write(bytes);
  }

  @override
  Future<void> dispose() {
    disposed++;
    return super.dispose();
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('demo session', () {
    late DemoSession session;
    MasterController master() => session.master;

    setUp(() async {
      session = DemoSession(
        transport: DemoTransport(latency: const Duration(milliseconds: 1)),
      );
      await session.start();
    });
    tearDown(() => session.dispose());

    ScriptDocument show([String text = demoShow]) =>
        ScriptDocument.parse(demoShowName, text);

    test('finds its modules and starts safe', () {
      expect(session.ready, isTrue, reason: session.status);
      expect(
        {for (final m in session.fieldModules) m.group: m.cueCount},
        {1: 24, 2: 8},
      );
      expect(session.fieldModules.every((m) => m.error == null), isTrue);
      expect(session.keyArmed, isFalse);
      expect(SystemArmStatus.from(session).label, 'SYSTEM SAFE');
    });

    test('the radio refuses to arm while the key is on SAFE', () async {
      expect(await master().armAll(), isFalse);
      expect(master().armed, isEmpty);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
    });

    test('the key arms every demo module and disarms them again', () async {
      await session.turnKey(true);
      expect(master().armed, hasLength(2), reason: master().status);
      expect(session.demo.modules.every((m) => m.armed), isTrue);
      expect(SystemArmStatus.from(session).level, SystemArmLevel.systemArmed);
      final uid = session.demo.modules.first.uid;
      expect(await master().fire(uid, 3), isTrue, reason: master().status);

      await session.turnKey(false);
      expect(master().armed, isEmpty);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
      expect(SystemArmStatus.from(session).label, 'SYSTEM SAFE');

      // And it can be used again straight away.
      await session.turnKey(true);
      expect(master().armed, hasLength(2), reason: master().status);
    });

    test('turning the key back while arming still ends safe', () async {
      final arming = session.turnKey(true);
      while (!session.keyArmed) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await session.turnKey(false);
      await arming;
      expect(session.keyArmed, isFalse);
      expect(master().armed, isEmpty);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
      expect(master().interrupted, isFalse);
    });

    test('a closed connection leaves the modules and key safe', () async {
      await session.turnKey(true);
      await session.disconnect();
      expect(session.keyArmed, isFalse);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
    });

    test('the demo show passes every check', () async {
      final script = show();
      expect(script.findings, isEmpty);
      expect(
        script.events.where((e) => e.channel == 1).map((e) => e.cue).toSet(),
        hasLength(24),
      );
      await session.checkAllContinuity();
      expect(await master().uploadScript(script), isTrue);
      final result = ShowChecklist.check(session, script, BatterySettings());
      expect(
        result.verdict,
        ShowVerdict.go,
        reason: result.items
            .map(
              (i) => '${i.title}: ${i.state} ${i.problems.map((p) => p.text)}',
            )
            .join('\n'),
      );
    });

    test(
      'a show runs to the end, with pause and resume, then disarms',
      () async {
        final script = show(
          '#Event Time,Channel,Cue,Description\n'
          '0.000,1,1,a\n0.000,2,1,b\n0.600,1,2,c\n1.500,1,3,d\n'
          '1.500,1,4,e\n1.700,2,2,f\nEND',
        );
        expect(await master().uploadScript(script), isTrue);
        await session.turnKey(true);
        expect(await master().startScript(), isTrue, reason: master().status);
        while (master().elapsedMs < 800) {
          expect(master().running, isTrue, reason: master().status);
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(await master().pauseScript(), isTrue, reason: master().status);
        expect(master().pausedAtMs, inInclusiveRange(601, 1500));
        expect(
          await master().startScript(offsetMs: master().pausedAtMs!),
          isTrue,
          reason: master().status,
        );
        while (master().running) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        while (session.busy) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(master().completed, isTrue, reason: master().status);
        expect(master().status, contains('all modules disarmed'));
        expect(session.demo.modules.any((m) => m.armed), isFalse);
      },
      timeout: const Timeout(Duration(seconds: 40)),
    );

    /// Two positions over both modules; group 2 is done early.
    ScriptDocument placed() => show(
      '#Event Time,Channel,Cue,Description,#Position\n'
      '0.000,1,1,a,Left\n0.000,2,1,b,Right\n0.300,1,2,c,Right\n'
      '1.500,1,3,d,Left\n1.500,1,4,e,Right\n1.800,1,5,f,Left\nEND',
    );
    Future<void> until(bool Function() done) async {
      while (!done()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<void> play() async {
      expect(await master().uploadScript(placed()), isTrue);
      await session.turnKey(true);
      expect(await master().startScript(), isTrue, reason: master().status);
      await until(() => master().elapsedMs >= 600);
    }

    Future<void> finish() async {
      await until(() => !master().running && !session.busy);
      expect(master().completed, isTrue, reason: master().status);
      expect(master().interrupted, isFalse, reason: master().lastError);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
    }

    int fired(int group) =>
        session.demo.modules.singleWhere((m) => m.group == group).fireSequence;

    test('holds a position mid-show and finishes the rest', () async {
      await play();
      expect(await master().holdPosition('Left'), isTrue);
      expect(master().running, isTrue, reason: master().lastError);
      await finish();
      expect(fired(1), 3); // Cues 1, 2 and 4; never 3 or 5.
      expect(fired(2), 1);
      expect(master().resend, isTrue);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('a finished module does not confuse a hold', () async {
      await play();
      // Group 2 has fired its only cue, which is at Right.
      expect(await master().holdPosition('Right'), isTrue);
      await finish();
      expect(fired(1), 4);
      expect(fired(2), 1);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('holds while paused, then resumes past finished modules', () async {
      await play();
      expect(await master().pauseScript(), isTrue, reason: master().status);
      expect(await master().holdPosition('Left'), isTrue);
      expect(
        await master().startScript(offsetMs: master().pausedAtMs!),
        isTrue,
        reason: master().status,
      );
      await finish();
      expect(fired(1), 3);
      expect(fired(2), 1);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('holds during a show with music', () async {
      expect(await master().uploadScript(placed()), isTrue);
      await session.turnKey(true);
      expect(
        await master().startChase(boxUid: 0xDE3000A0, file: '002.wav'),
        isTrue,
        reason: master().status,
      );
      await until(() => master().elapsedMs >= 600);
      expect(await master().holdPosition('Left'), isTrue);
      expect(master().running, isTrue, reason: master().lastError);
      await until(() => !master().running && !session.busy);
      expect(master().interrupted, isFalse, reason: master().lastError);
      expect(master().chaseUnfired, 0);
      expect(fired(1), 3);
      expect(fired(2), 1);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('SAFE stops a running show', () async {
      expect(await master().uploadScript(show()), isTrue);
      await session.turnKey(true);
      expect(await master().startScript(), isTrue, reason: master().status);
      await session.turnKey(false);
      expect(master().running, isFalse);
      expect(master().armed, isEmpty);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('steps through a show', () async {
      expect(await master().uploadScript(show()), isTrue);
      await session.turnKey(true);
      expect(await master().startScript(step: true), isTrue);
      expect(await master().nextStep(), isTrue, reason: master().status);
    });

    test('settings and maintenance answer like a module', () async {
      final uid = session.demo.modules.last.uid;
      expect(await session.setModuleGroup(uid, 5), isTrue);
      expect(await master().ping(uid, count: 3), isTrue);
      expect(session.values['Range test'], contains('3/3'));
      expect(await master().rawResistance(uid), isTrue);
      expect(await master().pushFirePulse(50), isTrue, reason: master().status);
      await session.setLedBrightness(80);
      expect(session.ledBrightness, 80);
      expect(await master().bridgeCommand(0x14), isTrue);
      // Firmware never goes to a demo module.
      expect(await master().updateModule(uid, 'a.mpy', [1]), isFalse);
      expect(await master().updateBridge('main.py', [1]), isFalse);
    });

    test('a hold time set in the demo is not saved for real modules', () async {
      session.firePulseMs = 1500;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt(RadioSession.firePulseKey), isNull);
    });
  });

  group('app', () {
    late WatchedRadio radio;
    late StreamController<void> attached;
    setUp(() {
      radio = WatchedRadio();
      attached = StreamController<void>.broadcast();
    });
    tearDown(() => attached.close());

    Future<void> open(
      WidgetTester tester, {
      required bool demo,
      Size? size,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size ?? const Size(1280, 800);
      addTearDown(tester.view.reset);
      moveTo(tester, AppLifecycleState.resumed);
      await tester.pumpWidget(
        MaterialApp(
          home: RadioPage(
            transport: radio,
            radioAttached: attached.stream,
            releaseRadioWhenPaused: true,
            demoMode: demo,
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 2));
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
    }

    final key = find.byKey(const ValueKey('demo-arm-key'));
    final toggle = find.byKey(const ValueKey('demo-mode'));

    testWidgets('demo mode never touches the real radio', (tester) async {
      await open(tester, demo: true);
      expect(find.textContaining('Module 0xDE30000'), findsNWidgets(2));
      attached.add(null);
      await tester.pump(const Duration(seconds: 2));
      moveTo(tester, AppLifecycleState.paused);
      moveTo(tester, AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('● DEMO MODE'), findsOneWidget);
      expect(radio.scans + radio.connects + radio.writes, 0);
      // USB install is the one other user of the USB port.
      await tester.tap(find.text('Firmware'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(FirmwarePanel), findsNothing);
      expect(find.textContaining('not available in demo mode'), findsOneWidget);
      await close(tester);
    });

    testWidgets('the key at the top right arms and disarms, and says so', (
      tester,
    ) async {
      await open(tester, demo: true);
      expect(find.text('Demo modules only'), findsOneWidget);
      expect(find.textContaining('never real ones'), findsOneWidget);
      expect(find.text('DEMO SYSTEM SAFE'), findsOneWidget);
      expect(tester.getCenter(key).dx, greaterThan(1150));
      await tester.tap(key);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('DEMO KEY: ARM'), findsOneWidget);
      expect(find.text('DEMO SYSTEM ARMED • 2 modules'), findsOneWidget);
      // Turned back with a finger: left along the top of the dial.
      await tester.timedDragFrom(
        tester.getCenter(key) + const Offset(14, -14),
        const Offset(-40, 0),
        const Duration(milliseconds: 300),
      );
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('DEMO KEY: SAFE'), findsOneWidget);
      expect(find.text('DEMO SYSTEM SAFE'), findsOneWidget);
      await close(tester);
    });

    testWidgets('the demo show loads without a file', (tester) async {
      await open(tester, demo: true);
      await tester.tap(find.text('Scripts'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(const ValueKey('load-demo-show')));
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('Demo show • 30 events'), findsOneWidget);
      await close(tester);
    });

    testWidgets('Settings turns it on and drops the real radio', (
      tester,
    ) async {
      radio.plugged = const [];
      await open(tester, demo: false);
      expect(key, findsNothing);
      await tester.tap(find.text('Settings'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(toggle);
      await tester.pump(const Duration(seconds: 2));
      expect(key, findsOneWidget);
      expect(radio.disposed, 1);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(DemoMode.storageKey), isTrue);
      expect(await DemoMode.load(), isTrue);
      await close(tester);
    });

    testWidgets('turning it off goes back to the real radio', (tester) async {
      await open(tester, demo: true);
      await tester.tap(find.text('Settings'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(toggle);
      await tester.pump(const Duration(seconds: 2));
      expect(key, findsNothing);
      expect(find.text('● DEMO MODE'), findsNothing);
      expect(radio.connects, 1); // Connects by itself, as when plugged in.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(DemoMode.storageKey), isFalse);
      await close(tester);
    });

    testWidgets('fits a phone', (tester) async {
      await open(tester, demo: true, size: const Size(360, 800));
      expect(key, findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  });
}
