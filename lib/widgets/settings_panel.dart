import 'dart:io';

import 'package:flutter/material.dart';

import '../controller/radio_session.dart';
import '../log/show_log.dart';
import 'auto_open_setting.dart';
import 'fire_pulse_setting.dart';
import 'led_brightness_setting.dart';

/// App settings.
class SettingsPanel extends StatelessWidget {
  const SettingsPanel({
    super.key,
    required this.session,
    this.showAutoConnect,
    this.demoMode = false,
    this.onDemoModeChanged,
    this.showLog,
  });
  final RadioSession? session;
  final ShowLog? showLog;

  /// Only Android reports the radio being plugged in. Overridden in tests.
  final bool? showAutoConnect;

  final bool demoMode;

  /// Null while demo mode can't change, because real modules may be armed.
  final ValueChanged<bool>? onDemoModeChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Demo', style: Theme.of(context).textTheme.titleLarge),
        SwitchListTile(
          key: const ValueKey('demo-mode'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Demo mode'),
          subtitle: Text(
            onDemoModeChanged == null
                ? 'Disarm every module and wait for other work to finish '
                      'before changing this.'
                : 'Try the app with simulated modules, no hardware needed. '
                      'The real radio stays disconnected while this is on, '
                      'so nothing you arm or fire reaches a real module.',
          ),
          value: demoMode,
          onChanged: onDemoModeChanged,
        ),
        const SizedBox(height: 12),
        Text('Modules', style: Theme.of(context).textTheme.titleLarge),
        SwitchListTile(
          key: const ValueKey('auto-continuity'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Automatic continuity checks'),
          subtitle: const Text(
            'After discovery, check one module each heartbeat while nothing '
            'is armed. Its light flashes green when the reply arrives.',
          ),
          value: session?.autoContinuity ?? true,
          onChanged: session == null
              ? null
              : (enabled) => session!.autoContinuity = enabled,
        ),
        const SizedBox(height: 12),
        FirePulseSetting(session: session),
        if (showLog case final log?) ...[
          const SizedBox(height: 24),
          Text('Show log', style: Theme.of(context).textTheme.titleLarge),
          ListenableBuilder(
            listenable: log,
            builder: (context, _) => SwitchListTile(
              key: const ValueKey('show-log-enabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Keep show logs'),
              subtitle: const Text(
                'Record what was armed, sent and fired on each connection, '
                'and what went wrong. The last ${ShowLog.keep} logs are kept '
                'on this device.',
              ),
              value: log.enabled,
              onChanged: (on) => log.enabled = on,
            ),
          ),
        ],
        const SizedBox(height: 24),
        Text('Command module', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        AutoOpenSetting(),
        if (showAutoConnect ?? Platform.isAndroid)
          SwitchListTile(
            key: const ValueKey('auto-connect'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Connect when the radio is plugged in'),
            subtitle: const Text(
              'Also connects when the app starts with the radio already '
              'plugged in. Field modules and audio boxes are ignored. '
              'Connecting never arms anything.',
            ),
            value: session?.autoConnect ?? true,
            onChanged: session == null
                ? null
                : (enabled) => session!.autoConnect = enabled,
          ),
        LedBrightnessSetting(session: session),
      ],
    );
  }
}
