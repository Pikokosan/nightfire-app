import 'dart:async';

import 'package:flutter/material.dart';

import '../controller/radio_session.dart';
import '../transport/radio_transport.dart';
import '../usb_install/board_firmware.dart';
import '../usb_install/firmware_package.dart';
import '../usb_install/raw_repl.dart';
import '../usb_install/usb_installer.dart';
import 'firmware_panel.dart';

/// Installs firmware on a field module or audio box plugged into this
/// device's USB port. The repair path when an update over the radio has
/// failed: it uses the board's MicroPython prompt, not the Nightfire files.
class UsbInstallPanel extends StatefulWidget {
  const UsbInstallPanel({
    super.key,
    required this.session,
    required this.pick,
    this.package,
    this.installer,
  });

  /// Its USB transport is borrowed; the radio is disconnected meanwhile.
  final RadioSession session;
  final FirmwarePicker pick;

  /// Its files are used for the board until others are chosen.
  final FirmwarePackage? package;

  /// Replaced in tests.
  final UsbInstaller? installer;

  @override
  State<UsbInstallPanel> createState() => _UsbInstallPanelState();
}

class _UsbInstallPanelState extends State<UsbInstallPanel> {
  late final UsbInstaller _installer =
      widget.installer ?? UsbInstaller(widget.session.transport);
  List<RadioDevice> _devices = [];
  String? _device;
  BoardSurvey? _survey;
  BoardKind _kind = BoardKind.fieldModule;

  /// Chosen one by one; null to use the package's.
  List<PickedFile>? _chosen;
  List<PickedFile> get _files =>
      _chosen ??
      [
        for (final file
            in widget.package?.boards[_kind]?.files.entries ??
                const <MapEntry<String, List<int>>>[])
          (name: file.key, bytes: file.value),
      ];

  @override
  void didUpdateWidget(UsbInstallPanel old) {
    super.didUpdateWidget(old);
    if (old.package != widget.package) _chosen = null;
  }

  bool _working = false;
  double? _progress;
  String? _status;
  bool _failed = false;
  bool _catchAtStart = false;

  RadioSession get _session => widget.session;

  bool get _showLive {
    final master = _session.master;
    return master.armed.isNotEmpty || master.running || master.stepping;
  }

  BoardFirmware get _firmware => BoardFirmware.of(_kind)!;

  List<String> get _problems =>
      _files.isEmpty ? [] : _firmware.fileProblems({for (final f in _files) f.name: f.bytes});

  void _setStatus(String status, {bool failed = false, double? progress}) {
    if (!mounted) return;
    setState(() {
      _status = status;
      _failed = failed;
      _progress = progress;
    });
  }

  Future<void> _scan() async {
    try {
      final devices = await _session.transport.devices();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        if (!devices.any((d) => d.id == _device)) {
          _device = devices.isEmpty ? null : devices.first.id;
          _survey = null;
        }
        _status = devices.isEmpty ? 'No USB board found.' : null;
        _failed = false;
      });
    } catch (error) {
      _setStatus('$error', failed: true);
    }
  }

  /// Frees the USB connection for the board. Returns false if the user
  /// would rather keep the radio connected.
  Future<bool> _releaseRadio() async {
    if (!_session.ready) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disconnect the radio?'),
        content: const Text(
          'USB install uses the USB connection, so the radio is '
          'disconnected until you connect it again in Radio.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Disconnect'),
          ),
        ],
      ),
    );
    if (ok != true) return false;
    await _session.disconnect();
    return true;
  }

  /// Runs [action] with the radio session held busy, so nothing else opens
  /// the USB connection meanwhile.
  Future<void> _withUsb(Future<void> Function(String device) action) async {
    final device = _device;
    if (device == null || _working || _session.busy) return;
    if (!await _releaseRadio() || !mounted) return;
    setState(() => _working = true);
    _session.lendUsb(true);
    try {
      await action(device);
    } on BoardNotListening catch (error) {
      if (mounted) setState(() => _catchAtStart = true);
      _setStatus('$error', failed: true);
    } catch (error) {
      _setStatus('$error', failed: true);
    } finally {
      // Catching the board at plug-in may find it under a new id.
      final id = _installer.lastDeviceId;
      if (mounted && id != null && id != _device) {
        unawaited(_scan().then((_) => mounted ? setState(() => _device = id) : null));
      }
      _session.lendUsb(false);
      if (mounted) setState(() => _working = false);
    }
  }

  /// Passed to the installer when the board is to be caught as it starts.
  void Function(String status)? get _plugInPrompt =>
      _catchAtStart ? (status) => _setStatus(status) : null;

  Future<void> _readBoard() => _withUsb((device) async {
    _setStatus('Reading the board…');
    final survey = await _installer.survey(
      device,
      waitForPlugIn: _plugInPrompt,
    );
    if (!mounted) return;
    setState(() {
      _survey = survey;
      if (BoardKind.installable.contains(survey.kind)) _kind = survey.kind;
    });
    _setStatus(switch (survey.kind) {
      BoardKind.radioBridge =>
        'This is the radio bridge. Update it from Radio bridge above.',
      BoardKind.unknown =>
        'No Nightfire firmware found. Choose what this board is.',
      _ => 'Found a ${survey.kind.label.toLowerCase()}.',
    });
  });

  Future<void> _chooseFiles() async {
    try {
      final files = await widget.pick(multiple: true);
      if (files.isEmpty || !mounted) return;
      setState(() => _chosen = files);
    } catch (error) {
      _setStatus('$error', failed: true);
    }
  }

  Future<void> _install() async {
    final label = _devices
        .firstWhere(
          (d) => d.id == _device,
          orElse: () => RadioDevice(_device ?? '', _device ?? ''),
        )
        .label;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Install ${_kind.label.toLowerCase()} firmware?'),
        content: Text(
          'Writes ${_files.length} file(s) and main.py to $label, replaces '
          'the old firmware files, then restarts the board. Its config is '
          'kept unless you chose a new one.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Install'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _withUsb((device) async {
      await _installer.install(
        device,
        _firmware,
        [for (final f in _files) (name: f.name, bytes: f.bytes)],
        progress: (progress, status) =>
            _setStatus(status, progress: progress),
        waitForPlugIn: _plugInPrompt,
      );
      if (!mounted) return;
      setState(() => _survey = null);
      _setStatus(
        'Installed. The board is restarting; check it in Modules once the '
        'radio is connected again.',
      );
    });
  }

  String _size(int bytes) => bytes >= 1024
      ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
      : '$bytes bytes';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocked = _showLive;
    final canUse = !blocked && !_working && !_session.busy;
    final survey = _survey;
    final problems = _problems;
    final isBridge = survey?.kind == BoardKind.radioBridge;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('USB install', style: theme.textTheme.titleLarge),
            const SizedBox(height: 4),
            const Text(
              'Repair a field module or audio box whose update over the '
              'radio failed: plug it into this device with a USB data cable.',
            ),
            if (blocked) ...[
              const SizedBox(height: 8),
              Text(
                'Disarm all modules and stop the show first.',
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: canUse ? _scan : null,
                  icon: const Icon(Icons.usb),
                  label: const Text('Scan USB'),
                ),
                if (_devices.isNotEmpty)
                  DropdownButton<String>(
                    value: _device,
                    onChanged: canUse
                        ? (value) => setState(() {
                            _device = value;
                            _survey = null;
                          })
                        : null,
                    items: [
                      for (final d in _devices)
                        DropdownMenuItem(value: d.id, child: Text(d.label)),
                    ],
                  ),
                OutlinedButton.icon(
                  onPressed: canUse && _device != null ? _readBoard : null,
                  icon: const Icon(Icons.search),
                  label: const Text('Read board'),
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Catch the board as it starts'),
              subtitle: const Text(
                'For a board that does not answer: you are asked to unplug it '
                'and plug it back in, and it is stopped as it powers up.',
              ),
              value: _catchAtStart,
              onChanged: canUse
                  ? (value) => setState(() => _catchAtStart = value)
                  : null,
            ),
            if (survey != null) ...[
              const SizedBox(height: 8),
              Text(
                '${survey.kind.label} • ${survey.files.length} files'
                '${survey.freeBytes == null ? '' : ' • ${_size(survey.freeBytes!)} free'}',
              ),
              Text(
                survey.files.keys.join(', '),
                style: theme.textTheme.bodySmall,
              ),
            ],
            // When catching the board at plug-in, reading it first would cost
            // a second replug: the install reads it anyway.
            if ((survey != null || _catchAtStart) && !isBridge) ...[
              const SizedBox(height: 12),
              SegmentedButton<BoardKind>(
                segments: [
                  for (final kind in BoardKind.installable)
                    ButtonSegment(value: kind, label: Text(kind.label)),
                ],
                selected: {_kind},
                onSelectionChanged: canUse
                    ? (value) => setState(() => _kind = value.single)
                    : null,
              ),
              const SizedBox(height: 8),
              Text(
                'Needs ${_firmware.modules.map((m) => '$m.mpy').join(', ')}; '
                'optionally a new ${_firmware.configModule}.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: canUse ? _chooseFiles : null,
                icon: const Icon(Icons.folder_open),
                label: const Text('Choose firmware files'),
              ),
              if (_chosen == null && _files.isNotEmpty)
                Text(
                  'From ${widget.package!.name}: ${_kind.label.toLowerCase()} '
                  '${widget.package!.boards[_kind]!.version}',
                ),
              for (final f in _files)
                Text('• ${f.name} (${_size(f.bytes.length)})'),
              for (final p in problems)
                Text(p, style: TextStyle(color: theme.colorScheme.error)),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: canUse && _files.isNotEmpty && problems.isEmpty
                    ? _install
                    : null,
                icon: const Icon(Icons.system_update_alt),
                label: const Text('Install over USB'),
              ),
            ],
            if (_working && _progress != null) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: _progress),
            ],
            if (_status != null) ...[
              const SizedBox(height: 8),
              Text(
                _status!,
                style: _failed
                    ? TextStyle(color: theme.colorScheme.error)
                    : null,
              ),
            ],
            const SizedBox(height: 8),
            Text(
              'Each file is written beside the old one and checked on the '
              'board before anything is replaced, so a failed transfer leaves '
              'the old files. The files come from the firmware package, unless '
              'you choose others.',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}
