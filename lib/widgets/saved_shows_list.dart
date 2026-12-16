import 'package:flutter/material.dart';

import '../log/show_log.dart';
import '../scripts/saved_shows.dart';

/// "2026-12-16 04:11".
String savedTime(DateTime time) => ShowLogRecord.stamp(time).substring(0, 16);

/// The scripts kept on this device. Tap one to load it.
class SavedShowsList extends StatelessWidget {
  const SavedShowsList({
    super.key,
    required this.saved,
    required this.loaded,
    required this.onOpen,
    required this.onDelete,
  });
  final SavedShows saved;
  final SavedShow? loaded;

  /// Null while scripts can't be swapped.
  final ValueChanged<SavedShow>? onOpen, onDelete;

  static String _length(int ms) {
    final seconds = ms ~/ 1000;
    return '${seconds ~/ 60}:${'${seconds % 60}'.padLeft(2, '0')}';
  }

  Future<void> _confirmDelete(BuildContext context, SavedShow show) async {
    final delete = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "${show.name}"?'),
        content: const Text(
          'This deletes the copy saved in the app. The file you loaded it '
          'from is not touched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (delete == true) onDelete?.call(show);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: saved,
    builder: (context, _) {
      final shows = saved.shows;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (saved.error case final error?)
            Text(
              'Saved shows: $error',
              style: const TextStyle(color: Colors.redAccent),
            ),
          if (shows.isNotEmpty)
            ExpansionTile(
              key: const PageStorageKey('saved-shows'),
              tilePadding: EdgeInsets.zero,
              leading: const Icon(Icons.folder_outlined),
              title: Text('Saved shows (${shows.length})'),
              initiallyExpanded: loaded == null,
              children: [
                for (final show in shows)
                  ListTile(
                    key: ValueKey('saved-${show.id}'),
                    enabled: onOpen != null,
                    selected: show.id == loaded?.id,
                    title: Text(show.name),
                    subtitle: Text(
                      [
                        if (show.id == loaded?.id) 'Open now',
                        if (show.filename != show.name) show.filename,
                        '${show.cues} cue${show.cues == 1 ? '' : 's'}',
                        _length(show.lengthMs),
                        'saved ${savedTime(show.saved)}',
                      ].join(' • '),
                    ),
                    onTap: onOpen == null ? null : () => onOpen!(show),
                    trailing: IconButton(
                      tooltip: 'Delete ${show.name}',
                      onPressed: onDelete == null
                          ? null
                          : () => _confirmDelete(context, show),
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ),
              ],
            ),
        ],
      );
    },
  );
}
