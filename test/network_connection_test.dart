import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:technowiz/services/network_connection_service.dart';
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
}
