import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flauncher/database.dart';
import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/models/category.dart';
import 'package:flauncher/providers/apps_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stands in for the platform: a list of installed apps and a way to send
/// package events. No generated mocks, so this file also runs in CI.
class _FakeChannel extends FLauncherChannel {
  List<Map<dynamic, dynamic>> installed;
  List<String> uninstalled = [];
  int appQueries = 0;
  void Function(Map<String, dynamic>)? _listener;

  _FakeChannel(this.installed);

  @override
  Future<List<Map<dynamic, dynamic>>> getApplications({bool background = false}) async {
    appQueries++;
    return installed;
  }

  @override
  Future<List<String>> getUninstalledPackages(List<String> packageNames) async =>
      packageNames.where(uninstalled.contains).toList();

  @override
  Future<Uint8List> getApplicationIcon(String packageName) async => Uint8List(0);

  @override
  Future<Uint8List> getApplicationBanner(String packageName) async => Uint8List(0);

  @override
  StreamSubscription addAppsChangedListener(void Function(Map<String, dynamic>) listener) {
    _listener = listener;
    return const Stream.empty().listen(null);
  }

  void send(Map<String, dynamic> event) => _listener!(event);
}

class _SlowChannel extends _FakeChannel {
  final Future<List<Map<dynamic, dynamic>>> _answer;

  _SlowChannel(this._answer) : super([]);

  @override
  Future<List<Map<dynamic, dynamic>>> getApplications({bool background = false}) {
    appQueries++;
    expect(background, isTrue, reason: 'the home screen is in use already');
    return appQueries == 1 ? _answer : Future.value(installed);
  }
}

const _retryDelay = Duration(milliseconds: 150);

Map<String, dynamic> _app(String packageName, {String version = '1', bool sideloaded = false}) =>
    {'packageName': packageName, 'name': packageName, 'version': version, 'sideloaded': sideloaded};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FLauncherDatabase database;
  AppsService? service;

  setUp(() {
    SharedPreferences.setMockInitialValues({'favorites_first_migration_done': true});
    database = FLauncherDatabase.inMemory();
  });

  tearDown(() async {
    service?.dispose();
    service = null;
    await database.close();
  });

  /// One "TV Apps" section holding [packageNames] in that order.
  Future<void> seed(List<String> packageNames) async {
    await database.customSelect('SELECT 1').get();
    // Drops what the first-run callback may have put there.
    await database.customStatement('DELETE FROM apps_categories');
    await database.customStatement('DELETE FROM categories');
    await database.customStatement('DELETE FROM apps');
    await database.customStatement(
        "INSERT INTO categories(id, name, \"order\") VALUES(1, 'TV Apps', 0)");
    for (var i = 0; i < packageNames.length; i++) {
      await database.customStatement(
          "INSERT INTO apps(package_name, name, version) VALUES('${packageNames[i]}', '${packageNames[i]}', '1')");
      await database.customStatement(
          "INSERT INTO apps_categories(category_id, app_package_name, \"order\") VALUES(1, '${packageNames[i]}', $i)");
    }
    database.wasCreated = false;
  }

  Future<AppsService> start(_FakeChannel channel) async {
    final created = AppsService(channel, database, missingAppsRetryDelays: const [_retryDelay, _retryDelay]);
    service = created;
    while (!created.initialized) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return created;
  }

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 80));

  List<String> shown(AppsService service) => service.categories
      .firstWhere((Category category) => category.name == 'TV Apps')
      .applications
      .map((app) => app.packageName)
      .toList();

  Future<List<String>> savedSections(String packageName) async => [
        for (final row in await database.getAppsCategories())
          if (row.appPackageName == packageName) '${row.categoryId}:${row.order}'
      ];

  test('an app missing from the first query keeps its section', () async {
    await seed(['a', 'b', 'c']);
    final channel = _FakeChannel([_app('a'), _app('c')]);
    final apps = await start(channel);

    expect(shown(apps), ['a', 'c']);
    expect(await savedSections('b'), ['1:1']);

    // It turns up later, as on a TV that is still starting.
    channel.send({'action': 'PACKAGE_ADDED', 'packageName': 'b', 'activityInfo': _app('b')});
    await settle();
    expect(shown(apps), ['a', 'b', 'c']);
  });

  test('an app installed while the launcher was off is put into a section', () async {
    await seed(['a']);
    final apps = await start(_FakeChannel([_app('a'), _app('new')]));

    expect(shown(apps), contains('new'));
    expect(await savedSections('new'), hasLength(1));
  });

  test('a known app the user took out of every section stays out', () async {
    await seed(['a', 'b']);
    await database.customStatement("DELETE FROM apps_categories WHERE app_package_name = 'b'");
    final apps = await start(_FakeChannel([_app('a'), _app('b')]));

    expect(shown(apps), ['a']);
  });

  test('the last launch time is read back', () async {
    await seed(['a']);
    final launched = DateTime(2026, 12, 1, 20, 30);
    await database.updateApp('a', AppsCompanion(lastLaunchedAt: Value(launched)));

    final apps = await start(_FakeChannel([_app('a')]));
    expect(apps.applications.single.lastLaunchedAt, launched);
  });

  test('a disabled app leaves the screen and returns to its place', () async {
    await seed(['a', 'b', 'c']);
    final channel = _FakeChannel([_app('a'), _app('b'), _app('c')]);
    final apps = await start(channel);

    channel.send({'action': 'PACKAGE_DISABLED', 'packageName': 'b'});
    await settle();
    expect(shown(apps), ['a', 'c']);

    channel.send({'action': 'PACKAGE_CHANGED', 'packageName': 'b', 'activityInfo': _app('b')});
    await settle();
    expect(shown(apps), ['a', 'b', 'c']);
  });

  test('a burst of events for one app leaves a single card', () async {
    await seed(['a']);
    final channel = _FakeChannel([_app('a')]);
    final apps = await start(channel);

    channel.send({'action': 'PACKAGE_ADDED', 'packageName': 'n', 'activityInfo': _app('n')});
    channel.send({'action': 'PACKAGE_CHANGED', 'packageName': 'n', 'activityInfo': _app('n', version: '2')});
    channel.send({'action': 'PACKAGE_CHANGED', 'packageName': 'n', 'activityInfo': _app('n', version: '3')});
    await settle();

    expect(shown(apps).where((name) => name == 'n'), hasLength(1));
    final onScreen = apps.categories.first.applications.firstWhere((app) => app.packageName == 'n');
    expect(onScreen.version, '3');
    expect(identical(onScreen, apps.applications.firstWhere((app) => app.packageName == 'n')), isTrue);
  });

  test('uninstalling removes the app and its section', () async {
    await seed(['a', 'b']);
    final channel = _FakeChannel([_app('a'), _app('b')]);
    final apps = await start(channel);

    channel.send({'action': 'PACKAGE_REMOVED', 'packageName': 'b'});
    await settle();

    expect(shown(apps), ['a']);
    expect(await savedSections('b'), isEmpty);
  });

  test('cancelling a move restores the order, also after an earlier move was saved', () async {
    await seed(['a', 'b', 'c']);
    final apps = await start(_FakeChannel([_app('a'), _app('b'), _app('c')]));
    final category = apps.categories.first;

    apps.reorderApplication(category, 0, 2);
    await apps.saveApplicationOrderInCategory(category);
    expect(shown(apps), ['b', 'c', 'a']);

    apps.reorderApplication(category, 0, 1);
    expect(shown(apps), ['c', 'b', 'a']);
    apps.cancelReorderApplication(category);
    expect(shown(apps), ['b', 'c', 'a']);
  });

  test('missing apps are asked for again, and only uninstalled ones deleted', () async {
    await seed(['a', 'gone', 'off']);
    final channel = _FakeChannel([_app('a')])..uninstalled = ['gone'];
    final apps = await start(channel);
    expect(channel.appQueries, 1);

    var notifications = 0;
    apps.addListener(() => notifications++);
    await Future<void>.delayed(_retryDelay * 4);
    expect(channel.appQueries, 3);
    expect(notifications, 0, reason: 'nothing turned up, so nothing to redraw');
    expect([for (final app in await database.getApplications()) app.packageName]..sort(), ['a', 'off']);
  });

  test('an app that turns up on the second query is shown without an event', () async {
    await seed(['a', 'late']);
    final channel = _FakeChannel([_app('a')]);
    final apps = await start(channel);
    expect(shown(apps), ['a']);

    channel.installed = [_app('a'), _app('late')];
    await Future<void>.delayed(_retryDelay * 4);
    expect(shown(apps), ['a', 'late']);
    expect(channel.appQueries, 2, reason: 'nothing is missing any more');
  });

  group('the next start', () {
    /// Runs the service once, so that it saves its state, then starts it again
    /// with a platform that has not answered yet.
    late _SlowChannel slowChannel;
    Future<(AppsService, Completer<List<Map<dynamic, dynamic>>>)> restart(
        List<Map<dynamic, dynamic>> installed) async {
      final first = await start(_FakeChannel(installed));
      await settle();
      first.dispose();

      final answer = Completer<List<Map<dynamic, dynamic>>>();
      slowChannel = _SlowChannel(answer.future);
      return (await start(slowChannel), answer);
    }

    Future<void> afterFirstFrame() => Future<void>.delayed(const Duration(milliseconds: 1300));

    test('an app installed during the query is not missed', () async {
      await seed(['a']);
      final (apps, answer) = await restart([_app('a')]);
      await afterFirstFrame();
      slowChannel.send({'action': 'PACKAGE_ADDED', 'activityInfo': _app('new')});
      answer.complete([_app('a')]);
      await settle();
      expect(shown(apps), ['a', 'new']);
    });

    test('a failed query keeps the screen and is repeated', () async {
      await seed(['a']);
      final (apps, answer) = await restart([_app('a')]);
      await afterFirstFrame();
      slowChannel.installed = [_app('a'), _app('new')];
      answer.completeError(TimeoutException('box is busy'));
      await settle();
      expect(shown(apps), ['a']);
      await Future<void>.delayed(_retryDelay);
      expect(shown(apps), ['a', 'new']);
    });

    test('shows the sections before the app list has arrived', () async {
      await seed(['a', 'b']);
      final installed = [_app('a'), _app('b', sideloaded: true)];
      final (apps, answer) = await restart(installed);

      expect(shown(apps), ['a', 'b']);
      final before = apps.applications.toList();
      expect(before.map((app) => app.sideloaded), [false, true]);

      answer.complete([...installed, _app('new')]);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(shown(apps), ['a', 'b', 'new']);
      // Unchanged apps keep their object, so their cards are not built again.
      expect(identical(apps.applications.first, before.first), isTrue);
    });

    test('does not flash apps that were not on the screen', () async {
      await seed(['a', 'off']);
      final (apps, answer) = await restart([_app('a')]);
      expect(shown(apps), ['a']);
      answer.complete([_app('a')]);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(shown(apps), ['a']);
      expect(await savedSections('off'), hasLength(1));
    });

    test('drops an app uninstalled in the meantime', () async {
      await seed(['a', 'b']);
      final (apps, answer) = await restart([_app('a'), _app('b')]);
      answer.complete([_app('a')]);
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(shown(apps), ['a']);
    });
  });
}
