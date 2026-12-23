/// What a USB install writes for each kind of Nightfire board. Mirrors the
/// PC installers in the firmware repo (scripts/install/upload_field_module.ps1
/// and upload_audio_box.ps1), so an app install leaves the same files.
library;

import 'dart:convert';

enum BoardKind {
  fieldModule('Field module'),
  audioBox('Audio box'),
  radioBridge('Radio bridge'),
  unknown('Unknown');

  const BoardKind(this.label);
  final String label;

  /// Kinds the app can install over USB.
  static const installable = [fieldModule, audioBox];
}

/// One firmware module the board needs, by name without extension. The
/// picked file may be compiled (.mpy) or source (.py); the other form is
/// removed so an old .py never shadows a new .mpy.
class BoardFirmware {
  const BoardFirmware({
    required this.kind,
    required this.modules,
    required this.bootScript,
    required this.leftovers,
    this.separate = const [],
    this.configModule = 'nrf_node_config',
  });

  final BoardKind kind;
  final List<String> modules;

  /// Written as main.py: it only imports the firmware.
  final String bootScript;

  /// Modules from other firmware (or older layouts) to delete, both forms.
  final List<String> leftovers;

  /// Files firmware from before it was one file has besides [modules]. A set
  /// holds all of them or none.
  final List<String> separate;

  /// Optional. Kept on the board unless a new one is picked.
  final String configModule;

  static BoardFirmware? of(BoardKind kind) => switch (kind) {
    BoardKind.fieldModule => field,
    BoardKind.audioBox => audioBox,
    _ => null,
  };

  // main/field_boot.py. field_main.mpy is one bundle of the field code.
  static const field = BoardFirmware(
    kind: BoardKind.fieldModule,
    modules: ['field_main'],
    bootScript: 'import field_main\n',
    leftovers: [
      'nfcp',
      'module_ota',
      'nrf_module_common',
      'module_link',
      'module_script',
      'module_lcd',
      'shift_register74hc595',
      'analog_mux74hc4051',
      'adc_scaling',
      'field_measurement',
      'lcd1602_i2c',
      'nrf_dummy_main',
      'bridge_radio',
      'field_hardware_test',
      'audio_main',
      'player_link',
    ],
  );

  // audio_box/main/audio_boot.py. From 0.2.7 audio_main.mpy is one bundle of
  // the box's code; before, the radio code it shares came as separate files.
  static const audioBox = BoardFirmware(
    kind: BoardKind.audioBox,
    modules: ['audio_main'],
    separate: [
      'player_link',
      'nfcp',
      'module_ota',
      'nrf_module_common',
      'mesh',
      'module_link',
    ],
    bootScript: 'import audio_main\n\naudio_main.main()\n',
    leftovers: [
      'module_script',
      'module_lcd',
      'lcd1602_i2c',
      'nrf_dummy_main',
      'field_main',
    ],
  );

  /// Checks [names] (picked file names) against this firmware. Returns the
  /// problems; empty means the set is complete and has nothing unexpected.
  List<String> problems(Iterable<String> names) {
    final byModule = <String, List<String>>{};
    final unexpected = <String>[];
    final needed = [
      ...modules,
      if (names.any((name) => separate.contains(moduleName(name))))
        ...separate,
    ];
    for (final name in names) {
      final module = moduleName(name);
      if (module == null ||
          (!needed.contains(module) && module != configModule)) {
        unexpected.add(name);
      } else {
        byModule.putIfAbsent(module, () => []).add(name);
      }
    }
    return [
      for (final module in needed)
        if (!byModule.containsKey(module)) 'Missing $module.mpy',
      for (final entry in byModule.entries)
        if (entry.value.length > 1)
          'Pick one of ${entry.value.join(' and ')}',
      if (unexpected.isNotEmpty)
        'Not ${kind.label.toLowerCase()} firmware: ${unexpected.join(', ')}',
    ];
  }

  /// [problems], and whether an audio_main that comes alone is all of the
  /// audio box's firmware.
  List<String> fileProblems(Map<String, List<int>> files) {
    final main = files.entries
        .where((file) => moduleName(file.key) == 'audio_main')
        .firstOrNull;
    return [
      ...problems(files.keys),
      if (kind == BoardKind.audioBox &&
          main != null &&
          !files.keys.any((name) => separate.contains(moduleName(name))) &&
          !isWholeAudioFirmware(main.value))
        '${main.key} is not complete: it needs the other files of its version',
    ];
  }

  /// Files to delete before the new ones go in: every leftover and every
  /// form of a module that the new files do not keep.
  List<String> filesToRemove(Iterable<String> installing) {
    final keep = installing.toSet();
    final config = installing.any((name) => moduleName(name) == configModule);
    return [
      for (final module in [
        ...modules,
        ...separate,
        ...leftovers,
        if (config) configModule,
      ])
        for (final ext in const ['.py', '.mpy'])
          if (!keep.contains('$module$ext')) '$module$ext',
    ];
  }
}

/// Whether [bytes], an audio_main file, hold all of the audio box's firmware.
/// Without this mark (put there by build_field_mpy_bundle.py) it needs the
/// files in [BoardFirmware.separate] next to it, of the same version.
bool isWholeAudioFirmware(List<int> bytes) =>
    latin1.decode(bytes).contains('nightfire-audio-bundle');

/// `field_main.mpy` -> `field_main`; null for anything but .py / .mpy, and
/// for main.py, which the installer writes itself.
String? moduleName(String fileName) {
  final match = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*)\.(py|mpy)$').firstMatch(
    fileName,
  );
  if (match == null || match[1] == 'main' || match[1] == 'boot') return null;
  return match[1];
}

/// Works out the board from the files on it. A board whose install failed
/// part way may have none of these; the user then picks the kind.
BoardKind detectBoard(Iterable<String> files) {
  final names = {for (final f in files) moduleName(f) ?? f};
  if (names.contains('usb_master_bundle') ||
      names.contains('nrf_usb_monitor_main') ||
      names.contains('usb_master_control')) {
    return BoardKind.radioBridge;
  }
  if (names.contains('audio_main')) return BoardKind.audioBox;
  if (names.contains('field_main')) return BoardKind.fieldModule;
  return BoardKind.unknown;
}
