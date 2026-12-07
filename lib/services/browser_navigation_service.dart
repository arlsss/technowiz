import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../navigation_persistence.dart';
import '../screens/login_screen.dart';
import 'browser_nav_bridge.dart';
import 'user_presence_service.dart';

/// Handles web browser Back/Forward (`<-` / `->`) vs Refresh (`reload`) policy:
///
/// - **Browser Refresh (`reload`)**: preserves the active session and exact last
///   page via [AdminNavPersistence], [QuizMasterNavPersistence], and
///   [CompetitorNavPersistence], so [SplashScreen] restores right back to where
///   the user stopped.
/// - **Browser Back (`<-`) out of the site followed by Forward (`->`) back in**
///   (whether full `back_forward` reload or instant BFCache `pageshow` restore):
///   signs the user out, clears active page session (while preserving Remember Me
///   saved credentials), and routes straight to [LoginScreen].
class BrowserNavigationService {
  BrowserNavigationService._();
  static final BrowserNavigationService instance = BrowserNavigationService._();

  GlobalKey<NavigatorState>? _navigatorKey;
  bool _initialized = false;
  bool _handlingBackForward = false;
  bool? _testBackForwardOverride;
  Future<void> Function()? _testSignOutHook;

  String get currentNavigationType => platformGetNavigationType();

  /// Initializes global BFCache Back/Forward listener using [MaterialApp]'s
  /// root [navigatorKey]. Safe to call multiple times.
  void init({required GlobalKey<NavigatorState> navigatorKey}) {
    _navigatorKey = navigatorKey;
    if (_initialized) return;
    _initialized = true;
    platformListenBackForwardRestore(_onBfCacheBackForwardRestored);
  }

  /// Consumes and returns true if this app boot came from browser Back/Forward
  /// navigation (`navigation.type === 'back_forward'`). Returns false on normal
  /// loads and browser Refresh (`reload`).
  bool consumePendingBackForward() {
    if (_testBackForwardOverride != null) {
      final bool val = _testBackForwardOverride!;
      _testBackForwardOverride = null;
      return val;
    }
    return platformConsumeBackForward();
  }

  void _onBfCacheBackForwardRestored() {
    // Consume the JS flag so it isn't processed twice, then redirect cleanly
    // to LoginScreen on the live navigator.
    platformConsumeBackForward();
    unawaited(handleBackForwardToLogin(navigate: true));
  }

  /// Signs out any active session, clears saved role page state (without wiping
  /// Remember Me credentials), and optionally resets the root navigator stack to
  /// [LoginScreen].
  Future<void> handleBackForwardToLogin({bool navigate = true}) async {
    if (_handlingBackForward) return;
    _handlingBackForward = true;
    try {
      try {
        await UserPresenceService.instance.setOffline();
      } catch (_) {}

      await AdminNavPersistence.clear();
      await QuizMasterNavPersistence.clearAll();
      await CompetitorNavPersistence.clearAll();
      await AuthNavPersistence.clearSession();

      if (_testSignOutHook != null) {
        await _testSignOutHook!();
      } else {
        try {
          if (FirebaseAuth.instance.currentUser != null) {
            await FirebaseAuth.instance.signOut();
          }
        } catch (e) {
          debugPrint('BROWSER BACK/FORWARD SIGN-OUT WARNING: $e');
        }
      }

      if (navigate) {
        final navState = _navigatorKey?.currentState;
        if (navState != null) {
          navState.pushAndRemoveUntil(
            PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => const LoginScreen(fromLogout: true),
              transitionDuration: Duration.zero,
              reverseTransitionDuration: Duration.zero,
            ),
            (route) => false,
          );
        }
      }
    } finally {
      _handlingBackForward = false;
    }
  }

  @visibleForTesting
  void debugSimulateBackForwardBoot() {
    _testBackForwardOverride = true;
  }

  @visibleForTesting
  Future<void> debugTriggerBfCacheRestore() async {
    await handleBackForwardToLogin(navigate: true);
  }

  @visibleForTesting
  void debugSetSignOutHook(Future<void> Function()? hook) {
    _testSignOutHook = hook;
  }

  @visibleForTesting
  void resetForTest() {
    _navigatorKey = null;
    _initialized = false;
    _handlingBackForward = false;
    _testBackForwardOverride = null;
    _testSignOutHook = null;
  }
}
