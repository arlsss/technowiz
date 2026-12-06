import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

String formatOrdinalRank(int rank) {
  if (rank <= 0) return '#$rank';
  final int mod100 = rank % 100;
  if (mod100 >= 11 && mod100 <= 13) return '${rank}th';
  switch (rank % 10) {
    case 1:
      return '${rank}st';
    case 2:
      return '${rank}nd';
    case 3:
      return '${rank}rd';
    default:
      return '${rank}th';
  }
}

class PublishedWinnersTracker {
  static const String _prefsKey = 'seen_published_winners_tokens_v1';
  static final Set<String> _memorySeen = <String>{};
  static final Map<String, int> _activeQuizScreenCounts = <String, int>{};

  static void registerActiveQuizScreen(String quizCode) {
    final key = quizCode.trim();
    if (key.isEmpty) return;
    _activeQuizScreenCounts[key] = (_activeQuizScreenCounts[key] ?? 0) + 1;
  }

  static void unregisterActiveQuizScreen(String quizCode) {
    final key = quizCode.trim();
    if (key.isEmpty) return;
    final next = (_activeQuizScreenCounts[key] ?? 0) - 1;
    if (next <= 0) {
      _activeQuizScreenCounts.remove(key);
    } else {
      _activeQuizScreenCounts[key] = next;
    }
  }

  static bool hasActiveQuizScreen(String quizCode) =>
      (_activeQuizScreenCounts[quizCode.trim()] ?? 0) > 0;

  static String buildKey(String quizCode, int token) => '${quizCode}_$token';

  static Future<bool> hasSeen(String quizCode, int token) async {
    final key = buildKey(quizCode, token);
    if (_memorySeen.contains(key)) return true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_prefsKey) ?? const <String>[];
      if (list.contains(key)) {
        _memorySeen.add(key);
        return true;
      }
    } catch (_) {}
    return false;
  }

  static Future<void> markSeen(String quizCode, int token) async {
    final key = buildKey(quizCode, token);
    _memorySeen.add(key);
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = List<String>.from(
        prefs.getStringList(_prefsKey) ?? const <String>[],
      );
      if (!list.contains(key)) {
        list.add(key);
        // Keep the stored list compact (latest 50 sessions)
        if (list.length > 50) {
          list.removeRange(0, list.length - 50);
        }
        await prefs.setStringList(_prefsKey, list);
      }
    } catch (_) {}
  }
}

/// Dialog card shown to contestants ranked 6th and above when the Quiz Master
/// clicks PUBLISH WINNERS.
Widget buildContestantRankDialogCard({
  required int rank,
  required int score,
  required String quizTitle,
  required String contestantName,
  required String buttonLabel,
  required VoidCallback onAction,
}) {
  const Color primaryGreen = Color(0xFF16A34A);
  const Color darkGreen = Color(0xFF14532D);

  return Container(
    width: double.infinity,
    constraints: const BoxConstraints(maxWidth: 400),
    padding: const EdgeInsets.fromLTRB(24, 28, 24, 24),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(26),
      border: Border.all(
        color: const Color(0xFFBBF7D0),
        width: 1.6,
      ),
      boxShadow: [
        BoxShadow(
          color: const Color(0xFF14532D).withValues(alpha: 0.14),
          blurRadius: 28,
          offset: const Offset(0, 12),
        ),
      ],
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Top pill badge
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFFE8F7EC),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: const Color(0xFFBBF7D0)),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.emoji_events_rounded, size: 15, color: primaryGreen),
              SizedBox(width: 6),
              Text(
                'OFFICIAL QUIZ RESULT',
                style: TextStyle(
                  color: darkGreen,
                  fontSize: 11,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0.8,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),

        // Rank Circle
        Container(
          width: 96,
          height: 96,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: const LinearGradient(
              colors: [Color(0xFFDCFCE7), Color(0xFFBBF7D0)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            border: Border.all(color: primaryGreen, width: 3),
            boxShadow: [
              BoxShadow(
                color: primaryGreen.withValues(alpha: 0.22),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Text(
                'RANK',
                style: TextStyle(
                  color: darkGreen,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.0,
                ),
              ),
              Text(
                '#$rank',
                style: const TextStyle(
                  color: darkGreen,
                  fontSize: 30,
                  fontWeight: FontWeight.w900,
                  height: 1.05,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        Text(
          'You placed ${formatOrdinalRank(rank)} Place!',
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Color(0xFF0F172A),
            fontSize: 21,
            fontWeight: FontWeight.w900,
            letterSpacing: -0.3,
          ),
        ),
        if (contestantName.trim().isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            contestantName.trim(),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFF15803D),
              fontSize: 14.5,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
        if (quizTitle.trim().isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            quizTitle.trim(),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Color(0xFF64748B),
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 16),

        // Score pill
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: const Color(0xFFF0FDF4),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFBBF7D0)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.stars_rounded, color: primaryGreen, size: 20),
              const SizedBox(width: 8),
              Text(
                'Final Score: $score ${score == 1 ? 'PT' : 'PTS'}',
                style: const TextStyle(
                  color: darkGreen,
                  fontSize: 15,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        const Text(
          'The Quiz Master has officially published the winners. Thank you for participating!',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Color(0xFF475569),
            fontSize: 13,
            height: 1.45,
          ),
        ),
        const SizedBox(height: 22),

        SizedBox(
          width: double.infinity,
          height: 48,
          child: ElevatedButton.icon(
            onPressed: onAction,
            icon: const Icon(Icons.check_circle_rounded, size: 19),
            label: Text(
              buttonLabel,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.6,
              ),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: primaryGreen,
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

Future<void> showContestantRankDialog(
  BuildContext context, {
  required int rank,
  required int score,
  required String quizTitle,
  required String contestantName,
  String buttonLabel = 'OK',
  VoidCallback? onClose,
}) async {
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) {
      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: buildContestantRankDialogCard(
          rank: rank,
          score: score,
          quizTitle: quizTitle,
          contestantName: contestantName,
          buttonLabel: buttonLabel,
          onAction: () {
            Navigator.of(dialogCtx).pop();
            onClose?.call();
          },
        ),
      );
    },
  );
}
