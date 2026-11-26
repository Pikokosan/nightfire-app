import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Android only: open Nightfire when the radio is plugged in. MainActivity
/// turns the manifest's USB-attached launcher alias on or off.
class AutoOpenSetting extends StatefulWidget {
  AutoOpenSetting({
    super.key,
    bool? supported,
    this.channel = const MethodChannel('com.nightfire/usb'),
  }) : supported = supported ?? Platform.isAndroid;

  final bool supported;
  final MethodChannel channel;

  @override
  State<AutoOpenSetting> createState() => _AutoOpenSettingState();
}

class _AutoOpenSettingState extends State<AutoOpenSetting> {
  bool? _enabled;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.supported) _load();
  }

  Future<void> _load() async {
    try {
      final enabled = await widget.channel.invokeMethod<bool>('autoOpen');
      if (mounted) setState(() => _enabled = enabled ?? true);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _set(bool enabled) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final now = await widget.channel.invokeMethod<bool>(
        'setAutoOpen',
        enabled,
      );
      if (mounted) setState(() => _enabled = now ?? enabled);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.supported) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          key: const ValueKey('auto-open'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Open when the radio is plugged in'),
          subtitle: const Text(
            'Android asks the first time; tick "Always" to skip the question '
            'and allow USB access. Field modules and the audio box use the '
            'same USB board, so they open the app too.',
          ),
          value: _enabled ?? false,
          onChanged: _enabled == null || _saving ? null : _set,
        ),
        if (_error != null)
          Text(_error!, style: const TextStyle(color: Colors.amber)),
      ],
    );
  }
}
