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

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'animated_character.dart';

class DateTimeWidget extends StatefulWidget {
  final Duration?   updateInterval;
  final String      _dateTimeFormatString;
  final TextStyle?  textStyle;
  final bool        animate;

  const DateTimeWidget(String dateTimeFormatString, {
    super.key,
    this.updateInterval,
    this.textStyle,
    this.animate = true,
  }) :
      _dateTimeFormatString = dateTimeFormatString;

  @override
  State<DateTimeWidget> createState() => _DateTimeWidgetState();
}

class _DateTimeWidgetState extends State<DateTimeWidget> with WidgetsBindingObserver {
  late DateFormat _dateFormat;
  late DateTime   _now;
  Timer?          _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _dateFormat = DateFormat(widget._dateTimeFormatString, Platform.localeName);
    _now = DateTime.now();
    _scheduleTick();
  }

  // Timers stand still while the box sleeps, so after waking the clock showed
  // the old time until the next tick. And nobody sees it tick behind an app.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshTime();
      _scheduleTick();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _timer?.cancel();
    }
  }

  /// Fires on the next interval boundary (the turn of the minute, or of the
  /// second), then re-arms itself.
  ///
  /// A plain Timer.periodic started whenever the widget happened to mount, so
  /// with a one-minute interval the clock could show the previous minute for up
  /// to 59 seconds.
  void _scheduleTick() {
    _timer?.cancel();
    final periodMs = (widget.updateInterval ?? _defaultInterval()).inMilliseconds;
    final delayMs = periodMs <= 0
        ? 1000
        : periodMs - DateTime.now().millisecondsSinceEpoch % periodMs;
    _timer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted) return;
      _refreshTime();
      _scheduleTick();
    });
  }

  /// Returns a 1-second interval if the format actually renders seconds,
  /// otherwise 1 minute.
  ///
  /// Only unquoted `s`/`S` are pattern characters; an `s` inside a literal (as
  /// in `'days'`) does not display seconds and must not make the whole app bar
  /// rebuild every second.
  Duration _defaultInterval() {
    final fmt = widget._dateTimeFormatString;
    var inLiteral = false;
    for (var i = 0; i < fmt.length; i++) {
      final char = fmt[i];
      if (char == "'") {
        inLiteral = !inLiteral;
        continue;
      }
      if (!inLiteral && (char == 's' || char == 'S')) {
        return const Duration(seconds: 1);
      }
    }
    return const Duration(minutes: 1);
  }

  @override
  void didUpdateWidget(DateTimeWidget oldWidget) {
    super.didUpdateWidget(oldWidget);

    final formatChanged =
        oldWidget._dateTimeFormatString != widget._dateTimeFormatString;
    final intervalChanged = oldWidget.updateInterval != widget.updateInterval;

    if (formatChanged) {
      _dateFormat = DateFormat(widget._dateTimeFormatString, Platform.localeName);
    }

    if (formatChanged || intervalChanged) {
      _scheduleTick();
      setState(() {
        _now = DateTime.now();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final formattedText = _dateFormat.format(_now);
    
    if (widget.animate) {
      return AnimatedTimeDisplay(
        displayText: formattedText,
        textStyle: widget.textStyle,
      );
    }
    
    return Text(formattedText, style: widget.textStyle);
  }

  void _refreshTime() {
    if (!mounted) return;
    setState(() {
      _now = DateTime.now();
    });
  }
}
