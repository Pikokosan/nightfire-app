import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../controller/radio_session.dart';
import '../protocol/bridge_codec.dart';
import '../usb_install/board_firmware.dart';
import '../usb_install/firmware_package.dart';
import 'usb_install_panel.dart';

typedef PickedFile = ({String name, List<int> bytes});

/// Opens the platform file picker. Replaced in tests.
typedef FirmwarePicker = Future<List<PickedFile>> Function({bool multiple});

Future<List<PickedFile>> pickFirmwareFiles({bool multiple = false}) async {
  final files = multiple
      ? await openFiles()
      : [?await openFile()];
  final picked = <PickedFile>[];
  for (final file in files) {
    final length = await file.length();
    final bytes = length <= FirmwarePackage.maxBytes
        ? await file.readAsBytes()
        : const <int>[];
    if (length > 256 * 1024 && !FirmwarePackage.looksLike(bytes)) {
      throw FormatException('${file.name} is larger than 256 KiB');
    }
    picked.add((name: restorePickedName(file.name), bytes: bytes));
  }
  return picked;
}

/// Android's picker copies a file whose type it does not know (.mpy) under a
/// MIME-derived name, so usb_master_bundle.mpy arrives as
/// usb_master_bundle.bin. MicroPython only imports .py and .mpy, so a .bin is
/// a renamed compiled module.
String restorePickedName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || name.substring(dot).toLowerCase() != '.bin') return name;
  return '${name.substring(0, dot)}.mpy';
}

/// Firmware updates for the USB radio bridge, the field modules and the audio
/// box.
class FirmwarePanel extends StatefulWidget {
  const FirmwarePanel({
    super.key,
    required this.session,
    this.pick = pickFirmwareFiles,
    this.onPickingFile,
  });
  final RadioSession session;
  final FirmwarePicker pick;
  final ValueChanged<bool>? onPickingFile;

  @override
  State<FirmwarePanel> createState() => _FirmwarePanelState();
}

class _FirmwarePanelState extends State<FirmwarePanel> {
  final _bridgeFiles = <String, List<int>>{};
  PickedFile? _moduleFile;

  /// audio_main.mpy holding all of the box's firmware.
  PickedFile? _audioFile;
  FirmwarePackage? _package;
  String _target = 'field_main.mpy';
  final _selected = <int>{};

  Future<List<PickedFile>> _pick({bool multiple = false}) async {
    widget.onPickingFile?.call(true);
    try {
      return await widget.pick(multiple: multiple);
    } finally {
      widget.onPickingFile?.call(false);
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(
          SnackBar(
            content: Text(error is FormatException ? error.message : '$error'),
          ),
        );
      }
    }
  }

  Future<void> _openPackage() async {
    final files = await _pick();
    if (files.isEmpty || !mounted) return;
    _usePackage(files.single.bytes);
  }

  /// Makes the package's firmware what every part of this page installs, and
  /// ticks the field modules that run another version. Installs nothing.
  void _usePackage(List<int> bytes) {
    final package = FirmwarePackage.read(bytes);
    final radio = package.boards[BoardKind.radioBridge];
    final field = package.boards[BoardKind.fieldModule];
    setState(() {
      _package = package;
      _bridgeFiles
        ..clear()
        ..addAll(radio?.files ?? const {});
      final file = field?.files.entries.single;
      _moduleFile = file == null ? null : (name: file.key, bytes: file.value);
      _target = file?.key ?? 'field_main.mpy';
      final audio = package.boards[BoardKind.audioBox]?.files.entries;
      // Older packages have it as several files, which only USB can install.
      _audioFile = audio?.length == 1
          ? (name: audio!.single.key, bytes: audio.single.value)
          : null;
      _selected.clear();
      if (field != null) _selected.addAll(_outdated(field.version));
    });
  }

  /// The field modules known to run something other than [version].
  Iterable<int> _outdated(String version) => [
    for (final module in widget.session.fieldModules)
      if (module.info['Firmware'] case final installed?
          when installed != version)
        module.uid,
  ];

  /// What the package holds for [kind], next to what is installed.
  String _compared(BoardKind kind, String version) {
    final session = widget.session;
    switch (kind) {
      case BoardKind.radioBridge:
        final installed = session.values['Firmware'];
        return installed == null
            ? 'radio not connected'
            : installed == version
            ? 'installed'
            : 'the radio has $installed';
      case BoardKind.fieldModule:
        final modules = session.fieldModules.length;
        final outdated = _outdated(version).length;
        return modules == 0
            ? 'no modules found yet'
            : outdated == 0
            ? 'no modules to update'
            : '$outdated of $modules to update';
      default:
        if (_audioFile == null) return 'install it with USB install below';
        final boxes = session.audioBoxes;
        final outdated = boxes.where((b) => b.info['Firmware'] != version);
        return boxes.isEmpty
            ? 'no audio box found yet'
            : outdated.isEmpty
            ? 'installed'
            : 'the audio box has '
                  '${outdated.first.info['Firmware'] ?? 'an unknown version'}';
    }
  }

  Future<void> _chooseBridgeFiles() async {
    final files = await _pick(multiple: true);
    if (files.isEmpty || !mounted) return;
    if (files.length == 1 && FirmwarePackage.looksLike(files.single.bytes)) {
      return _usePackage(files.single.bytes);
    }
    final rejected = [
      for (final file in files)
        if (!bridgeFirmwareFiles.contains(file.name)) file.name,
    ];
    if (rejected.isNotEmpty) {
      throw FormatException(
        'Not radio firmware: ${rejected.join(', ')}. '
        'Choose files from dist/android/usb-master-bundle.',
      );
    }
    setState(() {
      _bridgeFiles
        ..clear()
        ..addEntries(files.map((f) => MapEntry(f.name, f.bytes)));
    });
  }

  Future<void> _chooseModuleFile() async {
    final files = await _pick();
    if (files.isEmpty || !mounted) return;
    if (FirmwarePackage.looksLike(files.single.bytes)) {
      return _usePackage(files.single.bytes);
    }
    if (moduleName(files.single.name) == 'audio_main') {
      throw const FormatException(
        'This is audio box firmware. Choose it under Audio box.',
      );
    }
    setState(() {
      _moduleFile = files.single;
      _target = files.single.name;
    });
  }

  Future<void> _chooseAudioFile() async {
    final files = await _pick();
    if (files.isEmpty || !mounted) return;
    final file = files.single;
    if (FirmwarePackage.looksLike(file.bytes)) return _usePackage(file.bytes);
    if (moduleName(file.name) != 'audio_main' ||
        !isWholeAudioFirmware(file.bytes)) {
      throw FormatException(
        '${file.name} is not complete audio box firmware. Choose '
        'audio_main.mpy version 0.2.7 or later, or a .nfw package.',
      );
    }
    setState(() => _audioFile = file);
  }

  Widget _audioBoxCard(ThemeData theme, bool idle, Widget? progress) {
    final session = widget.session;
    final master = session.master;
    final file = _audioFile;
    final boxes = session.audioBoxes.toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Audio box', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: session.busy ? null : () => _run(_chooseAudioFile),
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Choose audio box firmware'),
                ),
                if (file != null)
                  Text('${file.name} (${_size(file.bytes.length)})'),
              ],
            ),
            const SizedBox(height: 8),
            if (boxes.isEmpty)
              const Text('Discover modules in Modules to find the audio box.'),
            for (final box in boxes) ...[
              Text(
                [
                  box.id,
                  'Firmware ${box.info['Firmware'] ?? 'unknown'}',
                  ?master.firmwareResults[box.uid],
                ].join(' • '),
                style: TextStyle(
                  color:
                      master.firmwareResults[box.uid]?.startsWith('Failed') ==
                          true
                      ? Colors.red.shade300
                      : null,
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: idle && file != null
                    ? () => _run(() async {
                        await master.updateModuleFirmware(
                          [box.uid],
                          file.name,
                          file.bytes,
                        );
                      })
                    : null,
                icon: const Icon(Icons.system_update_alt),
                label: const Text('Update audio box'),
              ),
              const SizedBox(height: 8),
            ],
            if (progress != null) ...[
              progress,
              OutlinedButton.icon(
                onPressed: master.cancelUpdate,
                icon: const Icon(Icons.cancel),
                label: const Text('Cancel'),
              ),
            ],
            Text(
              'Updated over the radio, and only while no music plays. The box '
              'checks the whole file before replacing its firmware, then '
              'restarts. Its settings are kept, and a cancelled or failed '
              'transfer leaves the old firmware. The player inside the box '
              '(ESP32) is separate and is not updated.',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  // A dialog rather than an always-mounted TextField: this page stays built
  // in the navigation stack, and EditableText listens to app lifecycle.
  Future<void> _changeTarget() async {
    final controller = TextEditingController(text: _target);
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Install as'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'File name on the module',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Apply'),
          ),
        ],
      ),
    );
    if (value != null && value.isNotEmpty && mounted) {
      setState(() => _target = value);
    }
  }

  String _size(int bytes) => bytes >= 1024
      ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
      : '$bytes bytes';

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final master = session.master;
    final idle =
        master.available &&
        master.armed.isEmpty &&
        !master.running &&
        !master.stepping;
    final updating = session.busy && master.updateProgress != null;
    final updatingBox = updating && master.status.contains('audio box');
    final modules = session.fieldModules
        .where((module) => MasterController.takesFile(module, _target))
        .toList()
      ..sort((a, b) => a.group.compareTo(b.group));
    _selected.retainAll({for (final module in modules) module.uid});
    final bundle = _bridgeFiles['usb_master_bundle.mpy'];
    final newVersion = bundle == null ? null : embeddedBridgeVersion(bundle);
    final theme = Theme.of(context);

    Widget progress() => Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(value: master.updateProgress),
          const SizedBox(height: 4),
          Text(master.status),
        ],
      ),
    );

    final stateNote = !session.ready
        ? 'Connect the radio in Radio first to update over the air. A '
              'board plugged in over USB can be repaired in USB install below.'
        : !master.supported
        ? 'Firmware updates need usb-master-0.4 bridge firmware.'
        : master.armed.isNotEmpty || master.running || master.stepping
        ? 'Disarm all modules before updating firmware.'
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (stateNote != null)
          Card(
            color: theme.colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(stateNote),
            ),
          ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Firmware package', style: theme.textTheme.titleLarge),
                const SizedBox(height: 4),
                const Text(
                  'One .nfw file with the firmware for the radio, the field '
                  'modules and the audio box. Opening it installs nothing: '
                  'it fills in the parts below.',
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: session.busy ? null : () => _run(_openPackage),
                  icon: const Icon(Icons.inventory_2_outlined),
                  label: const Text('Open package'),
                ),
                if (_package case final package?) ...[
                  const SizedBox(height: 8),
                  Text(package.name, style: theme.textTheme.titleMedium),
                  for (final MapEntry(key: kind, value: board)
                      in package.boards.entries)
                    Text(
                      '• ${kind.label}: ${board.version} '
                      '(${_compared(kind, board.version)})',
                    ),
                ],
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Radio bridge', style: theme.textTheme.titleLarge),
                const SizedBox(height: 4),
                Text(
                  'Installed: ${session.values['Firmware'] ?? 'not connected'}',
                ),
                const SizedBox(height: 8),
                const Text(
                  'Open a package above, or choose main.py and '
                  'usb_master_bundle.mpy. Network, channel and LED settings '
                  'on the radio are kept.',
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: session.busy
                          ? null
                          : () => _run(_chooseBridgeFiles),
                      icon: const Icon(Icons.folder_open),
                      label: const Text('Choose radio files'),
                    ),
                    FilledButton.icon(
                      onPressed: idle && _bridgeFiles.isNotEmpty
                          ? () => _run(() async {
                              await master.updateBridgeFirmware(
                                Map.of(_bridgeFiles),
                              );
                            })
                          : null,
                      icon: const Icon(Icons.system_update_alt),
                      label: const Text('Install on radio'),
                    ),
                  ],
                ),
                for (final entry in _bridgeFiles.entries)
                  Text('• ${entry.key} (${_size(entry.value.length)})'),
                if (newVersion != null) Text('New version: $newVersion'),
                if (updating && master.status.startsWith('Radio update'))
                  progress(),
                if (master.bridgeUpdateResult != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    master.bridgeUpdateResult!,
                    style: TextStyle(
                      color: master.bridgeUpdateResult!.startsWith('Radio updated')
                          ? Colors.lightGreen
                          : Colors.amber,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  'The radio restarts after installing. If the new firmware '
                  'cannot connect to this app, the radio puts the previous '
                  'version back the next time it powers up.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Field modules', style: theme.textTheme.titleLarge),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: session.busy
                          ? null
                          : () => _run(_chooseModuleFile),
                      icon: const Icon(Icons.folder_open),
                      label: const Text('Choose module firmware'),
                    ),
                    if (_moduleFile != null)
                      Text(
                        '${_moduleFile!.name} '
                        '(${_size(_moduleFile!.bytes.length)})',
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Flexible(child: Text('Install as: $_target')),
                    TextButton(
                      onPressed: session.busy ? null : _changeTarget,
                      child: const Text('Change'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (modules.isEmpty)
                  Text(
                    session.fieldModules.isEmpty
                        ? 'Discover modules in Modules to update them.'
                        : 'No board that uses $_target was found.',
                  )
                else ...[
                  Row(
                    children: [
                      TextButton(
                        onPressed: session.busy
                            ? null
                            : () => setState(() {
                                _selected.length == modules.length
                                    ? _selected.clear()
                                    : _selected.addAll(
                                        modules.map((m) => m.uid),
                                      );
                              }),
                        child: Text(
                          _selected.length == modules.length
                              ? 'Select none'
                              : 'Select all',
                        ),
                      ),
                    ],
                  ),
                  for (final module in modules)
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _selected.contains(module.uid),
                      onChanged: session.busy
                          ? null
                          : (value) => setState(() {
                              value == true
                                  ? _selected.add(module.uid)
                                  : _selected.remove(module.uid);
                            }),
                      title: Text(
                        'Group ${module.group} • ${module.id}',
                      ),
                      subtitle: Text(
                        [
                          'Firmware ${module.info['Firmware'] ?? 'unknown'}',
                          ?master.firmwareResults[module.uid],
                        ].join(' • '),
                        style: TextStyle(
                          color:
                              master.firmwareResults[module.uid]?.startsWith(
                                    'Failed',
                                  ) ==
                                  true
                              ? Colors.red.shade300
                              : null,
                        ),
                      ),
                    ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed:
                          idle && _moduleFile != null && _selected.isNotEmpty
                          ? () => _run(() async {
                              await master.updateModuleFirmware(
                                [
                                  for (final m in modules)
                                    if (_selected.contains(m.uid)) m.uid,
                                ],
                                _target,
                                _moduleFile!.bytes,
                              );
                            })
                          : null,
                      icon: const Icon(Icons.system_update_alt),
                      label: Text(
                        _selected.isEmpty
                            ? 'Update modules'
                            : 'Update ${_selected.length} module(s)',
                      ),
                    ),
                    if (updating && !updatingBox)
                      OutlinedButton.icon(
                        onPressed: master.cancelUpdate,
                        icon: const Icon(Icons.cancel),
                        label: const Text('Cancel'),
                      ),
                  ],
                ),
                if (updating &&
                    !updatingBox &&
                    !master.status.startsWith('Radio update'))
                  progress(),
                const SizedBox(height: 8),
                Text(
                  'Modules must be disarmed. Each module checks the file\'s '
                  'size and checksum before replacing its copy, then restarts '
                  'and is checked for its firmware version and safe outputs. '
                  'A cancelled or failed transfer leaves the old firmware.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ),
        _audioBoxCard(theme, idle, updatingBox ? progress() : null),
        UsbInstallPanel(session: session, pick: _pick, package: _package),
      ],
    );
  }
}
