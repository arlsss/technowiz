import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:technowiz/utils/quiz_expiry_helper.dart';

void main() {
  group('QuizExpiryHelper', () {
    final now = DateTime(2026, 12, 9, 12, 0);

    test('returns true for unused waiting quiz past endTime', () {
      final data = <String, dynamic>{
        'status': 'waiting',
        'endTime': Timestamp.fromDate(DateTime(2026, 12, 9, 10, 0)),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(data, now: now), isTrue);
    });

    test('returns false for unused waiting quiz still before endTime', () {
      final data = <String, dynamic>{
        'status': 'waiting',
        'endTime': Timestamp.fromDate(DateTime(2026, 12, 9, 14, 0)),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(data, now: now), isFalse);
    });

    test('returns false for finished quiz even if endTime is in the past', () {
      final data = <String, dynamic>{
        'status': 'finished',
        'isFinished': true,
        'endTime': Timestamp.fromDate(DateTime(2026, 12, 8, 10, 0)),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(data, now: now), isFalse);
      expect(QuizExpiryHelper.isFinished(data), isTrue);
    });

    test('returns false for active/started quiz even if endTime passed', () {
      final data = <String, dynamic>{
        'status': 'ongoing',
        'isStarted': true,
        'endTime': Timestamp.fromDate(DateTime(2026, 12, 9, 11, 0)),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(data, now: now), isFalse);
      expect(QuizExpiryHelper.isUsedOrActive(data), isTrue);
    });

    test('returns false for deleted quiz', () {
      final data = <String, dynamic>{
        'status': 'waiting',
        'deleted': true,
        'endTime': Timestamp.fromDate(DateTime(2026, 12, 1, 10, 0)),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(data, now: now), isFalse);
      expect(QuizExpiryHelper.isDeleted(data), isTrue);
    });

    test('uses end of quizDate when endTime is absent', () {
      final yesterday = <String, dynamic>{
        'status': 'waiting',
        'quizDate': DateTime(2026, 12, 8),
      };
      final today = <String, dynamic>{
        'status': 'waiting',
        'quizDate': DateTime(2026, 12, 9),
      };
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(yesterday, now: now), isTrue);
      expect(QuizExpiryHelper.isExpiredUnusedQuiz(today, now: now), isFalse);
    });
  });
}
