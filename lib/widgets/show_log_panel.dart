import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../log/show_log.dart';
import '../transport/native_usb_transport.dart';

/// Asks where to save [text] and writes it there. False if cancelled.
Future<bool> saveLogFile(String name, String text) async {
  // Excel reads a CSV as UTF-8 only with this mark in front.
  final marked = '﻿$text';
  if (Platform.isAndroid) return NativeUsbTransport.saveText(name, marked);
  final target = await getSaveLocation(
    suggestedName: name,
    acceptedTypeGroups: const [
      XTypeGroup(label: 'CSV', extensions: ['csv']),
    ],
  );
  if (target == null) return false;
  final path = target.path.toLowerCase().endsWith('.csv')
      ? target.path
      : '${target.path}.csv';
  await File(path).writeAsString(marked);
  return true;
}

enum _Filter { all, cues, problems }

/// Past and current connections, and what happened on each.
class ShowLogPanel extends StatefulWidget {
  const ShowLogPanel({
    super.key,
    required this.log,
    this.exportBlocked = false,
    this.onPickingFile,
    this.save = saveLogFile,
  });
  final ShowLog log;

  /// Saving opens a system dialog over the STOP button, so not while armed.
  final bool exportBlocked;
  final ValueChanged<bool>? onPickingFile;
  final Future<bool> Function(String name, String text) save;

  @override
  State<ShowLogPanel> createState() => _ShowLogPanelState();
}

class _ShowLogPanelState extends State<ShowLogPanel> {
  static const _step = 100;
  List<ShowLogRecord>? _records;
  ShowLogRecord? _open;
  String? _currentId;
  _Filter _filter = _Filter.all;
  int _shown = _step;

  @override
  void initState() {
    super.initState();
    widget.log.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    widget.log.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    // Only a new or ended record changes the list.
    if (widget.log.current?.id != _currentId) _load();
  }

  Future<void> _load() async {
    _currentId = widget.log.current?.id;
    final records = await widget.log.records();
    if (mounted) setState(() => _records = records);
  }

  Future<void> _export(ShowLogRecord record) async {
    final messenger = ScaffoldMessenger.of(context);
    String? message;
    widget.onPickingFile?.call(true);
    try {
      if (await widget.save(record.filename, record.toCsv())) {
        message = 'Log saved';
      }
    } catch (error) {
      message = 'Could not save the log: $error';
    } finally {
      widget.onPickingFile?.call(false);
    }
    if (message != null) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _clear() async {
    final keepsCurrent = widget.log.current != null;
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear show logs?'),
        content: Text(
          'Every saved log is deleted from this device. This can\'t be '
          'undone.${keepsCurrent ? ' The log of this connection keeps '
                    'recording.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const ValueKey('confirm-clear-logs'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (sure != true) return;
    await widget.log.clear();
    await _load();
  }

  static String _count(int count, String noun) =>
      '$count $noun${count == 1 ? '' : 's'}';

  Widget _chip(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
    decoration: BoxDecoration(
      border: Border.all(color: color),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      text,
      style: TextStyle(color: color, fontWeight: FontWeight.bold, fontSize: 12),
    ),
  );

  Widget _title(ShowLogRecord record, TextStyle? style) => Wrap(
    spacing: 10,
    runSpacing: 4,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(ShowLogRecord.stamp(record.started).substring(0, 16), style: style),
      if (record.demo) _chip('DEMO', Colors.amber),
      if (record.id == widget.log.current?.id) _chip('NOW', Colors.lightGreen),
    ],
  );

  String _summary(ShowLogRecord record) => [
    _count(record.cues, 'cue'),
    _count(record.problems, 'problem'),
    if (record.radio.isNotEmpty) record.radio,
  ].join(' • ');

  Widget _entry(ShowLogEntry entry) {
    final (icon, color) = switch (entry.kind) {
      ShowLogKind.info => (Icons.info_outline, Colors.blueGrey.shade200),
      ShowLogKind.action => (Icons.radio_button_checked, Colors.lightBlue),
      ShowLogKind.fire => (Icons.local_fire_department, Colors.deepOrange),
      ShowLogKind.warning => (Icons.warning_amber, Colors.amber),
      ShowLogKind.error => (Icons.error_outline, Colors.redAccent),
    };
    final where = [
      if (entry.group != null) 'Group ${entry.group}',
      ?entry.moduleId,
    ].join(' • ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 104,
            child: Text(
              ShowLogRecord.stamp(entry.time).substring(11),
              style: const TextStyle(
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.cue == null
                      ? entry.text
                      : 'Cue ${entry.cue} • ${entry.text}',
                  style: entry.isProblem ? TextStyle(color: color) : null,
                ),
                if (where.isNotEmpty)
                  Text(where, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _details(ShowLogRecord record) {
    final theme = Theme.of(context);
    final entries = record.entries.where(
      (entry) => switch (_filter) {
        _Filter.all => true,
        _Filter.cues => entry.kind == ShowLogKind.fire,
        _Filter.problems => entry.isProblem,
      },
    );
    final total = entries.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          onPressed: () => setState(() => _open = null),
          icon: const Icon(Icons.arrow_back),
          label: const Text('All logs'),
        ),
        const SizedBox(height: 8),
        _title(record, theme.textTheme.titleLarge),
        const SizedBox(height: 4),
        Text(_summary(record)),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final (filter, label) in [
              (_Filter.all, 'Everything'),
              (_Filter.cues, 'Cues'),
              (_Filter.problems, 'Problems'),
            ])
              ChoiceChip(
                label: Text(label),
                selected: _filter == filter,
                onSelected: (_) => setState(() {
                  _filter = filter;
                  _shown = _step;
                }),
              ),
            OutlinedButton.icon(
              key: const ValueKey('export-log'),
              onPressed: widget.exportBlocked ? null : () => _export(record),
              icon: const Icon(Icons.save_alt),
              label: const Text('Export CSV'),
            ),
          ],
        ),
        if (widget.exportBlocked)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Disarm every module before exporting.'),
          ),
        const SizedBox(height: 8),
        if (total == 0) const Text('Nothing to show here.'),
        for (final entry in entries.take(_shown)) _entry(entry),
        if (total > _shown)
          TextButton(
            onPressed: () => setState(() => _shown += _step),
            child: Text('Show more (${total - _shown} left)'),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final open = _open;
    final records = _records;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Show log', style: theme.textTheme.headlineLarge),
        const SizedBox(height: 8),
        const Text(
          'What was armed, sent and fired, and what went wrong. A fired cue '
          'means the module switched its output on, not that the firework lit.',
        ),
        const SizedBox(height: 12),
        if (!widget.log.enabled)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: Text(
              'Show logs are off, so nothing new is recorded. Turn on Keep '
              'show logs in Settings.',
              style: TextStyle(color: Colors.amber),
            ),
          ),
        if (widget.log.storageError case final error?)
          Text(
            'The log could not be saved on this device: $error',
            style: const TextStyle(color: Colors.redAccent),
          )
        else if (widget.log.directory == null)
          const Text(
            'Logs are not saved on this device. They last until the app closes.',
            style: TextStyle(color: Colors.amber),
          ),
        if (open != null)
          _details(open)
        else if (records == null)
          const LinearProgressIndicator()
        else if (records.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Text(
              'No logs yet. One starts when you arm, fire or send a script.',
            ),
          )
        else ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  '${_count(records.length, 'log')} • the last '
                  '${ShowLog.keep} are kept',
                ),
              ),
              TextButton.icon(
                key: const ValueKey('clear-logs'),
                // A dialog would cover the STOP button.
                onPressed: widget.exportBlocked ? null : _clear,
                icon: const Icon(Icons.delete_outline),
                label: const Text('Clear'),
              ),
            ],
          ),
          for (final record in records)
            Card(
              child: ListTile(
                key: ValueKey('log-${record.id}'),
                title: _title(record, null),
                subtitle: Text(_summary(record)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => setState(() {
                  _open = record;
                  _filter = _Filter.all;
                  _shown = _step;
                }),
              ),
            ),
        ],
      ],
    );
  }
}
