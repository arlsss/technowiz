import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/services/server_clock_service.dart';

void main() {
  group('ServerClockService', () {
    test('resolveConfiguredTimerSeconds honors Admin levelSettings over stale question timer', () {
      final quizData = {
        'levelSettings': {
          'Level 1': {'timerSeconds': 15},
          'level_2': {'timerSeconds': 20},
          'Level 3': {'timeLimit': '25'},
        },
      };
      // Regular level must strictly use Admin levelSettings even if question doc has old 30s
      expect(
        ServerClockService.resolveConfiguredTimerSeconds(
          quizData: quizData,
          level: 1,
          questionData: {'timer': 30, 'timerSeconds': 30},
          isTieBreaker: false,
        ),
        15,
      );
      expect(
        ServerClockService.resolveConfiguredTimerSeconds(
          quizData: quizData,
          level: 2,
          isTieBreaker: false,
        ),
        20,
      );
      expect(
        ServerClockService.resolveConfiguredTimerSeconds(
          quizData: quizData,
          level: 3,
          isTieBreaker: false,
        ),
        25,
      );
    });

    test('resolveConfiguredTimerSeconds honors Tie Breaker per-question and session timer', () {
      final quizData = {
        'tieBreakerTimerSeconds': 12,
        'levelSettings': {
          'Level 1': {'timerSeconds': 15},
          'Tie Breaker': {'timerSeconds': 10},
        },
      };
      // Explicit TB question timer overrides session TB timer
      expect(
        ServerClockService.resolveConfiguredTimerSeconds(
          quizData: quizData,
          level: 1,
          questionData: {'timerSeconds': 18},
          isTieBreaker: true,
        ),
        18,
      );
      // Otherwise session tieBreakerTimerSeconds is used
      expect(
        ServerClockService.resolveConfiguredTimerSeconds(
          quizData: quizData,
          level: 1,
          questionData: {},
          isTieBreaker: true,
        ),
        12,
      );
    });

    test('computeCountdownValue returns 3 -> 2 -> 1 -> 0 (GO!) cleanly', () {
      final now = ServerClockService.instance.nowMs;
      // Before start (lead-in buffer): still 3
      expect(
        ServerClockService.instance.computeCountdownValue(
          startServerMs: now + 200,
          durationSeconds: 3,
        ),
        3,
      );
      // 0.2s elapsed -> 3
      expect(
        ServerClockService.instance.computeCountdownValue(
          startServerMs: now - 200,
          durationSeconds: 3,
        ),
        3,
      );
      // 1.2s elapsed -> 2
      expect(
        ServerClockService.instance.computeCountdownValue(
          startServerMs: now - 1200,
          durationSeconds: 3,
        ),
        2,
      );
      // 2.2s elapsed -> 1
      expect(
        ServerClockService.instance.computeCountdownValue(
          startServerMs: now - 2200,
          durationSeconds: 3,
        ),
        1,
      );
      // 3.2s elapsed -> 0 (GO!)
      expect(
        ServerClockService.instance.computeCountdownValue(
          startServerMs: now - 3200,
          durationSeconds: 3,
        ),
        0,
      );
    });

    test('computeRemainingSeconds clamps strictly to Admin maxSeconds', () {
      final now = ServerClockService.instance.nowMs;
      // Even if deadline is 20s away, maxSeconds=15 clamps to 15
      expect(
        ServerClockService.instance.computeRemainingSeconds(
          endsAtServerMs: now + 20000,
          maxSeconds: 15,
        ),
        15,
      );
      // Expired deadline returns 0
      expect(
        ServerClockService.instance.computeRemainingSeconds(
          endsAtServerMs: now - 500,
          maxSeconds: 15,
        ),
        0,
      );
    });

    test('resolveAuthoritativeEndsAtMs prefers server timerAnchorAt over client fallback', () {
      final anchor = Timestamp.fromMillisecondsSinceEpoch(1700000000000);
      // Authoritative server Timestamp + duration wins over client fallback
      expect(
        ServerClockService.resolveAuthoritativeEndsAtMs({
          'timerAnchorAt': anchor,
          'timerAnchorDurationMs': 5000,
          'questionEndsAtServerMs': 1700000004200,
        }),
        1700000005000,
      );
      // While server Timestamp is still pending (null), falls back cleanly
      expect(
        ServerClockService.resolveAuthoritativeEndsAtMs({
          'timerAnchorAt': null,
          'timerAnchorDurationMs': 5000,
          'questionEndsAtServerMs': 1700000004800,
        }),
        1700000004800,
      );
      // Includes timerLeadInMs when resuming from a manual pause
      expect(
        ServerClockService.resolveAuthoritativeEndsAtMs({
          'timerAnchorAt': anchor,
          'timerLeadInMs': 400,
          'timerAnchorDurationMs': 5000,
        }),
        1700000005400,
      );
    });

    test('resolveAuthoritativeCountdownStartMs and QuestionStartMs use server anchors cleanly', () {
      final anchor = Timestamp.fromMillisecondsSinceEpoch(1700000000000);
      expect(
        ServerClockService.resolveAuthoritativeCountdownStartMs({
          'countdownAnchorAt': anchor,
          'countdownLeadInMs': 600,
          'countdownStartServerMs': 1699999999500,
        }),
        1700000000600,
      );
      expect(
        ServerClockService.resolveAuthoritativeQuestionStartMs({
          'questionStartsAtServerMs': 1700000004600,
          'timerAnchorAt': anchor,
          'timerLeadInMs': 400,
        }),
        1700000004600,
      );
    });
  });
}
