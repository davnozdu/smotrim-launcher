import 'package:flauncher/flauncher_channel.dart';
import 'package:flauncher/providers/hotel_mode_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<SharedPreferences> prefs([Map<String, Object> values = const {}]) {
    SharedPreferences.setMockInitialValues(values);
    return SharedPreferences.getInstance();
  }

  test('five wrong PINs lock the panel, and a restart does not unlock it', () async {
    final saved = await prefs();
    final service = HotelModeService(saved, FLauncherChannel());
    await service.setPin('12345678');

    for (var i = 0; i < 5; i++) {
      expect(service.lockoutRemaining, Duration.zero);
      expect(await service.verifyCode('00000000'), isFalse);
    }
    expect(service.lockoutRemaining, greaterThan(const Duration(seconds: 50)));
    expect(await service.verifyCode('12345678'), isFalse);
    service.dispose();

    // The same saved settings in a new process.
    final restarted = HotelModeService(saved, FLauncherChannel());
    expect(restarted.lockoutRemaining, greaterThan(const Duration(seconds: 50)));
    expect(await restarted.verifyCode('12345678'), isFalse);
    restarted.dispose();
  });

  testWidgets('the lockout is over after a minute, also for the next start', (tester) async {
    final saved = await prefs({'hotel_lockout_until': 1});
    final service = HotelModeService(saved, FLauncherChannel());
    expect(saved.getInt('hotel_lockout_until'), isNotNull);
    await tester.pump(const Duration(seconds: 61));
    expect(saved.getInt('hotel_lockout_until'), isNull);
    service.dispose();
  });

  test('without wrong PINs nothing is locked', () async {
    final service = HotelModeService(await prefs(), FLauncherChannel());
    await service.setPin('12345678');
    expect(service.lockoutRemaining, Duration.zero);
    expect(await service.verifyCode('12345678'), isTrue);
    service.dispose();
  });
}
