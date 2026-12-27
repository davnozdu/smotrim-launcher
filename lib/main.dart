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

import 'package:flauncher/database.dart';
import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/providers/apps_service.dart';
import 'package:flauncher/providers/launcher_state.dart';
import 'package:flauncher/providers/settings_service.dart';
import 'package:flauncher/providers/brightness_service.dart';
import 'package:flauncher/providers/wallpaper_service.dart';
import 'package:flauncher/providers/tv_inputs_service.dart';
import 'package:flauncher/providers/notifications_service.dart';
import 'package:flauncher/providers/update_service.dart';
import 'package:flauncher/providers/hotel_mode_service.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'flauncher_app.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Keep the decoded-image cache small — TV boxes are low on RAM and the home
  // only shows a bounded set of app banners/icons (already downscaled).
  PaintingBinding.instance.imageCache.maximumSizeBytes = 40 << 20; // 40 MB
  // A TV is driven by a remote. Left to find that out by itself, Flutter showed
  // no focus until the first key press, and rebuilt every card on it.
  FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
  initializeDateFormatting();

  final fLauncherChannel = FLauncherChannel();
  // Before the wait below, so that both get ready at the same time.
  final fLauncherDatabase = FLauncherDatabase(connect());
  final sharedPreferences = await SharedPreferences.getInstance();

  runApp(MultiProvider(
      providers: [
        ChangeNotifierProvider(
            create: (_) => SettingsService(sharedPreferences)
              ..chooseLightMode(fLauncherChannel.isLowEndDevice),
            lazy: false),
        ChangeNotifierProvider(create: (_) => AppsService(fLauncherChannel, fLauncherDatabase)),
        ChangeNotifierProvider(create: (_) => LauncherState()),
        ChangeNotifierProvider(
            create: (context) {
              SettingsService settingsService = Provider.of(context, listen: false);
              return WallpaperService(fLauncherChannel, settingsService);
            }
        ),
        ChangeNotifierProvider(
            create: (_) => BrightnessService(sharedPreferences),
            lazy: false),
        ChangeNotifierProvider(create: (_) => TvInputsService(fLauncherChannel)),
        ChangeNotifierProvider(create: (_) => NotificationsService(fLauncherChannel)),
        ChangeNotifierProvider(
            create: (_) => UpdateService(sharedPreferences, fLauncherChannel),
            lazy: false),
        ChangeNotifierProvider(
            create: (_) => HotelModeService(sharedPreferences, fLauncherChannel),
            lazy: false),
      ],
      child: FLauncherApp()
    )
  );
}