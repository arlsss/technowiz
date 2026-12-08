import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/services/quiz_screen_lock_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('technowiz/quiz_lock');

  tearDown(() async {
    await QuizScreenLockService.instance.stopLock();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('invokes startQuizLock and stopQuizLock on Android platform', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'startQuizLock' || call.method == 'isQuizLocked') {
            return true;
          }
          return true;
        });

    final locked = await QuizScreenLockService.instance.startLock();
    expect(locked, isTrue);
    expect(QuizScreenLockService.instance.isActive, isTrue);

    await QuizScreenLockService.instance.reapplyLockIfActive(requestPin: true);
    await QuizScreenLockService.instance.stopLock();
    expect(QuizScreenLockService.instance.isActive, isFalse);

    expect(
      calls.map((c) => c.method).toList(),
      equals(['startQuizLock', 'startQuizLock', 'stopQuizLock']),
    );
  });

  test('stays a safe no-op on non-Android platforms', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final calls = <MethodCall>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });

    final locked = await QuizScreenLockService.instance.startLock();
    expect(locked, isFalse);
    expect(QuizScreenLockService.instance.isActive, isTrue);

    await QuizScreenLockService.instance.stopLock();
    expect(QuizScreenLockService.instance.isActive, isFalse);
    expect(calls, isEmpty);
  });

  test('stopLock(force: true) cancels an in-flight startLock cleanly', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });

    final startFuture = QuizScreenLockService.instance.startLock();
    await QuizScreenLockService.instance.stopLock(force: true);
    final locked = await startFuture;

    expect(locked, isFalse);
    expect(QuizScreenLockService.instance.isActive, isFalse);
    expect(calls.map((c) => c.method).toList(), equals(['stopQuizLock']));
  });
}
