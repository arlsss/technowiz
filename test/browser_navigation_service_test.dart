import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:technowiz/navigation_persistence.dart';
import 'package:technowiz/screens/login_screen.dart';
import 'package:technowiz/services/browser_navigation_service.dart';
import 'package:technowiz/utils/refresh_blocker.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'technowiz_auth_uid': 'user-123',
      'technowiz_auth_role': 'admin',
      'technowiz_admin_last_page': 'manage_users',
      'remember_me_enabled': true,
      'remember_me_email': 'admin@ctu.edu.ph',
      'remember_me_password': 'secret',
    });
    BrowserNavigationService.instance.resetForTest();
  });

  tearDown(() {
    BrowserNavigationService.instance.resetForTest();
  });

  test('Normal load / Refresh does NOT consume back_forward and preserves saved page', () async {
    final service = BrowserNavigationService.instance;
    expect(service.consumePendingBackForward(), isFalse);
    expect(await AdminNavPersistence.getPage(), 'manage_users');
    expect(await AuthNavPersistence.getUid(), 'user-123');
  });

  test('Back/Forward boot flag is one-shot and clears active page while preserving Remember Me', () async {
    bool signedOut = false;
    final service = BrowserNavigationService.instance;
    service.debugSetSignOutHook(() async => signedOut = true);
    service.debugSimulateBackForwardBoot();

    expect(service.consumePendingBackForward(), isTrue);
    // One-shot: subsequent checks (like after next Refresh) return false.
    expect(service.consumePendingBackForward(), isFalse);

    await service.handleBackForwardToLogin(navigate: false);

    expect(signedOut, isTrue);
    expect(await AdminNavPersistence.getPage(), isNull);
    expect(await AuthNavPersistence.getUid(), isNull);

    // Remember Me credentials remain intact after back/forward sign-out.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('remember_me_enabled'), isTrue);
    expect(prefs.getString('remember_me_email'), 'admin@ctu.edu.ph');
    expect(prefs.getString('remember_me_password'), 'secret');
  });

  testWidgets('BFCache Back/Forward restore immediately redirects to LoginScreen', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    bool signedOut = false;

    final service = BrowserNavigationService.instance;
    service.init(navigatorKey: navKey);
    service.debugSetSignOutHook(() async => signedOut = true);

    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        home: const Scaffold(
          body: Center(child: Text('Simulated Admin Manage Users Page')),
        ),
      ),
    );

    expect(find.text('Simulated Admin Manage Users Page'), findsOneWidget);

    await service.debugTriggerBfCacheRestore();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(signedOut, isTrue);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.text('Simulated Admin Manage Users Page'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('RefreshBlocker blocks back and refresh attempts during ongoing quiz and releases on unblock', () {
    final List<String> blockedReasons = [];
    RefreshBlocker.unblock();
    expect(RefreshBlocker.isBlocked, isFalse);

    RefreshBlocker.block(onBlockedAttempt: blockedReasons.add);
    expect(RefreshBlocker.isBlocked, isTrue);

    RefreshBlocker.debugSimulateBlockedAttempt('back');
    RefreshBlocker.debugSimulateBlockedAttempt('refresh');
    expect(blockedReasons, ['back', 'refresh']);

    RefreshBlocker.unblock();
    expect(RefreshBlocker.isBlocked, isFalse);
    RefreshBlocker.debugSimulateBlockedAttempt('back');
    expect(blockedReasons, ['back', 'refresh']);
  });
}
