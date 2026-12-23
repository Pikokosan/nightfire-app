import '../log/show_log.dart';
import '../scripts/script_document.dart';
import '../settings/battery_settings.dart';
import 'field_module.dart';
import 'radio_session.dart';
import 'show_audio_check.dart';
import 'system_arm_status.dart';

/// How one line of the checklist stands. [waiting] means an earlier line has
/// to pass first; it stops a GO just like [blocked].
enum CheckState { pass, caution, blocked, waiting }

/// [live] is used once modules are armed or a show is under way: the modules
/// can't be queried then, so the checklist no longer says GO or NO-GO.
enum ShowVerdict { go, caution, noGo, live }

/// Something the operator has to look at, and the module it concerns.
class CheckProblem {
  const CheckProblem(this.text, {this.blocking = true, this.focus});
  final String text;
  final bool blocking;
  final ModuleFocus? focus;
}

class CheckItem {
  const CheckItem(
    this.title,
    this.state,
    this.summary, [
    this.problems = const [],
  ]);
  final String title;
  final CheckState state;
  final String summary;
  final List<CheckProblem> problems;

  bool get stopsShow =>
      state == CheckState.blocked || state == CheckState.waiting;

  /// Blocked if any problem blocks, otherwise a caution, otherwise a pass.
  factory CheckItem.from(
    String title,
    List<CheckProblem> problems, {
    required String pass,
    String? failed,
  }) {
    final state = problems.any((p) => p.blocking)
        ? CheckState.blocked
        : problems.isNotEmpty
        ? CheckState.caution
        : CheckState.pass;
    return CheckItem(
      title,
      state,
      state == CheckState.blocked ? failed ?? pass : pass,
      problems,
    );
  }
}

/// The pre-show go/no-go list. It only reads what the app already knows: it
/// sends nothing, and it neither arms nor unlocks anything.
class ShowChecklist {
  const ShowChecklist(this.verdict, this.items);
  final ShowVerdict verdict;
  final List<CheckItem> items;

  /// Saved continuity never expires elsewhere in the app; here an old reading
  /// does not count, because an igniter can come loose after it was taken.
  static const maxReadingAge = Duration(minutes: 10);

  /// Same limits as the battery and signal colours on the Modules page.
  static const lowBattery = 0.2, fairBattery = 0.5;
  static const weakSignalDbm = -85;

  int get stopping => items.where((item) => item.stopsShow).length;
  int get cautions =>
      items.where((item) => item.state == CheckState.caution).length;

  String get label => switch (verdict) {
    ShowVerdict.go => 'GO',
    ShowVerdict.caution => 'GO WITH CAUTION',
    ShowVerdict.noGo => 'NO-GO',
    ShowVerdict.live => 'IN PROGRESS',
  };

  String get detail => switch (verdict) {
    ShowVerdict.go => 'Every check passed.',
    ShowVerdict.caution =>
      'Nothing is blocking. ${_count(cautions, 'item')} to look at first.',
    ShowVerdict.noGo => '${_count(stopping, 'check')} not passed.',
    ShowVerdict.live =>
      'Modules are armed or a show is under way. Modules can\'t be checked '
          'until everything is disarmed.',
  };

  static String _count(int count, String noun) =>
      '$count $noun${count == 1 ? '' : 's'}';

  /// [arming] is for the moment modules are armed, when the key belongs on
  /// ARM.
  static ShowChecklist check(
    RadioSession? session,
    ScriptDocument? script,
    BatterySettings batteries, {
    DateTime? now,
    bool arming = false,
  }) {
    if (session != null && session.ready) {
      final master = session.master;
      if (master.armed.isNotEmpty ||
          master.running ||
          master.paused ||
          master.stepping) {
        return const ShowChecklist(ShowVerdict.live, []);
      }
    }
    final clock = now ?? DateTime.now();
    final radio = _radio(session);
    final radioOk = radio.state == CheckState.pass;
    final scriptItem = _script(script);
    final scriptOk = scriptItem.state == CheckState.pass;

    final items = <CheckItem>[
      radio,
      radioOk
          ? _armSwitch(session!, arming)
          : const CheckItem(
              'Arm switch',
              CheckState.waiting,
              'Needs the radio',
            ),
      scriptItem,
      if (script != null && session != null) ?_positions(session, script),
      if (script != null && script.audio.on)
        radioOk
            ? _audio(session!, script)
            : const CheckItem('Audio', CheckState.waiting, 'Needs the radio'),
    ];

    if (!radioOk || !scriptOk) {
      final needs = !radioOk && !scriptOk
          ? 'Needs the radio and a script'
          : !radioOk
          ? 'Needs the radio'
          : 'Needs a script without errors';
      for (final title in _moduleTitles) {
        items.add(CheckItem(title, CheckState.waiting, needs));
      }
    } else {
      // Held cues are not part of the show: their modules and wiring don't
      // stop it.
      final active = _withoutHeld(session!, script!);
      final (modulesItem, modules) = _modules(session, active);
      items.add(modulesItem);
      if (modules.isEmpty) {
        for (final title in _moduleTitles.skip(1)) {
          items.add(
            CheckItem(title, CheckState.waiting, 'Needs the script\'s modules'),
          );
        }
      } else {
        items
          ..add(_batteries(modules, batteries, clock))
          ..add(_signal(modules))
          ..add(_continuity(session, active, modules, clock, script))
          ..add(_upload(session, script, modules));
      }
    }
    final verdict = items.any((item) => item.stopsShow)
        ? ShowVerdict.noGo
        : items.any((item) => item.state == CheckState.caution)
        ? ShowVerdict.caution
        : ShowVerdict.go;
    return ShowChecklist(verdict, items);
  }

  static const _moduleTitles = [
    'Modules',
    'Batteries',
    'Signal',
    'Continuity',
    'Script on modules',
  ];

  static CheckItem _radio(RadioSession? session) {
    const title = 'Radio';
    if (session == null || !session.ready) {
      return const CheckItem(title, CheckState.blocked, 'Not connected');
    }
    final firmware = session.values['Firmware'];
    if (!session.master.supported) {
      return CheckItem(
        title,
        CheckState.blocked,
        'Firmware ${firmware ?? 'unknown'} can\'t run a show',
      );
    }
    if (session.heartbeatMisses > 0) {
      return const CheckItem(
        title,
        CheckState.blocked,
        'Missed its last heartbeat reply',
      );
    }
    return CheckItem(title, CheckState.pass, 'Connected • $firmware');
  }

  static CheckItem _armSwitch(RadioSession session, bool arming) {
    const title = 'Arm switch';
    final status = session.interfaceStatus;
    if (status == null) {
      return const CheckItem(
        title,
        CheckState.blocked,
        'No reading from the radio yet',
      );
    }
    final system = SystemArmStatus.from(session);
    if (system.level == SystemArmLevel.error) {
      return CheckItem(title, CheckState.blocked, system.error ?? system.label);
    }
    if (status.switchPin != null && status.switchPosition == 2) {
      if (arming && !session.armKeyLockout) {
        return const CheckItem(title, CheckState.pass, 'Key is on ARM');
      }
      return const CheckItem(
        title,
        CheckState.caution,
        'Key is on ARM. Keep it on SAFE until you are ready to arm',
      );
    }
    if (system.error case final error?) {
      return CheckItem(title, CheckState.caution, error);
    }
    return CheckItem(
      title,
      CheckState.pass,
      status.switchPin == null ? 'This radio has no ARM key' : 'Key is on SAFE',
    );
  }

  static CheckItem _script(ScriptDocument? script) {
    const title = 'Script';
    if (script == null) {
      return const CheckItem(title, CheckState.blocked, 'No script loaded');
    }
    final problems = [
      for (final finding in script.findings.where((f) => f.error))
        CheckProblem(finding.text),
      if (script.events.isEmpty) const CheckProblem('It has no cue events.'),
      if (script.auxiliaryCount != 0)
        CheckProblem(
          '${_count(script.auxiliaryCount, 'auxiliary/DMX row')} can\'t be '
          'sent to modules.',
        ),
    ];
    return CheckItem.from(
      title,
      problems,
      pass: '${script.name} • ${_count(script.events.length, 'cue event')}',
      failed: '${script.name} has errors',
    );
  }

  static ScriptDocument _withoutHeld(
    RadioSession session,
    ScriptDocument script,
  ) => ScriptDocument(
    script.filename,
    script.name,
    script.events.where((e) => !session.master.isHeld(e)).toList(),
    script.findings,
    script.auxiliaryCount,
  );

  /// Only listed while a position in this script is held.
  static CheckItem? _positions(RadioSession session, ScriptDocument script) {
    const title = 'Held positions';
    final held = MasterController.positionsOf(script).where(
      (p) => session.master.held.contains(MasterController.positionKey(p.name)),
    );
    if (held.isEmpty) return null;
    if (script.events.every(session.master.isHeld)) {
      return const CheckItem(
        title,
        CheckState.blocked,
        'Every position is held',
      );
    }
    final text = held
        .map((p) => '${p.name} (${_count(p.cues, 'cue')})')
        .join(', ');
    return CheckItem(title, CheckState.caution, '$text will not fire');
  }

  /// Only listed for a show that follows the music.
  static CheckItem _audio(RadioSession session, ScriptDocument script) {
    const title = 'Audio';
    final audio = ShowAudioCheck(session, script);
    final box = audio.box;
    final focus = box == null ? null : ModuleFocus(uid: box.uid);
    final blocked = audio.blocked;
    final rssi = box?.rssi;
    final length = audio.trackMs;
    return CheckItem.from(
      title,
      [
        if (blocked != null) CheckProblem(blocked),
        for (final text in audio.unreachable) CheckProblem(text),
        if (audio.silent)
          CheckProblem(
            'Audio box ${box!.id} has no player fitted, so it makes no sound.',
            blocking: false,
            focus: focus,
          ),
        if (box?.lastDeliveryFailed == true)
          CheckProblem(
            'Audio box ${box!.id}: the last message to it was not delivered',
            blocking: false,
            focus: focus,
          )
        else if (rssi != null && rssi < weakSignalDbm)
          CheckProblem(
            'Audio box ${box!.id}: weak signal, $rssi dBm',
            blocking: false,
            focus: focus,
          ),
      ],
      pass:
          '${script.audio.file ?? ''}'
          '${length == null ? '' : ' • ${ScriptEvent.clock(length)}'}',
      failed: 'Not ready to follow the music',
    );
  }

  /// The script's groups matched to modules; only a single module that
  /// answered the latest scan counts.
  static (CheckItem, List<FieldModule>) _modules(
    RadioSession session,
    ScriptDocument script,
  ) {
    final groups = script.events.map((e) => e.channel).toSet().toList()..sort();
    final found = <FieldModule>[];
    final problems = <CheckProblem>[];
    for (final group in groups) {
      final matches = session.fieldModules.where((m) => m.group == group);
      final seen = matches.where((m) => m.seenInScan).toList();
      if (seen.length != 1) {
        problems.add(
          CheckProblem(
            seen.length > 1
                ? 'Group $group is set on ${seen.map((m) => m.id).join(' and ')}.'
                : matches.isEmpty
                ? 'Group $group: no module found.'
                : 'Group $group: ${matches.map((m) => m.id).join(', ')} did '
                      'not answer the last scan.',
            focus: ModuleFocus(group: group),
          ),
        );
        continue;
      }
      final module = seen.single;
      found.add(module);
      final focus = ModuleFocus(uid: module.uid);
      if (module.error != null) {
        problems.add(
          CheckProblem(
            '${_name(module)}: last check failed. ${module.error}',
            focus: focus,
          ),
        );
      } else if (module.outputStatus?.startupFault == true) {
        problems.add(
          CheckProblem(
            '${_name(module)}: reports an output fault.',
            focus: focus,
          ),
        );
      }
    }
    final summary =
        '${found.length} of ${_count(groups.length, 'module')} found';
    return (CheckItem.from('Modules', problems, pass: summary), found);
  }

  static CheckItem _batteries(
    List<FieldModule> modules,
    BatterySettings settings,
    DateTime now,
  ) {
    final problems = <CheckProblem>[];
    for (final module in modules) {
      final reading = settings.read(module.info);
      final level = reading.level;
      final text = level == null
          ? ''
          : '${(level * 100).round()}% • '
                '${(reading.millivolts! / 1000).toStringAsFixed(2)} V • ';
      final problem = level == null
          ? 'no battery reading'
          : level <= lowBattery
          ? 'too low'
          : level <= fairBattery
          ? 'getting low'
          : _stale(module.infoAt, now)
          ? 'read ${_age(module.infoAt, now)}'
          : null;
      if (problem == null) continue;
      problems.add(
        CheckProblem(
          '${_name(module)}: $text$problem',
          blocking: level != null && level <= lowBattery,
          focus: ModuleFocus(uid: module.uid),
        ),
      );
    }
    return CheckItem.from(
      'Batteries',
      problems,
      pass: problems.isEmpty ? 'All above 50%' : 'Worth a look',
      failed: 'Charge or swap before the show',
    );
  }

  static CheckItem _signal(List<FieldModule> modules) {
    final problems = <CheckProblem>[];
    for (final module in modules) {
      final rssi = module.rssi;
      final problem = module.lastDeliveryFailed
          ? 'the last message to it was not delivered'
          : rssi == null
          ? 'no signal reading'
          : rssi < weakSignalDbm
          ? 'weak, $rssi dBm'
          : null;
      if (problem == null) continue;
      problems.add(
        CheckProblem(
          '${_name(module)}: $problem',
          blocking: false,
          focus: ModuleFocus(uid: module.uid),
        ),
      );
    }
    final readings = modules.map((m) => m.rssi).nonNulls;
    return CheckItem.from(
      'Signal',
      problems,
      pass: readings.isEmpty
          ? 'No readings'
          : 'Weakest ${readings.reduce((a, b) => a < b ? a : b)} dBm',
    );
  }

  static CheckItem _continuity(
    RadioSession session,
    ScriptDocument script,
    List<FieldModule> modules,
    DateTime now,
    ScriptDocument whole,
  ) {
    // The Scripts page's own cue check, plus an age limit on the readings.
    final report = ScriptReport.check(
      script,
      session.fieldModules,
      radioReady: true,
      now: now,
    );
    final byId = {for (final module in modules) module.id: module};
    final bad = <(FieldModule, String), Set<int>>{};
    final all = <(int, int)>{};
    final good = <(int, int)>{};
    for (final row in report.events) {
      final cue = (row.event.channel, row.event.cue);
      all.add(cue);
      final module = byId[row.moduleId];
      // Cues of a missing module are reported under Modules.
      if (module == null) continue;
      final problem = row.status != 'Connected'
          ? _shortStatus(row.status)
          : _stale(row.measuredAt, now)
          ? 'last read ${_age(row.measuredAt, now)}'
          : null;
      if (problem == null) {
        good.add(cue);
      } else {
        bad.putIfAbsent((module, problem), () => {}).add(row.event.cue);
      }
    }
    final unused = <int, Set<int>>{};
    for (final finding in report.findings) {
      if (!finding.error &&
          finding.moduleUid != null &&
          finding.cue != null &&
          !whole.usesCue(
            session.modules[finding.moduleUid]!.group,
            finding.cue!,
          )) {
        unused.putIfAbsent(finding.moduleUid!, () => {}).add(finding.cue!);
      }
    }
    final problems = [
      for (final MapEntry(key: (module, problem), value: cues) in bad.entries)
        CheckProblem(
          '${_name(module)}, ${cueList(cues)}: $problem',
          focus: ModuleFocus(
            uid: module.uid,
            cue: cues.length == 1 ? cues.single : null,
          ),
        ),
      for (final MapEntry(key: uid, value: cues) in unused.entries)
        CheckProblem(
          '${_name(session.modules[uid]!)}, ${cueList(cues)}: connected but '
          'not in this script',
          blocking: false,
          focus: ModuleFocus(uid: uid),
        ),
    ];
    final summary = '${good.length} of ${_count(all.length, 'cue')} ready';
    // Cues on a missing module have no line here but still can't pass.
    return good.length < all.length
        ? CheckItem('Continuity', CheckState.blocked, summary, problems)
        : CheckItem.from('Continuity', problems, pass: summary);
  }

  static CheckItem _upload(
    RadioSession session,
    ScriptDocument script,
    List<FieldModule> modules,
  ) {
    const title = 'Script on modules';
    final master = session.master;
    final id = master.scriptId;
    if (!identical(master.document, script) ||
        master.uploaded.isEmpty ||
        id == null) {
      return const CheckItem(
        title,
        CheckState.blocked,
        'Not sent yet. Use Send to modules on the Scripts page',
      );
    }
    if (master.resend) {
      return const CheckItem(
        title,
        CheckState.blocked,
        'Held positions have changed. Send the script again',
      );
    }
    final idField = 'id=${id.toRadixString(16).padLeft(4, '0')}';
    final problems = <CheckProblem>[];
    for (final module in modules) {
      // The same readback the upload checks, as of the latest scan: a module
      // that restarted since has lost the script.
      final entries = master.uploaded[module.uid];
      final fields = (module.info['Script'] ?? '').toLowerCase().split(
        RegExp(r'\s+'),
      );
      if (entries != null &&
          fields.contains(idField) &&
          fields.contains('entries=${entries.length}')) {
        continue;
      }
      problems.add(
        CheckProblem(
          '${_name(module)}: does not hold this script. Send it again.',
          focus: ModuleFocus(uid: module.uid),
        ),
      );
    }
    final wanted = modules.map((m) => m.uid).toSet();
    for (final uid in master.uploaded.keys.where((u) => !wanted.contains(u))) {
      problems.add(
        CheckProblem(
          '${session.modules[uid]?.id ?? uid}: was sent this script but is not '
          'one of its modules now. Send the script again.',
          focus: ModuleFocus(uid: uid),
        ),
      );
    }
    return CheckItem.from(
      title,
      problems,
      pass: 'Confirmed on ${_count(modules.length, 'module')}',
      failed: 'Not confirmed on every module',
    );
  }

  static String _name(FieldModule module) =>
      'Group ${module.group} (${module.id})';

  /// "Open: Open circuit" becomes "open"; statuses whose reason follows the
  /// colon are kept whole.
  static String _shortStatus(String status) {
    final keep =
        status.startsWith('Module query failed') ||
        status.startsWith('Measurement warning');
    final text = keep ? status : status.split(':').first;
    return text[0].toLowerCase() + text.substring(1);
  }

  static bool _stale(DateTime? at, DateTime now) =>
      at == null || now.difference(at) > maxReadingAge;

  static String _age(DateTime? at, DateTime now) {
    if (at == null) return 'at an unknown time';
    final minutes = now.difference(at).inMinutes;
    return minutes < 120 ? '$minutes min ago' : '${minutes ~/ 60} h ago';
  }
}
