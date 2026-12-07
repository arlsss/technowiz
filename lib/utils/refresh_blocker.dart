import 'package:flutter/foundation.dart';
import 'refresh_blocker_stub.dart'
    if (dart.library.js_interop) 'refresh_blocker_web.dart';

typedef BlockedNavigationCallback = void Function(String reason);

/// Locks down browser Back (`<-`), Refresh (`F5`/`Ctrl+R`/toolbar guard),
/// Alt+Left/Right, and context-menu reload while a Quiz Master or Contestant
/// is actively inside an ongoing quiz.
class RefreshBlocker {
  static bool _isBlocked = false;
  static BlockedNavigationCallback? _onBlockedAttempt;

  static bool get isBlocked => _isBlocked;

  static void block({BlockedNavigationCallback? onBlockedAttempt}) {
    _isBlocked = true;
    _onBlockedAttempt = onBlockedAttempt;
    if (kIsWeb) {
      enableRefreshBlocker(onBlockedAttempt: _dispatchBlockedAttempt);
    }
  }

  static void unblock() {
    _isBlocked = false;
    _onBlockedAttempt = null;
    if (kIsWeb) {
      disableRefreshBlocker();
    }
  }

  static void _dispatchBlockedAttempt(String reason) {
    if (!_isBlocked) return;
    try {
      _onBlockedAttempt?.call(reason);
    } catch (_) {}
  }

  @visibleForTesting
  static void debugSimulateBlockedAttempt(String reason) {
    _dispatchBlockedAttempt(reason);
  }
}
