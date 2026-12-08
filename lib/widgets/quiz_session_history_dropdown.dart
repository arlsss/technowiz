import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

/// Shared inline `QUIZ SESSION HISTORY` dropdown card used across Admin and
/// Quiz Master Leaderboard & Manage Participants screens so staff can switch
/// between live, waiting, and finished quiz sessions with a single click.
class QuizSessionHistoryDropdown extends StatelessWidget {
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions;
  final String selectedCode;
  final ValueChanged<String> onSelected;
  final Color accentColor;
  final Color lightBgColor;
  final Color borderColor;
  final String label;

  const QuizSessionHistoryDropdown({
    super.key,
    required this.sessions,
    required this.selectedCode,
    required this.onSelected,
    required this.accentColor,
    required this.lightBgColor,
    required this.borderColor,
    this.label = 'QUIZ SESSION HISTORY',
  });

  static const Set<String> _finishedStatuses = {
    'finished',
    'finish',
    'completed',
    'complete',
    'ended',
    'end',
    'archived',
    'cancelled',
    'canceled',
  };

  static const Set<String> _liveStatuses = {
    'active',
    'live',
    'started',
    'ongoing',
    'countdown',
    'paused',
    'level_pause',
    'contest_review',
    'in_progress',
    'inprogress',
    'tie_breaker_invite',
    'tie_breaker_preparation',
    'tie_breaker',
    'tie_breaker_ended',
    'tiebreaker',
  };

  static String _normalizedStatus(Map<String, dynamic> data) {
    return (data['status'] ?? '')
        .toString()
        .trim()
        .toLowerCase()
        .replaceAll('-', '_')
        .replaceAll(' ', '_');
  }

  static bool isDeletedSession(Map<String, dynamic> data) {
    final s = _normalizedStatus(data);
    return data['deleted'] == true ||
        data['isDeleted'] == true ||
        s == 'deleted';
  }

  static bool isTieBreakerActive(Map<String, dynamic> data) {
    final s = _normalizedStatus(data);
    return data['tieBreakerActive'] == true ||
        s.contains('tie_breaker') ||
        s.contains('tiebreaker') ||
        s.contains('tie');
  }

  static bool isFinishedSession(Map<String, dynamic> data) {
    if (isTieBreakerActive(data)) return false;
    final s = _normalizedStatus(data);
    return data['isFinished'] == true ||
        data['isCompleted'] == true ||
        data['completed'] == true ||
        data['finished'] == true ||
        _finishedStatuses.contains(s);
  }

  static bool isLiveSession(Map<String, dynamic> data) {
    if (isTieBreakerActive(data)) return true;
    if (isFinishedSession(data)) return false;
    final s = _normalizedStatus(data);
    return _liveStatuses.contains(s);
  }

  static bool isWaitingSession(Map<String, dynamic> data) {
    if (isLiveSession(data) || isFinishedSession(data)) return false;
    return true;
  }

  static String codeFor(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
    final code = doc.data()['quizCode']?.toString().trim() ?? '';
    return code.isNotEmpty ? code : doc.id.trim();
  }

  static String titleFor(Map<String, dynamic> data) {
    for (final candidate in [
      data['quizTitle'],
      data['title'],
      data['quizName'],
      data['name'],
    ]) {
      final text = candidate?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return 'Quiz Session';
  }

  static DateTime _sessionTimestamp(Map<String, dynamic> data) {
    for (final field in [
      data['updatedAt'],
      data['finishedAt'],
      data['endedAt'],
      data['startedAt'],
      data['createdAt'],
    ]) {
      if (field is Timestamp) return field.toDate();
      if (field is DateTime) return field;
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  /// Excludes deleted sessions, deduplicates by quiz code, and orders
  /// LIVE first -> WAITING next -> FINISHED last (newest first within each).
  static List<QueryDocumentSnapshot<Map<String, dynamic>>>
  filterAndSortSessions(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    final visible = docs.where((d) => !isDeletedSession(d.data())).toList();

    int priority(Map<String, dynamic> data) {
      if (isLiveSession(data)) return 0;
      if (isWaitingSession(data)) return 1;
      return 2;
    }

    visible.sort((a, b) {
      final pCmp = priority(a.data()).compareTo(priority(b.data()));
      if (pCmp != 0) return pCmp;
      return _sessionTimestamp(b.data()).compareTo(_sessionTimestamp(a.data()));
    });

    final seenCodes = <String>{};
    final unique = <QueryDocumentSnapshot<Map<String, dynamic>>>[];
    for (final doc in visible) {
      final code = codeFor(doc);
      if (code.isEmpty || seenCodes.contains(code)) continue;
      seenCodes.add(code);
      unique.add(doc);
    }
    return unique;
  }

  static QueryDocumentSnapshot<Map<String, dynamic>>? resolveSelected(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> sessions,
    String? selectedCode,
  ) {
    if (sessions.isEmpty) return null;
    final target = selectedCode?.trim() ?? '';
    if (target.isNotEmpty) {
      for (final doc in sessions) {
        if (codeFor(doc) == target || doc.id.trim() == target) {
          return doc;
        }
      }
    }
    return sessions.first;
  }

  @override
  Widget build(BuildContext context) {
    if (sessions.isEmpty) return const SizedBox.shrink();

    final effectiveValue = sessions.any((d) => codeFor(d) == selectedCode)
        ? selectedCode
        : codeFor(sessions.first);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
        boxShadow: [
          BoxShadow(
            color: accentColor.withValues(alpha: 0.06),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: lightBgColor,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.history_rounded,
                  color: accentColor,
                  size: 16,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  color: accentColor,
                  letterSpacing: 0.5,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            decoration: BoxDecoration(
              color: lightBgColor.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: borderColor),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: effectiveValue,
                isExpanded: true,
                dropdownColor: Colors.white,
                borderRadius: BorderRadius.circular(14),
                icon: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  color: accentColor,
                ),
                items: sessions.map((session) {
                  final data = session.data();
                  final title = titleFor(data);
                  final code = codeFor(session);
                  final live = isLiveSession(data);
                  final finished = isFinishedSession(data);

                  final tag = live
                      ? '🔴 LIVE'
                      : (finished ? '🏁 FINISHED' : '⏳ WAITING');

                  final badgeBg = live
                      ? const Color(0xFFDCFCE7)
                      : (finished
                            ? const Color(0xFFF1F5F9)
                            : const Color(0xFFFEF3C7));
                  final badgeFg = live
                      ? const Color(0xFF15803D)
                      : (finished
                            ? const Color(0xFF475569)
                            : const Color(0xFFB45309));

                  return DropdownMenuItem<String>(
                    value: code,
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: badgeBg,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            tag,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                              color: badgeFg,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '$title (Code: $code)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF172033),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
                onChanged: (newCode) {
                  if (newCode != null &&
                      newCode.isNotEmpty &&
                      newCode != effectiveValue) {
                    onSelected(newCode);
                  }
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
