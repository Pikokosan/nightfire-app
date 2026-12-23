import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/transport/radio_transport.dart';
import 'package:nightfire_controller/usb_install/board_firmware.dart';
import 'package:nightfire_controller/usb_install/raw_repl.dart';
import 'package:nightfire_controller/usb_install/usb_installer.dart';
import 'package:nightfire_controller/widgets/firmware_panel.dart';
import 'package:nightfire_controller/widgets/usb_install_panel.dart';

/// A MicroPython board at the other end of the USB cable: enough of the
/// raw REPL and a filesystem to run the installer's commands.
class FakeBoard implements RadioTransport {
  FakeBoard(this.files, {this.capacity = 200 * 1024, this.reportsSpace = true});
  final Map<String, List<int>> files;
  final int capacity;

  /// Like the nRF build, whose statvfs of the root reports zeros.
  final bool reportsSpace;
  final _out = StreamController<Uint8List>.broadcast();
  final _code = <int>[];
  bool connected = false;
  bool raw = false;
  bool ignoreCtrlC = false;
  int resets = 0;
  int softResets = 0;
  final executed = <String>[];

  /// Corrupts the file being written after this many write calls.
  int? corruptAfterWrites;
  int _writes = 0;
  String? _open;

  int get used => files.values.fold(0, (s, f) => s + f.length);

  @override
  Stream<Uint8List> get incoming => _out.stream;
  @override
  Future<List<RadioDevice>> devices() async =>
      [if (deviceId != null) RadioDevice(deviceId!, 'Board')];
  @override
  Future<void> connect(String id) async {
    if (id != deviceId) throw StateError('No device $id');
    connected = true;
  }

  /// Null while unplugged. Android gives a board a new id on each plug-in.
  String? deviceId = 'COM9';

  /// Like a running field module whose radio loop starves USB: every write
  /// times out until it is replugged.
  bool deaf = false;
  @override
  Future<void> disconnect() async => connected = false;
  @override
  Future<void> dispose() => _out.close();

  void _send(String text) => scheduleMicrotask(
    () => _out.add(Uint8List.fromList(latin1.encode(text))),
  );

  @override
  Future<void> write(Uint8List bytes) async {
    if (deaf) throw StateError('USB write timed out');
    for (final b in bytes) {
      if (!raw) {
        if (b == 3 && !ignoreCtrlC) _send('\r\n>>> ');
        if (b == 1 && !ignoreCtrlC) {
          raw = true;
          _send('raw REPL; CTRL-B to exit\r\n>');
        }
        if (b == 4) softResets++;
        continue;
      }
      if (b == 2) {
        raw = false;
        _send('\r\n>>> ');
      } else if (b == 4) {
        final code = utf8.decode(_code);
        _code.clear();
        _run(code);
      } else {
        _code.add(b);
      }
    }
  }

  void _run(String code) {
    executed.add(code);
    String out = '';
    String err = '';
    try {
      out = _execute(code);
    } on StateError catch (e) {
      err = 'Traceback (most recent call last):\r\nOSError: ${e.message}\r\n';
    }
    if (code.contains('machine.reset()')) {
      resets++;
      raw = false;
      return; // The board drops off USB.
    }
    _send('OK$out\x04$err\x04>');
  }

  String _execute(String code) {
    if (code.contains('os.listdir()')) {
      final list = files.entries.map((e) => "('${e.key}', ${e.value.length})");
      return reportsSpace
          ? '([${list.join(', ')}], ${capacity - used}, $capacity)\r\n'
          : '([${list.join(', ')}], 0, 0)\r\n';
    }
    if (code.startsWith('def _nf_sum')) return '';
    final open = RegExp(r"^f=open\('([^']+)','wb'\)").firstMatch(code);
    if (open != null) {
      _open = open[1];
      files[_open!] = [];
      return '';
    }
    if (code.startsWith('f.write(')) {
      final data = decodeBytes(code.substring(8, code.lastIndexOf(')')));
      if (used + data.length > capacity) throw StateError('[Errno 28] ENOSPC');
      files[_open!]!.addAll(data);
      _writes++;
      if (_writes == corruptAfterWrites) files[_open!]!.add(0);
      return '';
    }
    if (code.startsWith('f.close()')) return '';
    final sum = RegExp(r"_nf_sum\('([^']+)'\)").firstMatch(code);
    if (sum != null) {
      final data = files[sum[1]]!;
      return '(${data.length}, ${adler32(data)})\r\n';
    }
    final loop = RegExp(r'for n in \((.*),\):').firstMatch(code);
    if (loop != null) {
      for (final m in RegExp(r"'([^']+)'").allMatches(loop[1]!)) {
        files.remove(m[1]);
      }
      return '';
    }
    if (code.contains('os.rename(')) {
      for (final line in code.split('\n')) {
        final remove = RegExp(r"os\.remove\('([^']+)'\)").firstMatch(line);
        if (remove != null) files.remove(remove[1]);
        final rename = RegExp(r"os\.rename\('([^']+)','([^']+)'\)").firstMatch(line);
        if (rename != null) files[rename[2]!] = files.remove(rename[1])!;
      }
      return '';
    }
    if (code.contains('machine.reset()')) return '';
    throw StateError('unexpected code: $code');
  }
}

List<int> decodeBytes(String literal) {
  expect(literal.startsWith("b'") && literal.endsWith("'"), isTrue);
  final body = literal.substring(2, literal.length - 1);
  final out = <int>[];
  for (var i = 0; i < body.length; i++) {
    final c = body[i];
    if (c != r'\') {
      out.add(c.codeUnitAt(0));
      continue;
    }
    final next = body[++i];
    if (next == 'x') {
      out.add(int.parse(body.substring(i + 1, i + 3), radix: 16));
      i += 2;
    } else {
      out.add(next.codeUnitAt(0));
    }
  }
  return out;
}

List<int> blob(int length, int seed) =>
    List.generate(length, (i) => (i * 31 + seed) & 0xff);

Map<String, List<int>> brokenFieldModule() => {
  'boot.py': utf8.encode('# boot\n'),
  'main.py': utf8.encode('import field_main\n'),
  'field_main.mpy': blob(3000, 1),
  'nrf_node_config.mpy': blob(200, 2),
  'nfcp.py': blob(400, 3), // An old source file that would shadow nothing.
};

void main() {
  test('adler32 matches the reference value', () {
    expect(adler32(ascii.encode('Wikipedia')), 0x11E60398);
  });

  test('bytes literal round-trips every byte value', () {
    final all = List.generate(256, (i) => i);
    expect(decodeBytes(pythonBytes(all)), all);
    expect(pythonBytes([0x27, 0x5c, 0x41]), r"b'\'\\A'");
  });

  test('detects the board from its files', () {
    expect(detectBoard(['main.py', 'field_main.mpy']), BoardKind.fieldModule);
    expect(detectBoard(['audio_main.mpy', 'nfcp.mpy']), BoardKind.audioBox);
    expect(detectBoard(['usb_master_bundle.mpy']), BoardKind.radioBridge);
    expect(detectBoard(['boot.py']), BoardKind.unknown);
  });

  test('checks a picked file set against the board firmware', () {
    expect(BoardFirmware.field.problems(['field_main.mpy']), isEmpty);
    expect(
      BoardFirmware.field.problems(['field_main.mpy', 'nrf_node_config.mpy']),
      isEmpty,
    );
    expect(BoardFirmware.field.problems([]), ['Missing field_main.mpy']);
    expect(
      BoardFirmware.field.problems(['field_main.mpy', 'audio_main.mpy']),
      ['Not field module firmware: audio_main.mpy'],
    );
    expect(
      BoardFirmware.field.problems(['field_main.mpy', 'field_main.py']),
      ['Pick one of field_main.mpy and field_main.py'],
    );
    const box = BoardFirmware.audioBox;
    expect(box.problems(['audio_main.mpy']), isEmpty);
    expect(box.problems(['audio_main.mpy', 'nfcp.mpy']), hasLength(5));
    expect(
      box.problems([
        for (final m in [...box.modules, ...box.separate]) '$m.mpy',
      ]),
      isEmpty,
    );
    // One file replaces the separate ones from before.
    expect(
      box.filesToRemove(['audio_main.mpy']),
      containsAll([for (final m in box.separate) '$m.mpy']),
    );
  });

  test('keeps the config unless a new one is picked', () {
    final keep = BoardFirmware.field.filesToRemove(['field_main.mpy']);
    expect(keep, isNot(contains('nrf_node_config.mpy')));
    expect(keep, containsAll(['field_main.py', 'nfcp.py', 'nfcp.mpy']));
    expect(keep, isNot(contains('field_main.mpy')));
    final replace = BoardFirmware.field.filesToRemove([
      'field_main.mpy',
      'nrf_node_config.mpy',
    ]);
    expect(replace, contains('nrf_node_config.py'));
    expect(replace, isNot(contains('nrf_node_config.mpy')));
  });

  test('parses the survey the board prints', () {
    final s = parseSurvey("([('main.py', 17), ('field_main.mpy', 56620)], 81920)\r\n");
    expect(s.files, {'main.py': 17, 'field_main.mpy': 56620});
    expect(s.free, 81920);
    expect(parseSurvey('([], 4096)').files, isEmpty);
    expect(parseSurvey('([], 4096, 262144)').free, 4096);
    // The nRF build's statvfs of the root reports zeros: free is unknown.
    expect(parseSurvey('([], 0, 0)').free, isNull);
  });

  test('surveys a board and lets its program run again', () async {
    final board = FakeBoard(brokenFieldModule());
    final survey = await UsbInstaller(board).survey('COM9');
    expect(survey.kind, BoardKind.fieldModule);
    expect(survey.files['field_main.mpy'], 3000);
    expect(board.raw, isFalse);
    expect(board.resets, 1);
    expect(board.softResets, 0);
    expect(board.connected, isFalse);
  });

  test('installs a field module and keeps its config', () async {
    final board = FakeBoard(brokenFieldModule());
    final firmware = blob(5000, 9);
    final updates = <double>[];
    await UsbInstaller(board).install(
      'COM9',
      BoardFirmware.field,
      [(name: 'field_main.mpy', bytes: firmware)],
      progress: (p, _) => updates.add(p),
    );
    expect(board.files['field_main.mpy'], firmware);
    expect(utf8.decode(board.files['main.py']!), 'import field_main\n');
    expect(board.files['nrf_node_config.mpy'], blob(200, 2));
    expect(board.files.containsKey('nfcp.py'), isFalse);
    expect(board.files.keys.where((n) => n.endsWith('.tmp')), isEmpty);
    expect(board.files.containsKey('boot.py'), isTrue);
    expect(board.resets, 1);
    expect(board.connected, isFalse);
    expect(updates.last, 1.0);
    // main.py is renamed into place last.
    final rename = board.executed.lastWhere((c) => c.contains('os.rename'));
    expect(rename.lastIndexOf("'main.py'"), greaterThan(rename.indexOf('field_main.mpy')));
  });

  test('installs an audio box on a board with no Nightfire files', () async {
    final board = FakeBoard({'boot.py': utf8.encode('#\n')});
    final files = [
      for (final (i, m) in [
        ...BoardFirmware.audioBox.modules,
        ...BoardFirmware.audioBox.separate,
      ].indexed)
        (name: '$m.mpy', bytes: blob(700 + i, i)),
      (name: 'nrf_node_config.py', bytes: utf8.encode('GROUP = 7\n')),
    ];
    await UsbInstaller(board).install('COM9', BoardFirmware.audioBox, files);
    for (final f in files) {
      expect(board.files[f.name], f.bytes, reason: f.name);
    }
    expect(
      utf8.decode(board.files['main.py']!),
      'import audio_main\n\naudio_main.main()\n',
    );
  });

  test('a damaged transfer leaves the old files in place', () async {
    final board = FakeBoard(brokenFieldModule())..corruptAfterWrites = 2;
    final before = {
      for (final e in board.files.entries) e.key: [...e.value],
    };
    await expectLater(
      UsbInstaller(board).install('COM9', BoardFirmware.field, [
        (name: 'field_main.mpy', bytes: blob(5000, 9)),
      ]),
      throwsA(
        isA<ReplException>().having(
          (e) => e.message,
          'message',
          contains('did not arrive intact'),
        ),
      ),
    );
    for (final e in before.entries) {
      expect(board.files[e.key], e.value, reason: e.key);
    }
    expect(board.resets, 1); // Restarted on its old files.
    expect(board.raw, isFalse);
  });

  test('makes room by removing the files it replaces when flash is full', () async {
    final board = FakeBoard(brokenFieldModule(), capacity: 16 * 1024);
    final firmware = blob(6000, 4);
    await UsbInstaller(board).install('COM9', BoardFirmware.field, [
      (name: 'field_main.mpy', bytes: firmware),
    ]);
    expect(board.files['field_main.mpy'], firmware);
    expect(board.files['nrf_node_config.mpy'], blob(200, 2));
  });

  test('refuses when the files cannot fit even after making room', () async {
    final board = FakeBoard(brokenFieldModule(), capacity: 6 * 1024);
    await expectLater(
      UsbInstaller(board).install('COM9', BoardFirmware.field, [
        (name: 'field_main.mpy', bytes: blob(20000, 4)),
      ]),
      throwsA(isA<ReplException>()),
    );
  });

  test('a board that cannot report free space still installs', () async {
    final board = FakeBoard(brokenFieldModule(), reportsSpace: false);
    final firmware = blob(4000, 6);
    await UsbInstaller(board).install('COM9', BoardFirmware.field, [
      (name: 'field_main.mpy', bytes: firmware),
    ]);
    expect(board.files['field_main.mpy'], firmware);
  });

  test('running out of room mid-write leaves the old files', () async {
    final board = FakeBoard(
      brokenFieldModule(),
      capacity: 8 * 1024,
      reportsSpace: false,
    );
    final before = {for (final e in board.files.entries) e.key: [...e.value]};
    await expectLater(
      UsbInstaller(board).install('COM9', BoardFirmware.field, [
        (name: 'field_main.mpy', bytes: blob(6000, 6)),
      ]),
      throwsA(
        isA<ReplException>().having((e) => e.message, 'm', contains('ran out of room')),
      ),
    );
    expect(board.files, before);
  });

  test('clears .tmp files left by an earlier attempt', () async {
    final board = FakeBoard({...brokenFieldModule(), 'field_main.mpy.tmp': blob(900, 1)});
    await UsbInstaller(board).install('COM9', BoardFirmware.field, [
      (name: 'field_main.mpy', bytes: blob(100, 1)),
    ]);
    expect(board.files.keys.where((n) => n.endsWith('.tmp')), isEmpty);
  });

  test('refuses an incomplete file set before touching the board', () async {
    final board = FakeBoard(brokenFieldModule());
    await expectLater(
      UsbInstaller(board).install('COM9', BoardFirmware.audioBox, [
        (name: 'audio_main.mpy', bytes: [1]),
      ]),
      throwsA(isA<ReplException>()),
    );
    expect(board.executed, isEmpty);
  });

  test('will not install over the radio bridge', () async {
    final board = FakeBoard({'usb_master_bundle.mpy': [1, 2, 3]});
    await expectLater(
      UsbInstaller(board).install('COM9', BoardFirmware.field, [
        (name: 'field_main.mpy', bytes: [1]),
      ]),
      throwsA(
        isA<ReplException>().having((e) => e.message, 'm', contains('radio bridge')),
      ),
    );
    expect(board.files.keys, ['usb_master_bundle.mpy']);
  });

  test('a board that takes no USB input asks to be caught at start-up', () async {
    final board = FakeBoard(brokenFieldModule())..deaf = true;
    await expectLater(
      UsbInstaller(
        board,
        stopTimeout: const Duration(milliseconds: 300),
      ).survey('COM9'),
      throwsA(isA<BoardNotListening>()),
    );
    expect(board.connected, isFalse);
  });

  test('catches a replugged board under its new id and installs', () async {
    final board = FakeBoard(brokenFieldModule())..deaf = true;
    final installer = UsbInstaller(
      board,
      plugInPoll: const Duration(milliseconds: 5),
    );
    final prompts = <String>[];
    final firmware = blob(1500, 3);
    await installer.install(
      'COM9',
      BoardFirmware.field,
      [(name: 'field_main.mpy', bytes: firmware)],
      waitForPlugIn: (status) {
        prompts.add(status);
        if (status.startsWith('Unplug')) {
          board.deviceId = null;
        } else if (status.startsWith('Plug')) {
          board
            ..deaf = false
            ..deviceId = '/dev/bus/usb/001/007';
        }
      },
    );
    expect(prompts, [
      'Unplug the board now…',
      'Plug the board back in now…',
      'Catching the board as it starts…',
    ]);
    expect(installer.lastDeviceId, '/dev/bus/usb/001/007');
    expect(board.files['field_main.mpy'], firmware);
  });

  test('gives up waiting when no board is plugged in', () async {
    final board = FakeBoard(brokenFieldModule());
    await expectLater(
      UsbInstaller(
        board,
        plugInPoll: const Duration(milliseconds: 5),
        plugInTimeout: const Duration(milliseconds: 100),
      ).survey('COM9', waitForPlugIn: (_) {}),
      throwsA(
        isA<ReplException>().having((e) => e.message, 'm', contains('No board')),
      ),
    );
  });

  test('reports a board whose program cannot be stopped', () async {
    final board = FakeBoard({})..ignoreCtrlC = true;
    await expectLater(
      UsbInstaller(
        board,
        stopTimeout: const Duration(milliseconds: 500),
      ).survey('COM9'),
      throwsA(
        isA<BoardNotListening>().having(
          (e) => e.message,
          'm',
          contains('Catch the board as it starts'),
        ),
      ),
    );
    expect(board.connected, isFalse);
  });

  testWidgets('USB install card repairs a field module', (tester) async {
    await tester.runAsync(() async {
      final board = FakeBoard(brokenFieldModule());
      final session = RadioSession(board);
      final firmware = blob(2000, 5);
      Future<List<PickedFile>> pick({bool multiple = false}) async => [
        (name: 'field_main.mpy', bytes: firmware),
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: session,
                builder: (context, _) =>
                    UsbInstallPanel(session: session, pick: pick),
              ),
            ),
          ),
        ),
      );
      Future<void> settle(Finder until) async {
        for (var i = 0; i < 100 && until.evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
        }
        expect(until, findsWidgets);
      }

      await tester.tap(find.text('Scan USB'));
      await settle(find.text('Board'));
      await tester.tap(find.text('Read board'));
      await settle(find.text('Found a field module.'));
      expect(find.textContaining('Field module • 5 files'), findsOneWidget);
      await tester.tap(find.text('Choose firmware files'));
      await settle(find.text('• field_main.mpy (2.0 KiB)'));
      await tester.tap(find.text('Install over USB'));
      await tester.pump();
      await tester.tap(find.text('Install'));
      await settle(find.textContaining('Installed.'));
      expect(board.files['field_main.mpy'], firmware);
      expect(board.resets, 2); // After Read board and after the install.
      expect(session.busy, isFalse);
      await tester.pumpWidget(const SizedBox());
      session.dispose();
    });
  });
}
