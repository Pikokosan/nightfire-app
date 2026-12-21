import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/scripts/script_document.dart';

/// docs/examples/bench_show.nfs is the example in docs/show_script_format.md.
/// It must keep loading cleanly with the app's parser.
void main() {
  test('the example bench show parses with no findings', () {
    final source = File('docs/examples/bench_show.nfs').readAsStringSync();
    final script = ScriptDocument.parse('bench_show.nfs', source);

    expect(script.findings.map((f) => f.text), isEmpty);
    expect(script.name, 'Bench show (24 cues)');
    expect(script.events, hasLength(24));
    expect(script.events.map((e) => e.channel).toSet(), {1});
    expect(
      script.events.map((e) => e.cue).toList(),
      List.generate(24, (i) => i + 1),
    );
    expect(script.events.first.timeMs, 0);
    expect(script.events.last.timeMs, 62000);

    // Cues at the same time on one module upload as one step: 24 cues, 19
    // steps, well inside the field firmware's 192.
    expect(script.events.map((e) => e.timeMs).toSet(), hasLength(19));
    expect(script.events[9].description, 'Pair left, fired with cue 11');
  });

  test('the example positions show parses and fits its music', () {
    final source = File('docs/examples/positions_show.nfs').readAsStringSync();
    final script = ScriptDocument.parse('positions_show.nfs', source);

    expect(script.findings.map((f) => f.text), isEmpty);
    expect(script.name, 'Positions show (24 cues)');
    expect(script.audio.file, '007.wav');
    expect(script.events, hasLength(24));
    expect(
      script.events.map((e) => e.cue).toSet(),
      Set.of(List.generate(24, (i) => i + 1)),
    );
    expect(script.events.every((e) => e.position.isNotEmpty), isTrue);
    expect(
      script.events.every((e) => ScriptEvent.degrees(e.angle) != null),
      isTrue,
    );
    // 007.wav on the bench audio box is 40 s long.
    expect(script.events.last.timeMs, lessThan(40000));
    expect(script.events[11].label, 'Shell, pair with cue 13 • Left • -20°');
  });
}
