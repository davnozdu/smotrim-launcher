import 'dart:async';
import 'dart:io';

import 'package:flauncher/actions.dart';
import 'package:flauncher/database.dart';
import 'package:flauncher/flauncher.dart';
import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/l10n/app_localizations.dart';
import 'package:flauncher/models/app.dart';
import 'package:flauncher/models/category.dart';
import 'package:flauncher/providers/apps_service.dart';
import 'package:flauncher/providers/hotel_mode_service.dart';
import 'package:flauncher/providers/launcher_state.dart';
import 'package:flauncher/providers/notifications_service.dart';
import 'package:flauncher/providers/settings_service.dart';
import 'package:flauncher/providers/tv_inputs_service.dart';
import 'package:flauncher/providers/update_service.dart';
import 'package:flauncher/providers/wallpaper_service.dart';
import 'package:flauncher/widgets/add_to_category_dialog.dart';
import 'package:flauncher/widgets/app_card.dart';
import 'package:flauncher/widgets/application_info_panel.dart';
import 'package:flauncher/widgets/focusable_icon_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeChannel extends FLauncherChannel {
  final List<String> launched = [];

  @override
  Future<List<Map<dynamic, dynamic>>> getApplications({bool background = false}) => Completer<List<Map<dynamic, dynamic>>>().future;
  @override
  Future<Uint8List> getApplicationIcon(String packageName) async => Uint8List(0);
  @override
  Future<Uint8List> getApplicationBanner(String packageName) async => Uint8List(0);
  bool isHomeApp = true;
  @override
  Future<bool> isDefaultLauncher() async => isHomeApp;
  @override
  Future<bool> isAppInstalled(String packageName) async => false;
  @override
  Future<String?> getAppVersion(String packageName) async => null;
  @override
  Future<List<Map<dynamic, dynamic>>> getTvInputs() async => [];
  @override
  Future<bool> checkNotificationListenerPermission() async => false;
  @override
  Future<void> launchApp(String packageName) async => launched.add(packageName);
}

/// The real service minus its database: sections are handed in ready-made.
class _FakeAppsService extends AppsService {
  final List<LauncherSection> _sections;
  int saves = 0;

  _FakeAppsService(FLauncherChannel channel, this._sections)
      : super(channel, FLauncherDatabase.inMemory());

  Category _find(Category category) =>
      _sections.whereType<Category>().firstWhere((other) => other.id == category.id);

  @override
  bool get initialized => true;
  @override
  List<LauncherSection> get launcherSections => _sections;
  @override
  void reorderApplication(Category category, int oldIndex, int newIndex) {
    final applications = _find(category).applications;
    applications.insert(newIndex, applications.removeAt(oldIndex));
    notifyListeners();
  }
  @override
  void cancelReorderApplication(Category category) {
    _find(category).applications.sort(
        (a, b) => a.categoryOrders[category.id]!.compareTo(b.categoryOrders[category.id]!));
    notifyListeners();
  }
  @override
  Future<void> saveApplicationOrderInCategory(Category category) async => saves++;
}

Category _section(int id, CategoryType type, int count) {
  final category = Category(id: id, name: 'Section $id', order: id, type: type);
  for (var i = 0; i < count; i++) {
    category.applications.add(App(packageName: 's$id.a$i', name: 's$id.a$i', version: '1', hidden: false)
      ..categoryOrders[id] = i);
  }
  return category;
}

void main() {
  late _FakeChannel channel;
  late _FakeAppsService apps;
  late LauncherState launcherState;

  /// Calls that reached the platform, by name.
  late List<String> platformCalls;

  Future<void> pumpHome(WidgetTester tester, List<LauncherSection> sections,
      {Map<String, Object> settingsValues = const {},
      Map<String, Object>? network,
      bool closable = false,
      Size startSize = const Size(1920, 1080)}) async {
    platformCalls = [];
    for (final name in ['method', 'method_bg']) {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          MethodChannel('cz.smotrim.launcher/$name'), (call) async {
        platformCalls.add(call.method);
        return call.method == 'getActiveNetworkInformation' ? network : true;
      });
    }
    // As in main().
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    tester.view.physicalSize = startSize;
    tester.view.devicePixelRatio = 2; // 960x540 dp, a 1080p TV
    addTearDown(tester.view.reset);
    // The test font is far wider than the real one and overflows the menu.
    tester.platformDispatcher.textScaleFactorTestValue = 0.5;
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    for (final name in ['event_network', 'event_apps', 'event_notifications']) {
      tester.binding.defaultBinaryMessenger.setMockStreamHandler(
          EventChannel('cz.smotrim.launcher/$name'), MockStreamHandler.inline(onListen: (_, __) {}));
    }
    SharedPreferences.setMockInitialValues(settingsValues);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => Directory.systemTemp.path);
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;

    channel = _FakeChannel();
    apps = _FakeAppsService(channel, sections);
    launcherState = LauncherState(closable: closable);
    final settings = SettingsService(prefs);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsService>.value(value: settings),
        ChangeNotifierProvider<AppsService>.value(value: apps),
        ChangeNotifierProvider<LauncherState>.value(value: launcherState),
        ChangeNotifierProvider(create: (_) => WallpaperService(channel, settings)),
        ChangeNotifierProvider(create: (_) => TvInputsService(channel)),
        ChangeNotifierProvider(create: (_) => NotificationsService(channel)),
        ChangeNotifierProvider(create: (_) => UpdateService(prefs, channel)),
        ChangeNotifierProvider(create: (_) => HotelModeService(prefs, channel)),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        shortcuts: {
          ...WidgetsApp.defaultShortcuts,
          const SingleActivator(LogicalKeyboardKey.select): const ActivateIntent(),
        },
        home: Builder(
          builder: (context) => Actions(
            actions: {BackIntent: BackAction(context)},
            child: FLauncher(),
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    apps.dispose();
    // The start-up guard timer of the service.
    await tester.pump(const Duration(seconds: 30));
  }

  /// The card that has focus, or null when focus is elsewhere.
  String? focused() => FocusManager.instance.primaryFocus?.context
      ?.findAncestorWidgetOfExactType<AppCard>()
      ?.application
      .packageName;

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    // Back has no physical key of its own in the simulator's tables.
    await tester.sendKeyEvent(key,
        physicalKey: key == LogicalKeyboardKey.goBack ? PhysicalKeyboardKey.escape : null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<void> focusFirstCard(WidgetTester tester) async {
    if (focused() == null) await press(tester, LogicalKeyboardKey.arrowDown);
    expect(focused(), 's1.a0');
  }

  List<String> order(int id) => [
        for (final app in apps.launcherSections.whereType<Category>().firstWhere((c) => c.id == id).applications)
          app.packageName
      ];

  /// Long press on OK, then "Reorder" from the menu.
  Future<void> startMoving(WidgetTester tester) async {
    final card = tester.state(find.byWidgetPredicate(
        (widget) => widget is AppCard && widget.application.packageName == focused()));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 520)));
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ApplicationInfoPanel), findsOneWidget);
    // Still held: must not press the menu's first item.
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(ApplicationInfoPanel), findsOneWidget);
    expect(find.byType(AddToCategoryDialog), findsNothing);
    Navigator.of(card.context, rootNavigator: true).pop(ApplicationInfoPanelResult.reorderApp);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('rows far below the screen are not built', (tester) async {
    await pumpHome(tester, [for (var id = 1; id <= 14; id++) _section(id, CategoryType.row, 8)]);
    expect(find.text('s1.a0'), findsWidgets);
    final built = {
      for (final card in tester.widgetList<AppCard>(find.byType(AppCard, skipOffstage: false))) card.category.id
    };
    expect(built, contains(1));
    expect(built.length, lessThan(12), reason: 'built $built');
    expect(built, isNot(contains(14)));
    await close(tester);
  });

  testWidgets('D-pad down crosses several tall spacers', (tester) async {
    await pumpHome(tester, [
      _section(1, CategoryType.row, 8),
      for (var i = 1; i <= 5; i++) LauncherSpacer(id: i, height: 150, order: i),
      _section(2, CategoryType.row, 8),
    ]);
    await focusFirstCard(tester);
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(focused(), 's2.a0');
    await close(tester);
  });

  testWidgets('D-pad down visits every section and up returns', (tester) async {
    await pumpHome(tester, [
      _section(1, CategoryType.row, 8),
      _section(2, CategoryType.row, 8),
      for (var i = 1; i <= 3; i++) LauncherSpacer(id: i, height: 150, order: i),
      _section(3, CategoryType.row, 8),
      _section(4, CategoryType.grid, 4),
      _section(5, CategoryType.row, 8),
      _section(6, CategoryType.row, 8),
      _section(7, CategoryType.row, 8),
    ]);
    await focusFirstCard(tester);
    String section() => focused()?.split('.').first ?? 'none';

    final down = [section()];
    for (var i = 2; i <= 7; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
      down.add(section());
    }
    expect(down, ['s1', 's2', 's3', 's4', 's5', 's6', 's7']);

    final up = [section()];
    for (var i = 6; i >= 1; i--) {
      await press(tester, LogicalKeyboardKey.arrowUp);
      up.add(section());
    }
    expect(up, down.reversed);
    await close(tester);
  });

  testWidgets('a change to the app list does not rebuild the cards', (tester) async {
    await pumpHome(tester, [for (var id = 1; id <= 4; id++) _section(id, CategoryType.row, 6)]);
    var cards = 0;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is AppCard) cards++;
    };
    apps.notifyListeners();
    await tester.pump();
    expect(cards, 0);

    // Only the section that did change.
    apps.launcherSections.whereType<Category>().first.applications.removeLast();
    apps.notifyListeners();
    await tester.pump();
    debugOnRebuildDirtyWidget = null;
    expect(cards, inInclusiveRange(1, 6));
    expect(find.text('s1.a5'), findsNothing);
    await close(tester);
  });

  testWidgets('in light mode a key press is drawn without animation', (tester) async {
    await pumpHome(tester, [for (var id = 1; id <= 4; id++) _section(id, CategoryType.row, 10)],
        settingsValues: {'light_mode': true});
    await focusFirstCard(tester);
    for (final key in [LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowDown]) {
      await tester.sendKeyEvent(key);
      var frames = 0;
      while (tester.binding.hasScheduledFrame && frames < 20) {
        await tester.pump(const Duration(milliseconds: 16));
        frames++;
      }
      expect(frames, lessThanOrEqualTo(2));
    }
    await close(tester);
  });

  // The saved home screen is ready before Android has laid out the window. The
  // focused card was then centered in a window of no size, and the screen came
  // up scrolled down.
  testWidgets('the start shows the top of the screen', (tester) async {
    await pumpHome(tester, [_section(1, CategoryType.row, 2), _section(2, CategoryType.grid, 30)],
        startSize: Size.zero);
    tester.view.physicalSize = const Size(1920, 1080);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(focused(), 's1.a0');
    final scroll = tester.state<ScrollableState>(find
        .descendant(of: find.byType(CustomScrollView), matching: find.byType(Scrollable))
        .first);
    expect(scroll.position.pixels, 0);
    await close(tester);
  });

  testWidgets('Back closes the launcher only if it is not the home app', (tester) async {
    await pumpHome(tester, [_section(1, CategoryType.row, 4)], closable: true);
    final List<String> systemCalls = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      systemCalls.add(call.method);
      return null;
    });
    Future<void> back() async {
      launcherState.handleBackNavigation(tester.element(find.byType(FLauncher)));
      await tester.pump();
    }

    // The platform has not been asked before, as right after the start.
    expect(launcherState.isDefaultLauncher, isFalse);
    await back();
    expect(systemCalls, isNot(contains('SystemNavigator.pop')));

    channel.isHomeApp = false;
    await back(); // Finds out that it no longer is.
    await back();
    expect(systemCalls, contains('SystemNavigator.pop'));
    await close(tester);
  });

  group('the network icon', () {
    const wifi = {'networkAccess': true, 'internetAccess': true, 'networkType': 1};

    /// Up from the first row to the gear, then right to the network icon.
    Future<void> goToIcon(WidgetTester tester) async {
      await focusFirstCard(tester);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await press(tester, LogicalKeyboardKey.arrowRight);
    }

    testWidgets('opens the system Wi-Fi settings', (tester) async {
      await pumpHome(tester, [_section(1, CategoryType.row, 4)], network: wifi);
      expect(find.byIcon(Icons.wifi), findsOneWidget);
      await goToIcon(tester);
      expect(platformCalls, isNot(contains('openWifiSettings')));
      await press(tester, LogicalKeyboardKey.select);
      expect(platformCalls, contains('openWifiSettings'));
      await close(tester);
    });

    testWidgets('is crossed out without internet, and still opens the settings', (tester) async {
      // Connected to the router, but the line is dead.
      await pumpHome(tester, [_section(1, CategoryType.row, 4)], network: {...wifi, 'internetAccess': false});
      expect(find.byIcon(Icons.wifi_off), findsOneWidget);
      await goToIcon(tester);
      await press(tester, LogicalKeyboardKey.select);
      expect(platformCalls, contains('openWifiSettings'));
      await close(tester);
    });

    testWidgets('leads nowhere in hotel mode', (tester) async {
      final section = _section(1, CategoryType.row, 4);
      await pumpHome(tester, [section], network: wifi, settingsValues: {
        'hotel_enabled': true,
        'hotel_allowed': [for (final app in section.applications) app.packageName],
      });
      expect(find.byIcon(Icons.wifi), findsOneWidget);
      await goToIcon(tester);
      expect(
          find.ancestor(of: find.byIcon(Icons.wifi), matching: find.byType(FocusableIconButton)), findsNothing);
      await close(tester);
    });
  });

  testWidgets('a held arrow is slowed down, single presses are not', (tester) async {
    await pumpHome(tester, [_section(1, CategoryType.row, 12)]);
    await focusFirstCard(tester);

    for (var i = 1; i <= 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
    }
    expect(focused(), 's1.a3');

    // Repeats all at once, as when a slow box catches up: one at most gets in.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    for (var i = 0; i < 6; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    expect(int.parse(focused()!.split('.a').last), lessThanOrEqualTo(6));
    await close(tester);
  });

  testWidgets('OK launches, and still does after a long press', (tester) async {
    await pumpHome(tester, [_section(1, CategoryType.row, 4)]);
    await focusFirstCard(tester);
    await startMoving(tester);
    await press(tester, LogicalKeyboardKey.select); // Drops the card where it is.
    expect(apps.saves, 1);
    expect(channel.launched, isEmpty);

    await press(tester, LogicalKeyboardKey.select);
    expect(find.byType(ApplicationInfoPanel), findsNothing);
    expect(channel.launched, ['s1.a0']);
    await tester.pump(const Duration(seconds: 1));
    await close(tester);
  });

  for (final type in CategoryType.values) {
    testWidgets('moving a card in a ${type.name}: focus follows, Back puts it back', (tester) async {
      await pumpHome(tester, [_section(1, type, 4), _section(2, CategoryType.row, 4)]);
      await focusFirstCard(tester);
      await startMoving(tester);

      await press(tester, LogicalKeyboardKey.arrowRight);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(order(1), ['s1.a1', 's1.a2', 's1.a0', 's1.a3']);
      expect(focused(), 's1.a0');

      await press(tester, LogicalKeyboardKey.goBack);
      expect(order(1), ['s1.a0', 's1.a1', 's1.a2', 's1.a3']);
      expect(apps.saves, 0);
      expect(launcherState.launcherVisible, isTrue);

      // Back in normal navigation: an arrow moves focus, not the card.
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(order(1).first, 's1.a0');
      await close(tester);
    });
  }
}
