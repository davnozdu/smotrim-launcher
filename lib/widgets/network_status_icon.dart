/*
 * Smotrim.CZ Launcher
 * Based on FLauncher (C) 2021 Étienne Fesser — GPLv3.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import 'dart:async';

import 'package:flauncher/providers/hotel_mode_service.dart';
import 'package:flauncher/widgets/focusable_icon_button.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flauncher/flauncher_channel.dart';

/// Icon next to the settings gear that shows at a glance whether there is
/// internet, crossed out if not. OK on it opens the system Wi-Fi settings.
///
/// Reads the state once at startup and then follows the platform's network
/// callbacks. It used to poll every 15 seconds instead, which woke the launcher
/// up 5760 times a day to learn nothing.
class NetworkStatusIcon extends StatefulWidget {
  const NetworkStatusIcon({super.key});

  @override
  State<NetworkStatusIcon> createState() => _NetworkStatusIconState();
}

class _NetworkStatusIconState extends State<NetworkStatusIcon> with WidgetsBindingObserver {
  // Must match NetworkUtils: 0 cellular, 1 wifi, 2 VPN, 3 wired, 4 unknown.
  // This used to be 2, which is VPN -- a wired box never showed its ethernet icon.
  static const int _networkTypeWired = 3;

  final FLauncherChannel _channel = FLauncherChannel();
  StreamSubscription? _subscription;
  // Until the platform answers, or the crossed-out icon flashes on every start.
  bool _online = true;
  bool _ethernet = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    _subscription = _channel.addNetworkChangedListener(_apply);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription?.cancel();
    super.dispose();
  }

  // Back from the Wi-Fi settings, most likely.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    try {
      _apply(await _channel.getActiveNetworkInformation());
    } catch (_) {
      if (mounted && _online) setState(() => _online = false);
    }
  }

  void _apply(Map<String, dynamic> info) {
    // Connected to a router is not the same as online: without the second check
    // a dead line looked fine here.
    final network = (info["networkAccess"] as bool?) ?? false;
    final online = network && ((info["internetAccess"] as bool?) ?? network);
    final ethernet = (info["networkType"] as int?) == _networkTypeWired;
    if (mounted && (online != _online || ethernet != _ethernet)) {
      setState(() {
        _online = online;
        _ethernet = ethernet;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final IconData icon = !_online
        ? Icons.wifi_off
        : (_ethernet ? Icons.settings_ethernet : Icons.wifi);
    // A guest must not get into the system settings from hotel mode.
    final bool locked = context.select<HotelModeService, bool>((hotel) => hotel.enabled);
    return Padding(
      padding: const EdgeInsets.only(left: 16),
      child: locked
          ? Icon(icon)
          : FocusableIconButton(icon: icon, onPressed: _channel.openWifiSettings),
    );
  }
}
