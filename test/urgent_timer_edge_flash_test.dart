import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:technowiz/widgets/urgent_timer_edge_flash.dart';

void main() {
  testWidgets('UrgentTimerEdgeFlash shows flashing overlay when active without blocking taps', (tester) async {
    int taps = 0;

    Widget buildHarness(bool active) => MaterialApp(
          home: UrgentTimerEdgeFlash(
            active: active,
            child: Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => taps++,
                  child: const Text('Select Choice A'),
                ),
              ),
            ),
          ),
        );

    // Inactive (> 5s): no red edge flash overlay
    await tester.pumpWidget(buildHarness(false));
    expect(find.byKey(const ValueKey('urgent_timer_edge_flash_paint')), findsNothing);

    // Active (<= 5s): red edge flash overlay is rendered & animating
    await tester.pumpWidget(buildHarness(true));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('urgent_timer_edge_flash_paint')), findsOneWidget);

    // Taps pass straight through to the quiz choices underneath
    await tester.tap(find.text('Select Choice A'));
    expect(taps, 1);

    // Deactivated (answered or timer ended): overlay disappears immediately
    await tester.pumpWidget(buildHarness(false));
    await tester.pump();
    expect(find.byKey(const ValueKey('urgent_timer_edge_flash_paint')), findsNothing);
  });
}
