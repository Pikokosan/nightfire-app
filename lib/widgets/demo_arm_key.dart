import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../demo/demo_mode.dart';

/// Demo mode's ARM key: a dial that turns between SAFE and ARM, by tapping
/// it or by turning it with a finger. It only exists for a [DemoSession], so
/// it cannot arm a real module.
class DemoArmKey extends StatefulWidget {
  const DemoArmKey({super.key, required this.session});
  final DemoSession session;

  @override
  State<DemoArmKey> createState() => _DemoArmKeyState();
}

class _DemoArmKeyState extends State<DemoArmKey> {
  static const _size = 50.0;

  /// The pointer's angle from straight up: SAFE is to the left, ARM right.
  static const _throw = math.pi / 4;

  /// The pointer's angle while a finger is turning it.
  double? _dragging;

  bool get _armed => widget.session.keyArmed;
  double get _rest => _armed ? _throw : -_throw;

  void _turn(bool arm) => unawaited(widget.session.turnKey(arm));

  void _dragged(DragUpdateDetails details) {
    const centre = Offset(_size / 2, _size / 2);
    final at = details.localPosition - centre;
    if (at.distance < 6) return; // Too close to the middle to have an angle.
    var turned = at.direction - (at - details.delta).direction;
    if (turned > math.pi) turned -= 2 * math.pi;
    if (turned < -math.pi) turned += 2 * math.pi;
    setState(() {
      _dragging = ((_dragging ?? _rest) + turned).clamp(-_throw, _throw);
    });
  }

  void _dropped() {
    final angle = _dragging;
    if (angle == null) return;
    setState(() => _dragging = null);
    if (angle > 0 != _armed) _turn(angle > 0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final enabled = widget.session.canTurnKey;
    final color = _armed ? Colors.redAccent : Colors.lightGreen;
    final small = theme.textTheme.labelSmall;
    final dial = AnimatedRotation(
      turns: (_dragging ?? _rest) / (2 * math.pi),
      duration: Duration(milliseconds: _dragging == null ? 180 : 0),
      child: Container(
        width: _size,
        height: _size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: theme.colorScheme.surfaceContainerHighest,
          border: Border.all(color: color, width: 3),
        ),
        alignment: Alignment.topCenter,
        padding: const EdgeInsets.only(top: 5),
        child: Container(
          width: 6,
          height: 20,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              _armed ? 'DEMO KEY: ARM' : 'DEMO KEY: SAFE',
              style: theme.textTheme.labelLarge?.copyWith(
                color: color,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text('Demo modules only', style: small),
          ],
        ),
        const SizedBox(width: 10),
        Tooltip(
          message:
              'Arms and disarms the demo modules only. '
              'It cannot arm a real module.',
          child: Semantics(
            button: true,
            toggled: _armed,
            enabled: enabled,
            label: 'Demo ARM key, demo modules only',
            onTap: enabled ? () => _turn(!_armed) : null,
            excludeSemantics: true,
            child: Opacity(
              opacity: enabled ? 1 : 0.5,
              child: GestureDetector(
                key: const ValueKey('demo-arm-key'),
                behavior: HitTestBehavior.opaque,
                // Count the turn from where the finger landed.
                dragStartBehavior: DragStartBehavior.down,
                onTap: enabled ? () => _turn(!_armed) : null,
                onPanUpdate: enabled ? _dragged : null,
                onPanEnd: enabled ? (_) => _dropped() : null,
                onPanCancel: () => setState(() => _dragging = null),
                child: dial,
              ),
            ),
          ),
        ),
        const SizedBox(width: 16),
      ],
    );
  }
}
