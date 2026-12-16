import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/scripts/show_package.dart';

void main() {
  // Made by Python's zipfile: compressed, in a folder, with macOS leftovers.
  const made = 'test/packages/other_tool.nfsc';
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('package'));
  tearDown(() => folder.deleteSync(recursive: true));
  String write(String name, List<int> bytes) =>
      (File('${folder.path}/$name')..writeAsBytesSync(bytes)).path;

  test('a script is read from a package or on its own', () async {
    final packed = await readScriptFile(made, 'other_tool.nfsc');
    expect(packed.name, 'July.nfs');
    final script = ScriptDocument.parse(packed.name, packed.text);
    expect((script.name, script.audio.file), ('July', 'Finale.wav'));
    expect(script.findings, isEmpty);
    final music = packed.package!.music.single;
    expect((music.name, music.size), ('\u00c9t\u00e9.WAV', 256 * 40));
    final bytes = await packed.package!
        .read(music)
        .fold(<int>[], (all, part) => all..addAll(part));
    expect(bytes, [for (var i = 0; i < 256 * 40; i++) i & 255]);

    final plain = await readScriptFile(
      write('x', packed.text.codeUnits),
      'July.nfs',
    );
    expect((plain.name, plain.text), ('July.nfs', packed.text));
    expect(plain.package, isNull);
  });

  test('damaged and unrelated files are refused', () async {
    final good = File(made).readAsBytesSync();
    Future<void> refused(String name, List<int> bytes) => expectLater(
      readScriptFile(write(name, bytes), name),
      throwsFormatException,
      reason: name,
    );
    await refused('cut short', good.sublist(0, good.length - 60));
    await refused('only a start', good.sublist(0, 200));
    await refused('PK only', [0x50, 0x4b, 3, 4]);
    await refused('too long', List.filled(ScriptDocument.maxBytes + 1, 65));
    await refused('not text', [0xff, 0xfe, 0, 1]);
    // One byte wrong inside the script.
    final name = 'July.nfs'.codeUnits;
    var at = 0;
    while (!List.generate(8, (i) => good[at + i] == name[i]).every((e) => e)) {
      at++;
    }
    final bad = [...good]..[at + 40] ^= 0x10;
    await expectLater(
      readScriptFile(write('flipped', bad), 'flipped'),
      throwsA(anything),
    );
  });
}
