import 'package:cloud_firestore/cloud_firestore.dart';

/// Shared helper to determine whether a scheduled quiz session has expired
/// without ever being used (started/completed).
///
/// Rules:
/// - Deleted quizzes are NOT expired.
/// - Finished / completed / publishedWinners quizzes are NOT expired (they completed normally).
/// - Actively started / ongoing / paused quizzes are NOT expired (they were used).
/// - Unused waiting/draft quizzes whose scheduled `endTime` (or end of `quizDate`)
///   is strictly in the past ARE expired — they move to Quiz History with an
///   `EXPIRED` badge and can still be reused via "Create from Previous Event".
class QuizExpiryHelper {
  const QuizExpiryHelper._();

  static DateTime? _parseDate(dynamic raw) {
    if (raw == null) return null;
    if (raw is Timestamp) return raw.toDate();
    if (raw is DateTime) return raw;
    if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      return DateTime.tryParse(trimmed);
    }
    return null;
  }

  static bool isDeleted(Map<String, dynamic> data) {
    final status = (data['status'] ?? data['state'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    return data['deleted'] == true ||
        data['isDeleted'] == true ||
        status == 'deleted';
  }

  static bool isFinished(Map<String, dynamic> data) {
    if (isDeleted(data)) return false;
    final status = (data['status'] ?? data['state'] ?? '')
        .toString()
        .trim()
        .toLowerCase()
        .replaceAll(' ', '_');
    return status == 'finished' ||
        status == 'ended' ||
        status == 'completed' ||
        status == 'complete' ||
        status == 'done' ||
        data['isFinished'] == true ||
        data['isCompleted'] == true ||
        data['completed'] == true ||
        data['finished'] == true ||
        data['publishedWinners'] == true;
  }

  static bool isUsedOrActive(Map<String, dynamic> data) {
    if (isFinished(data)) return true;
    final status = (data['status'] ?? data['state'] ?? '')
        .toString()
        .trim()
        .toLowerCase()
        .replaceAll(' ', '_');
    final eventStatus = (data['eventStatus'] ?? '')
        .toString()
        .trim()
        .toLowerCase()
        .replaceAll(' ', '_');
    return status == 'ongoing' ||
        status == 'active' ||
        status == 'in_progress' ||
        status == 'started' ||
        status == 'paused' ||
        eventStatus == 'ongoing' ||
        eventStatus == 'active' ||
        eventStatus == 'in_progress' ||
        eventStatus == 'started' ||
        data['isStarted'] == true ||
        data['quizStarted'] == true ||
        data['startedAt'] != null;
  }

  /// Resolves the exact expiry cutoff for a scheduled quiz session, or `null`
  /// if no schedule date/time is configured.
  static DateTime? scheduledExpiryTime(Map<String, dynamic> data) {
    final endTime = _parseDate(data['endTime']);
    if (endTime != null) return endTime;

    final startTime = _parseDate(data['startTime']);
    final quizDate = _parseDate(
      data['quizDate'] ?? data['date'] ?? data['scheduledAt'],
    );
    if (quizDate != null) {
      return DateTime(
        quizDate.year,
        quizDate.month,
        quizDate.day,
        23,
        59,
        59,
      );
    }
    if (startTime != null) {
      return startTime.add(const Duration(hours: 1));
    }
    return null;
  }

  /// Returns `true` when a quiz was scheduled, its date/time has already passed,
  /// and it was never started or finished.
  static bool isExpiredUnusedQuiz(
    Map<String, dynamic> data, {
    DateTime? now,
  }) {
    if (isDeleted(data)) return false;
    if (isFinished(data)) return false;
    if (isUsedOrActive(data)) return false;

    final status = (data['status'] ?? data['state'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    if (status == 'expired') return true;

    final expiry = scheduledExpiryTime(data);
    if (expiry == null) return false;
    return (now ?? DateTime.now()).isAfter(expiry);
  }
}
