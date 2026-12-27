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

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class FLauncherChannel {
  static const _methodChannel = MethodChannel('cz.smotrim.launcher/method');
  // Served on a Flutter background task queue natively, so these calls do not
  // block the Android main thread. Every one of them is also still available on
  // _methodChannel, and _heavy() falls back to it, so a failure here can only
  // cost performance -- never a call that never comes back.
  static const _heavyChannel = MethodChannel('cz.smotrim.launcher/method_bg');

  // How long to give the background channel before giving up on it. A call that
  // hangs is the failure mode that actually happened in v1.4.0, and a bare
  // try/catch cannot see it: a Future that never completes never throws, so the
  // fallback below was unreachable and the caller waited forever.
  static const Duration _heavyTimeout = Duration(seconds: 6);

  // The app list has a background queue of its own. On the shared one every icon
  // waited behind it, and once that took longer than _heavyTimeout the icons
  // were loaded on the Android main thread for the next minutes.
  static const _appsChannel = MethodChannel('cz.smotrim.launcher/method_apps');
  static const Duration _appsTimeout = Duration(seconds: 12);
  static const Duration _backgroundAppsTimeout = Duration(seconds: 60);

  // When the background channel last let us down. Calls go straight to the
  // main channel for a while after that, so a broken background path costs one
  // short delay instead of one per call.
  //
  // This used to be a flag that was never reset. A launcher runs for months,
  // and a single slow answer -- say while the box was busy booting -- then
  // pinned all icon work onto the Android main thread for the rest of that
  // time. Now the background channel gets another chance after a cool-down.
  static DateTime? _heavyChannelFailedAt;
  static const Duration _heavyRetryAfter = Duration(minutes: 5);

  static bool get _heavyChannelUsable {
    final failedAt = _heavyChannelFailedAt;
    return failedAt == null ||
        DateTime.now().difference(failedAt) > _heavyRetryAfter;
  }

  static void _markHeavyChannelFailed() =>
      _heavyChannelFailedAt = DateTime.now();

  // How many calls the background channel has answered.
  static int _heavyAnswers = 0;

  /// Invokes [method] on the background channel, falling back to the main one
  /// on error, or if the channel stays silent.
  ///
  /// Silent, not slow: the calls wait in line there. Right after boot a screen
  /// full of icons takes longer than the timeout, and moving the rest of them to
  /// the main thread froze the remote just when the user wanted to use it.
  static Future<T> _heavy<T>(String method, [dynamic arguments]) async {
    if (_heavyChannelUsable) {
      final Future<T?> call = _heavyChannel.invokeMethod<T>(method, arguments);
      call.then((_) => _heavyAnswers++, onError: (_) {});
      while (true) {
        final int answersBefore = _heavyAnswers;
        try {
          return await call.timeout(_heavyTimeout) as T;
        } catch (e) {
          if (e is TimeoutException && _heavyAnswers != answersBefore) continue;
          debugPrint("Background channel unusable ($method: $e); "
              "falling back to the main channel for a while.");
          _markHeavyChannelFailed();
          break;
        }
      }
    }
    return await _methodChannel.invokeMethod<T>(method, arguments) as T;
  }
  static const _appsEventChannel = EventChannel('cz.smotrim.launcher/event_apps');
  static const _networkEventChannel = EventChannel('cz.smotrim.launcher/event_network');
  static const _notificationsEventChannel = EventChannel('cz.smotrim.launcher/event_notifications');

  /// The installed apps. With [background] the home screen is already in use:
  /// the query then gives way to it, may take its time, and rather fails than
  /// moves to the main thread, where it would block the remote for seconds.
  Future<List<Map<dynamic, dynamic>>> getApplications({bool background = false}) async {
    if (background) {
      return (await _appsChannel
          .invokeListMethod<Map<dynamic, dynamic>>("getApplications", true)
          .timeout(_backgroundAppsTimeout))!;
    }
    // On the very first start the home screen has nothing to show until this
    // answers. It must never be able to wait forever.
    try {
      final applications = await _appsChannel
          .invokeListMethod<Map<dynamic, dynamic>>("getApplications", false)
          .timeout(_appsTimeout);
      if (applications != null) return applications;
    } catch (e) {
      debugPrint("Background channel unusable (getApplications: $e); "
          "falling back to the main channel.");
    }
    List<Map<dynamic, dynamic>>? applications = await _methodChannel.invokeListMethod("getApplications");
    return applications!;
  }

  /// The given packages that are no longer installed. Empty on error, so that a
  /// failure never deletes anything.
  Future<List<String>> getUninstalledPackages(List<String> packageNames) async {
    try {
      return await _methodChannel.invokeListMethod<String>(
              "getUninstalledPackages", packageNames) ??
          const [];
    } catch (e) {
      debugPrint("getUninstalledPackages failed: $e");
      return const [];
    }
  }

  Future<Uint8List> getApplicationBanner(String packageName) =>
      _heavy<Uint8List>("getApplicationBanner", packageName);

  Future<Uint8List> getApplicationIcon(String packageName) =>
      _heavy<Uint8List>("getApplicationIcon", packageName);

  Future<void> launchActivityFromAction(String action) async => await _methodChannel.invokeMethod('launchActivityFromAction', action);

  Future<void> launchApp(String packageName) async => await _methodChannel.invokeMethod('launchApp', packageName);

  Future<void> openSettings() async => await _methodChannel.invokeMethod('openSettings');

  Future<void> openAppInfo(String packageName) async => await _methodChannel.invokeMethod('openAppInfo', packageName);

  Future<void> uninstallApp(String packageName) async => await _methodChannel.invokeMethod('uninstallApp', packageName);

  Future<bool> installApk(String filePath) async => await _methodChannel.invokeMethod('installApk', filePath);

  Future<bool> isAppInstalled(String packageName) async => await _methodChannel.invokeMethod('isAppInstalled', packageName);

  /// Installed app's versionName, or null if it isn't installed.
  Future<String?> getAppVersion(String packageName) async =>
      await _methodChannel.invokeMethod('getAppVersion', packageName);

  Future<bool> isDeviceOwner() async =>
      await _methodChannel.invokeMethod('isDeviceOwner') ?? false;

  /// Enables hotel-mode kiosk pinned to [allowedPackages] (Device Owner only).
  Future<bool> enableHotelMode(List<String> allowedPackages) async =>
      // A dozen device policy calls, repeated on every start.
      await _heavy<bool>('enableHotelMode', allowedPackages);

  Future<bool> disableHotelMode() async =>
      await _methodChannel.invokeMethod('disableHotelMode') ?? false;

  /// Wipes per-app data of the given packages (Device Owner, API 28+).
  Future<bool> clearGuestData(List<String> packages) async =>
      await _methodChannel.invokeMethod('clearGuestData', packages) ?? false;

  /// Full factory reset of the device (Device Owner). Irreversible.
  Future<bool> factoryReset() async =>
      await _methodChannel.invokeMethod('factoryReset') ?? false;

  /// Package to force-launch on boot in hotel mode ("" clears it).
  Future<bool> setHotelAutoLaunch(String packageName) async =>
      await _methodChannel.invokeMethod('setHotelAutoLaunch', packageName) ?? false;

  Future<bool> isDefaultLauncher() async => await _methodChannel.invokeMethod('isDefaultLauncher');

  Future<bool> checkForGetContentAvailability() async =>
      await _methodChannel.invokeMethod("checkForGetContentAvailability");

  /// Active network info: { networkAccess, internetAccess, networkType, wirelessSignalLevel }.
  Future<Map<String, dynamic>> getActiveNetworkInformation() async {
    final map = await _heavy<dynamic>("getActiveNetworkInformation");
    return (map as Map).cast<String, dynamic>();
  }

  /// Pushes the current network information whenever the active network
  /// changes, so callers do not have to poll for it.
  ///
  /// The native side wraps each event as `{name: ..., arguments: {...}}`, and
  /// the payload inside `arguments` is the same shape as
  /// [getActiveNetworkInformation] returns. Reading the envelope as if it were
  /// the payload yields nothing but nulls -- which a caller then reads as "no
  /// network", so every event reported the device as offline.
  ///
  /// An event with no recognisable payload is dropped rather than reported as
  /// offline; only an explicit loss counts as being disconnected.
  StreamSubscription addNetworkChangedListener(
          void Function(Map<String, dynamic>) listener) =>
      _networkEventChannel.receiveBroadcastStream().listen(
        (event) {
          if (event is! Map) return;
          final name = event["name"];
          final arguments = event["arguments"];

          if (arguments is Map) {
            listener(arguments.cast<String, dynamic>());
          } else if (name == "NETWORK_UNAVAILABLE") {
            listener(const {"networkAccess": false, "internetAccess": false});
          }
        },
        onError: (Object error) {
          debugPrint("Network event stream error: $error");
        },
        cancelOnError: false,
      );

  /// Bytes transferred today / this week / this month across all transports.
  /// Throws a PlatformException with code PERMISSION_DENIED when usage-stats
  /// access has not been granted. The native side has always implemented these;
  /// the Dart wrappers were missing.
  Future<int> getDailyDataUsage() => _heavy<int>("getDailyDataUsage");

  Future<int> getWeeklyDataUsage() => _heavy<int>("getWeeklyDataUsage");

  Future<int> getMonthlyDataUsage() => _heavy<int>("getMonthlyDataUsage");

  Future<bool> checkUsageStatsPermission() async =>
      await _methodChannel.invokeMethod("checkUsageStatsPermission");

  Future<void> requestUsageStatsPermission() async =>
      await _methodChannel.invokeMethod("requestUsageStatsPermission");

  Future<void> openWifiSettings() async =>
      await _methodChannel.invokeMethod("openWifiSettings");

  /// Whether the box is weak enough to start out in light mode.
  Future<bool> isLowEndDevice() async =>
      await _methodChannel.invokeMethod<bool>("isLowEndDevice") ?? false;

  Future<void> openDefaultLauncherSettings() async =>
      await _methodChannel.invokeMethod("openDefaultLauncherSettings");

  Future<void> startAmbientMode() async => await _methodChannel.invokeMethod("startAmbientMode");

  /// Subscribes to package add/remove/change events.
  ///
  /// Returns the subscription so the caller can cancel it. Errors are reported
  /// rather than escaping the stream: an unhandled error on a platform stream
  /// propagates to the zone and can take the launcher down.
  StreamSubscription addAppsChangedListener(void Function(Map<String, dynamic>) listener) =>
      _appsEventChannel.receiveBroadcastStream().listen(
        (event) {
          Map<dynamic, dynamic> eventMap = event;
          listener(eventMap.cast<String, dynamic>());
        },
        onError: (Object error) {
          debugPrint("Apps event stream error: $error");
        },
        cancelOnError: false,
      );

  Future<List<Map<dynamic, dynamic>>> getTvInputs() async {
    try {
      final inputs = await _heavy<List<dynamic>>("getTvInputs");
      return inputs.cast<Map<dynamic, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  Future<bool> launchTvInput(String inputId) async {
    try {
      final bool success = await _methodChannel.invokeMethod("launchTvInput", inputId);
      return success;
    } catch (_) {
      return false;
    }
  }

  Future<bool> checkNotificationListenerPermission() async =>
      await _methodChannel.invokeMethod("checkNotificationListenerPermission");

  Future<void> requestNotificationListenerPermission() async =>
      await _methodChannel.invokeMethod("requestNotificationListenerPermission");

  Future<bool> checkOverlayPermission() async =>
      await _methodChannel.invokeMethod("checkOverlayPermission");

  Future<void> requestOverlayPermission() async =>
      await _methodChannel.invokeMethod("requestOverlayPermission");

  Future<List<Map<dynamic, dynamic>>> getActiveNotifications() async {
    try {
      final List<dynamic> list = await _methodChannel.invokeMethod("getActiveNotifications");
      return list.cast<Map<dynamic, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  StreamSubscription addNotificationsChangedListener(void Function(List<Map<dynamic, dynamic>>) listener) =>
      _notificationsEventChannel.receiveBroadcastStream().listen(
        (event) {
          final List<dynamic> eventList = event;
          listener(eventList.cast<Map<dynamic, dynamic>>());
        },
        onError: (Object error) {
          debugPrint("Notifications event stream error: $error");
        },
        cancelOnError: false,
      );
}
