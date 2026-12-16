import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nightfire_controller/main.dart';
import 'package:nightfire_controller/scripts/saved_shows.dart';
import 'package:nightfire_controller/scripts/script_document.dart';
import 'package:nightfire_controller/widgets/scripts_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

String csv(String name, [int cues = 2]) => [
  '#Trigger Channel,#Script Name',
  '1,$name',
  '#Event Time,Channel,Cue,Description',
  for (var cue = 1; cue <= cues; cue++) '$cue.000,1,$cue,Shot',
  'END',
].join('\n');

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  SavedShow? keep(SavedShows shows, String filename, String text) =>
      shows.save(filename, text, ScriptDocument.parse(filename, text));

  group('storage', () {
    late Directory folder;
    setUp(
      () => folder = Directory.systemTemp.createTempSync('nightfire_saved'),
    );
    tearDown(() => folder.deleteSync(recursive: true));

    Future<SavedShows> restart() async {
      final shows = SavedShows(folder);
      await shows.read();
      return shows;
    }

    test('a restart brings the open show back once', () async {
      final text = csv('Été, "finale"');
      keep(await restart(), 'July.csv', text);
      final shows = await restart();
      final show = shows.takeReopened()!;
      expect(show.source, text);
      expect(show.name, contains('Été'));
      expect(show.cues, 2);
      expect(show.lengthMs, 2000);
      expect(shows.takeReopened(), isNull);
    });

    test('nothing comes back after Unload, but the copy stays', () async {
      final first = await restart();
      keep(first, 'July.csv', csv('July'));
      first.setOpen(null);
      final shows = await restart();
      expect(shows.takeReopened(), isNull);
      expect(shows.shows, hasLength(1));
    });

    test('the same filename replaces the copy', () async {
      final shows = await restart();
      keep(shows, 'July.csv', csv('July', 2));
      keep(shows, 'Other.csv', csv('Other'));
      keep(shows, 'July.csv', csv('July', 5));
      final after = (await restart()).shows;
      expect(after, hasLength(2));
      expect(after.first.filename, 'July.csv');
      expect(after.first.cues, 5);
    });

    test('a damaged copy does not hide the others', () async {
      keep(await restart(), 'July.csv', csv('July'));
      File('${folder.path}/1.json').writeAsStringSync('{"show":');
      final shows = await restart();
      expect(shows.shows.single.name, 'July');
      expect(shows.error, isNotNull);
    });

    test('a deleted show is gone and does not reopen', () async {
      final first = await restart();
      first.delete(keep(first, 'July.csv', csv('July'))!);
      final shows = await restart();
      expect(shows.shows, isEmpty);
      expect(shows.takeReopened(), isNull);
    });

    test('a storage failure is reported, not thrown', () {
      final shows = SavedShows(Directory('${folder.path}/missing'));
      expect(keep(shows, 'July.csv', csv('July')), isNull);
      expect(shows.error, isNotNull);
      expect(shows.shows, isEmpty);
    });
  });

  Future<void> show(
    WidgetTester tester,
    SavedShows saved, {
    String picked = '',
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ScriptsPanel(
              key: UniqueKey(),
              session: null,
              savedShows: saved,
              pickScript: () async => ScriptSource('July.csv', picked),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('loading keeps a copy that can be opened and deleted', (
    tester,
  ) async {
    final saved = SavedShows();
    await show(tester, saved, picked: csv('Big July'));
    expect(find.textContaining('Saved shows'), findsNothing);
    await tester.tap(find.text('Load script'));
    await tester.pumpAndSettle();
    expect(saved.shows.single.name, 'Big July');
    expect(find.textContaining('Opened from the copy'), findsNothing);

    await tester.tap(find.text('Unload'));
    await tester.pumpAndSettle();
    expect(find.textContaining('cue events'), findsNothing);
    final tile = find.byKey(ValueKey('saved-${saved.shows.single.id}'));
    if (tile.evaluate().isEmpty) {
      await tester.tap(find.text('Saved shows (1)'));
      await tester.pumpAndSettle();
    }
    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(find.textContaining('2 cue events'), findsOneWidget);
    expect(find.textContaining('Opened from the copy'), findsOneWidget);

    await tester.tap(find.byTooltip('Delete Big July'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(saved.shows, hasLength(1));
    await tester.tap(find.byTooltip('Delete Big July'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(saved.shows, isEmpty);
    // The loaded script itself stays.
    expect(find.textContaining('2 cue events'), findsOneWidget);
  });

  testWidgets('a file with no cues is not kept', (tester) async {
    final saved = SavedShows();
    await show(tester, saved, picked: 'not a script');
    await tester.tap(find.text('Load script'));
    await tester.pumpAndSettle();
    expect(saved.shows, isEmpty);
  });

  testWidgets('the demo show is not kept', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final saved = SavedShows();
    await tester.pumpWidget(
      MaterialApp(home: RadioPage(demoMode: true, savedShows: saved)),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Scripts'));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('load-demo-show')));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Demo show'), findsWidgets);
    expect(saved.shows, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a restart has the show ready without visiting Scripts', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('nightfire_saved');
    addTearDown(() => folder.deleteSync(recursive: true));
    keep(SavedShows(folder), 'July.csv', csv('Big July'));
    final saved = SavedShows(folder);
    await tester.runAsync(saved.read);
    await tester.pumpWidget(
      MaterialApp(home: RadioPage(demoMode: true, savedShows: saved)),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('Checks'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('Big July'), findsWidgets);
    expect(find.textContaining('Not sent yet'), findsOneWidget);
    await tester.tap(find.text('Scripts'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Saved shows (1)'), findsOneWidget);
    expect(find.byTooltip('Delete Big July'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });
}
