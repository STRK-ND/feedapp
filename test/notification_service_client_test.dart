import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:curatedfeeds/di/service_locator.dart';
import 'package:curatedfeeds/services/notification_service.dart';
import 'package:curatedfeeds/services/settings_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await getIt.reset();
    SharedPreferences.setMockInitialValues({});
    getIt.registerLazySingleton<SettingsService>(() => SettingsService());
  });

  test('enablePushNotifications uses the injected client', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.method, 'POST');
      expect(request.url.path.endsWith('/subscribe'), isTrue);
      return http.Response('{"ok":true}', 200);
    });

    await NotificationService.enablePushNotifications(
      fcmToken: 'test-token-1234567890',
      httpClient: client,
    );
    expect(calls, 1);
  });

  test('falls back to the DI-registered shared client', () async {
    var calls = 0;
    final shared = MockClient((request) async {
      calls++;
      return http.Response('{"ok":true}', 200);
    });
    getIt.registerLazySingleton<http.Client>(() => shared);

    await NotificationService.enablePushNotifications(
      fcmToken: 'test-token-1234567890',
    );
    await NotificationService.disablePushNotifications(
      fcmToken: 'test-token-1234567890',
    );
    expect(calls, 2);
  });
}
