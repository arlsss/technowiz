import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Locks Android system navigation ONLY during actively ongoing contestant
/// quizzes using:
/// - Immersive sticky fullscreen mode (hides the 3-button nav bar),
/// - Android Screen Pinning / Lock Task Mode (`startLockTask`, blocks Home & Recents),
/// - `FLAG_SECURE` (blocks screenshots and Recents preview thumbnails).
///
/// Uses a monotonic operation token so an in-flight `startLock()` can never
/// override a subsequent `stopLock()` when the quiz finishes or exits quickly.
/// Safe no-op on Web, desktop, and unit tests.
class QuizScreenLockService {
  QuizScreenLockService._();

  static final QuizScreenLockService instance = QuizScreenLockService._();

  static const MethodChannel _channel = MethodChannel('technowiz/quiz_lock');

  bool _isActive = false;
  bool _hasCalledNativeStart = false;
  bool _pinRequestedThisSession = false;
  int _operationToken = 0;

  bool get isActive => _isActive;

  bool get _isAndroidApp =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> startLock({bool requestPin = true}) async {
    final int token = ++_operationToken;
    _isActive = true;
    if (!_isAndroidApp) return false;

    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (_) {}

    if (!_isActive || token != _operationToken) return false;

    try {
      _hasCalledNativeStart = true;
      final bool shouldRequestPin = requestPin && !_pinRequestedThisSession;
      if (shouldRequestPin) {
        _pinRequestedThisSession = true;
      }
      final locked = await _channel.invokeMethod<bool>('startQuizLock', {
        'requestPin': shouldRequestPin,
      });
      if (!_isActive || token != _operationToken) {
        await stopLock(force: true);
        return false;
      }
      return locked ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> reapplyLockIfActive({bool requestPin = false}) async {
    if (!_isActive || !_isAndroidApp) return;
    final int token = _operationToken;

    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (_) {}

    if (!_isActive || token != _operationToken) return;

    try {
      _hasCalledNativeStart = true;
      await _channel.invokeMethod<bool>('startQuizLock', {
        'requestPin': requestPin,
      });
    } catch (_) {}
  }

  Future<bool> isNativeLocked() async {
    if (!_isAndroidApp) return false;
    try {
      final locked = await _channel.invokeMethod<bool>('isQuizLocked');
      return locked ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopLock({bool force = false}) async {
    ++_operationToken;
    final bool shouldNotifyNative = force || _isActive || _hasCalledNativeStart;
    _isActive = false;
    if (!shouldNotifyNative || !_isAndroidApp) return;

    _hasCalledNativeStart = false;
    _pinRequestedThisSession = false;

    try {
      await _channel.invokeMethod<bool>('stopQuizLock');
    } catch (_) {}

    try {
      await SystemChrome.setEnabledSystemUIMode(
        SystemUiMode.manual,
        overlays: SystemUiOverlay.values,
      );
    } catch (_) {}
  }
}
