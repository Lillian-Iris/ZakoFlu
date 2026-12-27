import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/providers/auth_provider.dart';
import 'package:kikoeru_flutter/src/providers/playlist_detail_provider.dart';
import 'package:kikoeru_flutter/src/services/kikoeru_api_service.dart'
    hide kikoeruApiServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'playlist detail state is disposed when its last listener leaves',
    () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer(
        overrides: [
          kikoeruApiServiceProvider.overrideWithValue(KikoeruApiService()),
        ],
      );
      addTearDown(container.dispose);

      const playlistId = 'playlist-1';
      final subscription = container.listen(
        playlistDetailProvider(playlistId),
        (_, __) {},
      );
      expect(container.exists(playlistDetailProvider(playlistId)), isTrue);

      subscription.close();
      await container.pump();

      expect(container.exists(playlistDetailProvider(playlistId)), isFalse);
    },
  );
}
