import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/controller/radio_session.dart';
import 'package:nightfire_controller/controller/show_audio_check.dart';
import 'package:nightfire_controller/controller/show_checklist.dart';
import 'package:nightfire_controller/demo/demo_mode.dart';
import 'package:nightfire_controller/demo/demo_transport.dart';
import 'package:nightfire_controller/log/show_log.dart';
import 'package:nightfire_controller/main.dart';
import 'package:nightfire_controller/scripts/saved_shows.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/scripts/show_audio.dart';
import 'package:nightfire_controller/settings/battery_settings.dart';
import 'package:nightfire_controller/widgets/scripts_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('file names and the numbers the radio carries for them', () {
    for (final (text, file) in [
      (' 7 ', '007.wav'),
      ('Finale Song', 'Finale Song.wav'),
      ('Mr. Blue.WAV', 'Mr. Blue.WAV'),
      ('1234', '1234.wav'),
    ]) {
      expect(ShowAudio.fileNamed(text), file);
    }
    for (final bad in ['', '.wav', 'a.mp3', 'Mr. Blue', 'music/a.wav', 'a?']) {
      expect(ShowAudio.fileNamed(bad), isNull, reason: bad);
    }
    // The player's test (scripts/tests/test_audio_player.py) has the same
    // list: the two must agree or the box plays the wrong file or none.
    for (final (file, track) in [
      ('007.wav', 7),
      ('7.WAV', 7),
      ('999.wav', 999),
      ('000.wav', 50928),
      ('1234.wav', 33171),
      ('Finale Song.WAV', 35665),
      ('finale song.wav', 35665),
      ('\u00e9t\u00e9.wav', 29550),
    ]) {
      expect(ShowAudio.trackOf(file), track, reason: file);
    }
  });

  test('delay text', () {
    expect(ShowAudio.parseDelay('-250'), -250);
    expect(ShowAudio.parseDelay('0'), 0);
    for (final bad in ['', '-', '30001', '-30001', '0.5']) {
      expect(ShowAudio.parseDelay(bad), isNull, reason: bad);
    }
  });

  String withMusic(String file, {String header = '#AudioBox Filename'}) =>
      '#Trigger Channel,#Trigger Button,$header,#Script Name\n'
      '1,1,$file,July\n'
      '#Event Time,Channel,Cue,Description\n1.000,1,1,a\nEND';

  test('the script names its music', () {
    ScriptDocument parse(String text) => ScriptDocument.parse('a.csv', text);
    for (final (file, meant) in [
      ('007.wav', '007.wav'),
      ('7', '007.wav'),
      ('Finale.wav', 'Finale.wav'),
    ]) {
      final script = parse(withMusic(file));
      expect(script.audio.on, isTrue, reason: file);
      expect(script.audio.file, meant, reason: file);
      expect(script.findings, isEmpty);
      expect(script.name, 'July');
    }
    for (final file in ['finale.mp3', 'music/finale.wav']) {
      final script = parse(withMusic(file));
      // Still on, so it can't be started by mistake without its music.
      expect(script.audio.on, isTrue, reason: file);
      expect(script.audio.track, isNull, reason: file);
      expect(script.findings.single.error, isFalse);
      expect(script.findings.single.text, contains(file));
    }
    expect(parse(withMusic('')).audio.on, isFalse);
    expect(parse(withMusic('007.wav', header: 'x')).audio.on, isFalse);
    expect(parse(demoShow).audio.on, isFalse);
    final delayed = parse(
      withMusic('007.wav,-150', header: '#AudioBox Filename,#Cue Delay'),
    );
    expect((delayed.audio.track, delayed.audio.delayMs), (7, -150));
    expect(delayed.findings, isEmpty);
    final wrong = parse(
      withMusic('007.wav,soon', header: '#AudioBox Filename,#Cue Delay'),
    );
    expect(wrong.audio.delayMs, isNull);
    expect(wrong.findings.single.text, contains('soon'));
    // What the file leaves out stays as it was set in the app.
    const kept = ShowAudio(on: true, file: '003.wav', delayMs: 20, boxUid: 9);
    final merged = delayed.audioKeeping(kept);
    expect((merged.track, merged.delayMs, merged.boxUid), (7, -150, 9));
    expect(parse(withMusic('007.wav')).audioKeeping(kept).delayMs, 20);
    expect(parse(demoShow).audioKeeping(kept).track, 3);
  });

  group('saved with the show', () {
    late Directory folder;
    setUp(
      () => folder = Directory.systemTemp.createTempSync('nightfire_audio'),
    );
    tearDown(() => folder.deleteSync(recursive: true));
    Future<SavedShows> restart() async {
      final shows = SavedShows(folder);
      await shows.read();
      return shows;
    }

    SavedShow keep(SavedShows shows) =>
        shows.save('a.csv', demoShow, ScriptDocument.parse('a.csv', demoShow))!;

    test('it survives a restart and a replaced script', () async {
      final first = await restart();
      first.setAudio(
        keep(first),
        const ShowAudio(on: true, file: '007.wav', delayMs: -40, boxUid: 9),
      );
      keep(first);
      final shows = await restart();
      final audio = shows.audioOf(shows.shows.single)!;
      expect(
        (audio.on, audio.track, audio.delayMs, audio.boxUid),
        (true, 7, -40, 9),
      );
      shows.delete(shows.shows.single);
      expect((await restart()).shows, isEmpty);
      expect(
        folder.listSync().where((file) => file.path.contains('.audio')),
        isEmpty,
      );
    });

    test('damaged settings never turn into a show without music', () async {
      final first = await restart();
      final show = keep(first);
      File('${folder.path}/${show.id}.audio').writeAsStringSync('{"on":');
      final shows = await restart();
      expect(shows.error, isNotNull);
      expect(shows.audioOf(shows.shows.single)!.on, isTrue);
      expect(shows.audioOf(shows.shows.single)!.track, isNull);
    });
  });

  group('demo audio box', () {
    late DemoSession session;
    MasterController master() => session.master;
    final box = DemoAudioBox().uid;

    setUp(() async {
      session = DemoSession(
        transport: DemoTransport(latency: const Duration(milliseconds: 1)),
      );
      master().audioSettle = const Duration(milliseconds: 5);
      await session.start();
    });
    tearDown(() => session.dispose());

    ScriptDocument show(ShowAudio audio, [String text = demoShow]) =>
        ScriptDocument.parse('a.csv', text)..audio = audio;

    CheckItem line(ScriptDocument script) => ShowChecklist.check(
      session,
      script,
      BatterySettings(),
    ).items.singleWhere((item) => item.title == 'Audio');

    test('is found as an audio box, not a field module', () {
      expect(session.audioBoxes.single.uid, box);
      expect(session.audioBoxes.single.error, isNull);
      expect(session.fieldModules, hasLength(2));
    });

    test('the checklist follows the track from missing to ready', () async {
      final off = show(const ShowAudio(file: '001.wav'));
      expect(
        ShowChecklist.check(
          session,
          off,
          BatterySettings(),
        ).items.where((item) => item.title == 'Audio'),
        isEmpty,
      );
      expect(
        line(show(const ShowAudio(on: true))).problems.single.text,
        contains('audio file name'),
      );
      final script = show(const ShowAudio(on: true, file: '001.wav'));
      expect(line(script).state, CheckState.blocked);
      expect(await master().checkFile(box, '009.wav'), isFalse);
      expect(master().lastError, contains('009.wav is not on'));
      expect(await master().checkFile(box, '001.wav'), isTrue);
      expect(line(script).state, CheckState.pass);
      expect(line(script).summary, '001.wav • 0:24.0');
    });

    test('cues the music never reaches block the checklist', () async {
      expect(await master().checkFile(box, '002.wav'), isTrue);
      final short = show(const ShowAudio(on: true, file: '002.wav'));
      expect(line(short).state, CheckState.blocked);
      expect(line(short).problems.single.text, contains('after the music'));
      // A cue due exactly at the end isn't fired either.
      final check = ShowAudioCheck(
        session,
        show(
          const ShowAudio(on: true, file: '002.wav', delayMs: -500),
          '#Event Time,Channel,Cue,Description\n'
          '0.400,1,1,a\n0.500,1,2,b\n10.499,1,3,c\n10.500,1,4,d\nEND',
        ),
      );
      expect(check.unreachable, hasLength(2));
      expect(check.unreachable.first, startsWith('1 cue event falls before'));
      expect(check.unreachable.last, startsWith('1 cue event falls after'));
    });

    test('a show follows the music to its end, then disarms', () async {
      final script = show(
        const ShowAudio(on: true, file: '002.wav'),
        '#Event Time,Channel,Cue,Description\n'
        '0.000,1,1,a\n1.000,2,1,b\n9.500,1,2,c\n10.500,1,3,late\nEND',
      );
      expect(await master().uploadScript(script), isTrue);
      // Left playing, it must not set the show off part-way through.
      expect(await master().startSoundCheck(box, '002.wav'), isTrue);
      await session.turnKey(true);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(session.demo.box.playing, isTrue);
      expect(
        await master().startChase(boxUid: box, file: '002.wav'),
        isTrue,
        reason: master().status,
      );
      expect(master().elapsedMs, lessThan(1000));
      expect(await master().pauseScript(), isFalse);
      while (master().running || session.busy) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(master().completed, isTrue, reason: master().status);
      expect(master().chaseUnfired, 1, reason: master().status);
      expect(session.demo.modules.any((m) => m.armed), isFalse);
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('the log times each cue by the music, not when it was read', () async {
      final log = ShowLog()..begin(demo: true);
      session.log = log;
      final script = show(
        const ShowAudio(on: true, file: '002.wav', delayMs: 200),
        '#Event Time,Channel,Cue,Description\n'
        '0.500,1,1,a\n3.000,1,2,b\n30.000,1,3,never\nEND',
      );
      expect(await master().uploadScript(script), isTrue);
      await session.turnKey(true);
      final started = DateTime.now();
      expect(
        await master().startChase(
          boxUid: box,
          file: '002.wav',
          audioOffsetMs: 200,
        ),
        isTrue,
        reason: master().status,
      );
      while (master().elapsedMs < 3600) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await master().stopAllAndDisarm();
      final stopped = DateTime.now();
      final fires = log.current!.entries
          .where((e) => e.kind == ShowLogKind.fire)
          .toList();
      expect(fires.map((e) => e.cue), [
        1,
        2,
      ], reason: log.current!.entries.map((e) => e.text).join('\n'));
      int ms(DateTime time) => time.difference(started).inMilliseconds;
      // Fired at 0.7 s and 3.2 s of music, well before the STOP read them.
      expect(ms(fires[0].time), inInclusiveRange(600, 1300));
      expect(
        fires[1].time.difference(fires[0].time).inMilliseconds,
        inInclusiveRange(2300, 2700),
      );
      expect(
        stopped.difference(fires[1].time).inMilliseconds,
        greaterThan(200),
      );
    }, timeout: const Timeout(Duration(seconds: 40)));
  });

  testWidgets('loading a script gets its music ready on the box', (
    tester,
  ) async {
    final saved = SavedShows();
    final session = DemoSession(
      transport: DemoTransport(latency: const Duration(milliseconds: 1)),
    );
    var picked = withMusic('002.wav');
    Future<void> settle() async {
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> load() async {
      await tester.tap(find.text('Load script'));
      await settle();
    }

    unawaited(session.start());
    await settle();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: session,
              builder: (_, _) => ScriptsPanel(
                session: session,
                savedShows: saved,
                pickScript: () async => ScriptSource('July.csv', picked),
              ),
            ),
          ),
        ),
      ),
    );
    await load();
    expect(find.widgetWithText(TextField, '002.wav'), findsOneWidget);
    expect(find.textContaining('002.wav is on the audio box'), findsOneWidget);
    expect(session.demo.box.playing, isFalse);
    expect(saved.audioOf(saved.shows.single)!.track, 2);

    // A corrected file wins over what was saved, but keeps the delay.
    await tester.enterText(find.byKey(const Key('show-audio-delay')), '-40');
    await settle();
    picked = withMusic('001.wav');
    await load();
    expect(find.textContaining('001.wav is on the audio box'), findsOneWidget);
    expect(saved.audioOf(saved.shows.single)!.delayMs, -40);

    // A track typed over it is kept, shown as different, and not checked.
    await tester.enterText(find.byKey(const Key('show-audio-file-name')), '2');
    await settle();
    expect(
      find.text('The script names a different file: 001.wav'),
      findsOneWidget,
    );
    expect(session.master.readyTrack!.track, 1);
    await tester.tap(find.text('Unload'));
    await settle();
    final tile = find.byKey(ValueKey('saved-${saved.shows.single.id}'));
    if (tile.evaluate().isEmpty) {
      await tester.tap(find.text('Saved shows (1)'));
      await settle();
    }
    await tester.tap(tile);
    await settle();
    expect(find.textContaining('002.wav is on the audio box'), findsOneWidget);

    // Any name is asked for; the demo box just hasn't got this one.
    picked = withMusic('Finale.wav');
    await load();
    expect(
      find.textContaining('Finale.wav is not on the audio box'),
      findsWidgets,
    );

    picked = withMusic('finale.mp3');
    await load();
    expect(find.widgetWithText(TextField, 'finale.mp3'), findsOneWidget);
    expect(find.text('Use the full name, ending in .wav'), findsOneWidget);
    expect(find.text('Enter the audio file name.'), findsWidgets);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('the Scripts page sets up and starts a show with music', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 2400);
    addTearDown(tester.view.reset);
    Future<void> settle([int ticks = 30]) async {
      for (var i = 0; i < ticks; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.pumpWidget(const MaterialApp(home: RadioPage(demoMode: true)));
    await settle();
    await tester.tap(find.text('Scripts'));
    await settle(5);
    await tester.tap(find.byKey(const ValueKey('load-demo-show')));
    await settle(5);
    expect(find.byKey(const Key('show-audio-file-name')), findsNothing);
    await tester.tap(find.byKey(const Key('show-audio-on')));
    await settle(5);
    expect(find.text('Start with music'), findsOneWidget);

    final track = find.byKey(const Key('show-audio-file-name'));
    await tester.enterText(track, '9');
    await settle(2);
    await tester.tap(find.text('Check file'));
    await settle();
    expect(
      find.descendant(
        of: find.byKey(const Key('show-audio')),
        matching: find.textContaining('009.wav is not on'),
      ),
      findsOneWidget,
    );
    await tester.enterText(track, '2');
    await settle(2);
    await tester.tap(find.text('Check file'));
    await settle();
    expect(find.textContaining('after the music ends'), findsOneWidget);
    await tester.enterText(track, '1');
    await settle(2);
    await tester.tap(find.text('Sound check'));
    await settle();
    expect(find.textContaining('Playing 001.wav'), findsOneWidget);
    await tester.tap(find.text('Stop sound check'));
    await settle();
    expect(find.textContaining('001.wav is on the audio box'), findsOneWidget);

    await tester.tap(find.text('Send to modules'));
    await settle();
    await tester.tap(find.byKey(const ValueKey('demo-arm-key')));
    await settle();
    await tester.enterText(
      find.byKey(const Key('show-audio-delay')),
      'nonsense',
    );
    await settle(2);
    // The page redraws with every radio reply; typing must survive that.
    await settle();
    expect(find.text('nonsense'), findsOneWidget);
    expect(
      tester
          .widget<EditableText>(
            find.descendant(
              of: find.byKey(const Key('show-audio-delay')),
              matching: find.byType(EditableText),
            ),
          )
          .focusNode
          .hasFocus,
      isTrue,
    );
    final start = find.widgetWithText(FilledButton, 'Start with music');
    expect(tester.widget<FilledButton>(start).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('show-audio-delay')), '0');
    await settle(2);
    expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
    await tester.tap(find.byTooltip('Fire cues 10 ms later'));
    await settle(2);
    expect(find.text('Cues fire 10 ms after the music'), findsOneWidget);
    await tester.tap(find.byTooltip('Fire cues 10 ms earlier'));
    await tester.tap(find.byTooltip('Fire cues 10 ms earlier'));
    await settle(2);
    expect(find.text('Cues fire 10 ms before the music'), findsOneWidget);
    // Moving on from the name fills in the rest of it.
    expect(find.widgetWithText(TextField, '001.wav'), findsOneWidget);
    expect(
      find.textContaining(RegExp(r'\btrack\b', caseSensitive: false)),
      findsNothing,
    );
    await tester.tap(start);
    await settle();
    expect(find.text('RUNNING'), findsOneWidget);
    expect(find.textContaining('Following the music'), findsOneWidget);
    final pause = find.widgetWithText(FilledButton, 'Pause');
    expect(tester.widget<FilledButton>(pause).onPressed, isNull);
    await tester.tap(find.text('STOP ALL & DISARM').last);
    await settle();
    expect(find.text('RUNNING'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
