import 'package:flutter/material.dart';

import '../controller/field_module.dart';
import '../controller/radio_session.dart';
import '../controller/show_audio_check.dart';
import '../controller/show_checklist.dart';
import '../scripts/script_document.dart';
import '../settings/battery_settings.dart';

Color verdictColor(ShowVerdict verdict) => switch (verdict) {
  ShowVerdict.go => Colors.lightGreen,
  ShowVerdict.caution => Colors.amber,
  ShowVerdict.noGo => Colors.redAccent,
  ShowVerdict.live => Colors.orange,
};

/// The pre-show go/no-go page. Run checks only scans the modules and reads
/// continuity; nothing here arms, fires or uploads.
class ChecklistPanel extends StatefulWidget {
  const ChecklistPanel({
    super.key,
    required this.session,
    required this.script,
    this.onOpenRadio,
    this.onOpenScripts,
    this.onOpenModule,
  });
  final RadioSession? session;
  final ScriptDocument? script;
  final VoidCallback? onOpenRadio, onOpenScripts;
  final ValueChanged<ModuleFocus>? onOpenModule;

  @override
  State<ChecklistPanel> createState() => _ChecklistPanelState();
}

class _ChecklistPanelState extends State<ChecklistPanel> {
  bool _checking = false;

  Future<void> _runChecks(RadioSession session) async {
    setState(() => _checking = true);
    try {
      await session.discoverModules();
      if (!mounted ||
          !identical(session, widget.session) ||
          !session.canQueryModules) {
        return;
      }
      await session.checkAllContinuity();
      final script = widget.script;
      if (!mounted ||
          script == null ||
          !script.audio.on ||
          !identical(session, widget.session)) {
        return;
      }
      final box = ShowAudioCheck(session, script).box;
      final file = script.audio.file;
      if (box != null && file != null) {
        await session.master.checkFile(box.uid, file);
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = widget.session;
    final checklist = ShowChecklist.check(
      session,
      widget.script,
      BatterySettingsScope.of(context),
    );
    final color = _checking
        ? theme.colorScheme.outline
        : verdictColor(checklist.verdict);
    final canRun =
        !_checking &&
        session != null &&
        !session.busy &&
        session.canQueryModules;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Pre-show checklist', style: theme.textTheme.headlineLarge),
        const SizedBox(height: 8),
        const Text('Check everything the loaded script needs before arming'),
        const SizedBox(height: 16),
        Container(
          key: const Key('checklist-verdict'),
          width: double.infinity,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            border: Border.all(color: color, width: 2),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                // No verdict from half-refreshed readings.
                _checking ? 'CHECKING…' : checklist.label,
                style: theme.textTheme.displaySmall?.copyWith(
                  color: color,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _checking
                    ? (session?.continuityProgress ??
                          session?.status ??
                          'Checking modules…')
                    : checklist.detail,
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: canRun ? () => _runChecks(session) : null,
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('Run checks'),
            ),
            if (session?.ready != true && widget.onOpenRadio != null)
              OutlinedButton.icon(
                onPressed: widget.onOpenRadio,
                icon: const Icon(Icons.usb),
                label: const Text('Open radio connection'),
              ),
            if (widget.onOpenScripts != null)
              OutlinedButton.icon(
                onPressed: widget.onOpenScripts,
                icon: const Icon(Icons.description_outlined),
                label: const Text('Open script page'),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (_checking) const LinearProgressIndicator(),
        const SizedBox(height: 4),
        for (final item in checklist.items)
          _ItemCard(item: item, onOpenModule: widget.onOpenModule),
        const SizedBox(height: 12),
        Text(
          'Run checks scans the modules and reads continuity. It never arms or '
          'fires. Cue readings older than '
          '${ShowChecklist.maxReadingAge.inMinutes} minutes don\'t count. GO '
          'means these checks passed; it does not replace your own site and '
          'safety checks.',
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _ItemCard extends StatelessWidget {
  const _ItemCard({required this.item, this.onOpenModule});
  final CheckItem item;
  final ValueChanged<ModuleFocus>? onOpenModule;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (icon, color, word) = switch (item.state) {
      CheckState.pass => (Icons.check_circle, Colors.lightGreen, 'Passed'),
      CheckState.caution => (Icons.warning_amber, Colors.amber, 'Caution'),
      CheckState.blocked => (Icons.cancel, Colors.redAccent, 'Not passed'),
      CheckState.waiting => (
        Icons.hourglass_empty,
        theme.colorScheme.outline,
        'Waiting',
      ),
    };
    return Card(
      key: ValueKey('check-${item.title}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: color, size: 28, semanticLabel: word),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.title, style: theme.textTheme.titleMedium),
                  Text(item.summary),
                  for (final problem in item.problems)
                    _ProblemRow(problem: problem, onOpenModule: onOpenModule),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProblemRow extends StatelessWidget {
  const _ProblemRow({required this.problem, this.onOpenModule});
  final CheckProblem problem;
  final ValueChanged<ModuleFocus>? onOpenModule;

  @override
  Widget build(BuildContext context) {
    final focus = problem.focus;
    final open = onOpenModule;
    return InkWell(
      onTap: focus == null || open == null ? null : () => open(focus),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                problem.text,
                style: TextStyle(
                  color: problem.blocking ? Colors.redAccent : Colors.amber,
                ),
              ),
            ),
            if (focus != null && open != null)
              const Icon(Icons.chevron_right, size: 20),
          ],
        ),
      ),
    );
  }
}

/// One-line verdict for the Scripts page; opens the checklist.
class ChecklistSummary extends StatelessWidget {
  const ChecklistSummary({
    super.key,
    required this.session,
    required this.script,
    required this.onOpen,
  });
  final RadioSession? session;
  final ScriptDocument script;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final checklist = ShowChecklist.check(
      session,
      script,
      BatterySettingsScope.of(context),
    );
    return Card(
      key: const Key('checklist-summary'),
      child: ListTile(
        leading: Icon(Icons.checklist, color: verdictColor(checklist.verdict)),
        title: Text('Checklist: ${checklist.label}'),
        subtitle: Text(checklist.detail),
        trailing: const Icon(Icons.chevron_right),
        onTap: onOpen,
      ),
    );
  }
}
