/*
 * FLauncher
 * Copyright (C) 2021  Oscar Rojas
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

package cz.smotrim.launcher;

import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.*;
import android.app.admin.DevicePolicyManager;
import android.app.ActivityManager;
import android.os.UserManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import android.util.Pair;
import android.media.tv.TvInputManager;
import android.media.tv.TvInputInfo;
import android.media.tv.TvContract;

import androidx.annotation.NonNull;

import android.app.usage.NetworkStats;
import android.app.usage.NetworkStatsManager;
import android.app.AppOpsManager;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

import java.io.ByteArrayOutputStream;
import java.io.Serializable;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletionService;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

import android.service.notification.StatusBarNotification;
import android.content.ComponentName;

public class MainActivity extends FlutterActivity {
    private final String METHOD_CHANNEL = "cz.smotrim.launcher/method";
    private final String APPS_EVENT_CHANNEL = "cz.smotrim.launcher/event_apps";
    private final String NETWORK_EVENT_CHANNEL = "cz.smotrim.launcher/event_network";
    private final String NOTIFICATIONS_EVENT_CHANNEL = "cz.smotrim.launcher/event_notifications";

    // Heavy calls (PackageManager queries, icon/banner encoding, NetworkStats)
    // are served on a second channel bound to a Flutter background task queue.
    //
    // An earlier attempt hand-rolled this with an ExecutorService plus generic
    // Callable lambdas, and it broke in release builds only: the app's own
    // package has no keep rule and R8 runs in full mode, so the plumbing was
    // optimised into something that never completed the result. Every call that
    // went through it hung forever. Flutter's own task queue does the same job
    // with no custom threading to get mangled -- the handler simply runs on a
    // background thread and completes the result from there.
    private static final String HEAVY_METHOD_CHANNEL = "cz.smotrim.launcher/method_bg";

    // The app list, on a queue of its own. A queue runs one call at a time, and
    // this one takes seconds on a slow box; every icon waited behind it.
    private static final String APPS_METHOD_CHANNEL = "cz.smotrim.launcher/method_apps";

    // Kept so they can be cancelled when the engine goes away. Flutter does not
    // do that itself, and each one is registered with a system service that
    // would otherwise hold this activity -- and keep calling into a dead
    // engine -- for as long as the process lives.
    private LauncherAppsEventStreamHandler _appsStreamHandler;
    private NetworkEventStreamHandler _networkStreamHandler;
    private EventChannel.StreamHandler _notificationsStreamHandler;

    private ArtworkCache _artworkCache;

    synchronized ArtworkCache artworkCache() {
        if (_artworkCache == null) _artworkCache = new ArtworkCache(this);
        return _artworkCache;
    }

    // Notification changes arrive in bursts (a download's progress, a media
    // player's position) and every one used to trigger a full binder query of
    // all active notifications plus a message to Dart -- even while the user was
    // watching TV with the launcher in the background. Changes are now batched
    // to at most one query per this interval.
    private static final long NOTIFICATIONS_THROTTLE_MS = 400;

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        BinaryMessenger messenger = flutterEngine.getDartExecutor().getBinaryMessenger();

        new MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "getApplications" -> result.success(getApplications(false));
                case "getUninstalledPackages" -> result.success(getUninstalledPackages(call.arguments()));
                case "getApplicationBanner" -> result.success(getApplicationBanner(call.arguments()));
                case "getApplicationIcon" -> result.success(getApplicationIcon(call.arguments()));
                case "launchActivityFromAction" -> result.success(launchActivityFromAction(call.arguments()));
                case "launchApp" -> result.success(launchApp(call.arguments()));
                case "openSettings" -> result.success(openSettings());
                case "openScreensaverSettings" -> result.success(openScreensaverSettings());
                case "openAppInfo" -> result.success(openAppInfo(call.arguments()));
                case "uninstallApp" -> result.success(uninstallApp(call.arguments()));
                case "installApk" -> result.success(installApk(call.arguments()));
                case "isAppInstalled" -> result.success(isAppInstalled(call.arguments()));
                case "getAppVersion" -> result.success(getAppVersion(call.arguments()));
                case "isDeviceOwner" -> result.success(isDeviceOwner());
                case "enableHotelMode" -> result.success(enableHotelMode(call.arguments()));
                case "disableHotelMode" -> result.success(disableHotelMode());
                case "clearGuestData" -> result.success(clearGuestData(call.arguments()));
                case "factoryReset" -> result.success(factoryReset());
                case "setHotelAutoLaunch" -> result.success(setHotelAutoLaunch(call.arguments()));
                case "isDefaultLauncher" -> result.success(isDefaultLauncher());
                case "checkForGetContentAvailability" -> result.success(checkForGetContentAvailability());
                case "startAmbientMode" -> result.success(startAmbientMode());
                case "getActiveNetworkInformation" -> result.success(getActiveNetworkInformation());
                case "getDailyDataUsage" -> reportDataUsage(getDailyDataUsage(), result);
                case "getWeeklyDataUsage" -> reportDataUsage(getWeeklyDataUsage(), result);
                case "getMonthlyDataUsage" -> reportDataUsage(getMonthlyDataUsage(), result);
                case "checkUsageStatsPermission" -> result.success(checkUsageStatsPermission());
                case "requestUsageStatsPermission" -> {
                    requestUsageStatsPermission();
                    result.success(null);
                }
                case "checkWriteSettingsPermission" -> result.success(checkWriteSettingsPermission());
                case "requestWriteSettingsPermission" -> {
                    requestWriteSettingsPermission();
                    result.success(null);
                }
                case "setSystemBrightness" -> {
                    int brightness = call.argument("brightness");
                    result.success(setSystemBrightness(brightness));
                }
                case "openDefaultLauncherSettings" -> result.success(openDefaultLauncherSettings());
                case "openWifiSettings" -> result.success(openWifiSettings());
                case "isLowEndDevice" -> result.success(isLowEndDevice());
                case "getTvInputs" -> result.success(getTvInputs());
                case "launchTvInput" -> result.success(launchTvInput(call.arguments()));
                case "checkNotificationListenerPermission" -> result.success(checkNotificationListenerPermission());
                case "requestNotificationListenerPermission" -> result.success(requestNotificationListenerPermission());
                case "getActiveNotifications" -> result.success(getActiveNotifications());
                case "checkOverlayPermission" -> result.success(checkOverlayPermission());
                case "requestOverlayPermission" -> result.success(requestOverlayPermission());
                // Throwing here surfaced as an opaque channel error; notImplemented()
                // is what the Dart side can actually reason about.
                default -> result.notImplemented();
            }
        });

        // Same heavy methods again, this time delivered on a background thread by
        // Flutter itself. Dart prefers this channel and falls back to the main
        // one above if anything here fails, so the worst case is the original
        // on-the-platform-thread behaviour rather than a call that never returns.
        new MethodChannel(messenger, HEAVY_METHOD_CHANNEL, StandardMethodCodec.INSTANCE,
                messenger.makeBackgroundTaskQueue())
                .setMethodCallHandler((call, result) -> {
                    try {
                        switch (call.method) {
                            case "getApplicationBanner" -> result.success(getApplicationBanner(call.arguments()));
                            case "getApplicationIcon" -> result.success(getApplicationIcon(call.arguments()));
                            case "getActiveNetworkInformation" -> result.success(getActiveNetworkInformation());
                            case "getTvInputs" -> result.success(getTvInputs());
                            case "enableHotelMode" -> result.success(enableHotelMode(call.arguments()));
                            case "getDailyDataUsage" -> reportDataUsage(getDailyDataUsage(), result);
                            case "getWeeklyDataUsage" -> reportDataUsage(getWeeklyDataUsage(), result);
                            case "getMonthlyDataUsage" -> reportDataUsage(getMonthlyDataUsage(), result);
                            default -> result.notImplemented();
                        }
                    } catch (Throwable t) {
                        // Must always complete the result: a handler that returns
                        // without answering leaves the Dart Future pending forever,
                        // which the UI can only render as an endless spinner.
                        t.printStackTrace();
                        result.error("NATIVE_ERROR", String.valueOf(t), null);
                    }
                });

        new MethodChannel(messenger, APPS_METHOD_CHANNEL, StandardMethodCodec.INSTANCE,
                messenger.makeBackgroundTaskQueue())
                .setMethodCallHandler((call, result) -> {
                    try {
                        if ("getApplications".equals(call.method)) {
                            result.success(getApplications(Boolean.TRUE.equals(call.arguments)));
                        } else {
                            result.notImplemented();
                        }
                    } catch (Throwable t) {
                        t.printStackTrace();
                        result.error("NATIVE_ERROR", String.valueOf(t), null);
                    }
                });

        _appsStreamHandler = new LauncherAppsEventStreamHandler(this);
        new EventChannel(messenger, APPS_EVENT_CHANNEL).setStreamHandler(_appsStreamHandler);

        _networkStreamHandler = new NetworkEventStreamHandler(this);
        new EventChannel(messenger, NETWORK_EVENT_CHANNEL).setStreamHandler(_networkStreamHandler);

        _notificationsStreamHandler = new EventChannel.StreamHandler() {
            private final android.os.Handler handler = new android.os.Handler(android.os.Looper.getMainLooper());
            private LauncherNotificationListenerService.NotificationListener listener;
            private Runnable emit;
            private List<Map<String, Object>> lastSent;

            @Override
            public void onListen(Object arguments, EventChannel.EventSink events) {
                final java.util.concurrent.atomic.AtomicBoolean scheduled =
                        new java.util.concurrent.atomic.AtomicBoolean(false);
                final Runnable thisEmit = new Runnable() {
                    @Override
                    public void run() {
                        scheduled.set(false);
                        if (emit != this) return; // Cancelled meanwhile.
                        List<Map<String, Object>> current = getActiveNotifications();
                        // Most bursts change nothing that a badge shows.
                        if (current.equals(lastSent)) return;
                        lastSent = current;
                        try {
                            events.success(current);
                        } catch (Exception e) {
                            e.printStackTrace();
                        }
                    }
                };
                emit = thisEmit;
                lastSent = null;
                // A throttle, not a debounce: a steady stream of updates must
                // still get through, just not more often than the interval.
                listener = () -> {
                    if (scheduled.compareAndSet(false, true)) {
                        handler.postDelayed(thisEmit, NOTIFICATIONS_THROTTLE_MS);
                    }
                };
                LauncherNotificationListenerService.registerListener(listener);
                // Send the current state straight away.
                handler.post(thisEmit);
            }

            @Override
            public void onCancel(Object arguments) {
                if (listener != null) {
                    LauncherNotificationListenerService.unregisterListener(listener);
                    listener = null;
                }
                if (emit != null) {
                    handler.removeCallbacks(emit);
                    emit = null;
                }
                lastSent = null;
            }
        };
        new EventChannel(messenger, NOTIFICATIONS_EVENT_CHANNEL).setStreamHandler(_notificationsStreamHandler);
    }

    @Override
    public void cleanUpFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        cancelQuietly(_appsStreamHandler);
        cancelQuietly(_networkStreamHandler);
        cancelQuietly(_notificationsStreamHandler);
        _appsStreamHandler = null;
        _networkStreamHandler = null;
        _notificationsStreamHandler = null;
        super.cleanUpFlutterEngine(flutterEngine);
    }

    private static void cancelQuietly(EventChannel.StreamHandler handler) {
        if (handler == null) return;
        try {
            handler.onCancel(null);
        } catch (RuntimeException e) {
            e.printStackTrace();
        }
    }

    // Below normal, so that the interface goes first, but above
    // THREAD_PRIORITY_BACKGROUND: Android gives that group next to no time while
    // the box is busy, and right after boot the query might never finish.
    private static final int BACKGROUND_QUERY_PRIORITY = 5;

    /**
     * @param background the home screen is already in use, so this must not get
     *                   in its way; otherwise the user is waiting for the answer
     */
    private List<Map<String, Serializable>> getApplications(boolean background) {
        // Its own pool, shut down before returning: this method blocks waiting on
        // the tasks it submits, so it must never share a pool with its caller.
        ExecutorService executor = Executors.newFixedThreadPool(background ? 2 : 4, task ->
                new Thread(() -> {
                    if (background) android.os.Process.setThreadPriority(BACKGROUND_QUERY_PRIORITY);
                    task.run();
                }, "app-list"));
        try {
            return getApplications(executor);
        } finally {
            executor.shutdown();
        }
    }

    private List<Map<String, Serializable>> getApplications(ExecutorService executor) {
        CompletionService<Pair<Boolean, List<ResolveInfo>>> queryIntentActivitiesCompletionService = new ExecutorCompletionService<>(
                executor);
        queryIntentActivitiesCompletionService.submit(() -> Pair.create(false, queryIntentActivities(false)));
        queryIntentActivitiesCompletionService.submit(() -> Pair.create(true, queryIntentActivities(true)));
        List<ResolveInfo> tvActivitiesInfo = null;
        List<ResolveInfo> nonTvActivitiesInfo = null;

        int completed = 0;
        while (completed < 2) {
            try {
                var activitiesInfo = queryIntentActivitiesCompletionService.take().get();

                if (!activitiesInfo.first) {
                    tvActivitiesInfo = activitiesInfo.second;
                } else {
                    nonTvActivitiesInfo = activitiesInfo.second;
                }
            } catch (InterruptedException | ExecutionException ignored) {
            } finally {
                completed += 1;
            }
        }

        // A failed query leaves its list null; without this the code below used to
        // throw an NPE, which killed the channel call and left the launcher stuck
        // on its loading spinner forever.
        if (tvActivitiesInfo == null) {
            tvActivitiesInfo = new ArrayList<>();
        }
        if (nonTvActivitiesInfo == null) {
            nonTvActivitiesInfo = new ArrayList<>();
        }

        CompletionService<Map<String, Serializable>> completionService = new ExecutorCompletionService<>(executor);

        List<Map<String, Serializable>> applications = new ArrayList<>(
                tvActivitiesInfo.size() + nonTvActivitiesInfo.size());

        // Package names of the TV activities, so the sideloaded pass can skip
        // duplicates with a hash lookup instead of a nested scan.
        java.util.Set<String> tvPackageNames = new java.util.HashSet<>();
        for (ResolveInfo tvActivityInfo : tvActivitiesInfo) {
            tvPackageNames.add(tvActivityInfo.activityInfo.packageName);
        }

        boolean settingsPresent = tvPackageNames.contains("com.android.tv.settings");
        int appCount = 0;
        for (ResolveInfo tvActivityInfo : tvActivitiesInfo) {
            completionService.submit(() -> buildAppMap(tvActivityInfo.activityInfo, false, null));
            appCount += 1;
        }

        for (ResolveInfo nonTvActivityInfo : nonTvActivitiesInfo) {
            if (!settingsPresent) {
                settingsPresent = nonTvActivityInfo.activityInfo.packageName.equals("com.android.settings");
            }

            if (!tvPackageNames.contains(nonTvActivityInfo.activityInfo.packageName)) {
                appCount += 1;
                completionService.submit(() -> buildAppMap(nonTvActivityInfo.activityInfo, true, null));
            }
        }

        while (appCount > 0) {
            try {
                Future<Map<String, Serializable>> appMap = completionService.take();
                applications.add(appMap.get());
            } catch (InterruptedException | ExecutionException ignored) {
            } finally {
                appCount -= 1;
            }
        }

        if (!settingsPresent) {
            PackageManager packageManager = getPackageManager();
            Intent settingsIntent = new Intent(Settings.ACTION_SETTINGS);
            ActivityInfo activityInfo = settingsIntent.resolveActivityInfo(packageManager, 0);

            if (activityInfo != null) {
                applications.add(buildAppMap(activityInfo, false, Settings.ACTION_SETTINGS));
            }
        }

        return applications;
    }

    /**
     * The given packages that PackageManager does not know. Unlike an app list
     * query, this does not depend on activities resolving.
     */
    private List<String> getUninstalledPackages(List<String> packageNames) {
        PackageManager packageManager = getPackageManager();
        List<String> uninstalled = new ArrayList<>();
        for (String packageName : packageNames) {
            try {
                packageManager.getPackageInfo(packageName, 0);
            } catch (PackageManager.NameNotFoundException e) {
                uninstalled.add(packageName);
            }
        }
        return uninstalled;
    }

    public Map<String, Serializable> getApplication(String packageName) {
        Map<String, Serializable> map = new java.util.HashMap<>();
        PackageManager packageManager = getPackageManager();
        Intent intent = packageManager.getLeanbackLaunchIntentForPackage(packageName);
        // Same meaning as in getApplications: no TV start screen.
        boolean sideloaded = intent == null;

        if (intent == null) {
            intent = packageManager.getLaunchIntentForPackage(packageName);
        }

        if (intent != null) {
            ActivityInfo activityInfo = intent.resolveActivityInfo(getPackageManager(), 0);

            if (activityInfo != null) {
                map = buildAppMap(activityInfo, sideloaded, null);
            }
        }

        return map;
    }

    // The launcher never draws these larger than a card on a 1080p TV, so there is
    // no point shipping (or encoding) anything bigger across the channel.
    private static final int MAX_BANNER_WIDTH = 512;
    private static final int MAX_ICON_WIDTH = 192;

    private byte[] getApplicationBanner(String packageName) {
        return getArtwork(ArtworkCache.BANNER, packageName);
    }

    private byte[] getApplicationIcon(String packageName) {
        return getArtwork(ArtworkCache.ICON, packageName);
    }

    /** An app's banner or icon, encoded for Dart; served from disk when possible. */
    private byte[] getArtwork(String kind, String packageName) {
        PackageManager packageManager = getPackageManager();
        ArtworkCache cache = artworkCache();
        String stamp = ArtworkCache.stampOf(packageManager, packageName);

        byte[] cached = cache.get(kind, packageName, stamp);
        if (cached != null) return cached;

        byte[] imageBytes = new byte[0];
        try {
            ApplicationInfo info = packageManager.getApplicationInfo(packageName, 0);
            boolean banner = ArtworkCache.BANNER.equals(kind);
            Drawable drawable = banner ? info.loadBanner(packageManager) : info.loadIcon(packageManager);

            if (drawable != null) {
                imageBytes = drawableToByteArray(drawable, banner ? MAX_BANNER_WIDTH : MAX_ICON_WIDTH);
            }
        } catch (PackageManager.NameNotFoundException e) {
            return imageBytes; // Gone; nothing worth caching.
        }

        cache.put(kind, packageName, stamp, imageBytes);
        return imageBytes;
    }

    private List<ResolveInfo> queryIntentActivities(boolean sideloaded) {
        String category;
        if (sideloaded) {
            category = Intent.CATEGORY_LAUNCHER;
        } else {
            category = Intent.CATEGORY_LEANBACK_LAUNCHER;
        }

        // NOTE: Would be nice to query the applications that match *either* of the
        // above categories
        // but from the addCategory function documentation, it says that it will "use
        // activities
        // that provide *all* the requested categories"
        Intent intent = new Intent(Intent.ACTION_MAIN)
                .addCategory(category);

        return getPackageManager()
                .queryIntentActivities(intent, 0);
    }

    private Map<String, Serializable> buildAppMap(ActivityInfo activityInfo, boolean sideloaded, String action) {
        PackageManager packageManager = getPackageManager();

        String applicationName = activityInfo.loadLabel(packageManager).toString(),
                applicationVersionName = "";
        try {
            applicationVersionName = packageManager.getPackageInfo(activityInfo.packageName, 0).versionName;
        } catch (PackageManager.NameNotFoundException ignored) {
        }

        Map<String, Serializable> appMap = new HashMap<>();
        appMap.put("name", applicationName);
        appMap.put("packageName", activityInfo.packageName);
        appMap.put("version", applicationVersionName);
        appMap.put("sideloaded", sideloaded);

        if (action != null) {
            appMap.put("action", action);
        }
        return appMap;
    }

    private boolean launchActivityFromAction(String action) {
        // Prevent Intent Action Injection by only allowing known actions
        if (Settings.ACTION_SETTINGS.equals(action)) {
            return tryStartActivity(new Intent(action));
        }
        return false;
    }

    private boolean launchApp(String packageName) {
        PackageManager packageManager = getPackageManager();
        Intent intent = packageManager.getLeanbackLaunchIntentForPackage(packageName);

        if (intent == null) {
            intent = packageManager.getLaunchIntentForPackage(packageName);
        }

        return tryStartActivity(intent);
    }

    private static final String PLAYER_PACKAGE = "cz.smotrim.player";
    private boolean playerAutostartChecked = false;

    @Override
    protected void onResume() {
        super.onResume();
        _resumed = true;
        maybeReenterHotelLock();
        maybeHotelAutoLaunch();
        maybeAutostartPlayer();
    }

    private boolean _resumed = false;

    @Override
    protected void onPause() {
        _resumed = false;
        super.onPause();
    }

    // ===================== Режим отеля (Device Owner / kiosk) =====================
    private static final String HOTEL_PREFS = "hotel_prefs";
    private static final String HOTEL_ACTIVE = "active";

    private boolean isDeviceOwner() {
        try {
            DevicePolicyManager dpm = (DevicePolicyManager) getSystemService(Context.DEVICE_POLICY_SERVICE);
            return dpm != null && dpm.isDeviceOwnerApp(getPackageName());
        } catch (Exception e) {
            return false;
        }
    }

    /** Turns this box into a kiosk pinned to [allowed] + the launcher itself. */
    private boolean enableHotelMode(java.util.List<String> allowed) {
        try {
            DevicePolicyManager dpm = (DevicePolicyManager) getSystemService(Context.DEVICE_POLICY_SERVICE);
            ComponentName admin = HotelAdminReceiver.getComponentName(this);
            if (dpm == null || !dpm.isDeviceOwnerApp(getPackageName())) return false;

            java.util.List<String> lock = new java.util.ArrayList<>();
            lock.add(getPackageName());
            if (allowed != null) lock.addAll(allowed);
            dpm.setLockTaskPackages(admin, lock.toArray(new String[0]));

            // Keep this launcher the persistent HOME so the box can't escape it.
            IntentFilter home = new IntentFilter(Intent.ACTION_MAIN);
            home.addCategory(Intent.CATEGORY_HOME);
            home.addCategory(Intent.CATEGORY_DEFAULT);
            // Runs on every start while the mode is on, and each call would add
            // one more entry.
            dpm.clearPackagePersistentPreferredActivities(admin, getPackageName());
            dpm.addPersistentPreferredActivity(admin, home, new ComponentName(this, MainActivity.class));

            // Hide Google Play and block what destabilises a kiosk.
            trySetHidden(dpm, admin, "com.android.vending", true);
            addRestriction(dpm, admin, UserManager.DISALLOW_FACTORY_RESET);
            addRestriction(dpm, admin, UserManager.DISALLOW_SAFE_BOOT);
            addRestriction(dpm, admin, UserManager.DISALLOW_ADD_USER);
            addRestriction(dpm, admin, UserManager.DISALLOW_DEBUGGING_FEATURES);
            addRestriction(dpm, admin, UserManager.DISALLOW_UNINSTALL_APPS);
            addRestriction(dpm, admin, UserManager.DISALLOW_APPS_CONTROL);

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                dpm.setLockTaskFeatures(admin,
                        DevicePolicyManager.LOCK_TASK_FEATURE_HOME
                                | DevicePolicyManager.LOCK_TASK_FEATURE_GLOBAL_ACTIONS);
            }

            getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE).edit().putBoolean(HOTEL_ACTIVE, true).apply();
            // This may be a background thread; see the heavy channel.
            runOnUiThread(this::startLockTaskSafely);
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    private boolean disableHotelMode() {
        getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE).edit().putBoolean(HOTEL_ACTIVE, false).apply();
        try { stopLockTask(); } catch (Exception ignored) {}
        try {
            DevicePolicyManager dpm = (DevicePolicyManager) getSystemService(Context.DEVICE_POLICY_SERVICE);
            ComponentName admin = HotelAdminReceiver.getComponentName(this);
            if (dpm != null && dpm.isDeviceOwnerApp(getPackageName())) {
                try { dpm.setLockTaskPackages(admin, new String[]{}); } catch (Exception ignored) {}
                // Otherwise HOME stays pinned to this launcher for good, with no
                // way to pick another one in the system settings.
                try { dpm.clearPackagePersistentPreferredActivities(admin, getPackageName()); } catch (Exception ignored) {}
                trySetHidden(dpm, admin, "com.android.vending", false);
                clearRestriction(dpm, admin, UserManager.DISALLOW_FACTORY_RESET);
                clearRestriction(dpm, admin, UserManager.DISALLOW_SAFE_BOOT);
                clearRestriction(dpm, admin, UserManager.DISALLOW_ADD_USER);
                clearRestriction(dpm, admin, UserManager.DISALLOW_DEBUGGING_FEATURES);
                clearRestriction(dpm, admin, UserManager.DISALLOW_UNINSTALL_APPS);
                clearRestriction(dpm, admin, UserManager.DISALLOW_APPS_CONTROL);
            }
        } catch (Exception ignored) {}
        return true;
    }

    private void maybeReenterHotelLock() {
        try {
            if (!getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE).getBoolean(HOTEL_ACTIVE, false)) return;
            if (isDeviceOwner()) startLockTaskSafely();
        } catch (Exception ignored) {}
    }

    private void startLockTaskSafely() {
        try {
            ActivityManager am = (ActivityManager) getSystemService(Context.ACTIVITY_SERVICE);
            boolean inLock;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                inLock = am.getLockTaskModeState() != ActivityManager.LOCK_TASK_MODE_NONE;
            } else {
                inLock = am.isInLockTaskMode();
            }
            if (!inLock) startLockTask();
        } catch (Exception ignored) {}
    }

    private void addRestriction(DevicePolicyManager dpm, ComponentName a, String r) {
        try { dpm.addUserRestriction(a, r); } catch (Exception ignored) {}
    }

    private void clearRestriction(DevicePolicyManager dpm, ComponentName a, String r) {
        try { dpm.clearUserRestriction(a, r); } catch (Exception ignored) {}
    }

    private void trySetHidden(DevicePolicyManager dpm, ComponentName a, String pkg, boolean hidden) {
        try { dpm.setApplicationHidden(a, pkg, hidden); } catch (Exception ignored) {}
    }

    /** Wipes per-app data of the guest apps (e.g. YouTube logins) — checkout reset. */
    private boolean clearGuestData(java.util.List<String> packages) {
        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false; // clearApplicationUserData: API 28+
            DevicePolicyManager dpm = (DevicePolicyManager) getSystemService(Context.DEVICE_POLICY_SERVICE);
            ComponentName admin = HotelAdminReceiver.getComponentName(this);
            if (dpm == null || !dpm.isDeviceOwnerApp(getPackageName()) || packages == null) return false;
            java.util.concurrent.Executor exec = getMainExecutor();
            for (String pkg : packages) {
                if (pkg == null || pkg.equals(getPackageName())) continue;
                try {
                    dpm.clearApplicationUserData(admin, pkg, exec, (p, ok) -> { });
                } catch (Exception ignored) {}
            }
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    /** Full factory reset of the device (Device Owner). Irreversible. */
    private boolean factoryReset() {
        try {
            DevicePolicyManager dpm = (DevicePolicyManager) getSystemService(Context.DEVICE_POLICY_SERVICE);
            if (dpm == null || !dpm.isDeviceOwnerApp(getPackageName())) return false;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                // wipeData throws here for apps targeting Android 14 and later.
                dpm.wipeDevice(0);
            } else {
                dpm.wipeData(0);
            }
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    // The player can't self-start from its boot receiver on Android 12+/14
    // (background-activity-launch is blocked). This launcher IS the home app and
    // is allow-listed to start activities, so on boot we launch the player when
    // its "autostart on boot" setting is enabled.
    private boolean hotelAutoLaunched = false;
    private static final String HOTEL_AUTOLAUNCH = "autolaunch";

    private boolean setHotelAutoLaunch(String pkg) {
        getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE).edit()
                .putString(HOTEL_AUTOLAUNCH, pkg == null ? "" : pkg).apply();
        return true;
    }

    // In hotel mode, force-launch the admin's chosen app right after boot so the
    // guest always lands on it (e.g. the TV app on its last channel).
    private void maybeHotelAutoLaunch() {
        if (hotelAutoLaunched) return;
        hotelAutoLaunched = true;
        if (android.os.SystemClock.elapsedRealtime() > 120000) return; // only right after a real boot
        SharedPreferences p = getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE);
        if (!p.getBoolean(HOTEL_ACTIVE, false)) return;
        String pkg = p.getString(HOTEL_AUTOLAUNCH, "");
        if (pkg == null || pkg.isEmpty()) return;
        try {
            PackageManager pm = getPackageManager();
            Intent intent = pm.getLeanbackLaunchIntentForPackage(pkg);
            if (intent == null) intent = pm.getLaunchIntentForPackage(pkg);
            if (intent != null) {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(intent);
            }
        } catch (Exception ignored) {
        }
    }

    private void maybeAutostartPlayer() {
        if (playerAutostartChecked) return;
        playerAutostartChecked = true;
        // In hotel mode the admin's auto-launch choice wins over player autostart.
        SharedPreferences hp = getSharedPreferences(HOTEL_PREFS, MODE_PRIVATE);
        if (hp.getBoolean(HOTEL_ACTIVE, false) && !hp.getString(HOTEL_AUTOLAUNCH, "").isEmpty()) return;
        // Only right after a real boot — so returning to HOME later (or the
        // launcher being recreated) doesn't keep re-launching the player.
        if (android.os.SystemClock.elapsedRealtime() > 120000) return;
        // The query starts the player's process and waits for it. On the main
        // thread that froze the home screen for as long, right after boot, when
        // the box is at its slowest.
        new Thread(() -> {
            if (!isPlayerAutostartEnabled()) return;
            runOnUiThread(() -> {
                // Unless the user has opened something else in the meantime.
                if (_resumed) startPlayer();
            });
        }, "player-autostart").start();
    }

    private void startPlayer() {
        try {
            PackageManager pm = getPackageManager();
            Intent intent = pm.getLeanbackLaunchIntentForPackage(PLAYER_PACKAGE);
            if (intent == null) intent = pm.getLaunchIntentForPackage(PLAYER_PACKAGE);
            if (intent != null) {
                intent.putExtra("autostart", true);
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(intent);
            }
        } catch (Exception ignored) {
        }
    }

    private boolean isPlayerAutostartEnabled() {
        android.database.Cursor cursor = null;
        try {
            cursor = getContentResolver().query(
                    Uri.parse("content://cz.smotrim.player.autostart/state"),
                    null, null, null, null);
            if (cursor != null && cursor.moveToFirst()) {
                return cursor.getInt(0) == 1;
            }
        } catch (Exception ignored) {
        } finally {
            if (cursor != null) cursor.close();
        }
        return false;
    }

    private boolean openSettings() {
        return launchActivityFromAction(Settings.ACTION_SETTINGS);
    }

    private boolean openAppInfo(String packageName) {
        Intent intent = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", packageName, null));

        return tryStartActivity(intent);
    }

    private boolean uninstallApp(String packageName) {
        Intent intent = new Intent(Intent.ACTION_DELETE)
                .setData(Uri.fromParts("package", packageName, null));

        return tryStartActivity(intent);
    }

    private boolean isAppInstalled(String packageName) {
        try {
            getPackageManager().getPackageInfo(packageName, 0);
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    // Returns the installed app's versionName, or null if it isn't installed.
    private String getAppVersion(String packageName) {
        try {
            return getPackageManager().getPackageInfo(packageName, 0).versionName;
        } catch (Exception e) {
            return null;
        }
    }

    private boolean installApk(String filePath) {
        try {
            java.io.File file = new java.io.File(filePath);
            Uri uri = androidx.core.content.FileProvider.getUriForFile(
                    this, getPackageName() + ".provider", file);
            Intent intent = new Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    private boolean checkForGetContentAvailability() {
        List<ResolveInfo> intentActivities = getPackageManager().queryIntentActivities(
                new Intent(Intent.ACTION_GET_CONTENT, null).setTypeAndNormalize("image/*"),
                0);

        return !intentActivities.isEmpty();
    }

    private boolean isDefaultLauncher() {
        Intent intent = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME);
        ResolveInfo defaultLauncher = getPackageManager().resolveActivity(intent, 0);

        if (defaultLauncher != null && defaultLauncher.activityInfo != null) {
            return defaultLauncher.activityInfo.packageName.equals(getPackageName());
        }

        return false;
    }

    private boolean startAmbientMode() {
        Intent intent = new Intent(Intent.ACTION_MAIN)
                .setClassName("com.android.systemui", "com.android.systemui.Somnambulator");

        return tryStartActivity(intent);
    }

    private Map<String, Object> getActiveNetworkInformation() {
        try {
            ConnectivityManager connectivityManager = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                return NetworkUtils.getNetworkInformation(this, connectivityManager.getActiveNetwork());
            } else {
                // noinspection deprecation
                return NetworkUtils.getNetworkInformation(this, connectivityManager.getActiveNetworkInfo());
            }
        } catch (Exception e) {
            e.printStackTrace();
            Map<String, Object> map = new java.util.HashMap<>();
            map.put(NetworkUtils.KEY_NETWORK_TYPE, NetworkUtils.NETWORK_TYPE_UNKNOWN);
            map.put(NetworkUtils.KEY_NETWORK_ACCESS, false);
            map.put(NetworkUtils.KEY_INTERNET_ACCESS, false);
            map.put(NetworkUtils.KEY_WIRELESS_SIGNAL_LEVEL, 0);
            return map;
        }
    }

    private boolean tryStartActivity(Intent intent) {
        boolean success = true;

        try {
            startActivity(intent);
        } catch (Exception ignored) {
            success = false;
        }

        return success;
    }

    /**
     * Encodes [drawable] for the Dart side, downscaled to at most [maxWidth].
     *
     * This used to PNG-encode the drawable at its full intrinsic size, which was
     * the single most expensive thing the launcher did at startup — lossless PNG
     * of a full-resolution banner costs tens of milliseconds each, multiplied by
     * every installed app. Scaling first and encoding WEBP is an order of
     * magnitude cheaper and produces far fewer bytes to ship over the channel,
     * with no visible difference on a TV card.
     */
    private byte[] drawableToByteArray(Drawable drawable, int maxWidth) {
        if (drawable.getIntrinsicWidth() <= 0 || drawable.getIntrinsicHeight() <= 0) {
            return new byte[0];
        }

        Bitmap bitmap;
        if (drawable instanceof BitmapDrawable bitmapDrawable && bitmapDrawable.getBitmap() != null) {
            bitmap = bitmapDrawable.getBitmap();
        } else {
            // Rasterise straight at the target size, so a vector or adaptive icon
            // never allocates a full-size bitmap just to be scaled down after.
            bitmap = drawableToBitmap(drawable, maxWidth);
        }

        if (bitmap.getWidth() > maxWidth) {
            int targetHeight = Math.max(1,
                    Math.round(bitmap.getHeight() * (maxWidth / (float) bitmap.getWidth())));
            try {
                bitmap = Bitmap.createScaledBitmap(bitmap, maxWidth, targetHeight, true);
            } catch (Throwable t) {
                // Config.HARDWARE bitmaps cannot be read back for scaling. Shipping
                // the image at its original size is better than shipping none.
                t.printStackTrace();
            }
        }

        // Deliberately no recycle() here. A BitmapDrawable obtained from the
        // PackageManager can be backed by a bitmap the system's resource cache
        // still owns and hands out again; freeing that by hand breaks icons
        // process-wide. These bitmaps are short-lived, so leave them to the GC.
        return compress(bitmap);
    }

    /**
     * WEBP, falling back to PNG.
     *
     * Deliberately uses the plain WEBP constant rather than the API 30
     * WEBP_LOSSY one: a version-guarded enum constant is a linkage error waiting
     * to happen on the wide range of Android TV builds this runs on, and the
     * saving over WEBP is not worth that. Any failure still falls back to PNG so
     * a card always gets bytes to show.
     */
    @SuppressWarnings("deprecation")
    private static byte[] compress(Bitmap bitmap) {
        try {
            ByteArrayOutputStream stream = new ByteArrayOutputStream();
            if (bitmap.compress(Bitmap.CompressFormat.WEBP, 92, stream)) {
                return stream.toByteArray();
            }
        } catch (Throwable t) {
            t.printStackTrace();
        }

        ByteArrayOutputStream stream = new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, stream);
        return stream.toByteArray();
    }

    Bitmap drawableToBitmap(Drawable drawable, int maxWidth) {
        int width = drawable.getIntrinsicWidth();
        int height = drawable.getIntrinsicHeight();

        if (width > maxWidth) {
            height = Math.max(1, Math.round(height * (maxWidth / (float) width)));
            width = maxWidth;
        }

        Bitmap bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);

        Canvas canvas = new Canvas(bitmap);
        drawable.setBounds(0, 0, canvas.getWidth(), canvas.getHeight());
        drawable.draw(canvas);
        return bitmap;
    }

    private int getActiveNetworkTransportType() {
        try {
            ConnectivityManager connectivityManager = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            if (connectivityManager == null) return -1;
            
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                android.net.Network activeNetwork = connectivityManager.getActiveNetwork();
                if (activeNetwork != null) {
                    NetworkCapabilities capabilities = connectivityManager.getNetworkCapabilities(activeNetwork);
                    if (capabilities != null) {
                        if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                            return ConnectivityManager.TYPE_WIFI;
                        } else if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) {
                            return ConnectivityManager.TYPE_MOBILE;
                        } else if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) {
                            return ConnectivityManager.TYPE_ETHERNET;
                        } else if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                            return ConnectivityManager.TYPE_VPN;
                        }
                    }
                }
            } else {
                // noinspection deprecation
                android.net.NetworkInfo activeNetworkInfo = connectivityManager.getActiveNetworkInfo();
                if (activeNetworkInfo != null) {
                    return activeNetworkInfo.getType();
                }
            }
        } catch (Exception e) {
            e.printStackTrace();
        }
        return -1;
    }

    /** Maps the -1 "no permission" sentinel to a channel error. */
    private static void reportDataUsage(long usage, MethodChannel.Result result) {
        if (usage == -1) {
            result.error("PERMISSION_DENIED", "Usage stats permission not granted", null);
        } else {
            result.success(usage);
        }
    }

    private long getDailyDataUsage() {
        if (!checkUsageStatsPermission()) {
            return -1;
        }

        NetworkStatsManager networkStatsManager = (NetworkStatsManager) getSystemService(Context.NETWORK_STATS_SERVICE);
        if (networkStatsManager == null)
            return 0;



        java.util.Calendar calendar = java.util.Calendar.getInstance();
        calendar.set(java.util.Calendar.HOUR_OF_DAY, 0);
        calendar.set(java.util.Calendar.MINUTE, 0);
        calendar.set(java.util.Calendar.SECOND, 0);
        calendar.set(java.util.Calendar.MILLISECOND, 0);
        long startTime = calendar.getTimeInMillis();
        long endTime = System.currentTimeMillis();

        long totalBytes = 0;
        try {
            NetworkStats.Bucket wifiBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_WIFI,
                    null,
                    startTime,
                    endTime);
            totalBytes += wifiBucket.getRxBytes() + wifiBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket mobileBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_MOBILE,
                    null,
                    startTime,
                    endTime);
            totalBytes += mobileBucket.getRxBytes() + mobileBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket ethernetBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_ETHERNET,
                    null,
                    startTime,
                    endTime);
            totalBytes += ethernetBucket.getRxBytes() + ethernetBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        return totalBytes;
    }

    private long getWeeklyDataUsage() {
        if (!checkUsageStatsPermission()) {
            return -1;
        }

        NetworkStatsManager networkStatsManager = (NetworkStatsManager) getSystemService(Context.NETWORK_STATS_SERVICE);
        if (networkStatsManager == null)
            return 0;



        java.util.Calendar calendar = java.util.Calendar.getInstance();
        calendar.set(java.util.Calendar.DAY_OF_WEEK, calendar.getFirstDayOfWeek());
        calendar.set(java.util.Calendar.HOUR_OF_DAY, 0);
        calendar.set(java.util.Calendar.MINUTE, 0);
        calendar.set(java.util.Calendar.SECOND, 0);
        calendar.set(java.util.Calendar.MILLISECOND, 0);
        long startTime = calendar.getTimeInMillis();
        long endTime = System.currentTimeMillis();

        long totalBytes = 0;
        try {
            NetworkStats.Bucket wifiBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_WIFI,
                    null,
                    startTime,
                    endTime);
            totalBytes += wifiBucket.getRxBytes() + wifiBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket mobileBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_MOBILE,
                    null,
                    startTime,
                    endTime);
            totalBytes += mobileBucket.getRxBytes() + mobileBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket ethernetBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_ETHERNET,
                    null,
                    startTime,
                    endTime);
            totalBytes += ethernetBucket.getRxBytes() + ethernetBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        return totalBytes;
    }

    private long getMonthlyDataUsage() {
        if (!checkUsageStatsPermission()) {
            return -1;
        }

        NetworkStatsManager networkStatsManager = (NetworkStatsManager) getSystemService(Context.NETWORK_STATS_SERVICE);
        if (networkStatsManager == null)
            return 0;



        java.util.Calendar calendar = java.util.Calendar.getInstance();
        calendar.set(java.util.Calendar.DAY_OF_MONTH, 1);
        calendar.set(java.util.Calendar.HOUR_OF_DAY, 0);
        calendar.set(java.util.Calendar.MINUTE, 0);
        calendar.set(java.util.Calendar.SECOND, 0);
        calendar.set(java.util.Calendar.MILLISECOND, 0);
        long startTime = calendar.getTimeInMillis();
        long endTime = System.currentTimeMillis();

        long totalBytes = 0;
        try {
            NetworkStats.Bucket wifiBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_WIFI,
                    null,
                    startTime,
                    endTime);
            totalBytes += wifiBucket.getRxBytes() + wifiBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket mobileBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_MOBILE,
                    null,
                    startTime,
                    endTime);
            totalBytes += mobileBucket.getRxBytes() + mobileBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        try {
            NetworkStats.Bucket ethernetBucket = networkStatsManager.querySummaryForDevice(
                    ConnectivityManager.TYPE_ETHERNET,
                    null,
                    startTime,
                    endTime);
            totalBytes += ethernetBucket.getRxBytes() + ethernetBucket.getTxBytes();
        } catch (Exception e) {
            e.printStackTrace();
        }

        return totalBytes;
    }

    private boolean checkUsageStatsPermission() {
        AppOpsManager appOps = (AppOpsManager) getSystemService(Context.APP_OPS_SERVICE);
        int mode = appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS,
                android.os.Process.myUid(), getPackageName());
        return mode == AppOpsManager.MODE_ALLOWED;
    }

    private void requestUsageStatsPermission() {
        Intent intent = new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS);
        tryStartActivity(intent);
    }

    private boolean checkWriteSettingsPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return Settings.System.canWrite(this);
        }
        return true;
    }

    private void requestWriteSettingsPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Intent intent = new Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS);
            intent.setData(Uri.parse("package:" + getPackageName()));
            tryStartActivity(intent);
        }
    }

    private boolean setSystemBrightness(int brightness) {
        if (checkWriteSettingsPermission()) {
            try {
                android.content.ContentResolver resolver = getContentResolver();
                // 1. Standard Android brightness
                Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS_MODE, Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL);
                Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, brightness);
                
                // 2. Try common TV "Backlight" keys (Vendor specific)
                Settings.System.putInt(resolver, "backlight", brightness);
                Settings.System.putInt(resolver, "backlight_level", brightness);
                
                return true;
            } catch (Exception e) {
                // Ignore errors on specific keys as they may not exist
                return true; 
            }
        }
        return false;
    }

    private boolean openDefaultLauncherSettings() {
        // 1. Try Android TV home settings
        Intent homeIntent = new Intent(Settings.ACTION_HOME_SETTINGS);
        if (tryStartActivity(homeIntent)) {
            return true;
        }

        // 2. Try manage default apps settings
        Intent defaultAppsIntent = new Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS);
        if (tryStartActivity(defaultAppsIntent)) {
            return true;
        }

        // 3. Fallback to main settings
        return launchActivityFromAction(Settings.ACTION_SETTINGS);
    }

    // Boxes sold with 1 or 1.5 GB; those with 2 GB report about 1.8.
    private static final long LOW_END_MEMORY_BYTES = 1700L * 1024 * 1024;

    /** Whether this box is weak enough to start out in light mode. */
    private boolean isLowEndDevice() {
        ActivityManager manager = (ActivityManager) getSystemService(Context.ACTIVITY_SERVICE);
        if (manager == null) return false;
        if (manager.isLowRamDevice()) return true;
        ActivityManager.MemoryInfo info = new ActivityManager.MemoryInfo();
        manager.getMemoryInfo(info);
        return info.totalMem < LOW_END_MEMORY_BYTES;
    }

    private boolean openWifiSettings() {
        // 1. The full system page: networks, passwords, switching Wi-Fi on. On a
        // TV it covers a wired connection too.
        if (tryStartActivity(new Intent(Settings.ACTION_WIFI_SETTINGS))) {
            return true;
        }

        // 2. General wireless settings
        if (tryStartActivity(new Intent(Settings.ACTION_WIRELESS_SETTINGS))) {
            return true;
        }

        // 3. The small Wi-Fi panel (Android 10 and later)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                && tryStartActivity(new Intent(Settings.Panel.ACTION_WIFI))) {
            return true;
        }

        // 4. Final fallback - open main settings
        return launchActivityFromAction(Settings.ACTION_SETTINGS);
    }

    private boolean openScreensaverSettings() {
        // 1. Try Android TV specific screensaver settings (DaydreamActivity - from
        // Aerial Views)
        Intent tvIntent = new Intent(Intent.ACTION_MAIN);
        tvIntent.setClassName("com.android.tv.settings",
                "com.android.tv.settings.device.display.daydream.DaydreamActivity");
        if (tryStartActivity(tvIntent)) {
            return true;
        }

        // 2. Try standard Android screensaver/dream settings
        Intent dreamIntent = new Intent(Settings.ACTION_DREAM_SETTINGS);
        if (tryStartActivity(dreamIntent)) {
            return true;
        }

        // 3. FALLBACK: Try Display Settings (often contains screensaver on newer
        // Android TV/Google TV)
        Intent displayIntent = new Intent(Settings.ACTION_DISPLAY_SETTINGS);
        if (tryStartActivity(displayIntent)) {
            return true;
        }

        // 4. Final fallback - open main settings
        return launchActivityFromAction(Settings.ACTION_SETTINGS);
    }

    private List<Map<String, Object>> getTvInputs() {
        List<Map<String, Object>> result = new ArrayList<>();
        try {
            TvInputManager manager = (TvInputManager) getSystemService(Context.TV_INPUT_SERVICE);
            if (manager != null) {
                List<TvInputInfo> inputs = manager.getTvInputList();
                for (TvInputInfo input : inputs) {
                    if (input.isPassthroughInput()) {
                        Map<String, Object> map = new HashMap<>();
                        map.put("id", input.getId());
                        CharSequence label = input.loadLabel(this);
                        map.put("label", label != null ? label.toString() : input.getId());
                        map.put("type", input.getType());
                        result.add(map);
                    }
                }
            }
        } catch (Exception e) {
            // TIF might not be supported or initialized on emulator
        }
        return result;
    }

    private boolean launchTvInput(String inputId) {
        try {
            Uri uri = TvContract.buildChannelUriForPassthroughInput(inputId);
            Intent intent = new Intent(Intent.ACTION_VIEW);
            intent.setData(uri);
            intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            return tryStartActivity(intent);
        } catch (Exception e) {
            return false;
        }
    }

    private boolean checkNotificationListenerPermission() {
        String packageName = getPackageName();
        String flat = Settings.Secure.getString(getContentResolver(), "enabled_notification_listeners");
        if (flat != null) {
            String[] names = flat.split(":");
            for (String name : names) {
                ComponentName cn = ComponentName.unflattenFromString(name);
                if (cn != null && cn.getPackageName().equals(packageName)) {
                    return true;
                }
            }
        }
        return false;
    }

    private boolean requestNotificationListenerPermission() {
        try {
            Intent intent = new Intent("android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS");
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(intent);
            return true;
        } catch (Exception e) {
            e.printStackTrace();
            return false;
        }
    }

    private List<Map<String, Object>> getActiveNotifications() {
        List<Map<String, Object>> list = new ArrayList<>();
        LauncherNotificationListenerService service = LauncherNotificationListenerService.getInstance();
        if (service == null) {
            return list;
        }
        try {
            StatusBarNotification[] sbns = service.getActiveNotifications();
            if (sbns != null) {
                // Sorted, so identical states produce equal lists and the event
                // handler can recognise and skip them.
                Map<String, Integer> counts = new java.util.TreeMap<>();
                for (StatusBarNotification sbn : sbns) {
                    if (sbn.isClearable()) {
                        String pkg = sbn.getPackageName();
                        // Not getOrDefault: it needs Android 7, and on 5 and 6
                        // the resulting NoSuchMethodError is not an Exception,
                        // so the catch below let it take the launcher down.
                        Integer count = counts.get(pkg);
                        counts.put(pkg, count == null ? 1 : count + 1);
                    }
                }
                for (Map.Entry<String, Integer> entry : counts.entrySet()) {
                    Map<String, Object> map = new HashMap<>();
                    map.put("packageName", entry.getKey());
                    map.put("count", entry.getValue());
                    list.add(map);
                }
            }
        } catch (Exception e) {
            e.printStackTrace();
        }
        return list;
    }

    private boolean checkOverlayPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            return Settings.canDrawOverlays(this);
        }
        return true;
    }

    private boolean requestOverlayPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                Intent intent = new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:" + getPackageName()));
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                startActivity(intent);
                return true;
            } catch (Exception e) {
                try {
                    Intent intent = new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION);
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    startActivity(intent);
                    return true;
                } catch (Exception ex) {
                    ex.printStackTrace();
                    return false;
                }
            }
        }
        return true;
    }

}
