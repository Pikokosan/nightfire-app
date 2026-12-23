import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/field_module.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/controller/show_checklist.dart';
import 'package:nightfire_controller/protocol/interface_status.dart';
import 'package:nightfire_controller/protocol/nfcp_codec.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/settings/battery_settings.dart';
import 'package:nightfire_controller/widgets/checklist_panel.dart';
import 'package:nightfire_controller/widgets/scripts_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'auto_continuity_test.dart' show HeartbeatRadio;
import 'module_diagnostics_test.dart' show FieldRadio;

InterfaceStatus key(int position, {int faults = 0, int? pin = 6}) =>
    InterfaceStatus(position, 0, 1, faults, 0, 3000, pin, null, 4, 0);

const header = '#Event Time,#Channel,#Cue,#Description\n';
const connected = CueReading('Connected', '2 Ω');
const open = CueReading('Open', 'Open circuit');

void main() {
  late RadioSession session;
  late ScriptDocument script;
  late FieldModule one, two;
  final batteries = BatterySettings();

  FieldModule module(int uid, int group, {int cues = 2}) =>
      FieldModule(uid, group, cues, 0x20)
        ..seenInScan = true
        ..rssi = -60
        ..measuredAt = DateTime.now()
        ..resistance = ResistanceSnapshot(0, true, List.filled(cues, connected))
        ..info = {
          'App': 'field-module',
          'Battery mV': '8200',
          'Battery type': '2S',
          'Script': 'id=00ab entries=2',
        };

  /// Everything in place: two modules holding a four-cue script.
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    script = ScriptDocument.parse(
      'show.csv',
      '${header}0,1,1,A\n1,1,2,B\n2,2,1,C\n3,2,2,D\n',
    );
    one = module(1, 1);
    two = module(2, 2);
    session = RadioSession(HeartbeatRadio())
      ..ready = true
      ..values['Firmware'] = 'usb-master-0.4.7'
      ..interfaceStatus = key(1);
    session.modules.addAll({1: one, 2: two});
    session.master
      ..document = script
      ..scriptId = 0xab
      ..uploaded.addAll({
        1: [(0, BigInt.one), (1000, BigInt.two)],
        2: [(2000, BigInt.one), (3000, BigInt.two)],
      });
  });
  tearDown(() => session.dispose());

  ShowChecklist check({ScriptDocument? other, DateTime? now}) =>
      ShowChecklist.check(session, other ?? script, batteries, now: now);
  CheckItem item(String title, {DateTime? now}) =>
      check(now: now).items.singleWhere((item) => item.title == title);

  /// The one line that fails, with everything else still passing.
  CheckItem onlyBlocked() {
    final list = check();
    expect(list.verdict, ShowVerdict.noGo);
    return list.items.singleWhere((item) => item.state != CheckState.pass);
  }

  test('everything in place is a GO', () {
    final list = check();
    expect(list.verdict, ShowVerdict.go);
    expect(list.items, hasLength(8));
    expect(list.items.every((i) => i.state == CheckState.pass), isTrue);
    expect(item('Continuity').summary, '4 of 4 cues ready');
  });

  test('no session, no radio and no script are never a GO', () {
    expect(
      ShowChecklist.check(null, null, batteries).verdict,
      ShowVerdict.noGo,
    );
    session.ready = false;
    final offline = check();
    expect(offline.verdict, ShowVerdict.noGo);
    expect(offline.items.first.state, CheckState.blocked);
    // Saved module readings must not pass while the radio is away.
    expect(offline.items.last.state, CheckState.waiting);
    session.ready = true;
    final none = ShowChecklist.check(session, null, batteries);
    expect(none.verdict, ShowVerdict.noGo);
    expect(none.items[2].summary, 'No script loaded');
  });

  test('a held position is a caution, and its cues do not count', () async {
    script = ScriptDocument.parse(
      'show.nfs',
      '#Event Time,#Channel,#Cue,#Description,#Position\n'
          '0,1,1,A,Left\n1,1,2,B,Left\n2,2,1,C,Right\n3,2,2,D,Right\n',
    );
    session.master.document = script;
    // Left's rack is down: its module is gone.
    one.seenInScan = false;
    expect(check().verdict, ShowVerdict.noGo);
    expect(await session.master.holdPosition('Left'), isTrue);
    expect(item('Script on modules').state, CheckState.blocked);
    // As after sending again.
    session.master
      ..resend = false
      ..uploaded.remove(1);
    expect(check().verdict, ShowVerdict.caution);
    expect(item('Held positions').summary, 'Left (2 cues) will not fire');
    expect(item('Continuity').summary, '2 of 2 cues ready');
    // Its wired cues aren't reported as missing from the script.
    one.seenInScan = true;
    expect(item('Continuity').state, CheckState.pass);
    await session.master.holdPosition('Right');
    session.master.resend = false;
    expect(item('Held positions').state, CheckState.blocked);
  });

  test('a radio that cannot run a show blocks', () {
    session.heartbeatMisses = 1;
    expect(item('Radio').state, CheckState.blocked);
    expect(check().verdict, ShowVerdict.noGo);
    session
      ..heartbeatMisses = 0
      ..values['Firmware'] = 'usb-monitor-0.3.1';
    expect(item('Radio').state, CheckState.blocked);
  });

  test('arm switch: SAFE passes, ARM warns, faults and lockout block', () {
    expect(item('Arm switch').state, CheckState.pass);
    session.interfaceStatus = key(2);
    expect(item('Arm switch').state, CheckState.caution);
    expect(check().verdict, ShowVerdict.caution);
    session.interfaceStatus = key(0);
    expect(onlyBlocked().title, 'Arm switch');
    session.interfaceStatus = key(1, faults: 8);
    expect(onlyBlocked().title, 'Arm switch');
    session.interfaceStatus = key(2, faults: InterfaceStatus.keyLatchedFault);
    expect(onlyBlocked().title, 'Arm switch');
    session.interfaceStatus = null;
    expect(onlyBlocked().title, 'Arm switch');
  });

  test('a script with errors or DMX rows blocks', () {
    for (final text in ['0,1,1,A\n0,1,1,again\n', '0,1,1,A\n1,,,DMX\n', '']) {
      final bad = ScriptDocument.parse('bad.csv', '$header$text');
      final list = check(other: bad);
      expect(list.verdict, ShowVerdict.noGo);
      expect(list.items[2].state, CheckState.blocked, reason: text);
      expect(list.items[2].problems, isNotEmpty);
    }
  });

  test('a missing module blocks and its cues do not count as ready', () {
    two.seenInScan = false;
    expect(item('Modules').state, CheckState.blocked);
    expect(item('Modules').summary, '1 of 2 modules found');
    expect(item('Modules').problems.single.text, contains('last scan'));
    expect(item('Continuity').state, CheckState.blocked);
    expect(item('Continuity').summary, '2 of 4 cues ready');
    expect(check().verdict, ShowVerdict.noGo);
  });

  test('two modules on one group block', () {
    session.modules[3] = module(3, 1);
    expect(item('Modules').problems.single.text, contains('Group 1 is set on'));
    expect(check().verdict, ShowVerdict.noGo);
  });

  test('a module that stopped answering blocks', () {
    one.error = 'Automatic continuity check: no reply';
    expect(item('Modules').state, CheckState.blocked);
    expect(check().verdict, ShowVerdict.noGo);
  });

  test('bad cues are listed together by module', () {
    one.resistance = const ResistanceSnapshot(0, true, [open, open]);
    final line = onlyBlocked();
    expect(line.title, 'Continuity');
    expect(line.summary, '2 of 4 cues ready');
    expect(line.problems.single.text, 'Group 1 (0x00000001), cues 1–2: open');
  });

  test('a good reading stops counting after ten minutes', () {
    final at = DateTime.now();
    one.measuredAt = at;
    two.measuredAt = at;
    expect(
      item('Continuity', now: at.add(const Duration(minutes: 10))).state,
      CheckState.pass,
    );
    final old = item('Continuity', now: at.add(const Duration(minutes: 11)));
    expect(old.state, CheckState.blocked);
    expect(old.problems.first.text, contains('last read 11 min ago'));
  });

  test('connected cues outside the script are a caution', () {
    session.modules[2] = two = module(2, 2, cues: 3);
    final line = item('Continuity');
    expect(line.state, CheckState.caution);
    expect(line.problems.single.text, contains('cue 3: connected but not'));
    expect(check().verdict, ShowVerdict.caution);
  });

  test('battery: low blocks, middling or unknown warns', () {
    one.info['Battery mV'] = '6700';
    expect(onlyBlocked().title, 'Batteries');
    one.info['Battery mV'] = '7300';
    expect(item('Batteries').state, CheckState.caution);
    one.info.remove('Battery mV');
    expect(item('Batteries').state, CheckState.caution);
    expect(item('Batteries').problems.single.text, contains('no battery'));
    expect(check().verdict, ShowVerdict.caution);
  });

  test('weak signal and a failed delivery warn', () {
    one.rssi = -90;
    expect(item('Signal').state, CheckState.caution);
    one
      ..rssi = -60
      ..lastDeliveryFailed = true;
    expect(item('Signal').state, CheckState.caution);
  });

  test('the script must be the one the modules hold', () {
    final reloaded = ScriptDocument.parse(
      'show.csv',
      '${header}0,1,1,A\n1,1,2,B\n2,2,1,C\n3,2,2,D\n',
    );
    expect(check(other: reloaded).items.last.state, CheckState.blocked);
    // A restarted module reports no script at the next scan.
    one.info['Script'] = 'none';
    expect(onlyBlocked().title, 'Script on modules');
    one.info['Script'] = 'id=00ab entries=1';
    expect(onlyBlocked().title, 'Script on modules');
  });

  test('modules that swapped groups after the upload block', () {
    session.modules.remove(1);
    session.modules[9] = module(9, 1);
    final line = onlyBlocked();
    expect(line.title, 'Script on modules');
    expect(line.problems, hasLength(2));
  });

  test('no verdict is given once modules are armed', () {
    session.master.armed.add(1);
    expect(check().verdict, ShowVerdict.live);
    expect(check().items, isEmpty);
  });

  testWidgets('the page shows the verdict and opens the module at fault', (
    tester,
  ) async {
    one.resistance = const ResistanceSnapshot(0, true, [open, connected]);
    ModuleFocus? opened;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AnimatedBuilder(
              animation: session,
              builder: (context, _) => ChecklistPanel(
                session: session,
                script: script,
                onOpenModule: (focus) => opened = focus,
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text('NO-GO'), findsOneWidget);
    final line = find.text('Group 1 (0x00000001), cue 1: open');
    await tester.ensureVisible(line);
    await tester.tap(line);
    expect(opened?.uid, 1);
    expect(opened?.cue, 1);
    one.resistance = const ResistanceSnapshot(0, true, [connected, connected]);
    session.notifyListeners();
    await tester.pump();
    expect(find.text('GO'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Run checks only scans and reads', (tester) async {
    final radio = FieldRadio();
    final live = RadioSession(
      radio,
      discoveryRounds: 1,
      discoveryInterval: Duration.zero,
    );
    await tester.runAsync(() => live.connect('field'));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ChecklistPanel(session: live, script: script),
          ),
        ),
      ),
    );
    expect(radio.queryCommands, isEmpty);
    await tester.tap(find.text('Run checks'));
    await tester.pumpAndSettle();
    expect(radio.queryCommands, [0x40, 0x52, 0x24]);
    await tester.pumpWidget(const SizedBox());
    live.dispose();
  });

  testWidgets('the Scripts page links to the checklist', (tester) async {
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ScriptsPanel(
              session: session,
              onOpenChecklist: () => opened = true,
              pickScript: () async =>
                  const ScriptSource('show.csv', '${header}0,1,1,A\n'),
            ),
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('checklist-summary')), findsNothing);
    await tester.tap(find.text('Load script'));
    await tester.pumpAndSettle();
    expect(find.text('Checklist: NO-GO'), findsOneWidget);
    await tester.tap(find.text('Checklist: NO-GO'));
    expect(opened, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}
