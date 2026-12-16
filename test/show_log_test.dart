import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/controller/show_checklist.dart';
import 'package:nightfire_controller/demo/demo_mode.dart';
import 'package:nightfire_controller/demo/demo_transport.dart';
import 'package:nightfire_controller/log/show_log.dart';
import 'package:nightfire_controller/main.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/settings/battery_settings.dart';
import 'package:nightfire_controller/widgets/show_log_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('storage', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync('nightfire_log'));
    tearDown(() => folder.deleteSync(recursive: true));

    test('every entry is on disk at once and reads back', () async {
      final log = ShowLog(folder)
        ..begin(demo: false, radio: 'usb-master-0.4.7');
      log.add(ShowLogKind.info, 'Connected', keep: false);
      expect(folder.listSync(), isEmpty); // Nothing worth keeping yet.
      log.add(ShowLogKind.action, 'Armed', uid: 0xD96E30DD, group: 1);
      log.add(ShowLogKind.fire, 'Sent', uid: 0xD96E30DD, group: 1, cue: 3);
      // The app dies here: a second one reads the file.
      final record = (await ShowLog(folder).records()).single;
      expect(record.radio, 'usb-master-0.4.7');
      expect(record.demo, isFalse);
      expect(record.entries.map((e) => e.text), ['Connected', 'Armed', 'Sent']);
      expect(record.entries.last.cue, 3);
      expect(record.entries.last.moduleId, '0xD96E30DD');
      expect(record.cues, 1);
    });

    test('a connection where nothing happened is not kept', () async {
      final log = ShowLog(folder)..begin(demo: false);
      log.add(ShowLogKind.info, 'Connected', keep: false);
      log.end();
      expect(await log.records(), isEmpty);
      expect(folder.listSync(), isEmpty);
    });

    test('a line cut short by a crash does not lose the rest', () async {
      final log = ShowLog(folder)..begin(demo: false);
      log.add(ShowLogKind.action, 'Armed');
      final file = folder.listSync().whereType<File>().single;
      file.writeAsStringSync('{"t":"2026-', mode: FileMode.append);
      expect((await ShowLog(folder).records()).single.entries, hasLength(1));
    });

    test('an app that died with modules armed says so', () async {
      final log = ShowLog(folder)..begin(demo: false);
      log.add(ShowLogKind.action, ShowLogRecord.armed, uid: 1, group: 1);
      log.add(ShowLogKind.action, ShowLogRecord.armed, uid: 2, group: 2);
      log.add(ShowLogKind.action, ShowLogRecord.disarmed, uid: 2, group: 2);
      final read = (await ShowLog(folder).records()).single;
      expect(read.problems, 1);
      expect(read.entries.last.uid, 1);
      expect(read.entries.last.text, contains('Treat its cues as live'));
      // A log closed properly already tells its own story.
      log.end();
      expect((await ShowLog(folder).records()).single.problems, 0);
    });

    test('demos never push out real shows', () async {
      final real = ShowLog(folder)..begin(demo: false);
      real.add(ShowLogKind.action, 'Armed');
      for (var i = 0; i < ShowLog.keepDemo + 5; i++) {
        File(
          '${folder.path}/2020010100000${i + 10}-demo.jsonl',
        ).writeAsStringSync('{"log":1,"started":"2020-01-01","demo":true}\n');
      }
      final log = ShowLog(folder)..begin(demo: true);
      log.add(ShowLogKind.action, 'Armed');
      final records = await log.records();
      expect(records.where((r) => r.demo), hasLength(ShowLog.keepDemo));
      expect(records.where((r) => !r.demo), hasLength(1));
    });

    test('a storage failure is reported, not thrown', () {
      final gone = Directory('${folder.path}/missing');
      final log = ShowLog(gone)..begin(demo: false);
      log.add(ShowLogKind.action, 'Armed');
      expect(log.storageError, isNotNull);
      expect(log.current!.entries, hasLength(1));
    });

    test('CSV marks demo rows and defuses formulas', () {
      final log = ShowLog()..begin(demo: true);
      log.add(ShowLogKind.action, '=HYPERLINK("x"), then');
      final record = log.current!;
      expect(record.filename, startsWith('nightfire-DEMO-log-'));
      final rows = record.toCsv().split('\r\n');
      expect(rows.first, 'Time,Modules,Type,Group,Module,Cue,Event');
      expect(rows[1], endsWith(',DEMO,action,,,,"\'=HYPERLINK(""x""), then"'));
    });
  });

  group('recording', () {
    late ShowLog log;
    late DemoSession session;
    late List<ShowLogEntry> Function() entries;
    MasterController master() => session.master;

    setUp(() async {
      log = ShowLog();
      session = DemoSession(
        transport: DemoTransport(latency: const Duration(milliseconds: 1)),
      )..log = log;
      await session.start();
      entries = () => log.current?.entries ?? const [];
    });
    tearDown(() => session.dispose());

    List<String> texts() => entries().map((e) => e.text).toList();
    List<(int?, int?)> fired() => [
      for (final e in entries())
        if (e.kind == ShowLogKind.fire) (e.group, e.cue),
    ];

    Future<void> until(bool Function() done) async {
      while (!done()) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<void> start(String rows) async {
      final script = ScriptDocument.parse(
        'test.csv',
        '#Event Time,Channel,Cue,Description\n$rows\nEND',
      );
      expect(await master().uploadScript(script), isTrue);
      await session.turnKey(true);
      expect(await master().startScript(), isTrue, reason: master().status);
    }

    test('arming, manual fire and disarming', () async {
      expect(log.current, isNull);
      await session.turnKey(true);
      await master().fire(session.demo.modules.first.uid, 3);
      await session.turnKey(false);
      expect(texts().first, contains('Demo radio connected'));
      expect(texts().where((t) => t == 'Armed, confirmed'), hasLength(2));
      expect(texts().where((t) => t == 'Disarmed, confirmed'), hasLength(2));
      expect(texts(), contains('ARM key turned to ARM'));
      expect(fired(), [(1, 3)]);
      expect(log.current!.demo, isTrue);
    });

    test('a finished script lists each cue at the time it fired', () async {
      await start('0.000,1,1,Opening\n0.300,1,2,\n0.300,2,1,Both');
      await until(() => !master().running && !session.busy);
      expect(fired(), [(1, 1), (1, 2), (2, 1)]);
      final cues = entries().where((e) => e.kind == ShowLogKind.fire).toList();
      expect(cues.first.text, 'Fired by the script: Opening');
      expect(cues[1].time.difference(cues[0].time).inMilliseconds, 300);
      expect(texts(), contains('Script finished'));
      expect(entries().where((e) => e.isProblem), isEmpty);
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('STOP says which cues are still live', () async {
      await start('0.000,1,1,a\n20.000,1,2,b\n21.000,1,4,c');
      await until(() => master().elapsedMs > 300);
      await master().stopAllAndDisarm();
      expect(fired(), [(1, 1)]);
      expect(texts(), contains('Not fired: cues 2, 4. Treat as live.'));
      expect(texts(), contains('STOP and DISARM sent to every module'));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('a paused cue is only reported unfired once it cannot fire', () async {
      await start('0.000,1,1,a\n20.000,1,2,b');
      await until(() => master().elapsedMs > 300);
      expect(await master().pauseScript(), isTrue, reason: master().status);
      expect(fired(), [(1, 1)]);
      expect(texts().where((t) => t.startsWith('Not fired')), isEmpty);
      expect(await master().stopScript(), isTrue);
      expect(texts(), contains('Not fired: cue 2. Treat as live.'));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('manual fire after a script makes its count uncertain', () async {
      await start('0.000,1,1,a\n20.000,1,2,b');
      await until(() => master().elapsedMs > 300);
      expect(await master().stopScript(), isTrue);
      await master().fire(session.demo.modules.first.uid, 9);
      await session.turnKey(false);
      expect(fired(), [(1, 9)]);
      expect(
        texts().where((t) => t.startsWith('Can\'t tell which')),
        hasLength(1),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('losing the radio while armed or running is an error', () async {
      await start('0.000,1,1,a\n20.000,1,2,b');
      final record = log.current!;
      await session.disconnect();
      expect(log.current, isNull);
      final errors = record.entries
          .where((e) => e.kind == ShowLogKind.error)
          .map((e) => e.text);
      expect(errors, anyElement(contains('Treat cues 1–2 as live')));
      expect(errors, anyElement(contains('with 2 modules armed')));
    });

    test('the key on ARM is only a caution before arming', () async {
      session.demo.keyArmed = true;
      await session.readInterfaceStatus();
      CheckState arm(bool arming) => ShowChecklist.check(
        session,
        null,
        BatterySettings(),
        arming: arming,
      ).items.firstWhere((item) => item.title == 'Arm switch').state;
      expect(arm(false), CheckState.caution);
      expect(arm(true), CheckState.pass);
    });

    test('a refused arm is an error on its module', () async {
      await master().armAll();
      final errors = entries().where((e) => e.kind == ShowLogKind.error);
      expect(errors.where((e) => e.uid != null), hasLength(2));
    });
  });

  testWidgets('the log page shows, filters and exports a record', (
    tester,
  ) async {
    final log = ShowLog()..begin(demo: true, radio: 'usb-master-0.4.7');
    log.add(ShowLogKind.action, 'Armed, confirmed', uid: 1, group: 1);
    log.add(ShowLogKind.fire, 'Manual fire sent', uid: 1, group: 1, cue: 7);
    log.add(ShowLogKind.warning, 'Not fired: cue 2. Treat as live.');
    final saved = <String>[];
    final picking = <bool>[];
    Future<void> show({bool blocked = false}) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ShowLogPanel(
              log: log,
              exportBlocked: blocked,
              onPickingFile: picking.add,
              save: (name, text) async {
                saved.add(name);
                return true;
              },
            ),
          ),
        ),
      ),
    );
    await show();
    await tester.pumpAndSettle();
    expect(find.text('DEMO'), findsOneWidget);
    expect(find.textContaining('1 cue • 1 problem'), findsOneWidget);
    await tester.tap(find.byType(ListTile));
    await tester.pumpAndSettle();
    expect(find.text('Cue 7 • Manual fire sent'), findsOneWidget);
    // New entries appear while it is open.
    log.add(ShowLogKind.action, 'Disarmed, confirmed');
    await tester.pumpAndSettle();
    expect(find.text('Disarmed, confirmed'), findsOneWidget);
    await tester.tap(find.text('Problems'));
    await tester.pumpAndSettle();
    expect(find.text('Cue 7 • Manual fire sent'), findsNothing);
    expect(find.textContaining('Not fired'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('export-log')));
    await tester.pumpAndSettle();
    expect(saved.single, endsWith('.csv'));
    expect(picking, [true, false]);
    expect(find.text('Log saved'), findsOneWidget);
    await show(blocked: true);
    await tester.tap(
      find.byKey(const ValueKey('export-log')),
      warnIfMissed: false,
    );
    expect(saved, hasLength(1));
  });

  testWidgets('arming records the checklist verdict', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final log = ShowLog();
    await tester.pumpWidget(
      MaterialApp(home: RadioPage(demoMode: true, showLog: log)),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Scripts'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('load-demo-show')));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('demo-arm-key')));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final texts = log.current!.entries.map((e) => e.text);
    expect(texts, contains('Checklist before arming: NO-GO'));
    expect(texts, anyElement(startsWith('Script on modules: Not sent yet')));
    await tester.tap(find.text('Checks'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Show log'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('NOW'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });
}
