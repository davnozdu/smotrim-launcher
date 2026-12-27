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
import 'dart:convert';
import 'dart:io';
import 'dart:collection';
import 'package:collection/collection.dart' as collection;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:drift/drift.dart';
import 'package:flauncher/database.dart';
import 'package:flauncher/flauncher_channel.dart';
import 'package:flutter/foundation.dart' hide Category;
import 'package:flutter/widgets.dart' hide Category;

import '../models/app.dart';
import '../models/category.dart';

/// Insertion-ordered cache with a hard entry cap.
///
/// The icon and banner caches used to be plain unbounded maps: on a box with a
/// large app list they grew until every decoded image was resident at once,
/// which on a low-RAM TV stick is the difference between smooth scrolling and
/// constant eviction churn.
class _LruCache<K, V> {
  _LruCache(this._maxEntries);

  final int _maxEntries;
  final Map<K, V> _entries = {};

  bool containsKey(K key) => _entries.containsKey(key);

  V? operator [](K key) {
    final value = _entries.remove(key);
    if (value == null) return null;
    _entries[key] = value; // Re-insert so it counts as most recently used.
    return value;
  }

  void operator []=(K key, V value) {
    _entries.remove(key);
    _entries[key] = value;
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void remove(K key) => _entries.remove(key);

  void clear() => _entries.clear();
}

class AppsService extends ChangeNotifier with WidgetsBindingObserver {
  final FLauncherChannel _fLauncherChannel;
  final FLauncherDatabase _database;

  // Enough to cover a full screen of cards several times over, while staying
  // bounded. Banners are the bigger of the two, hence the smaller cap.
  static const int _iconCacheSize = 60;
  static const int _bannerCacheSize = 40;

  // Hard ceiling on how long the home screen may stay behind its loading
  // spinner. Startup normally takes well under a second, so reaching this means
  // something is wrong — and showing a partly-populated launcher is strictly
  // better than showing one that never loads.
  static const Duration _initTimeout = Duration(seconds: 20);
  static const Duration _backgroundRefreshTimeout = Duration(seconds: 90);

  // The app list could not be read, and the home screen shows saved data.
  bool _refreshPending = false;

  bool _initialized = false;
  bool _disposed = false;
  StreamSubscription? _appsChangedSubscription;

  /// Package events are handled strictly one after another. Handling one awaits
  /// the database, so two in quick succession (ADDED then CHANGED, which is what
  /// an install sends) used to interleave and could leave a category holding an
  /// App object the service no longer knew about.
  Future<void> _appsChangedQueue = Future<void>.value();

  /// Apps in the database that the last app query did not report.
  Set<String> _missingPackageNames = {};
  Timer? _missingAppsRetryTimer;

  /// When to query again while known apps are missing (a partial list right
  /// after boot).
  final List<Duration> _missingAppsRetryDelays;

  List<LauncherSection> _launcherSections = List.empty(growable: true);
  Map<String, App> _applications = Map();
  final _LruCache<String, Uint8List> _iconCache = _LruCache(_iconCacheSize);
  final _LruCache<String, Uint8List> _bannerCache = _LruCache(_bannerCacheSize);
  // Bumped when an app's custom banner changes, so only the affected card
  // reloads its image (instead of every card on every notifyListeners()).
  final Map<String, int> _bannerVersions = {};

  int bannerVersion(String packageName) => _bannerVersions[packageName] ?? 0;

  // Apps known to ship no banner. Without this every such card, each time it
  // scrolled back into view, asked the platform for a banner it already knew
  // was not there, and that request queued ahead of real work on the serial
  // background channel. Bounded by the number of installed apps.
  final Set<String> _noBanner = {};

  /// Forgets everything cached about [packageName]'s artwork and makes its card
  /// reload it -- an updated app may well have a new icon.
  void _invalidateArtwork(String packageName) {
    _iconCache.remove(packageName);
    _bannerCache.remove(packageName);
    _noBanner.remove(packageName);
    _bannerVersions[packageName] = bannerVersion(packageName) + 1;
  }

  /// Swaps a freshly reported [newApp] in for [existing], carrying over the
  /// user's state: hidden flag, category placement and last launch.
  ///
  /// Pass [categoriesToSort] when updating many apps: touched categories are
  /// collected there for the caller to sort once, instead of once per app.
  void _replaceApp(App existing, App newApp, {Set<Category>? categoriesToSort}) {
    newApp.hidden = existing.hidden;
    // Dropped before, so a "recently used" row forgot the app on every update.
    newApp.lastLaunchedAt = existing.lastLaunchedAt;
    newApp.categoryOrders = Map.from(existing.categoryOrders);
    // Set only for system Settings; a package event does not carry it.
    newApp.action ??= existing.action;
    for (final categoryId in newApp.categoryOrders.keys) {
      final category = _categoriesById[categoryId];
      if (category == null) continue;
      // By package name, not identity: the category may hold another instance.
      final index = category.applications
          .indexWhere((app) => app.packageName == newApp.packageName);
      if (newApp.hidden) {
        // A hidden app is absent from its categories on purpose. Adding it
        // back unconditionally made it reappear on the home screen every time
        // it was updated.
        if (index != -1) category.applications.removeAt(index);
        continue;
      }
      if (index != -1) {
        category.applications[index] = newApp;
      } else {
        category.applications.add(newApp);
      }
      if (categoriesToSort != null) {
        categoriesToSort.add(category);
      } else {
        sortCategory(category);
      }
    }
    _applications[newApp.packageName] = newApp;
  }

  Map<int, Category> _categoriesById = Map();
  Map<String, Category>? _categoriesByNameCache;
  Category? _fallbackCategoryCache;

  void _invalidateCategoryCache() {
    _categoriesByNameCache = null;
    _fallbackCategoryCache = null;
    _categoriesViewCache = null;
  }

  void _invalidateApplicationsCache() {
    _sortedApplicationsCache = null;
  }

  // Cached SharedPreferences instance to avoid repeated disk I/O
  SharedPreferences? _prefs;
  Future<SharedPreferences> get _prefsAsync async {
    _prefs ??= await SharedPreferences.getInstance();
    return _prefs!;
  }

  bool get initialized => _initialized;

  String? _pendingReorderFocusPackage;
  int? _pendingReorderFocusCategoryId;
  String? get pendingReorderFocusPackage => _pendingReorderFocusPackage;
  int? get pendingReorderFocusCategoryId => _pendingReorderFocusCategoryId;
  void clearPendingReorderFocusPackage() {
    _pendingReorderFocusPackage = null;
    _pendingReorderFocusCategoryId = null;
  }

  void setPendingReorderFocus(String packageName, int categoryId) {
    _pendingReorderFocusPackage = packageName;
    _pendingReorderFocusCategoryId = categoryId;
  }

  // Both getters allocate, and both get read from build methods, so their result
  // is memoised until something actually changes it.
  List<App>? _sortedApplicationsCache;
  List<Category>? _categoriesViewCache;

  List<App> get applications => _sortedApplicationsCache ??= UnmodifiableListView(
      _applications.values.sortedBy((application) => application.name));

  List<LauncherSection> get launcherSections =>
      List.unmodifiable(_launcherSections);

  List<Category> get categories => _categoriesViewCache ??= _categoriesById
      .values
      .map((category) => category.unmodifiable())
      .toList(growable: false);

  AppsService(
    this._fLauncherChannel,
    this._database, {
    List<Duration> missingAppsRetryDelays = const [
      Duration(seconds: 30),
      Duration(minutes: 2),
    ],
  })  : _missingAppsRetryDelays = missingAppsRetryDelays {
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  // The system is short of memory (onTrimMemory). The framework drops its
  // decoded-image cache on its own; the encoded bytes held here are ours to
  // give back. Cards on screen keep showing what they already decoded, the
  // rest simply fetch again when they next appear.
  @override
  void didHaveMemoryPressure() {
    _iconCache.clear();
    _bannerCache.clear();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _disposed = true;
    _appsChangedSubscription?.cancel();
    _missingAppsRetryTimer?.cancel();
    _iconCache.clear();
    _bannerCache.clear();
    _noBanner.clear();
    super.dispose();
  }

  // Platform events and in-flight database writes can land after the provider is
  // gone; notifying then throws instead of being a harmless no-op.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  Future<void> _init() async {
    // `_initialized` gates the entire home screen: while it is false the user
    // sees nothing but a spinner. Two things used to be able to pin it there —
    // an exception (no handler) and, worse, a dependency that simply never
    // answered (no timeout, so nothing to catch). Both are covered here: come
    // what may, the launcher gives up waiting and renders what it has.
    try {
      await _showSavedState().timeout(_initTimeout);
    } catch (e) {
      debugPrint("AppsService: no saved state to show: $e");
    }
    final bool homeInUse = _initialized;
    if (homeInUse) {
      // Let that screen appear before the box gets busy with the app list. The
      // limit is for a launcher started in the background, which draws nothing.
      await WidgetsBinding.instance.endOfFrame
          .timeout(const Duration(seconds: 1), onTimeout: () {});
    }
    if (_disposed) return;

    // Package changes are listened to from here on, but wait in the queue until
    // the app list is there. Listening only afterwards missed whatever happened
    // during the query, which may take a while in the background.
    final Future<void> firstRefresh = _firstRefresh(homeInUse);
    _appsChangedQueue = firstRefresh;
    _appsChangedSubscription = _fLauncherChannel.addAppsChangedListener(
        (event) => _enqueue(() => _handleAppsChanged(event)));
    await firstRefresh;

    _initialized = true;
    notifyListeners();

    _scheduleMissingAppsRetry(0);
  }

  Future<void> _firstRefresh(bool homeInUse) async {
    try {
      await _refreshState(shouldNotifyListeners: false, background: homeInUse)
          .timeout(homeInUse ? _backgroundRefreshTimeout : _initTimeout);
      if (_database.wasCreated) {
        await _initDefaultCategories().timeout(_initTimeout);
      } else {
        await _migrateFavoritesFirst().timeout(_initTimeout);
      }
    } catch (e, stackTrace) {
      _refreshPending = homeInUse;
      debugPrint("AppsService init failed or timed out: $e\n$stackTrace");
    }
  }

  // What the database does not hold about the apps, so that the home screen can
  // be drawn from saved data alone.
  static const String _snapshotKey = "apps_snapshot";
  String? _savedSnapshot;

  /// Shows the home screen as it was left, before the platform is asked what is
  /// installed.
  ///
  /// That question means reading the label of every app out of its APK, which on
  /// a slow box takes seconds, and until it was answered there was nothing but a
  /// spinner. A box short of memory kills the launcher while a video plays, so
  /// this happened on ordinary Home presses, not only after boot.
  /// [_refreshState] follows and corrects whatever has changed.
  Future<void> _showSavedState() async {
    final String? snapshot = (await _prefsAsync).getString(_snapshotKey);
    if (snapshot == null) return;
    final Map<String, dynamic> saved = jsonDecode(snapshot);
    final Set<String> away = Set.from(saved["away"]);
    final Set<String> sideloaded = Set.from(saved["sideloaded"]);
    final Map<String, dynamic> actions = saved["actions"];

    final apps = await _database.getApplications();
    if (_database.wasCreated || apps.isEmpty) return;
    for (final app in apps) {
      app.sideloaded = sideloaded.contains(app.packageName);
      app.action = actions[app.packageName];
    }
    await _loadSections(apps.where((app) => !away.contains(app.packageName)));
    if (_disposed || _launcherSections.isEmpty) return;

    _savedSnapshot = snapshot;
    _initialized = true;
    notifyListeners();
  }

  Future<void> _saveSnapshot() async {
    final snapshot = jsonEncode({
      // In the database but not on the screen: disabled apps, for one. Without
      // this they would flash up on every start.
      "away": _missingPackageNames.toList()..sort(),
      "sideloaded": [
        for (final app in _applications.values)
          if (app.sideloaded) app.packageName
      ]..sort(),
      "actions": {
        for (final app in _applications.values)
          if (app.action != null) app.packageName: app.action
      },
    });
    if (snapshot == _savedSnapshot) return;
    _savedSnapshot = snapshot;
    await (await _prefsAsync).setString(_snapshotKey, snapshot);
  }

  /// Runs [action] once every package change queued before it has finished.
  Future<void> _enqueue(Future<void> Function() action) =>
      _appsChangedQueue = _appsChangedQueue.then((_) async {
        if (_disposed) return;
        try {
          await action();
        } catch (e, stackTrace) {
          // One bad event must not stop the ones queued behind it.
          debugPrint("AppsService: handling a package change failed: $e");
          debugPrintStack(stackTrace: stackTrace);
        }
      });

  Future<void> _handleAppsChanged(Map<dynamic, dynamic> event) async {
    String? changedPackageName;
    if (event.containsKey('packageName')) {
      changedPackageName = event['packageName'];
    } else if (event.containsKey('activityInfo')) {
      changedPackageName = event['activityInfo']['packageName'];
    }

    if (changedPackageName != null) {
      _invalidateArtwork(changedPackageName);
    }

    switch (event["action"]) {
      case "PACKAGE_ADDED":
      case "PACKAGE_CHANGED":
        Map<dynamic, dynamic> applicationInfo = event['activityInfo'];
        App newApp = App.fromSystem(applicationInfo);
        App? existingApp = _applications[newApp.packageName] ??
            (await _savedApps([newApp.packageName]))[newApp.packageName];
        await _database.persistApps([_buildAppCompanion(applicationInfo)]);

        if (existingApp != null) {
          _replaceApp(existingApp, newApp);
        } else {
          _applications[newApp.packageName] = newApp;
          final targetCategory =
              _findTargetCategoryForNewApp(newApp.sideloaded);
          if (targetCategory != null) {
            await addToCategory(newApp, targetCategory,
                shouldNotifyListeners: false);
          }
        }
        _missingPackageNames.remove(newApp.packageName);
        break;
      case "PACKAGES_AVAILABLE":
        List<dynamic> applicationsInfo = event["activitiesInfo"];
        final Map<String, App> savedApps = await _savedApps(applicationsInfo
            .map((applicationInfo) => applicationInfo['packageName'] as String));
        await _database
            .persistApps((applicationsInfo).map(_buildAppCompanion));

        final Set<Category> categoriesToSort = {};
        for (Map<dynamic, dynamic> applicationInfo in applicationsInfo) {
          App newApp = App.fromSystem(applicationInfo);
          App? existingApp =
              _applications[newApp.packageName] ?? savedApps[newApp.packageName];

          if (existingApp != null) {
            _replaceApp(existingApp, newApp, categoriesToSort: categoriesToSort);
          } else {
            _applications[newApp.packageName] = newApp;
          }
          _missingPackageNames.remove(newApp.packageName);
          _invalidateArtwork(newApp.packageName);
        }
        categoriesToSort.forEach(sortCategory);
        break;
      case "PACKAGE_DISABLED":
        // The database rows stay, so the app returns to its sections when it is
        // enabled again. Apps launched by an action (system Settings) have no
        // start screen of their own.
        final App? disabled = _applications[event['packageName']];
        if (disabled == null || disabled.action != null) return;
        _applications.remove(disabled.packageName);
        _missingPackageNames.add(disabled.packageName);
        _removeFromCategories(disabled);
        break;
      case "PACKAGE_REMOVED":
        String packageName = event['packageName'];
        await _database.deleteApps([packageName]);
        _missingPackageNames.remove(packageName);
        _bannerVersions.remove(packageName);

        App? application = _applications.remove(packageName);
        if (application != null) _removeFromCategories(application);
        break;
    }

    // Last, not first: the awaits above let a build re-create the memoised list
    // from the state before this event.
    _invalidateApplicationsCache();
    notifyListeners();
    await _saveSnapshot();
  }

  void _removeFromCategories(App application) {
    for (final categoryId in application.categoryOrders.keys) {
      _categoriesById[categoryId]
          ?.applications
          .removeWhere((app) => app.packageName == application.packageName);
    }
  }

  /// Saved copies, with their saved sections, of the given apps that are not in
  /// memory but are in the database. Used when apps missing from the last app
  /// query come back.
  Future<Map<String, App>> _savedApps(Iterable<String> packageNames) async {
    final Set<String> wanted =
        packageNames.where((pkg) => !_applications.containsKey(pkg)).toSet();
    if (wanted.isEmpty) return {};
    final Map<String, App> saved = {
      for (final App app in await _database.getApplications())
        if (wanted.contains(app.packageName)) app.packageName: app
    };
    if (saved.isEmpty) return saved;
    for (final AppCategory appCategory in await _database.getAppsCategories()) {
      saved[appCategory.appPackageName]
          ?.categoryOrders[appCategory.categoryId] = appCategory.order;
    }
    return saved;
  }

  void _scheduleMissingAppsRetry(int attempt) {
    if (_disposed || (!_refreshPending && _missingPackageNames.isEmpty)) return;
    if (attempt >= _missingAppsRetryDelays.length) {
      if (_refreshPending) return; // Nothing is known about the missing ones.
      _enqueue(_deleteUninstalledMissingApps);
      return;
    }
    _missingAppsRetryTimer = Timer(_missingAppsRetryDelays[attempt], () async {
      await _enqueue(_retryMissingApps);
      _scheduleMissingAppsRetry(attempt + 1);
    });
  }

  /// Rebuilds the home screen only if a missing app has turned up. Usually none
  /// has (a disabled app is missing on every start), and a rebuild would undo a
  /// card move the user is in the middle of.
  Future<void> _retryMissingApps() async {
    final appsFromSystem =
        await _fLauncherChannel.getApplications(background: true);
    final bool found = _refreshPending ||
        appsFromSystem
            .any((app) => _missingPackageNames.contains(app['packageName']));
    if (!found || _disposed) return;
    await _refreshState(appsFromSystem: appsFromSystem);
    _refreshPending = false;
  }

  /// Deletes the apps still missing after the retries that PackageManager
  /// confirms are not installed (uninstalled while the launcher was not
  /// running). The rest keep their sections.
  Future<void> _deleteUninstalledMissingApps() async {
    final List<String> uninstalled = await _fLauncherChannel
        .getUninstalledPackages(_missingPackageNames.toList());
    debugPrint('AppsService: still missing $_missingPackageNames, '
        'uninstalled $uninstalled');
    if (uninstalled.isEmpty) return;
    await _database.deleteApps(uninstalled);
    _missingPackageNames.removeAll(uninstalled);
    await _saveSnapshot();
  }

  // There is deliberately no startup icon pre-cache any more.
  //
  // It made sense when the home screen built every card up front. Now the
  // screen is lazy and each card requests its own image, while the native side
  // serves these calls on a *serial* background queue. Warming dozens of apps
  // at launch therefore did not help anything: it put requests for apps that
  // are not on screen ahead of the ones that are, so the visible icons were the
  // last to arrive.

  AppsCompanion _buildAppCompanion(dynamic data) {
    String? version = data["version"];
    if (version == null) {
      version = "";
    }

    return AppsCompanion(
        packageName: Value(data["packageName"]),
        name: Value(data["name"]),
        version: Value(version),
        hidden: const Value.absent());
  }

  Future<void> _initDefaultCategories() {
    final tvApplications = _applications.values
        .where((application) => application.sideloaded == false);
    final nonTvApplications = _applications.values
        .where((application) => application.sideloaded == true);

    return _database.transaction(() async {
      await addCategory("Favorites", shouldNotifyListeners: false);

      if (nonTvApplications.isNotEmpty) {
        int categoryId = await addCategory(
          "Non-TV Apps",
          shouldNotifyListeners: false,
        );
        Category nonTvAppsCategory = _categoriesById[categoryId]!;
        await addAllToCategory(nonTvApplications, nonTvAppsCategory,
            shouldNotifyListeners: false);
      }

      if (tvApplications.isNotEmpty) {
        int categoryId = await addCategory("TV Apps",
            type: CategoryType.grid, shouldNotifyListeners: false);

        Category tvAppsCategory = _categoriesById[categoryId]!;
        await addAllToCategory(tvApplications, tvAppsCategory,
            shouldNotifyListeners: false);
      }
    });
  }

  // One-time migration for existing installs: move the "Favorites" category to
  // the top of the home screen (above the app categories). New installs already
  // seed it first, so this only fixes boxes created before that change.
  static const String _favoritesFirstMigrationKey = "favorites_first_migration_done";

  Future<void> _migrateFavoritesFirst() async {
    final prefs = await _prefsAsync;
    if (prefs.getBool(_favoritesFirstMigrationKey) ?? false) return;

    final index = _launcherSections.indexWhere(
        (section) => section is Category && section.name == "Favorites");
    if (index > 0) {
      moveSectionInMemory(index, 0);
      await persistSectionsOrder();
    }

    await prefs.setBool(_favoritesFirstMigrationKey, true);
  }

  Future<void> _refreshState({
    bool shouldNotifyListeners = true,
    bool background = false,
    List<Map<dynamic, dynamic>>? appsFromSystem,
  }) async {
    // What the launcher knew before this query: telling a new app from a known
    // one that is in no section depends on it. Asking now also opens the
    // database while the platform is still collecting the app list.
    final Future<List<App>> knownAppsFuture = _database.getApplications();
    appsFromSystem ??=
        await _fLauncherChannel.getApplications(background: background);
    Iterable<MapEntry<String, (Map, AppsCompanion)>> appEntries =
        appsFromSystem.map((appFromSystem) => new MapEntry(
            appFromSystem['packageName'],
            (appFromSystem, _buildAppCompanion(appFromSystem))));
    Map<String, (Map, AppsCompanion)> appsFromSystemByPackageName =
        Map.fromEntries(appEntries);

    final Set<String> knownPackageNames = (await knownAppsFuture)
        .map((application) => application.packageName)
        .toSet();

    // Known apps missing from this query keep their rows and sections. Right
    // after boot some TVs report only part of the installed apps; uninstalls are
    // deleted by the PACKAGE_REMOVED event instead.
    _missingPackageNames = knownPackageNames
        .where((pkg) => !appsFromSystemByPackageName.containsKey(pkg))
        .toSet();
    if (_missingPackageNames.isNotEmpty) {
      debugPrint(
          'AppsService: app query missed known apps $_missingPackageNames');
    }

    await _database.transaction(() async {
      await _database.persistApps(
          appsFromSystemByPackageName.values.map((record) => record.$2));
    });

    // Read the apps back only after persisting, so the rows reflect what the
    // system just reported. (This query used to be issued twice: once before
    // the write — whose result was silently discarded — and once after.)
    //
    // The sections are read here too, not before the app query: the home screen
    // is already in use by then (see _showSavedState), and whatever the user
    // rearranged while the platform was answering would be lost from it.
    final List<App> apps = [];
    for (final App saved in await _database.getApplications()) {
      final Map? fromSystem = appsFromSystemByPackageName[saved.packageName]?.$1;
      if (fromSystem == null) continue;
      if (fromSystem.containsKey('action')) {
        saved.action = fromSystem['action'];
      }
      if (fromSystem.containsKey('sideloaded')) {
        saved.sideloaded = fromSystem['sideloaded'];
      }
      apps.add(saved);
    }
    final Set<String> packagesInSections = await _loadSections(apps);

    // Installed while the launcher was not running. A known app without
    // sections was taken out of them by the user, so that one stays out.
    //
    // On the very first start there are no sections yet, so this does nothing:
    // _initDefaultCategories creates them and distributes the apps.
    for (final application in _applications.values.toList()) {
      if (knownPackageNames.contains(application.packageName) ||
          packagesInSections.contains(application.packageName)) continue;
      final targetCategory =
          _findTargetCategoryForNewApp(application.sideloaded);
      if (targetCategory != null) {
        await addToCategory(application, targetCategory,
            shouldNotifyListeners: false);
      }
    }

    if (shouldNotifyListeners) {
      notifyListeners();
    }
    await _saveSnapshot();
  }

  /// The app to keep in memory for [fresh], just read from the database: the one
  /// already there if nothing about it has changed. Its card then stays as it is
  /// instead of being built again.
  App _reuse(App fresh) {
    final App? current = _applications[fresh.packageName];
    if (current == null ||
        current.name != fresh.name ||
        current.version != fresh.version ||
        current.hidden != fresh.hidden) return fresh;
    current.sideloaded = fresh.sideloaded;
    current.action = fresh.action;
    // The one in memory may be newer: launching saves it without waiting.
    current.lastLaunchedAt ??= fresh.lastLaunchedAt;
    current.categoryOrders = {};
    return current;
  }

  /// Reads the sections from the database and puts [apps] into them. Returns the
  /// packages that are in at least one.
  Future<Set<String>> _loadSections(Iterable<App> apps) async {
    Future<List<AppCategory>> appsCategoriesFuture =
        _database.getAppsCategories();
    Future<List<Category>> categoriesFuture = _database.getCategories();
    Future<List<LauncherSpacer>> spacersFuture = _database.getLauncherSpacers();

    await Future.wait([appsCategoriesFuture, categoriesFuture, spacersFuture]);

    List<AppCategory> appsCategories = await appsCategoriesFuture;
    List<Category> categories = await categoriesFuture;
    List<LauncherSpacer> spacers = await spacersFuture;

    _categoriesById = Map.fromEntries(
        categories.map((category) => MapEntry(category.id, category)));
    _invalidateCategoryCache();
    _invalidateApplicationsCache();
    _applications = {
      for (final application in apps)
        application.packageName: _reuse(application)
    };

    _launcherSections.clear();
    _launcherSections.addAll(categories);
    _launcherSections.addAll(spacers);
    _launcherSections.sort((ls0, ls1) => ls0.order.compareTo(ls1.order));

    Map<String, List<AppCategory>> appsCategoriesByPackage = {};
    if (appsCategories.isNotEmpty) {
      for (AppCategory appCategory in appsCategories) {
        (appsCategoriesByPackage[appCategory.appPackageName] ??= [])
            .add(appCategory);
      }
    }

    for (App application in _applications.values) {
      List<AppCategory>? currentApplicationCategories =
          appsCategoriesByPackage[application.packageName];

      if (currentApplicationCategories != null) {
        for (AppCategory appCategory in currentApplicationCategories) {
          final category = _categoriesById[appCategory.categoryId];
          if (category != null) {
            application.categoryOrders[category.id] = appCategory.order;
            if (!application.hidden) {
              category.applications.add(application);
            }
          }
        }
      }
    }

    for (Category category in _categoriesById.values) {
      sortCategory(category);
    }
    return appsCategoriesByPackage.keys.toSet();
  }

  void sortCategory(Category category) {
    if (category.sort == CategorySort.alphabetical) {
      category.applications.sortBy((application) => application.name);
    } else if (category.sort == CategorySort.lastUsed) {
      category.applications.sort((a, b) {
        final aTime =
            a.lastLaunchedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bTime =
            b.lastLaunchedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return bTime.compareTo(aTime); // Descending (newest first)
      });
    } else {
      category.applications.sort((a, b) {
        final aOrder = a.categoryOrders[category.id] ?? double.infinity;
        final bOrder = b.categoryOrders[category.id] ?? double.infinity;
        if (aOrder == bOrder) return a.packageName.compareTo(b.packageName);
        return aOrder.compareTo(bOrder);
      });
    }
  }

  /// Finds the appropriate category for a newly installed app.
  /// Returns "TV Apps" for TV apps, "Non-TV Apps" for sideloaded apps,
  /// or falls back to first non-Favorites category if defaults don't exist.
  Category? _findTargetCategoryForNewApp(bool isSideloaded) {
    if (_categoriesById.isEmpty) return null;

    if (_categoriesByNameCache == null) {
      _categoriesByNameCache = {};
      for (var c in _categoriesById.values) {
        _categoriesByNameCache!.putIfAbsent(c.name.toLowerCase(), () => c);
      }
      _fallbackCategoryCache = _categoriesById.values.firstWhere(
        (c) => c.name.toLowerCase() != 'favorites',
        orElse: () => _categoriesById.values.first,
      );
    }

    final targetName = isSideloaded ? "non-tv apps" : "tv apps";
    return _categoriesByNameCache![targetName] ?? _fallbackCategoryCache;
  }

  // Image loading is deliberately the plain, original implementation: check the
  // cache, otherwise ask the platform. An earlier version wrapped this in an
  // in-flight request map returning SynchronousFuture for cache hits, and on a
  // real box the card Futures simply never completed -- the platform thread sat
  // idle at zero work while every card span forever, so the request was never
  // even reaching the channel. Whatever the exact interaction was, this layer is
  // on the path to the very first thing the user sees and is not the place to be
  // clever.
  Future<Uint8List> getAppBanner(String packageName) async {
    if (_bannerCache.containsKey(packageName)) {
      return _bannerCache[packageName]!;
    }

    try {
      final prefs = await _prefsAsync;
      final customBannerPath = prefs.getString('custom_banner_$packageName');
      if (customBannerPath != null) {
        final file = File(customBannerPath);
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          _bannerCache[packageName] = bytes;
          return bytes;
        }
      }
    } on FileSystemException {
      // File was deleted between check and read - clear stale reference
      final prefs = await _prefsAsync;
      await prefs.remove('custom_banner_$packageName');
    } catch (_) {
      // Ignore other errors reading custom banner
    }

    if (_noBanner.contains(packageName)) return Uint8List(0);

    final bytes = await _fLauncherChannel.getApplicationBanner(packageName);
    if (bytes.isNotEmpty) {
      _bannerCache[packageName] = bytes;
    } else {
      _noBanner.add(packageName);
    }
    return bytes;
  }

  Future<void> setCustomAppBanner(String packageName, String imagePath) async {
    final prefs = await _prefsAsync;
    await prefs.setString('custom_banner_$packageName', imagePath);
    _bannerCache.remove(packageName);
    _bannerVersions[packageName] = bannerVersion(packageName) + 1;
    notifyListeners();
  }

  Future<void> removeCustomAppBanner(String packageName) async {
    final prefs = await _prefsAsync;
    final customBannerPath = prefs.getString('custom_banner_$packageName');
    if (customBannerPath != null) {
      try {
        await File(customBannerPath).delete();
      } catch (_) {
        // Ignore file deletion errors
      }
    }
    await prefs.remove('custom_banner_$packageName');
    _bannerCache.remove(packageName);
    _bannerVersions[packageName] = bannerVersion(packageName) + 1;
    notifyListeners();
  }

  Future<bool> hasCustomBanner(String packageName) async {
    final prefs = await _prefsAsync;
    return prefs.containsKey('custom_banner_$packageName');
  }

  Future<Uint8List> getAppIcon(String packageName) async {
    if (_iconCache.containsKey(packageName)) {
      return _iconCache[packageName]!;
    }
    final bytes = await _fLauncherChannel.getApplicationIcon(packageName);
    if (bytes.isNotEmpty) {
      _iconCache[packageName] = bytes;
    }
    return bytes;
  }

  Future<void> launchApp(App app) async {
    app.lastLaunchedAt = DateTime.now();

    // Start the app first: the user pressed OK and everything else can wait.
    // Persisting the timestamp used to be awaited before the intent was even
    // sent, and the notify that followed rebuilt the whole home screen at the
    // exact moment responsiveness matters most.
    final Future<void> launch = app.action == null
        ? _fLauncherChannel.launchApp(app.packageName)
        : _fLauncherChannel.launchActivityFromAction(app.action!);

    unawaited(_database
        .updateApp(app.packageName,
            AppsCompanion(lastLaunchedAt: Value(app.lastLaunchedAt)))
        .then((_) {
      // Only a "recently used" category actually renders this value, so there
      // is nothing to repaint otherwise.
      if (_categoriesById.values
          .any((category) => category.sort == CategorySort.lastUsed)) {
        for (final category in _categoriesById.values) {
          if (category.sort == CategorySort.lastUsed) sortCategory(category);
        }
        notifyListeners();
      }
    }).catchError((Object e) {
      debugPrint("Could not record last launch of ${app.packageName}: $e");
    }));

    return launch;
  }

  Future<void> openAppInfo(App app) =>
      _fLauncherChannel.openAppInfo(app.packageName);

  Future<void> uninstallApp(App app) =>
      _fLauncherChannel.uninstallApp(app.packageName);

  Future<void> openSettings() => _fLauncherChannel.openSettings();

  Future<bool> isDefaultLauncher() => _fLauncherChannel.isDefaultLauncher();

  Future<void> startAmbientMode() => _fLauncherChannel.startAmbientMode();

  Future<void> addToCategory(App app, Category category,
      {bool shouldNotifyListeners = true}) async {
    await addAllToCategory([app], category,
        shouldNotifyListeners: shouldNotifyListeners);
  }

  Future<void> addAllToCategory(Iterable<App> apps, Category category,
      {bool shouldNotifyListeners = true}) async {
    if (apps.isEmpty) return;

    final categoryFound = _categoriesById[category.id];
    if (categoryFound == null) return;

    int nextOrder = await _database.nextAppCategoryOrder(categoryFound.id) ?? 0;
    List<AppsCategoriesCompanion> batch = [];

    // The database insert ignores conflicts, but the in-memory list did not:
    // re-adding an app (e.g. via autoPopulateCategory) duplicated its card.
    final existing = categoryFound.applications
        .map((application) => application.packageName)
        .toSet();

    for (final app in apps) {
      if (!existing.add(app.packageName)) continue;

      batch.add(AppsCategoriesCompanion.insert(
        categoryId: categoryFound.id,
        appPackageName: app.packageName,
        order: nextOrder,
      ));
      app.categoryOrders[categoryFound.id] = nextOrder;
      // Category lists hold visible apps only; showApplication adds the rest.
      if (!app.hidden) categoryFound.applications.add(app);
      nextOrder++;
    }

    if (batch.isEmpty) return;

    await _database.insertAppsCategories(batch);

    sortCategory(categoryFound); // also for new apps, which arrive without notify
    if (shouldNotifyListeners) {
      notifyListeners();
    }
  }

  Future<void> removeFromCategory(App application, Category category) async {
    await _database.deleteAppCategory(category.id, application.packageName);
    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      application.categoryOrders.remove(categoryFound.id);
      categoryFound.applications.remove(application);

      notifyListeners();
    }
  }

  /// Auto-populates a category based on its special name
  /// For TV Apps: adds all non-sideloaded apps
  /// For Non-TV Apps: adds all sideloaded apps
  Future<void> autoPopulateCategory(Category category) async {
    // Get the actual category from internal map
    if (!_categoriesById.containsKey(category.id)) {
      return;
    }
    Category actualCategory = _categoriesById[category.id]!;

    Iterable<App> appsToAdd;

    switch (actualCategory.name) {
      case 'TV Apps':
        appsToAdd =
            _applications.values.where((app) => !app.sideloaded && !app.hidden);
        break;
      case 'Non-TV Apps':
        appsToAdd =
            _applications.values.where((app) => app.sideloaded && !app.hidden);
        break;
      default:
        return; // Not a special category
    }

    await addAllToCategory(appsToAdd, actualCategory);
  }

  // === FAVORITES METHODS ===

  /// Gets the Favorites category, creating it if it doesn't exist
  Future<Category> getOrCreateFavoritesCategory() async {
    // Look for existing Favorites category
    Category? favorites = _categoriesById.values
        .firstWhereOrNull((category) => category.name == 'Favorites');

    if (favorites != null) {
      return favorites;
    }

    // Create Favorites category if it doesn't exist
    int categoryId =
        await addCategory('Favorites', shouldNotifyListeners: false);
    return _categoriesById[categoryId]!;
  }

  /// Checks if an app is in the Favorites category
  bool isAppInFavorites(App app) {
    Category? favorites = _categoriesById.values
        .firstWhereOrNull((category) => category.name == 'Favorites');

    if (favorites == null) {
      return false;
    }

    return favorites.applications.any((a) => a.packageName == app.packageName);
  }

  /// Adds an app to Favorites
  Future<void> addToFavorites(App app) async {
    Category favorites = await getOrCreateFavoritesCategory();

    // Check if already in favorites
    if (!favorites.applications.any((a) => a.packageName == app.packageName)) {
      await addToCategory(app, favorites);
    }
  }

  /// Removes an app from Favorites
  Future<void> removeFromFavorites(App app) async {
    Category? favorites = _categoriesById.values
        .firstWhereOrNull((category) => category.name == 'Favorites');

    if (favorites != null) {
      await removeFromCategory(app, favorites);
    }
  }

  /// Toggles an app in/out of Favorites
  Future<void> toggleFavorite(App app) async {
    if (isAppInFavorites(app)) {
      await removeFromFavorites(app);
    } else {
      await addToFavorites(app);
    }
  }

  Future<void> saveApplicationOrderInCategory(Category category) async {
    if (!_categoriesById.containsKey(category.id)) {
      return;
    }

    Category categoryFound = _categoriesById[category.id]!;
    List<App> applications = categoryFound.applications;
    List<AppsCategoriesCompanion> orderedAppCategories = [];

    for (int i = 0; i < applications.length; ++i) {
      // In memory too: sorting goes by this value, so with only the database
      // updated the next sort put the category back into its previous order.
      applications[i].categoryOrders[categoryFound.id] = i;
      orderedAppCategories.add(AppsCategoriesCompanion(
        categoryId: Value(categoryFound.id),
        appPackageName: Value(applications[i].packageName),
        order: Value(i),
      ));
    }
    await _database.replaceAppsCategories(orderedAppCategories);
    notifyListeners();
  }

  void reorderApplication(Category category, int oldIndex, int newIndex) {
    if (!_categoriesById.containsKey(category.id)) {
      return;
    }
    Category categoryFound = _categoriesById[category.id]!;
    List<App> applications = categoryFound.applications;
    App application = applications.removeAt(oldIndex);
    applications.insert(newIndex, application);

    notifyListeners();
  }

  /// Puts a category back into its saved order after a move was cancelled.
  void cancelReorderApplication(Category category) {
    final categoryFound = _categoriesById[category.id];
    if (categoryFound == null) return;
    sortCategory(categoryFound);
    notifyListeners();
  }

  Future<int> addCategory(String categoryName,
      {CategorySort sort = Category.Sort,
      CategoryType type = Category.Type,
      int columnsCount = Category.ColumnsCount,
      int rowHeight = Category.RowHeight,
      bool shouldNotifyListeners = true}) async {
    int order = _launcherSections.length;

    // Failures used to be swallowed and reported as id -1, which callers then
    // dereferenced with `!` and crashed on. Let the error propagate instead.
    final int newCategoryId = await _database.transaction(() async {
      return await _database.insertCategory(
          CategoriesCompanion.insert(
            name: categoryName,
            order: order,
            sort: Value(sort),
            type: Value(type),
            columnsCount: Value(columnsCount),
            rowHeight: Value(rowHeight),
          ));
    });

    Category newCategory = Category(
        id: newCategoryId,
        name: categoryName,
        sort: sort,
        type: type,
        columnsCount: columnsCount,
        rowHeight: rowHeight,
        order: order);

    _categoriesById[newCategoryId] = newCategory;
    _invalidateCategoryCache();
    _launcherSections.add(newCategory);

    if (shouldNotifyListeners) {
      notifyListeners();
    }

    return newCategoryId;
  }

  Future<void> updateCategory(int categoryId, String name, CategorySort sort,
      CategoryType type, int columnsCount, int rowHeight,
      {bool shouldNotifyListeners = true}) async {
    Category? category = _categoriesById[categoryId];
    assert(category != null);

    await _database.updateCategory(
        categoryId,
        CategoriesCompanion(
            name: Value(name),
            sort: Value(sort),
            type: Value(type),
            columnsCount: Value(columnsCount),
            rowHeight: Value(rowHeight)));

    CategorySort oldSort = category!.sort;

    category.name = name;
    _invalidateCategoryCache();
    category.sort = sort;
    category.type = type;
    category.columnsCount = columnsCount;
    category.rowHeight = rowHeight;

    if (oldSort != sort) {
      sortCategory(category);
    }

    if (shouldNotifyListeners) {
      notifyListeners();
    }
  }

  Future<void> addSpacer(int height) async {
    int order = launcherSections.length;
    int spacerId = await _database.insertSpacer(
        LauncherSpacersCompanion.insert(height: height, order: order));

    _launcherSections
        .add(LauncherSpacer(id: spacerId, height: height, order: order));

    notifyListeners();
  }

  Future<void> updateSpacerHeight(LauncherSpacer spacer, int height) async {
    await _database.updateSpacer(
        spacer.id, LauncherSpacersCompanion(height: Value(height)));

    spacer.height = height;
    notifyListeners();
  }

  Future<void> renameCategory(Category category, String categoryName) async {
    await _database.updateCategory(
        category.id, CategoriesCompanion(name: Value(categoryName)));

    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      categoryFound.name = categoryName;
      _invalidateCategoryCache();
      notifyListeners();
    }
  }

  Future<void> deleteSection(int index) async {
    assert(index < _launcherSections.length);

    LauncherSection section = _launcherSections[index];
    if (section is Category) {
      await _database.deleteCategory(section.id);
      _categoriesById.remove(section.id);
      _invalidateCategoryCache();
    } else {
      await _database.deleteSpacer(section.id);
    }

    _launcherSections.removeAt(index);

    notifyListeners();
  }

  void moveSectionInMemory(int oldIndex, int newIndex) {
    if (oldIndex < 0 ||
        oldIndex >= _launcherSections.length ||
        newIndex < 0 ||
        newIndex >= _launcherSections.length) return;

    final section = _launcherSections.removeAt(oldIndex);
    _launcherSections.insert(newIndex, section);
    notifyListeners();
  }

  Future<void> persistSectionsOrder() async {
    List<CategoriesCompanion> orderedCategories = [];
    List<LauncherSpacersCompanion> orderedSpacers = [];

    for (int i = 0; i < _launcherSections.length; ++i) {
      LauncherSection section = _launcherSections[i];
      // Update the order property on the object itself
      if (section is Category)
        section.order = i;
      else if (section is LauncherSpacer) section.order = i;

      if (section is Category) {
        orderedCategories
            .add(CategoriesCompanion(id: Value(section.id), order: Value(i)));
      } else {
        orderedSpacers.add(
            LauncherSpacersCompanion(id: Value(section.id), order: Value(i)));
      }
    }

    await Future.wait([
      _database.updateCategories(orderedCategories),
      _database.updateSpacers(orderedSpacers)
    ]);
  }

  Future<void> moveSection(int oldIndex, int newIndex) async {
    moveSectionInMemory(oldIndex, newIndex);
    await persistSectionsOrder();
  }

  Future<void> hideApplication(App application) async {
    await _database.updateApp(
        application.packageName, const AppsCompanion(hidden: Value(true)));

    final applicationFound = _applications[application.packageName];
    if (applicationFound != null) {
      applicationFound.hidden = true;

      for (int categoryId in applicationFound.categoryOrders.keys) {
        final category = _categoriesById[categoryId];
        if (category != null) {
          category.applications.removeWhere((application0) =>
              application0.packageName == application.packageName);
        }
      }

      notifyListeners();
    }
  }

  Future<void> showApplication(App application) async {
    await _database.updateApp(
        application.packageName, const AppsCompanion(hidden: Value(false)));

    final applicationFound = _applications[application.packageName];
    if (applicationFound != null) {
      applicationFound.hidden = false;

      // Always re-insert the instance this service owns. Putting the caller's
      // (possibly stale) copy into a category left the category holding an
      // object that later updates would no longer touch.
      for (int categoryId in applicationFound.categoryOrders.keys) {
        final category = _categoriesById[categoryId];
        if (category != null) {
          if (!category.applications.contains(applicationFound)) {
            category.applications.add(applicationFound);
          }
          sortCategory(category);
        }
      }

      notifyListeners();
    }
  }

  Future<void> setCategoryType(Category category, CategoryType type,
      {bool shouldNotifyListeners = true}) async {
    await _database.updateCategory(
        category.id, CategoriesCompanion(type: Value(type)));

    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      categoryFound.type = type;
      _invalidateCategoryCache();

      if (shouldNotifyListeners) {
        notifyListeners();
      }
    }
  }

  Future<void> setCategorySort(Category category, CategorySort sort) async {
    await _database.updateCategory(
        category.id, CategoriesCompanion(sort: Value(sort)));
    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      categoryFound.sort = sort;
      _invalidateCategoryCache();
      sortCategory(categoryFound);

      notifyListeners();
    }
  }

  Future<void> setCategoryColumnsCount(
      Category category, int columnsCount) async {
    await _database.updateCategory(
        category.id, CategoriesCompanion(columnsCount: Value(columnsCount)));

    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      categoryFound.columnsCount = columnsCount;
      _invalidateCategoryCache();

      notifyListeners();
    }
  }

  Future<void> setCategoryRowHeight(Category category, int rowHeight) async {
    await _database.updateCategory(
        category.id, CategoriesCompanion(rowHeight: Value(rowHeight)));

    final categoryFound = _categoriesById[category.id];
    if (categoryFound != null) {
      categoryFound.rowHeight = rowHeight;
      _invalidateCategoryCache();
      notifyListeners();
    }
  }
}
