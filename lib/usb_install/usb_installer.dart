import 'dart:convert';

import '../transport/radio_transport.dart';
import 'board_firmware.dart';
import 'raw_repl.dart';

/// What is on a board plugged in over USB.
class BoardSurvey {
  const BoardSurvey({
    required this.files,
    required this.freeBytes,
    required this.kind,
  });
  final Map<String, int> files;

  /// Null when the board cannot say (its statvfs reports nothing).
  final int? freeBytes;
  final BoardKind kind;
}

typedef InstallFile = ({String name, List<int> bytes});

/// Installs Nightfire firmware on a field module or audio box over USB,
/// through the board's MicroPython raw REPL: the fallback when an OTA update
/// over the radio has failed or left the board unable to answer.
///
/// Each file is written as `<name>.tmp` and checked (size and Adler-32,
/// computed on the board) before anything is replaced, so a cable pulled
/// mid-transfer leaves the old files in place.
class UsbInstaller {
  UsbInstaller(
    this.transport, {
    this.chunkSize = 512,
    this.stopTimeout = const Duration(seconds: 12),
    this.plugInPoll = const Duration(milliseconds: 100),
    this.plugInTimeout = const Duration(minutes: 3),
  });
  final RadioTransport transport;
  final int chunkSize;

  /// How often, and how long, to look for the board while waiting for it
  /// to be unplugged and plugged back in.
  final Duration plugInPoll;
  final Duration plugInTimeout;

  /// The USB device last used. Catching a board at plug-in may find it
  /// under a new id (Android numbers USB devices afresh on each plug-in).
  String? lastDeviceId;

  /// How long to keep sending Ctrl-C to stop the board's program.
  final Duration stopTimeout;

  static const _tmp = '.tmp';

  // Kept short: each exec is a USB round trip.
  static const _survey = '''
import os
r=[]
for n in os.listdir():
 try:r.append((n,os.stat(n)[6]))
 except OSError:pass
s=os.statvfs(os.getcwd())
print(repr((r,s[0]*s[3],s[0]*s[2])))
''';

  static const _checker = '''
def _nf_sum(p):
 a=1;b=0;n=0
 f=open(p,'rb')
 while 1:
  d=f.read(512)
  if not d:break
  n+=len(d)
  for x in d:
   a=(a+x)%65521;b=(b+a)%65521
 f.close()
 return n,(b<<16)|a
''';

  /// Stops the board, reads its files and free space, then lets it restart.
  ///
  /// With [waitForPlugIn], waits for the board to be unplugged and plugged
  /// back in and stops it as it starts; it reports what to do through that
  /// callback. Use it for a board that does not answer while running.
  Future<BoardSurvey> survey(
    String deviceId, {
    void Function(String status)? waitForPlugIn,
  }) => _session(deviceId, waitForPlugIn, (repl) async {
    final survey = await _read(repl);
    await repl.leave();
    return survey;
  });

  /// Writes [files] plus main.py for [firmware] and resets the board.
  /// [progress] gets 0..1 and a status line.
  Future<void> install(
    String deviceId,
    BoardFirmware firmware,
    List<InstallFile> files, {
    void Function(double progress, String status)? progress,
    void Function(String status)? waitForPlugIn,
  }) async {
    final problems = firmware.fileProblems({
      for (final f in files) f.name: f.bytes,
    });
    if (problems.isNotEmpty) throw ReplException(problems.join('. '));
    final all = <InstallFile>[
      ...files,
      (name: 'main.py', bytes: utf8.encode(firmware.bootScript)),
    ];
    final total = all.fold<int>(0, (sum, f) => sum + f.bytes.length);
    void report(int done, String status) =>
        progress?.call(total == 0 ? 1 : done / total, status);

    await _session(deviceId, waitForPlugIn, (repl) async {
      report(0, 'Reading the board…');
      var survey = await _read(repl);
      if (survey.kind == BoardKind.radioBridge) {
        throw ReplException(
          'This is the radio bridge. Update it from Radio bridge above.',
        );
      }
      // The new files sit beside the old until all are checked. If they do
      // not fit, the old copies of those files go first: the board is being
      // repaired, and its old files are what failed.
      final removals = firmware.filesToRemove(all.map((f) => f.name));
      final replaced = {...all.map((f) => f.name), ...removals};
      final needed = total + 8 * 1024;
      // Leftovers of an earlier attempt only take up room.
      await _remove(repl, [
        for (final name in survey.files.keys)
          if (name.endsWith(_tmp)) name,
      ]);
      final free = survey.freeBytes;
      if (free != null && free < needed) {
        report(0, 'Making room on the board…');
        await _remove(repl, [
          for (final name in survey.files.keys)
            if (replaced.contains(name) || name.endsWith(_tmp)) name,
        ]);
        survey = await _read(repl);
        final after = survey.freeBytes ?? 0;
        if (after < needed) {
          throw ReplException(
            'Not enough room on the board: ${after ~/ 1024} KiB free, '
            '${needed ~/ 1024} KiB needed.',
          );
        }
      }

      await repl.exec(_checker);
      try {
        await _writeAll(repl, all, report);
      } on ReplException catch (error) {
        // A full flash: take the half-written copies away again.
        if (!error.message.contains('ENOSPC') &&
            !error.message.contains('Errno 28')) {
          rethrow;
        }
        await _remove(repl, [for (final f in all) '${f.name}$_tmp']);
        throw ReplException(
          'The board ran out of room. The old files are unchanged.',
        );
      }
      report(total, 'Replacing the old files…');
      await _remove(repl, removals);
      // main.py last: until it is replaced the board still boots whatever
      // it booted before.
      final ordered = [
        for (final f in all)
          if (f.name != 'main.py') f.name,
        'main.py',
      ];
      await repl.exec([
        'import os',
        for (final name in ordered) ...[
          'try:os.remove(${_q(name)})',
          'except OSError:pass',
          'os.rename(${_q('$name$_tmp')},${_q(name)})',
        ],
      ].join('\n'));
      report(total, 'Restarting the board…');
      await repl.hardReset();
    });
  }

  /// Writes each file as `<name>.tmp` and checks it on the board.
  Future<void> _writeAll(
    RawRepl repl,
    List<InstallFile> all,
    void Function(int done, String status) report,
  ) async {
    var done = 0;
    for (final file in all) {
      final tmp = '${file.name}$_tmp';
      report(done, 'Writing ${file.name}…');
      await repl.exec("f=open('$tmp','wb')\n");
      for (var at = 0; at < file.bytes.length; at += chunkSize) {
        final end = (at + chunkSize).clamp(0, file.bytes.length);
        await repl.exec(
          'f.write(${pythonBytes(file.bytes.sublist(at, end))})\n',
        );
        report(done + end, 'Writing ${file.name}…');
      }
      await repl.exec('f.close()\n');
      final check = await repl.exec("print(_nf_sum('$tmp'))\n");
      final expected = '(${file.bytes.length}, ${adler32(file.bytes)})';
      if (check.trim() != expected) {
        throw ReplException(
          '${file.name} did not arrive intact (board $check, expected '
          '$expected). The old files are unchanged.',
        );
      }
      done += file.bytes.length;
    }
  }

  Future<T> _session<T>(
    String deviceId,
    void Function(String status)? waitForPlugIn,
    Future<T> Function(RawRepl repl) body,
  ) async {
    final repl = RawRepl(transport);
    if (waitForPlugIn != null) {
      deviceId = await _catchPlugIn(deviceId, waitForPlugIn);
    } else {
      await transport.connect(deviceId);
    }
    lastDeviceId = deviceId;
    try {
      await repl.enter(timeout: stopTimeout);
      return await body(repl);
    } catch (_) {
      // Let the board run again rather than leave it at the raw REPL.
      await repl.leave();
      rethrow;
    } finally {
      await repl.close();
      await transport.disconnect();
    }
  }

  /// Waits for [deviceId] to go and a board to come (back), then opens it
  /// at once: a board that has just started listens to USB before its own
  /// program gets going. Returns the id the board came back under.
  Future<String> _catchPlugIn(
    String deviceId,
    void Function(String status) status,
  ) async {
    final deadline = DateTime.now().add(plugInTimeout);
    Future<Set<String>> ids() async =>
        {for (final d in await transport.devices()) d.id};
    void check() {
      if (DateTime.now().isAfter(deadline)) {
        throw ReplException('No board was plugged in. Try again when ready.');
      }
    }

    var present = await ids();
    if (present.contains(deviceId)) {
      status('Unplug the board now…');
      while ((present = await ids()).contains(deviceId)) {
        check();
        await Future<void>.delayed(plugInPoll);
      }
    }
    status('Plug the board back in now…');
    final others = present;
    String? found;
    while (found == null) {
      check();
      await Future<void>.delayed(plugInPoll);
      final now = await ids();
      found = now.contains(deviceId)
          ? deviceId
          : now.difference(others).firstOrNull;
    }
    status('Catching the board as it starts…');
    // Windows lists the port a moment before it can be opened.
    final openBy = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      try {
        await transport.connect(found);
        return found;
      } catch (_) {
        if (DateTime.now().isAfter(openBy)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  }

  Future<BoardSurvey> _read(RawRepl repl) async {
    final text = await repl.exec(_survey);
    final parsed = parseSurvey(text);
    return BoardSurvey(
      files: parsed.files,
      freeBytes: parsed.free,
      kind: detectBoard(parsed.files.keys),
    );
  }

  Future<void> _remove(RawRepl repl, List<String> names) async {
    if (names.isEmpty) return;
    await repl.exec([
      'import os',
      'for n in (${names.map(_q).join(',')},):',
      ' try:os.remove(n)',
      ' except OSError:pass',
    ].join('\n'));
  }

  static String _q(String name) => "'${name.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'";
}

/// Parses `([('main.py', 17), ...], free, total)` as the board prints it.
/// Free space is null when the board reports a zero-sized filesystem.
({Map<String, int> files, int? free}) parseSurvey(String text) {
  final trimmed = text.trim();
  final space = RegExp(r'\],\s*(\d+)(?:,\s*(\d+))?\)$').firstMatch(trimmed);
  if (!trimmed.startsWith('([') || space == null) {
    throw ReplException('Unexpected reply from the board: $trimmed');
  }
  final files = <String, int>{
    for (final m in RegExp(r"\('([^']*)',\s*(\d+)\)").allMatches(trimmed))
      m[1]!: int.parse(m[2]!),
  };
  final total = space[2] == null ? null : int.parse(space[2]!);
  return (files: files, free: total == 0 ? null : int.parse(space[1]!));
}
