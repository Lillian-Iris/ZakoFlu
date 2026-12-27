import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:kikoeru_flutter/src/services/channel_swap_service.dart';
import 'package:kikoeru_flutter/src/widgets/player/channel_swap_button.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.meteor.kikoeruflutter/channel_swap');

  testWidgets('player button toggles channel swap in real time and persists', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    ChannelSwapService.debugIsAndroidOverride = true;
    ChannelSwapService.instance.resetForTest();
    final calls = <bool>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add((call.arguments as Map)['enabled'] as bool);
          return true;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      ChannelSwapService.debugIsAndroidOverride = null;
      ChannelSwapService.instance.resetForTest();
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          localizationsDelegates: S.localizationsDelegates,
          supportedLocales: S.supportedLocales,
          home: const Scaffold(body: Center(child: ChannelSwapButton())),
        ),
      ),
    );
    await tester.pumpAndSettle();
    calls.clear();

    expect(find.byTooltip('Swap Left / Right Channels'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.swap_horiz));
    await tester.pumpAndSettle();

    expect(calls, [true]);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('channel_swap_enabled'), isTrue);
    final activeColor = Theme.of(
      tester.element(find.byType(ChannelSwapButton)),
    ).colorScheme.primary;
    expect(
      tester.widget<Icon>(find.byIcon(Icons.swap_horiz)).color,
      activeColor,
    );

    await tester.tap(find.byIcon(Icons.swap_horiz));
    await tester.pumpAndSettle();
    expect(calls, [true, false]);
    expect(prefs.getBool('channel_swap_enabled'), isFalse);
  });
}
