import 'package:flauncher/providers/settings_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<SettingsService> settings(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    return SettingsService(await SharedPreferences.getInstance());
  }

  test('a weak box starts out in light mode, a strong one does not', () async {
    for (final weak in [true, false]) {
      final service = await settings({});
      await service.chooseLightMode(() async => weak);
      expect(service.lightMode, weak);
    }
  });

  test("the user's choice is kept", () async {
    final service = await settings({'light_mode': false});
    await service.chooseLightMode(() async => true);
    expect(service.lightMode, isFalse);
  });

  test('an unanswered question leaves everything as it was', () async {
    final service = await settings({});
    await service.chooseLightMode(() async => throw StateError('no platform'));
    expect(service.lightMode, isFalse);
  });
}
