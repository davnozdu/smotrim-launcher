/*
 * FLauncher
 * Copyright (C) 2021  Étienne Fesser
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const longPressableKeys = [LogicalKeyboardKey.select, LogicalKeyboardKey.enter, LogicalKeyboardKey.gameButtonA];

const _arrowKeys = [
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
];

class FocusKeyboardListener extends StatefulWidget {
  final WidgetBuilder builder;
  final KeyEventResult Function(LogicalKeyboardKey)? onPressed;
  final KeyEventResult Function(LogicalKeyboardKey)? onLongPress;

  FocusKeyboardListener({
    Key? key,
    required this.builder,
    this.onPressed,
    this.onLongPress,
  }) : super(key: key);

  @override
  _FocusKeyboardListenerState createState() => _FocusKeyboardListenerState();
}

class _FocusKeyboardListenerState extends State<FocusKeyboardListener> {
  // Slowest pace at which a held arrow key is allowed to move. Android repeats a
  // held key about every 50 ms; a slow box cannot draw a move that fast, so the
  // rest piled up and focus kept running after the key was released.
  static const Duration _arrowRepeatInterval = Duration(milliseconds: 90);

  // Shared by all cards: every accepted repeat moves focus to another card, so a
  // per-card time would never hold anything back.
  static DateTime? _lastArrowRepeat;

  int? _keyDownAt;

  // Keys whose press was consumed here, so that their release is too. Otherwise
  // Android sees the release of Back alone and still goes back.
  final Set<LogicalKeyboardKey> _handledKeys = {};

  @override
  Widget build(BuildContext context) => Focus(
        canRequestFocus: false,
        onKeyEvent: (_, keyEvent) => _handleKey(context, keyEvent),
        child: Builder(builder: widget.builder),
      );

  KeyEventResult _handleKey(BuildContext context, KeyEvent keyEvent) {
    final key = keyEvent.logicalKey;

    if (keyEvent is KeyRepeatEvent && _arrowKeys.contains(key)) {
      final now = DateTime.now();
      final last = _lastArrowRepeat;
      if (last != null && now.difference(last).abs() < _arrowRepeatInterval) {
        return KeyEventResult.handled;
      }
      _lastArrowRepeat = now;
    }

    if (longPressableKeys.contains(key)) {
      // A held OK key keeps repeating after the long press fired (or after focus
      // moved here mid-press). Only a fresh press may start a long press, or the
      // next ordinary OK would open the menu instead of the app.
      if (keyEvent is KeyRepeatEvent && _keyDownAt == null) {
        return KeyEventResult.handled;
      }
      if (keyEvent is KeyDownEvent) _keyDownAt = null;
    }

    switch (keyEvent.runtimeType) {
      case KeyDownEvent:
      case KeyRepeatEvent:
        return _keyDownEvent(context, keyEvent.logicalKey);
      case KeyUpEvent:
        return _keyUpEvent(context, keyEvent.logicalKey);
    }
    // Anything else is not ours to consume.
    return KeyEventResult.ignored;
  }

  KeyEventResult _keyDownEvent(BuildContext context, LogicalKeyboardKey key) {
    if (!longPressableKeys.contains(key)) {
      final result = widget.onPressed?.call(key) ?? KeyEventResult.ignored;
      if (result == KeyEventResult.handled) _handledKeys.add(key);
      return result;
    }
    if (_keyDownAt == null) {
      _keyDownAt = DateTime.now().millisecondsSinceEpoch;
      return KeyEventResult.handled;
    } else if (_longPress()) {
      _keyDownAt = null;
      return widget.onLongPress?.call(key) ?? KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _keyUpEvent(BuildContext context, LogicalKeyboardKey key) {
    if (_handledKeys.remove(key)) return KeyEventResult.handled;
    if (_keyDownAt != null) {
      _keyDownAt = null;
      return widget.onPressed?.call(key) ?? KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  }

  bool _longPress() => _keyDownAt != null && DateTime.now().millisecondsSinceEpoch - _keyDownAt! >= 500;
}
