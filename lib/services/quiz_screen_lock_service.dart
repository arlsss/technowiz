import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Locks Android system navigation during ongoing contestant quizzes using:
/// - Immersive sticky fullscreen mode (hides the 3-button nav bar),
/// - Android Screen Pinning / Lock Task Mode (`startLockTask`, blocks Home & Recents),
/// - `FLAG_SECURE` (blocks screenshots and Recents preview thumbnails).
///
/// Works alongside Flutter's [PopScope] (`canPop: false`), which blocks Back.
/// Safe no-op on Web, desktop, and unit tests.
class QuizScreenLockService {
  QuizScreenLockService._();

  static final QuizScreenLockService instance = QuizScreenLockService._();

  static const MethodChannel _channel = MethodChannel('technowiz/quiz_lock');

  bool _isActive = false;

  bool get isActive => _isActive;

  bool get _isAndroidApp =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> startLock({bool requestPin = true}) async {
    _isActive = true;
    if (!_isAndroidApp) return false;

    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (_) {}

    try {
      final locked = await _channel.invokeMethod<bool>('startQuizLock', {
        'requestPin': requestPin,
      });
      return locked ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> reapplyLockIfActive({bool requestPin = false}) async {
    if (!_isActive || !_isAndroidApp) return;

    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } catch (_) {}

    try {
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

  Future<void> stopLock() async {
    if (!_isActive) return;
    _isActive = false;
    if (!_isAndroidApp) return;

    try {
      await _channel.invokeMethod<bool>('stopQuizLock');
    } catch (_) {}

    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } catch (_) {}
  }
}
