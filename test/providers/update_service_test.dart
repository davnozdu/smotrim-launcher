import 'dart:io';

import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/providers/update_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// A start soon after a check that found [knownCode], on build 10136.
  Future<UpdateService> restart({required int knownCode}) async {
    PackageInfo.setMockInitialValues(
        appName: '', packageName: '', version: '1.5.0', buildNumber: '10136', buildSignature: '');
    SharedPreferences.setMockInitialValues({
      'update_last_check_ms': DateTime.now().millisecondsSinceEpoch,
      'update_known_version_code': knownCode,
      'update_known_version_name': '1.6.0',
    });
    final service = UpdateService(await SharedPreferences.getInstance(), FLauncherChannel());
    await service.maybeCheckForUpdate();
    return service;
  }

  test('a known update is offered again after a restart', () async {
    final service = await restart(knownCode: 10140);
    expect(service.updateAvailable, isTrue);
    expect(service.latestVersionName, '1.6.0');
    service.dispose();
  });

  test('an update that has been installed is not', () async {
    final service = await restart(knownCode: 10136);
    expect(service.updateAvailable, isFalse);
    service.dispose();
  });

  testWidgets('the first check waits until the start is over', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = (await tester.runAsync(SharedPreferences.getInstance))!;
    var requests = 0;
    final service = HttpOverrides.runZoned(() => UpdateService(prefs, FLauncherChannel()),
        createHttpClient: (_) {
      requests++;
      throw const SocketException('no network');
    });
    await tester.pump(const Duration(seconds: 20));
    expect(requests, 0);
    await tester.pump(const Duration(seconds: 20));
    expect(requests, 1);
    service.dispose();
  });
}
