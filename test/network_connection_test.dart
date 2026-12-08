import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:technowiz/services/network_connection_service.dart';
import 'package:technowiz/splash_screen.dart';
import 'package:technowiz/widgets/network_status_overlay.dart';

void main() {
  setUp(() {
    NetworkConnectionService.instance.resetForTest();
  });

  tearDown(() {
    NetworkConnectionService.instance.resetForTest();
  });

  test('Requires two consecutive probe failures before marking unstable, then restores cleanly', () async {
    bool probeResult = false;
    int reconnectCount = 0;

    final service = NetworkConnectionService.instance;
    service.addReconnectListener(() => reconnectCount++);
    service.init(customProbe: ({timeout = const Duration(seconds: 3)}) async => probeResult);

    // 1st transient failure does not immediately freeze the UI.
    expect(await service.checkNow(), isFalse);
    expect(service.visualState.value, NetworkVisualState.online);
    expect(service.isOffline, isFalse);

    // 2nd consecutive failure marks Unstable Network.
    expect(await service.checkNow(), isFalse);
    expect(service.visualState.value, NetworkVisualState.unstable);
    expect(service.isOffline, isTrue);
    expect(reconnectCount, 0);

    // Successful probe restores connection -> Stable Network + reconnect notify.
    probeResult = true;
    expect(await service.checkNow(), isTrue);
    expect(service.visualState.value, NetworkVisualState.restored);
    expect(service.isOffline, isFalse);
    expect(reconnectCount, 1);
    expect(service.reconnectEpoch.value, 1);
  });

  testWidgets('NetworkStatusOverlay freezes screen on Unstable Network and unfreezes on green Stable Network', (tester) async {
    int buttonTaps = 0;
    int reconnectCallbacks = 0;

    final service = NetworkConnectionService.instance;
    service.addReconnectListener(() => reconnectCallbacks++);

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => NetworkStatusOverlay(
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => buttonTaps++,
              child: const Text('Submit Answer'),
            ),
          ),
        ),
      ),
    );

    // Online initially: no banner, button works normally.
    expect(find.text('Unstable Network'), findsNothing);
    expect(find.text('Stable Network'), findsNothing);
    await tester.tap(find.text('Submit Answer'));
    expect(buttonTaps, 1);

    // Connection drops -> Unstable Network banner appears & page freezes.
    service.debugSetOfflineForTest();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Unstable Network'), findsOneWidget);
    expect(find.text('Stable Network'), findsNothing);

    // Taps on the underlying screen must be blocked while frozen.
    await tester.tap(find.text('Submit Answer'), warnIfMissed: false);
    expect(buttonTaps, 1);

    // Connection returns -> green Stable Network banner, reconnect fired, page unfreezes.
    service.debugSetOnlineForTest(
      restoredBannerDuration: const Duration(milliseconds: 500),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Unstable Network'), findsNothing);
    expect(find.text('Stable Network'), findsOneWidget);
    expect(reconnectCallbacks, 1);

    // Underlying page is immediately interactive again.
    await tester.tap(find.text('Submit Answer'));
    expect(buttonTaps, 2);

    // After banner timeout, Stable Network auto-dismisses cleanly.
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Stable Network'), findsNothing);
    expect(service.visualState.value, NetworkVisualState.online);
  });

  test('verifyStartupConnection detects offline startup immediately and marks unstable', () async {
    final service = NetworkConnectionService.instance;
    service.init(customProbe: ({timeout = const Duration(seconds: 3)}) async => false);

    final online = await service.verifyStartupConnection();
    expect(online, isFalse);
    expect(service.isOffline, isTrue);
    expect(service.visualState.value, NetworkVisualState.unstable);
  });

  testWidgets('SplashScreen stays continuously loading with No Connection when launched offline', (tester) async {
    final service = NetworkConnectionService.instance;
    service.init(customProbe: ({timeout = const Duration(seconds: 3)}) async => false);
    service.debugSetOfflineForTest();

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => NetworkStatusOverlay(
          child: child ?? const SizedBox.shrink(),
        ),
        home: const SplashScreen(),
      ),
    );

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Must stay on SplashScreen continuously loading in normal blue state,
    // while the top red "Unstable Network" banner alerts the user.
    expect(find.byType(SplashScreen), findsOneWidget);
    expect(find.text('No Connection'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Unstable Network'), findsOneWidget);
    expect(service.splashHoldingOffline.value, isTrue);

    // Even after 4 seconds (longer than normal 2.5s splash), must STILL remain on SplashScreen
    // continuously showing the normal blue loading indicator (top banner handles offline alert).
    await tester.pump(const Duration(seconds: 4));
    expect(find.byType(SplashScreen), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('No Connection'), findsNothing);

    // Unmount SplashScreen before resetting singleton timers
    await tester.pumpWidget(const SizedBox.shrink());
    service.resetForTest();
  });

  test('Backgrounding and resuming with Wi-Fi still on never triggers false network banners', () async {
    bool probeResult = true;
    int reconnectCount = 0;

    final service = NetworkConnectionService.instance;
    service.addReconnectListener(() => reconnectCount++);
    service.init(
      customProbe: ({timeout = const Duration(seconds: 3)}) async => probeResult,
    );

    // User minimizes / leaves app while Wi-Fi is still on (Android blocks bg sockets)
    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    probeResult = false;
    await service.checkNow();
    await service.checkNow();

    // Must NEVER mark unstable while paused in background
    expect(service.visualState.value, NetworkVisualState.online);
    expect(service.isOffline, isFalse);

    // User returns to the app with Wi-Fi still connected
    probeResult = true;
    service.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 750));

    // Must remain quietly online with ZERO false Unstable or Stable Network banners
    expect(service.visualState.value, NetworkVisualState.online);
    expect(reconnectCount, 0);
  });
}
