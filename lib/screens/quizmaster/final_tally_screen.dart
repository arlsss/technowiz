import 'dart:async';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import 'quizmaster_theme.dart';
import 'quizmaster_dashboard.dart';
import 'final_ranking_screen.dart';
import 'contestant_readiness_page.dart';
import '../../navigation_persistence.dart';
import '../../services/canonical_ranking_service.dart';
import '../../utils/question_answer_resolver.dart';

/// Contestant Tally Model
class ContestantTally {
  final String uid;
  final String displayName;
  final String teamName;
  final bool isTeam;
  final List<String> teamMembers;
  final int score;
  final int rank;
  final int correctCount;
  final int wrongCount;
  final int unansweredCount;
  final int contestedCount;
  final int submissionTimeMs;
  final bool isEliminated;
  final bool isTied;
  final bool isSharedBracket;
  final bool isManualTieBreak;
  final Map<int, int> levelPoints;
  final int? eliminatedLevel;
  final int tieBreakerScore;
  final List<int> tieBreakerHistory;
  final String bracketKey;

  const ContestantTally({
    required this.uid,
    required this.displayName,
    required this.teamName,
    required this.isTeam,
    required this.teamMembers,
    required this.score,
    required this.rank,
    required this.correctCount,
    required this.wrongCount,
    required this.unansweredCount,
    required this.contestedCount,
    required this.submissionTimeMs,
    required this.isEliminated,
    required this.isTied,
    this.isSharedBracket = false,
    this.isManualTieBreak = false,
    this.levelPoints = const {},
    this.eliminatedLevel,
    this.tieBreakerScore = 0,
    this.tieBreakerHistory = const <int>[],
    this.bracketKey = '',
  });

  String get effectiveName {
    if (isTeam && teamName.trim().isNotEmpty) {
      return teamName.trim();
    }
    return displayName.trim().isNotEmpty ? displayName.trim() : 'Contestant';
  }

  /// Regular-level score ONLY (excludes tie-breaker points).
  /// Never modified during tie-breaker rounds or manual tie-breaks.
  int get regularScore {
    if (levelPoints.isNotEmpty) {
      return levelPoints.values.fold<int>(0, (acc, v) => acc + v);
    }
    final reg = score - tieBreakerScore;
    return reg > 0 ? reg : 0;
  }

  ContestantTally copyWith({
    int? rank,
    bool? isTied,
    bool? isSharedBracket,
    bool? isManualTieBreak,
    Map<int, int>? levelPoints,
    int? eliminatedLevel,
    int? tieBreakerScore,
    List<int>? tieBreakerHistory,
    String? bracketKey,
  }) {
    return ContestantTally(
      uid: uid,
      displayName: displayName,
      teamName: teamName,
      isTeam: isTeam,
      teamMembers: teamMembers,
      score: score,
      rank: rank ?? this.rank,
      correctCount: correctCount,
      wrongCount: wrongCount,
      unansweredCount: unansweredCount,
      contestedCount: contestedCount,
      submissionTimeMs: submissionTimeMs,
      isEliminated: isEliminated,
      isTied: isTied ?? this.isTied,
      isSharedBracket: isSharedBracket ?? this.isSharedBracket,
      isManualTieBreak: isManualTieBreak ?? this.isManualTieBreak,
      levelPoints: levelPoints ?? this.levelPoints,
      eliminatedLevel: eliminatedLevel ?? this.eliminatedLevel,
      tieBreakerScore: tieBreakerScore ?? this.tieBreakerScore,
      tieBreakerHistory: tieBreakerHistory ?? this.tieBreakerHistory,
      bracketKey: bracketKey ?? this.bracketKey,
    );
  }
}

/// Final Tally Screen
/// Displays a comprehensive table form showing all contestants, their:
/// - Correct answers (Check / ✔️)
/// - Wrong answers (❌)
/// - Unanswered questions (❓)
/// - Contested answers (⚖️)
/// - Total Score & Rank
/// With bottom actions: "TIE BREAKER" and "FINISH QUIZ" (or "NEXT LEVEL").
class FinalTallyScreen extends StatefulWidget {
  final String quizCode;
  final int level;
  final bool isFinal;
  final Future<void> Function()? onFinishQuiz;
  final Future<void> Function()? onProceedToNextLevel;

  const FinalTallyScreen({
    super.key,
    required this.quizCode,
    this.level = 1,
    this.isFinal = true,
    this.onFinishQuiz,
    this.onProceedToNextLevel,
  });

  @override
  State<FinalTallyScreen> createState() => _FinalTallyScreenState();
}

class _FinalTallyScreenState extends State<FinalTallyScreen> {
  String get quizCode => widget.quizCode;
  int get level => widget.level;
  bool get isFinal => widget.isFinal;

  late final DocumentReference<Map<String, dynamic>> _sessionRef;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _sessionStream;
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _requestsStream;
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _scoresStream;
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _contestsStream;

  final Map<String, Map<String, dynamic>> _contestantResponsesCache = {};
  final Map<String, StreamSubscription<QuerySnapshot<Map<String, dynamic>>>>
      _responseSubs = {};

  Map<String, dynamic> _sessionData = {};
  bool _isFinishing = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
      _sessionDeletionSubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>?
      _questionsSubscription;
  bool _hasAdminTieBreakerQuestions = false;
  bool _tieBreakerCheckLoaded = false;
  bool _isExitingDueToDeletion = false;

  @override
  void initState() {
    super.initState();
    _saveCurrentPage();

    _sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);
    _sessionStream = _sessionRef.snapshots();
    _requestsStream = _sessionRef.collection('join_requests').snapshots();
    _scoresStream = _sessionRef.collection('scores').snapshots();
    _contestsStream = _sessionRef.collection('contest_requests').snapshots();

    _questionsSubscription = _sessionRef.collection('questions').snapshots().listen(
      (snapshot) {
        final hasTb = snapshot.docs.any((doc) {
          final data = doc.data();
          final isTB = data['isTieBreaker'] == true;
          final sLvl =
              (data['sessionLevel'] ?? '').toString().trim().toLowerCase();
          return isTB ||
              sLvl == 'tie breaker' ||
              sLvl == 'tiebreaker' ||
              sLvl == 'tie_breaker';
        });
        if (mounted &&
            (hasTb != _hasAdminTieBreakerQuestions || !_tieBreakerCheckLoaded)) {
          setState(() {
            _hasAdminTieBreakerQuestions = hasTb;
            _tieBreakerCheckLoaded = true;
          });
        }
      },
      onError: (_) {
        if (mounted && !_tieBreakerCheckLoaded) {
          setState(() => _tieBreakerCheckLoaded = true);
        }
      },
    );

    _sessionDeletionSubscription = _sessionStream.listen((snapshot) {
      if (snapshot.exists && snapshot.data() != null) {
        _sessionData = snapshot.data()!;
      }
      final isDeleted = !snapshot.exists ||
          snapshot.data()?['deleted'] == true ||
          snapshot.data()?['isDeleted'] == true ||
          snapshot.data()?['status'] == 'deleted';
      if (isDeleted && mounted && !_isExitingDueToDeletion) {
        _handleQuizDeletedByAdmin();
      }
    });
  }

  int _getAdminPointsForLevel(int level) {
    if (level < 1) return 1;

    int? parsePts(dynamic val) {
      if (val is num && val > 0) return val.toInt();
      if (val != null) {
        final p = int.tryParse(val.toString().trim());
        if (p != null && p > 0) return p;
      }
      return null;
    }

    final dataSources = <Map<String, dynamic>>[
      _sessionData,
      if (_sessionData['settings'] is Map)
        Map<String, dynamic>.from(_sessionData['settings'] as Map),
      if (_sessionData['quizSettings'] is Map)
        Map<String, dynamic>.from(_sessionData['quizSettings'] as Map),
    ];

    for (final src in dataSources) {
      final rawSettings =
          src['levelSettings'] ?? src['levels'] ?? src['level_settings'];
      if (rawSettings is Map) {
        final target = 'level$level';
        for (final entry in rawSettings.entries) {
          final norm = entry.key
              .toString()
              .toLowerCase()
              .replaceAll(RegExp(r'[^a-z0-9]'), '');
          if (norm == target || norm == '$level') {
            if (entry.value is Map) {
              final map = entry.value as Map;
              final pts = parsePts(map['pointsPerCorrectAnswer']) ??
                  parsePts(map['points_per_correct_answer']) ??
                  parsePts(map['pointsPerQuestion']) ??
                  parsePts(map['points']) ??
                  parsePts(map['scorePerQuestion']);
              if (pts != null) return pts;
            } else {
              final pts = parsePts(entry.value);
              if (pts != null) return pts;
            }
          }
        }
      } else if (rawSettings is List) {
        for (final item in rawSettings) {
          if (item is Map) {
            final lvlVal = item['level'] ?? item['levelNumber'] ?? item['id'];
            final lvlParsed = int.tryParse(lvlVal.toString());
            if (lvlParsed == level) {
              final pts = parsePts(item['pointsPerCorrectAnswer']) ??
                  parsePts(item['points_per_correct_answer']) ??
                  parsePts(item['pointsPerQuestion']) ??
                  parsePts(item['points']);
              if (pts != null) return pts;
            }
          }
        }
      }

      for (final key in [
        'level${level}Points',
        'level${level}PointsPerCorrectAnswer',
        'level${level}PointsPerQuestion',
        'level_${level}_points',
        'level_$level',
      ]) {
        final pts = parsePts(src[key]);
        if (pts != null) return pts;
      }
    }

    final rawQuestions = _sessionData['questions'];
    if (rawQuestions is List) {
      for (final q in rawQuestions) {
        if (q is Map) {
          final qLvl = int.tryParse(q['level']?.toString() ?? '');
          if (qLvl == level) {
            final pts = parsePts(q['points']);
            if (pts != null) return pts;
          }
        }
      }
    }

    return level > 0 ? level : 1;
  }

  Future<void> _handleQuizDeletedByAdmin() async {
    if (_isExitingDueToDeletion) return;
    _isExitingDueToDeletion = true;

    await QuizMasterNavPersistence.savePage('dashboard');

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('This quiz was deleted by the Admin.'),
        backgroundColor: Colors.red,
        duration: Duration(seconds: 5),
      ),
    );

    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => const QuizMasterDashboard(
          restoreLastPage: false,
        ),
      ),
      (route) => false,
    );
  }

  Future<void> _saveCurrentPage() async {
    await QuizMasterNavPersistence.savePage(
      'tally',
      quizCode: widget.quizCode,
      rankingLevel: widget.level,
      rankingIsFinal: widget.isFinal,
    );
  }

  @override
  void dispose() {
    _sessionDeletionSubscription?.cancel();
    _questionsSubscription?.cancel();
    for (final sub in _responseSubs.values) {
      sub.cancel();
    }
    _responseSubs.clear();
    super.dispose();
  }

  bool _hasConfiguredTieBreaker(Map<String, dynamic> sessionData) {
    if (_hasAdminTieBreakerQuestions) return true;
    final lq = sessionData['levelQuestions'];
    if (lq is Map) {
      for (final entry in lq.entries) {
        final k = entry.key.toString().trim().toLowerCase();
        if (k == 'tie breaker' || k == 'tiebreaker' || k == 'tie_breaker') {
          if (entry.value is List && (entry.value as List).isNotEmpty) {
            return true;
          }
        }
      }
    }
    final tbList = sessionData['tieBreakerQuestions'];
    if (tbList is List && tbList.isNotEmpty) return true;
    final rawQs = sessionData['questions'];
    if (rawQs is List) {
      for (final q in rawQs) {
        if (q is Map) {
          final isTB = q['isTieBreaker'] == true;
          final sLvl =
              (q['sessionLevel'] ?? '').toString().trim().toLowerCase();
          if (isTB ||
              sLvl == 'tie breaker' ||
              sLvl == 'tiebreaker' ||
              sLvl == 'tie_breaker') {
            return true;
          }
        }
      }
    }
    return false;
  }

  void _ensureResponseSubscription(String uid) {
    if (_responseSubs.containsKey(uid)) return;

    final sub = _sessionRef
        .collection('answers')
        .doc(uid)
        .collection('responses')
        .snapshots()
        .listen(
      (snapshot) {
        int correct = 0;
        int wrong = 0;
        int unanswered = 0;
        int contested = 0;
        int latestTimeMs = 0;
        int tbPoints = 0;
        final Map<int, int> levelPoints = {};

        for (final doc in snapshot.docs) {
          final data = doc.data();
          final answerStatus =
              (data['answerStatus'] ?? '').toString().toLowerCase();
          final rawCorrect = data['isCorrect'];

          if (answerStatus == 'correct' || rawCorrect == true) {
            correct++;
          } else if (answerStatus == 'wrong' ||
              (answerStatus.isEmpty && rawCorrect == false)) {
            wrong++;
          } else if (answerStatus == 'unanswered') {
            unanswered++;
          }

          final contestStatus =
              (data['contestStatus'] ?? '').toString().toLowerCase();
          if (contestStatus.isNotEmpty && contestStatus != 'none') {
            contested++;
          }

          final answeredAt = data['answeredAt'];
          if (answeredAt is Timestamp) {
            final ms = answeredAt.millisecondsSinceEpoch;
            if (ms > latestTimeMs) latestTimeMs = ms;
          }

          // Accumulate points per level
          final rawLvl =
              data['sessionLevel'] ?? data['level'] ?? data['questionLevel'];
          int? lvl;
          if (rawLvl is num) {
            lvl = rawLvl.toInt();
          } else if (rawLvl != null) {
            final match = RegExp(r'(\d+)').firstMatch(rawLvl.toString());
            if (match != null) lvl = int.tryParse(match.group(1)!);
          }
          lvl ??= 1;

          final bool isTB = data['isTieBreaker'] == true ||
              doc.id.startsWith('tb_') ||
              (rawLvl != null &&
                  rawLvl.toString().toLowerCase().contains('tie'));

          final bool isCorrect = answerStatus == 'correct' ||
              rawCorrect == true ||
              contestStatus == 'approved';

          if (isCorrect) {
            if (isTB) {
              tbPoints += 1;
            } else {
              final adminPts = _getAdminPointsForLevel(lvl);
              final rawPts = data['points'] ?? data['score'];
              int pts = 0;
              if (adminPts > 0) {
                pts = adminPts;
              } else if (rawPts is num && rawPts > 0) {
                pts = rawPts.toInt();
              } else if (rawPts != null) {
                final parsed = int.tryParse(rawPts.toString());
                if (parsed != null && parsed > 0) pts = parsed;
              } else {
                pts = 1;
              }
              levelPoints[lvl] = (levelPoints[lvl] ?? 0) + pts;
            }
          }
        }

        if (mounted) {
          setState(() {
            _contestantResponsesCache[uid] = {
              'correct': correct,
              'wrong': wrong,
              'unanswered': unanswered,
              'contested': contested,
              'latestTimeMs': latestTimeMs,
              'levelPoints': levelPoints,
              'tbPoints': tbPoints,
            };
          });
        }
      },
      onError: (_) {},
    );

    _responseSubs[uid] = sub;
  }

  // ============================================================
  // TIE BREAKER ACTION
  // ============================================================

  Future<void> _handleTieBreaker(List<ContestantTally> contestants) async {
    if (contestants.isEmpty) return;

    // Group active contestants by canonical bracketKey = (regularScore, tieBreakerHistory)
    // so separate tied brackets (e.g., Rank 1 tie and Rank 3 tie, or 20 pts and 19 pts)
    // are NEVER merged together and NEVER collide.
    final Map<String, List<ContestantTally>> bracketGroups = {};
    for (final c in contestants) {
      if (!c.isEliminated) {
        final key = c.bracketKey.isNotEmpty
            ? c.bracketKey
            : CanonicalRankingService.bracketKeyFor(
                c.regularScore,
                c.tieBreakerHistory,
              );
        bracketGroups.putIfAbsent(key, () => []).add(c);
      }
    }

    // Filter tied groups (more than 1 contestant in the exact same bracket)
    final tiedEntries =
        bracketGroups.entries.where((e) => e.value.length > 1).toList()
          ..sort((a, b) => a.value.first.rank.compareTo(b.value.first.rank));

    if (tiedEntries.isEmpty) {
      showDialog<void>(
        context: context,
        builder: (ctx) {
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
            ),
            title: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.green.shade50,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    Icons.check_circle_rounded,
                    color: Colors.green.shade700,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'No Ties Detected',
                    style: TextStyle(
                      color: QuizMasterColors.darkBlue,
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                  ),
                ),
              ],
            ),
            content: const Text(
              'All contestants have distinct rankings. No tie-breaker is required!\n\nYou can proceed directly to PUBLISH WINNERS.',
              style: TextStyle(
                color: QuizMasterColors.textDark,
                fontSize: 14,
                height: 1.4,
              ),
            ),
            actions: [
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                style: ElevatedButton.styleFrom(
                  backgroundColor: QuizMasterColors.primaryBlue,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                child: const Text('OK'),
              ),
            ],
          );
        },
      );
      return;
    }

    // Fetch session doc (for usedTieBreakerQuestionIds & sharedTieBrackets)
    // and Admin's Tie Breaker Questions from Firestore.
    Map<String, dynamic> liveSessionData = const <String, dynamic>{};
    List<QueryDocumentSnapshot<Map<String, dynamic>>> tieBreakerQuestions = [];
    final Set<String> usedTbQuestionIds = <String>{};
    final Set<String> sharedBrackets = <String>{};
    try {
      final sessionSnap = await _sessionRef.get();
      liveSessionData = sessionSnap.data() ?? const <String, dynamic>{};
      final rawUsed = liveSessionData['usedTieBreakerQuestionIds'];
      if (rawUsed is List) {
        for (final item in rawUsed) {
          final id = item?.toString().trim() ?? '';
          if (id.isNotEmpty) usedTbQuestionIds.add(id);
        }
      }
      sharedBrackets.addAll(
        CanonicalRankingService.parseSharedBrackets(
          liveSessionData['sharedTieBrackets'],
        ),
      );

      final snap = await _sessionRef.collection('questions').get();
      tieBreakerQuestions = snap.docs.where((doc) {
        final data = doc.data();
        final isTB = data['isTieBreaker'] == true;
        final sLvl = (data['sessionLevel'] ?? data['level'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        return isTB ||
            sLvl == 'tie breaker' ||
            sLvl == 'tiebreaker' ||
            sLvl == 'tie_breaker';
      }).toList();

      final rawTbIds = liveSessionData['tieBreakerQuestionIds'] ??
          liveSessionData['levelQuestions']?['Tie Breaker'] ??
          liveSessionData['levelQuestions']?['tie breaker'];
      final List<String> tbIdOrder = [];
      if (rawTbIds is List) {
        for (final item in rawTbIds) {
          final s = item?.toString().trim() ?? '';
          if (s.isNotEmpty && !tbIdOrder.contains(s)) tbIdOrder.add(s);
        }
      }

      tieBreakerQuestions.sort((a, b) {
        if (tbIdOrder.isNotEmpty) {
          final aIdx = tbIdOrder.indexOf(a.id);
          final bIdx = tbIdOrder.indexOf(b.id);
          if (aIdx != -1 && bIdx != -1) return aIdx.compareTo(bIdx);
          if (aIdx != -1) return -1;
          if (bIdx != -1) return 1;
        }
        final ao = (a.data()['order'] as num?)?.toInt() ?? 999999;
        final bo = (b.data()['order'] as num?)?.toInt() ?? 999999;
        if (ao != bo) return ao.compareTo(bo);
        return a.id.compareTo(b.id);
      });
    } catch (_) {}

    final List<QueryDocumentSnapshot<Map<String, dynamic>>> unusedTbQuestions =
        tieBreakerQuestions
            .where((doc) => !usedTbQuestionIds.contains(doc.id))
            .toList();
    final bool hasUnusedTbQuestions = unusedTbQuestions.isNotEmpty;
    final bool allTbExhausted =
        tieBreakerQuestions.isNotEmpty && unusedTbQuestions.isEmpty;

    final List<MapEntry<String, List<ContestantTally>>> unresolvedEntries =
        tiedEntries.where((e) => !sharedBrackets.contains(e.key)).toList();
    final MapEntry<String, List<ContestantTally>> defaultBracket =
        unresolvedEntries.isNotEmpty ? unresolvedEntries.first : tiedEntries.first;

    if (!mounted) return;

    // Ties detected! Show Tie-Breaker Dialog with bracket-scoped controls.
    showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  Icons.balance_rounded,
                  color: Colors.amber.shade900,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Tie Breaker Review',
                  style: TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                  ),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tiedEntries.length == 1
                      ? '1 tied rank bracket detected:'
                      : '${tiedEntries.length} separate tied rank brackets detected (each resolves independently):',
                  style: const TextStyle(
                    fontSize: 13,
                    color: QuizMasterColors.textDark,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 10),
                ...tiedEntries.map((entry) {
                  final bracketKey = entry.key;
                  final group = entry.value;
                  final regScore = group.first.regularScore;
                  final bool isBracketShared = sharedBrackets.contains(bracketKey);
                  return Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: isBracketShared
                          ? const Color(0xFFF0FDF4)
                          : const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: isBracketShared
                            ? Colors.green.shade300
                            : Colors.amber.shade300,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: isBracketShared
                                    ? Colors.green.shade700
                                    : Colors.amber.shade800,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '$regScore PTS',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w900,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                            Text(
                              'Rank ${group.first.rank} (${group.length} Contestants Tied)',
                              style: TextStyle(
                                color: isBracketShared
                                    ? Colors.green.shade900
                                    : Colors.amber.shade900,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                            if (isBracketShared)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.green.shade100,
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'KEPT SHARED',
                                  style: TextStyle(
                                    color: Colors.green.shade900,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        ...group.map((c) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.chevron_right_rounded,
                                  size: 16,
                                  color: Colors.amber,
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        c.effectiveName,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w700,
                                          fontSize: 13,
                                          color: QuizMasterColors.darkBlue,
                                        ),
                                      ),
                                      if (c.submissionTimeMs > 0)
                                        Text(
                                          'Last submission: ${DateTime.fromMillisecondsSinceEpoch(c.submissionTimeMs).toLocal().toString().substring(14, 19)}',
                                          style: const TextStyle(
                                            fontSize: 10.5,
                                            color: Colors.black54,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Tooltip(
                                  message:
                                      'Award tie-break priority to ${c.effectiveName} within Rank ${group.first.rank} only (does not alter global score)',
                                  child: InkWell(
                                    onTap: () => _awardTieBreakerPoint(
                                      ctx,
                                      c,
                                      group,
                                      bracketKey,
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF16A34A),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: const Text(
                                        'BREAK TIE',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w900,
                                          fontSize: 10.5,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            if (hasUnusedTbQuestions)
                              ElevatedButton.icon(
                                onPressed: () async {
                                  Navigator.pop(ctx);
                                  await _handleQuizAgain(
                                    [entry],
                                    allSortedTbDocs: tieBreakerQuestions,
                                    usedTbQuestionIds: usedTbQuestionIds,
                                  );
                                },
                                icon: const Icon(Icons.play_arrow_rounded, size: 16),
                                label: Text(
                                  'RUN TB FOR RANK ${group.first.rank}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: const Color(0xFF15803D),
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  minimumSize: const Size(0, 32),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                              ),
                            if (!isBracketShared)
                              OutlinedButton.icon(
                                onPressed: () async {
                                  await _markBracketShared(ctx, [bracketKey]);
                                },
                                icon: const Icon(Icons.handshake_outlined, size: 15),
                                label: const Text(
                                  'KEEP SHARED',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: QuizMasterColors.darkBlue,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  minimumSize: const Size(0, 32),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  );
                }),

                // Admin-set Tie Breaker Questions section
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 8, bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.help_outline_rounded,
                            size: 16,
                            color: QuizMasterColors.primaryBlue,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Admin Tie Breaker Questions (${unusedTbQuestions.length} unused / ${tieBreakerQuestions.length} total)',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                                color: QuizMasterColors.darkBlue,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (tieBreakerQuestions.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            'No tie-breaker questions configured by Admin.\nUse "BREAK TIE" to award bracket-scoped priority manually, or tap "KEEP SHARED" to publish shared ranks.',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: Colors.black54,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        )
                      else ...[
                        if (allTbExhausted)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFEF2F2),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: const Color(0xFFFCA5A5)),
                            ),
                            child: const Text(
                              'All prepared Tie-Breaker questions have already been used in previous rounds. Please resolve any remaining tie using "BREAK TIE" or mark it as "KEEP SHARED".',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFFB91C1C),
                              ),
                            ),
                          ),
                        ...tieBreakerQuestions.asMap().entries.map((entry) {
                          final idx = entry.key + 1;
                          final qDoc = entry.value;
                          final bool isUsed = usedTbQuestionIds.contains(qDoc.id);
                          final qData = qDoc.data();
                          final qText = (qData['questionText'] ??
                                  qData['question'] ??
                                  qData['text'] ??
                                  '')
                              .toString();
                          final qAns =
                              QuestionAnswerResolver.isFillInTheBlank(qData)
                              ? QuestionAnswerResolver
                                    .resolveFillInTheBlankAnswer(qData)
                              : (qData['correctAnswer'] ??
                                        qData['answer'] ??
                                        '')
                                    .toString();

                          return Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: isUsed
                                  ? const Color(0xFFF1F5F9)
                                  : const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: const Color(0xFFE2E8F0),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isUsed
                                            ? Colors.grey.shade300
                                            : QuizMasterColors.primaryBlue
                                                .withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        isUsed ? 'Q$idx • USED' : 'Q$idx',
                                        style: TextStyle(
                                          color: isUsed
                                              ? Colors.grey.shade700
                                              : QuizMasterColors.primaryBlue,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 10,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        qText,
                                        style: TextStyle(
                                          fontWeight: FontWeight.w700,
                                          fontSize: 12,
                                          color: isUsed
                                              ? Colors.grey.shade600
                                              : QuizMasterColors.darkBlue,
                                          decoration: isUsed
                                              ? TextDecoration.lineThrough
                                              : null,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.check_circle_rounded,
                                      size: 14,
                                      color: Color(0xFF16A34A),
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        'Answer: $qAns',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF15803D),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          );
                        }),
                      ],
                    ],
                  ),
                ),

                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: const [
                          Icon(
                            Icons.assignment_outlined,
                            size: 15,
                            color: QuizMasterColors.primaryBlue,
                          ),
                          SizedBox(width: 6),
                          Text(
                            'Quiz Instructions for Tie-Breaker:',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: QuizMasterColors.darkBlue,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        '• RUN TB: Launches a live tie-breaker round for that specific tied bracket using unused tie-breaker questions.\n'
                        '• BREAK TIE: Awards priority strictly within that tied bracket without altering regular scores or colliding with higher ranks.\n'
                        '• KEEP SHARED: Explicitly allows tied contestants in a bracket to share the same official rank and unlocks PUBLISH WINNERS.',
                        style: TextStyle(
                          fontSize: 11,
                          color: Color(0xFF475569),
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('CLOSE'),
            ),
            if (unresolvedEntries.isNotEmpty)
              OutlinedButton(
                onPressed: () async {
                  await _markBracketShared(
                    ctx,
                    unresolvedEntries.map((e) => e.key).toList(),
                  );
                },
                child: const Text('KEEP ALL SHARED'),
              ),
            if (hasUnusedTbQuestions)
              ElevatedButton.icon(
                onPressed: () async {
                  Navigator.pop(ctx);
                  await _handleQuizAgain(
                    [defaultBracket],
                    allSortedTbDocs: tieBreakerQuestions,
                    usedTbQuestionIds: usedTbQuestionIds,
                  );
                },
                icon: const Icon(Icons.replay_rounded, size: 18),
                label: Text(
                  'START TB (RANK ${defaultBracket.value.first.rank})',
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF15803D),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _markBracketShared(
    BuildContext dialogCtx,
    List<String> bracketKeys,
  ) async {
    if (bracketKeys.isEmpty) return;
    try {
      await _sessionRef.set({
        'sharedTieBrackets': FieldValue.arrayUnion(bracketKeys),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (dialogCtx.mounted) {
        Navigator.pop(dialogCtx);
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Tie marked as KEEP SHARED. You can now publish winners once all ties are handled.',
            ),
            backgroundColor: Color(0xFF16A34A),
            duration: Duration(seconds: 5),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to mark shared rank: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  Future<void> _awardTieBreakerPoint(
    BuildContext dialogCtx,
    ContestantTally contestant,
    List<ContestantTally> bracketMembers,
    String bracketKey,
  ) async {
    try {
      // Bracket-scoped tie-break:
      // NEVER increment global `score` / `totalScore` / `regularScore`.
      // Append `1` to the winner's tieBreakerHistory and `0` to all other
      // members of this EXACT tied bracket so it can NEVER collide with or
      // overtake an already-resolved higher rank or a higher regularScore!
      final batch = FirebaseFirestore.instance.batch();
      final Map<String, dynamic> sessionHistoryUpdates = {};

      for (final member in bracketMembers) {
        final bool isWinner = member.uid == contestant.uid;
        final List<int> nextHistory = <int>[
          ...member.tieBreakerHistory,
          isWinner ? 1 : 0,
        ];
        final int nextTbScore =
            member.tieBreakerScore + (isWinner ? 1 : 0);
        final int nextOverallScore = member.regularScore + nextTbScore;

        final scoreRef = _sessionRef.collection('scores').doc(member.uid);
        batch.set(scoreRef, {
          'regularScore': member.regularScore,
          'score': nextOverallScore,
          'totalScore': nextOverallScore,
          'tieBreakerHistory': nextHistory,
          'tieBreakerScore': nextTbScore,
          'tie_breaker_score': nextTbScore,
          'tieBreakerWon': isWinner,
          if (isWinner) 'tieBreakerManualAward': true,
          'tieBreakerResolved': true,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));

        sessionHistoryUpdates['tieBreakerHistories.${member.uid}'] =
            nextHistory;
      }

      batch.set(_sessionRef, {
        'sharedTieBrackets': FieldValue.arrayRemove([bracketKey]),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      batch.update(_sessionRef, sessionHistoryUpdates);

      await batch.commit();

      if (dialogCtx.mounted) {
        Navigator.pop(dialogCtx);
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Tie-break priority awarded to ${contestant.effectiveName} within Rank ${contestant.rank}!',
            ),
            backgroundColor: const Color(0xFF16A34A),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to resolve tie: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  Future<void> _handleQuizAgain(
    List<MapEntry<String, List<ContestantTally>>>? tiedEntries, {
    List<QueryDocumentSnapshot<Map<String, dynamic>>>? allSortedTbDocs,
    Set<String>? usedTbQuestionIds,
  }) async {
    final List<String> tiedUids = [];
    final List<String> tiedNames = [];
    int tiedRank = 1;
    String tieBreakerFor = '';
    String bracketKey = '';

    // Always resolve ONE single tied bracket per tie-breaker round so two
    // different score brackets are never mixed into one showdown.
    if (tiedEntries != null && tiedEntries.isNotEmpty) {
      final targetEntry = tiedEntries.first;
      bracketKey = targetEntry.key;
      final group = targetEntry.value;
      if (group.isNotEmpty) {
        tiedRank = group.first.rank;
        if (tiedRank == 1) {
          tieBreakerFor = '1st Place';
        } else if (tiedRank == 2) {
          tieBreakerFor = '2nd Place';
        } else if (tiedRank == 3) {
          tieBreakerFor = '3rd Place';
        } else {
          tieBreakerFor = 'Rank $tiedRank';
        }
        for (final c in group) {
          if (!tiedUids.contains(c.uid)) {
            tiedUids.add(c.uid);
            tiedNames.add(c.effectiveName);
          }
        }
      }
    }

    // Determine the first UNUSED tie-breaker question index so Round 2+
    // never repeats Tie-Breaker Question 1.
    int startQuestionIndex = 0;
    try {
      final sessionSnap = await _sessionRef.get();
      final sData = sessionSnap.data() ?? const <String, dynamic>{};
      final Set<String> usedIds = Set<String>.from(usedTbQuestionIds ?? const <String>{});
      if (usedIds.isEmpty && sData['usedTieBreakerQuestionIds'] is List) {
        for (final item in (sData['usedTieBreakerQuestionIds'] as List)) {
          final id = item?.toString().trim() ?? '';
          if (id.isNotEmpty) usedIds.add(id);
        }
      }

      List<QueryDocumentSnapshot<Map<String, dynamic>>> tbDocs =
          allSortedTbDocs ?? [];
      if (tbDocs.isEmpty) {
        final qSnap = await _sessionRef.collection('questions').get();
        tbDocs = qSnap.docs.where((doc) {
          final d = doc.data();
          final isTB = d['isTieBreaker'] == true;
          final sLvl = (d['sessionLevel'] ?? d['level'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
          return isTB ||
              sLvl == 'tie breaker' ||
              sLvl == 'tiebreaker' ||
              sLvl == 'tie_breaker';
        }).toList();
        final rawTbIds = sData['tieBreakerQuestionIds'] ??
            sData['levelQuestions']?['Tie Breaker'] ??
            sData['levelQuestions']?['tie breaker'];
        final List<String> tbOrder = [];
        if (rawTbIds is List) {
          for (final item in rawTbIds) {
            final s = item?.toString().trim() ?? '';
            if (s.isNotEmpty && !tbOrder.contains(s)) tbOrder.add(s);
          }
        }
        tbDocs.sort((a, b) {
          if (tbOrder.isNotEmpty) {
            final aIdx = tbOrder.indexOf(a.id);
            final bIdx = tbOrder.indexOf(b.id);
            if (aIdx != -1 && bIdx != -1) return aIdx.compareTo(bIdx);
            if (aIdx != -1) return -1;
            if (bIdx != -1) return 1;
          }
          final ao = (a.data()['order'] as num?)?.toInt() ?? 999999;
          final bo = (b.data()['order'] as num?)?.toInt() ?? 999999;
          if (ao != bo) return ao.compareTo(bo);
          return a.id.compareTo(b.id);
        });
      }

      final int firstUnusedIdx = tbDocs.indexWhere(
        (doc) => !usedIds.contains(doc.id),
      );
      if (tbDocs.isNotEmpty && firstUnusedIdx == -1) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'All prepared tie-breaker questions have been used. Please use manual BREAK TIE or KEEP SHARED.',
              ),
              backgroundColor: Colors.orange,
              duration: Duration(seconds: 5),
            ),
          );
        }
        return;
      }
      startQuestionIndex = firstUnusedIdx >= 0 ? firstUnusedIdx : 0;

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final sessionId = nowMs.toString();
      final roundId = 'tb_$nowMs';
      final Map<String, int> freshRoundScores = {
        for (final u in tiedUids) u: 0,
      };
      final batch = FirebaseFirestore.instance.batch();
      final int initialTargetRank = tiedRank > 0 ? tiedRank : 1;
      final updateData = <String, dynamic>{
        'tieBreakerActive': true,
        'tieBreakerResolved': false,
        'tieBreakerEnded': false,
        'tieBreakerAllResolved': false,
        'tieBreakerLiveAllResolved': false,
        'tieBreakerWinnerUid': FieldValue.delete(),
        'tieBreakerWinnerName': FieldValue.delete(),
        'tieBreakerLiveWinnerUid': FieldValue.delete(),
        'tieBreakerLiveWinnerName': FieldValue.delete(),
        'tieBreakerResolvedRanks': <String, int>{},
        'tieBreakerLiveResolvedRanks': <String, int>{},
        'tieBreakerResolvedWinners': <String, bool>{},
        'tieBreakerLiveResolvedWinners': <String, bool>{},
        'tieBreakerActiveUids': tiedUids,
        'tieBreakerLiveActiveUids': tiedUids,
        'tieBreakerCurrentTargetRank': initialTargetRank,
        'tieBreakerLiveTargetRank': initialTargetRank,
        'tieBreakerLastCommittedQuestion': -1,
        'tieBreakerRoundStepHistories': <String, dynamic>{},
        'endedLevel': FieldValue.delete(),
        'levelEndedEarly': FieldValue.delete(),
        'levelEndedAt': FieldValue.delete(),
        'tieBreakerStarted': false,
        'showTieBreakerResult': false,
        'status': 'tie_breaker_invite',
        'eventStatus': 'tie_breaker_invite',
        'questionState': 'waiting',
        'timer': 0,
        'countdown': 0,
        'countdownActive': false,
        'readyCheckActive': false,
        'manuallyPaused': false,
        'countdownStartServerMs': FieldValue.delete(),
        'questionStartServerMs': FieldValue.delete(),
        'questionEndsAtServerMs': FieldValue.delete(),
        'questionEndsAtMs': FieldValue.delete(),
        'pausedRemainingSeconds': FieldValue.delete(),
        'pausedRemainingMs': FieldValue.delete(),
        'startedAt': FieldValue.delete(),
        'isFinished': false,
        'finished': false,
        'currentQuestion': startQuestionIndex,
        'tieBreakerQuestionIndex': startQuestionIndex,
        'tieBreakerRoundStartIndex': startQuestionIndex,
        'tieBreakerReadyUids': <String>[],
        'tieBreakerSessionId': sessionId,
        'tieBreakerRoundId': roundId,
        'tieBreakerBracketKey': bracketKey,
        'tieBreakerRoundScores': freshRoundScores,
        'updatedAt': FieldValue.serverTimestamp(),
      };
      if (tiedRank > 0) {
        updateData['tieBreakerRank'] = tiedRank;
      }
      if (tieBreakerFor.isNotEmpty) {
        updateData['tieBreakerFor'] = tieBreakerFor;
      }
      if (tiedUids.isNotEmpty) {
        updateData['tieBreakerContestantUids'] = tiedUids;
        updateData['tieBreakerContestantNames'] = tiedNames;
      }
      batch.set(_sessionRef, updateData, SetOptions(merge: true));

      for (final uid in tiedUids) {
        final reqRef = _sessionRef.collection('join_requests').doc(uid);
        final resetFlags = <String, dynamic>{
          'tieBreakerReady': false,
          'ready': false,
          'nextQuestionReady': false,
          'resultConfirmed': false,
          'resultConfirmedQuestion': FieldValue.delete(),
        };
        batch.set(reqRef, resetFlags, SetOptions(merge: true));
        batch.set(
          _sessionRef.collection('scores').doc(uid),
          {
            'tieBreakerReady': false,
            'nextQuestionReady': false,
            'resultConfirmed': false,
            'resultConfirmedQuestion': FieldValue.delete(),
          },
          SetOptions(merge: true),
        );
      }

      await batch.commit();
    } catch (e) {
      debugPrint('Error activating tie breaker: $e');
    }

    await QuizMasterNavPersistence.savePage(
      'participant_readiness',
      quizCode: widget.quizCode,
      readinessLevel: widget.level,
      readinessIsTieBreaker: true,
      readinessTieBreakerFor: tieBreakerFor,
    );

    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (_) => ContestantReadinessPage(
          quizCode: widget.quizCode,
          isTieBreaker: true,
          tiedContestantUids: tiedUids,
          tieBreakerFor: tieBreakerFor,
        ),
      ),
    );
  }

  // ============================================================
  // PUBLISH WINNERS ACTION
  // ============================================================

  void _confirmFinishQuiz() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Row(
            children: [
              Icon(
                Icons.emoji_events_rounded,
                color: QuizMasterColors.primaryBlue,
                size: 26,
              ),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Publish Final Winners?',
                  style: TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.bold,
                    fontSize: 18,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            'This will finalize the competition results and open the Winners Podium & Final Results screen.\n\nProceed to publish the final winners?',
            style: TextStyle(
              color: QuizMasterColors.textDark,
              fontSize: 14,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('CANCEL'),
            ),
            ElevatedButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                _executeFinishQuiz();
              },
              icon: const Icon(Icons.emoji_events_rounded),
              label: const Text('PUBLISH WINNERS'),
              style: ElevatedButton.styleFrom(
                backgroundColor: QuizMasterColors.primaryBlue,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _executeFinishQuiz() async {
    if (_isFinishing) return;
    setState(() => _isFinishing = true);

    try {
      // Always compute and persist canonical official final ranks & scores for ALL contestants
      // using CanonicalRankingService (regularScore DESC, tieBreakerHistory lexicographic DESC).
      final Map<String, int> ranksByUid = {};
      final Map<String, int> scoresByUid = {};
      final Map<String, int> tbScoresByUid = {};
      final Map<String, List<int>> tbHistoriesByUid = {};
      try {
        final sessionSnap = await _sessionRef.get();
        final sessionData = sessionSnap.data() ?? const <String, dynamic>{};
        final sessionHistories = CanonicalRankingService.parseSessionHistories(
          sessionData['tieBreakerHistories'],
        );
        final sharedBrackets = CanonicalRankingService.parseSharedBrackets(
          sessionData['sharedTieBrackets'],
        );

        final scoresSnap = await _sessionRef.collection('scores').get();
        final requestsSnap = await _sessionRef.collection('join_requests').get();

        final Map<String, Map<String, dynamic>> scoreByUid = {
          for (final d in scoresSnap.docs) d.id: d.data(),
        };
        final Map<String, Map<String, dynamic>> reqByUid = {
          for (final d in requestsSnap.docs) d.id: d.data(),
        };

        final Set<String> allUids = {...scoreByUid.keys, ...reqByUid.keys};
        final List<CanonicalRankInput> rankInputs = [];

        for (final uid in allUids) {
          final rData = reqByUid[uid] ?? const <String, dynamic>{};
          final rStatus =
              (rData['status'] ?? '').toString().trim().toLowerCase();
          if (rStatus == 'pending' ||
              rStatus == 'rejected' ||
              rStatus == 'declined' ||
              rStatus == 'left') {
            continue;
          }
          final sData = scoreByUid[uid] ?? const <String, dynamic>{};

          int lvlSum = 0;
          if (sData['scoredQuestions'] is Map) {
            (sData['scoredQuestions'] as Map).forEach((k, v) {
              if (k.toString().startsWith('lvl_')) {
                lvlSum += int.tryParse(v.toString()) ?? 0;
              }
            });
          }
          if (lvlSum == 0) {
            for (int l = 1; l <= 20; l++) {
              final v = sData['level${l}Score'] ?? sData['level_$l'];
              if (v != null) lvlSum += int.tryParse(v.toString()) ?? 0;
            }
            if (sData['levelScores'] is Map) {
              int mSum = 0;
              for (final v in (sData['levelScores'] as Map).values) {
                if (v != null) mSum += int.tryParse(v.toString()) ?? 0;
              }
              if (mSum > lvlSum) lvlSum = mSum;
            }
          }

          final cachedResp = _contestantResponsesCache[uid];
          final int cachedTb =
              cachedResp != null ? (cachedResp['tbPoints'] as int? ?? 0) : 0;
          final int dbTb = int.tryParse(
                (sData['tieBreakerScore'] ??
                        sData['tie_breaker_score'] ??
                        rData['tieBreakerScore'])
                    ?.toString() ??
                '',
              ) ??
              0;
          final int tiePts = sData['tieBreakerManualAward'] == true
              ? (dbTb > cachedTb ? dbTb : (cachedTb > 0 ? cachedTb : 1))
              : (dbTb > cachedTb ? dbTb : cachedTb);

          final int explicitReg = int.tryParse(
                sData['regularScore']?.toString() ?? '',
              ) ??
              0;
          final int stored = int.tryParse(
                (sData['totalScore'] ??
                        sData['score'] ??
                        rData['finalScore'] ??
                        rData['score'])
                    ?.toString() ??
                '',
              ) ??
              0;
          final int regularScore = lvlSum > 0
              ? lvlSum
              : (explicitReg > 0
                  ? explicitReg
                  : (stored - tiePts).clamp(0, stored));

          final List<int> history = CanonicalRankingService.parseHistory(
            sessionHistories[uid] ?? sData['tieBreakerHistory'],
            fallbackTieBreakerScore: tiePts,
            fallbackWonTieBreaker: sData['tieBreakerWon'] == true,
          );

          final bool isElim = sData['eliminated'] == true ||
              sData['isEliminated'] == true ||
              sData['status']?.toString().toLowerCase() == 'eliminated' ||
              rData['eliminated'] == true ||
              rData['isEliminated'] == true ||
              rStatus == 'eliminated';

          final String name = CanonicalRankingService.resolveDisplayName(
            joinData: rData,
            scoreData: sData,
            uid: uid,
          );

          rankInputs.add(
            CanonicalRankInput(
              uid: uid,
              name: name,
              regularScore: regularScore,
              tieBreakerScore: tiePts,
              tieBreakerHistory: history,
              tieBreakerManualAward: sData['tieBreakerManualAward'] == true,
              isEliminated: isElim,
            ),
          );
        }

        final canonicalResults = CanonicalRankingService.computeRankings(
          rankInputs,
          sharedTieBrackets: sharedBrackets,
        );

        final Map<String, int> overallScoresByUid = {};
        for (final r in canonicalResults) {
          ranksByUid[r.uid] = r.rank;
          scoresByUid[r.uid] = r.regularScore;
          tbScoresByUid[r.uid] = r.tieBreakerScore;
          overallScoresByUid[r.uid] = r.regularScore + r.tieBreakerScore;
          if (r.tieBreakerHistory.isNotEmpty) {
            tbHistoriesByUid[r.uid] = r.tieBreakerHistory;
          }
        }

        final batch = FirebaseFirestore.instance.batch();
        for (final req in requestsSnap.docs) {
          final rRank = ranksByUid[req.id];
          final rScore = scoresByUid[req.id];
          final rTb = tbScoresByUid[req.id];
          final rOverall = overallScoresByUid[req.id];
          if (rRank != null) {
            batch.set(req.reference, {
              'quizFinished': true,
              'quizEnded': true,
              'finalRank': rRank,
              'rank': rRank,
              'levelRank': rRank,
              'currentRank': rRank,
              'regularScore': ?rScore,
              'finalScore': ?rOverall,
              'score': ?rOverall,
              'totalScore': ?rOverall,
              'tieBreakerScore': ?rTb,
              'rankUpdatedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
          }
        }
        for (final doc in scoresSnap.docs) {
          final sRank = ranksByUid[doc.id];
          final sScore = scoresByUid[doc.id];
          final sTb = tbScoresByUid[doc.id];
          final sOverall = overallScoresByUid[doc.id];
          final sHist = tbHistoriesByUid[doc.id];
          if (sRank != null) {
            batch.set(doc.reference, {
              'finalRank': sRank,
              'rank': sRank,
              'levelRank': sRank,
              'currentRank': sRank,
              'regularScore': ?sScore,
              'finalScore': ?sOverall,
              'score': ?sOverall,
              'totalScore': ?sOverall,
              'tieBreakerScore': ?sTb,
              'tie_breaker_score': ?sTb,
              'tieBreakerHistory': ?sHist,
            }, SetOptions(merge: true));
          }
        }
        batch.set(
          _sessionRef,
          {
            'status': 'finished',
            'isFinished': true,
            'publishedWinners': true,
            'publishedWinnersAt': FieldValue.serverTimestamp(),
            'publishedWinnersToken': DateTime.now().millisecondsSinceEpoch,
            if (ranksByUid.isNotEmpty) 'officialFinalRanks': ranksByUid,
            if (ranksByUid.isNotEmpty) 'officialRanks': ranksByUid,
            if (overallScoresByUid.isNotEmpty)
              'officialFinalScores': overallScoresByUid,
            if (scoresByUid.isNotEmpty) 'officialRegularScores': scoresByUid,
            if (tbScoresByUid.isNotEmpty)
              'officialTieBreakerScores': tbScoresByUid,
            if (tbHistoriesByUid.isNotEmpty)
              'tieBreakerHistories': tbHistoriesByUid,
            'finishedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
        await batch.commit();
      } catch (e) {
        debugPrint('PUBLISH WINNERS RANK SYNC ERROR: $e');
        await _sessionRef.set(
          {
            'status': 'finished',
            'isFinished': true,
            'publishedWinners': true,
            'publishedWinnersAt': FieldValue.serverTimestamp(),
            'publishedWinnersToken': DateTime.now().millisecondsSinceEpoch,
            'finishedAt': FieldValue.serverTimestamp(),
            'updatedAt': FieldValue.serverTimestamp(),
          },
          SetOptions(merge: true),
        );
      }

      // Run the Quiz Control finish hook only AFTER the canonical official
      // ranks are committed, so it never recomputes stale/intermediate ranks.
      if (widget.onFinishQuiz != null) {
        try {
          await widget.onFinishQuiz!();
        } catch (e) {
          debugPrint('ON FINISH QUIZ HOOK ERROR: $e');
        }
      }

      await QuizMasterNavPersistence.savePage(
        'ranking',
        quizCode: widget.quizCode,
        rankingLevel: widget.level,
        rankingIsFinal: true,
      );

      if (!mounted) return;

      // Navigate to Winners Result (Final Winners page)
      Navigator.of(context).pushReplacement(
        PageRouteBuilder<void>(
          pageBuilder: (_, _, _) => FinalRankingScreen(
            quizCode: widget.quizCode,
            level: widget.level,
            isFinal: true,
          ),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        ),
      );
    } catch (e) {
      debugPrint('PUBLISH WINNERS ERROR: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to publish winners: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isFinishing = false);
      }
    }
  }

  // ============================================================
  // BUILD
  // ============================================================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: QuizMasterAppBar(
        title: 'Final Tally',
        subtitle: 'Code: $quizCode',
        badgeText: 'TECHNOWIZ • SCOREBOARD',
        badgeIcon: Icons.table_chart_rounded,
        showBackButton: false,
      ),
      body: QuizMasterCircuitBackground(
        child: SafeArea(
          child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: _sessionStream,
            builder: (context, sessionSnap) {
              final sessionData = sessionSnap.data?.data() ?? {};
              if (sessionData.isNotEmpty) _sessionData = sessionData;
              final totalQuizQuestions =
                  (sessionData['questions'] as List?)?.length ?? 0;

              return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: _requestsStream,
                builder: (context, requestsSnap) {
                  return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: _scoresStream,
                    builder: (context, scoresSnap) {
                      return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                        stream: _contestsStream,
                        builder: (context, contestsSnap) {
                          if ((requestsSnap.connectionState ==
                                      ConnectionState.waiting &&
                                  !requestsSnap.hasData) ||
                              (scoresSnap.connectionState ==
                                      ConnectionState.waiting &&
                                  !scoresSnap.hasData)) {
                            return const Center(
                              child: CircularProgressIndicator(
                                color: QuizMasterColors.primaryBlue,
                              ),
                            );
                          }

                          // 1. Map scores by uid
                          final scoreDocs = scoresSnap.data?.docs ?? [];
                          final Map<String, Map<String, dynamic>> scoreByUid = {};
                          for (final d in scoreDocs) {
                            scoreByUid[d.id] = d.data();
                          }

                          // 2. Map contests by uid
                          final contestDocs = contestsSnap.data?.docs ?? [];
                          final Map<String, int> contestCountByUid = {};
                          for (final d in contestDocs) {
                            final data = d.data();
                            final uid = (data['contestantUid'] ??
                                    d.id.split('_').first)
                                .toString()
                                .trim();
                            if (uid.isNotEmpty) {
                              contestCountByUid[uid] =
                                  (contestCountByUid[uid] ?? 0) + 1;
                            }
                          }

                          // 3. Process join_requests (all approved/joined contestants)
                          final requestDocs = requestsSnap.data?.docs ?? [];
                          final List<ContestantTally> tallyList = [];

                          for (final doc in requestDocs) {
                            final data = doc.data();
                            final status = (data['status'] ?? '')
                                .toString()
                                .trim()
                                .toLowerCase();

                            // Skip left, pending or rejected
                            if (status == 'left' ||
                                status == 'pending' ||
                                status == 'rejected' ||
                                status == 'denied' ||
                                status == 'declined' ||
                                data['leftQuiz'] == true) {
                              continue;
                            }

                            final uid =
                                (data['uid'] ?? doc.id).toString().trim();
                            if (uid.isEmpty) continue;

                            // Ensure responses are subscribed to
                            _ensureResponseSubscription(uid);

                            final sData = scoreByUid[uid] ?? {};
                            final Map<int, int> levelPoints = {};

                            // 1. Check scoredQuestions map first (strictly separating lvl_ from tb_)
                            final Map<int, int> scoredByLvl = {};
                            if (sData['scoredQuestions'] is Map) {
                              (sData['scoredQuestions'] as Map).forEach((k, v) {
                                final m = RegExp(r'^lvl_(\d+)_').firstMatch(k.toString());
                                if (m != null) {
                                  final lvl = int.tryParse(m.group(1)!);
                                  final val = int.tryParse(v.toString()) ?? 0;
                                  if (lvl != null && lvl > 0 && val > 0) {
                                    scoredByLvl[lvl] = (scoredByLvl[lvl] ?? 0) + val;
                                  }
                                }
                              });
                            }

                            // 2. Read level scores from authoritative score doc (scores/{uid})
                            for (int l = 1; l <= 20; l++) {
                              if (scoredByLvl.containsKey(l)) {
                                levelPoints[l] = scoredByLvl[l]!;
                                continue;
                              }
                              final v = sData['level${l}Score'] ??
                                  sData['level_$l'];
                              if (v is num && v > 0) {
                                levelPoints[l] = v.toInt();
                              } else if (v != null) {
                                final parsed = int.tryParse(v.toString());
                                if (parsed != null && parsed > 0) {
                                  levelPoints[l] = parsed;
                                }
                              }
                            }
                            if (scoredByLvl.isEmpty && sData['levelScores'] is Map) {
                              for (final entry in (sData['levelScores'] as Map).entries) {
                                final numStr = entry.key
                                    .toString()
                                    .replaceAll(RegExp(r'[^0-9]'), '');
                                final lvl = int.tryParse(numStr);
                                final val =
                                    int.tryParse(entry.value?.toString() ?? '') ??
                                        0;
                                if (lvl != null && val > 0) {
                                  if ((levelPoints[lvl] ?? 0) < val) {
                                    levelPoints[lvl] = val;
                                  }
                                }
                              }
                            }

                            // 3. Validate against cached responses from answers subcollection
                            final cachedResp = _contestantResponsesCache[uid];
                            if (cachedResp != null &&
                                cachedResp['levelPoints'] is Map) {
                              for (final entry
                                  in (cachedResp['levelPoints'] as Map).entries) {
                                final lvl = int.tryParse(entry.key.toString());
                                final val =
                                    int.tryParse(entry.value?.toString() ?? '') ??
                                        0;
                                if (lvl != null && val > 0) {
                                  levelPoints[lvl] = val;
                                }
                              }
                            }

                            for (final entry in scoredByLvl.entries) {
                              levelPoints[entry.key] = entry.value;
                            }

                            int lvlSum = 0;
                            for (final pts in levelPoints.values) {
                              lvlSum += pts;
                            }

                            final rawScore = sData['totalScore'] ?? sData['score'];
                            final stored = rawScore is num
                                ? rawScore.toInt()
                                : int.tryParse(rawScore?.toString() ?? '') ?? 0;

                            // Count distinct tie-breaker questions scored (strictly 1 pt each)
                            final Set<String> scoredTbKeys = {};
                            if (sData['scoredQuestions'] is Map) {
                              (sData['scoredQuestions'] as Map).forEach((k, v) {
                                final keyStr = k.toString();
                                if (keyStr.startsWith('tb_')) {
                                  final val = int.tryParse(v.toString()) ?? 0;
                                  if (val > 0) {
                                    final m = RegExp(r'q(\d+)$').firstMatch(keyStr);
                                    scoredTbKeys.add(
                                      m != null ? 'tb_q${m.group(1)}' : keyStr,
                                    );
                                  }
                                }
                              });
                            }

                            final int dbTiePts = int.tryParse(
                              (sData['tieBreakerScore'] ??
                               sData['tie_breaker_score'] ??
                               sData['tbScore'] ??
                               sData['tieScore'] ??
                               data['tieBreakerScore'] ??
                               data['tie_breaker_score'])?.toString() ?? '',
                            ) ?? 0;
                            final bool isManualTbAward =
                                sData['tieBreakerManualAward'] == true;
                            final int cachedTb = cachedResp != null
                                ? (cachedResp['tbPoints'] as int? ?? 0)
                                : 0;

                            int tiePts;
                            if (isManualTbAward) {
                              tiePts = dbTiePts > cachedTb
                                  ? dbTiePts
                                  : (cachedTb > 0 ? cachedTb : 1);
                            } else if (dbTiePts > cachedTb) {
                              tiePts = dbTiePts;
                            } else if (cachedResp != null) {
                              tiePts = cachedTb;
                            } else if (scoredTbKeys.isNotEmpty) {
                              tiePts = scoredTbKeys.length;
                            } else {
                              tiePts = dbTiePts;
                            }

                            final Map<String, List<int>> sessionHistories =
                                CanonicalRankingService.parseSessionHistories(
                              sessionData['tieBreakerHistories'],
                            );
                            final List<int> tbHistory =
                                CanonicalRankingService.parseHistory(
                              sessionHistories[uid] ??
                                  sData['tieBreakerHistory'],
                              fallbackTieBreakerScore: tiePts,
                              fallbackWonTieBreaker:
                                  sData['tieBreakerWon'] == true,
                            );

                            // Keep regularScore pure for canonical ranking, and include
                            // tie-breaker points (1 pt each) in overall score.
                            final int explicitReg = int.tryParse(
                                  sData['regularScore']?.toString() ?? '',
                                ) ??
                                0;
                            final int regularScoreVal = lvlSum > 0
                                ? lvlSum
                                : (explicitReg > 0
                                    ? explicitReg
                                    : (stored - tiePts).clamp(0, stored));
                            final int score = regularScoreVal + tiePts;

                            final isElim = sData['eliminated'] == true ||
                                sData['isEliminated'] == true ||
                                sData['status']?.toString().toLowerCase() ==
                                    'eliminated';

                            final rawTeam =
                                (data['teamName'] ?? '').toString().trim();
                            final contestantType = (data['contestantType'] ?? '')
                                .toString()
                                .trim()
                                .toLowerCase();
                            final bool isTeam = data['isTeam'] == true ||
                                contestantType == 'team' ||
                                rawTeam.isNotEmpty;

                            final displayName = (data['displayName'] ??
                                    data['realName'] ??
                                    data['fullName'] ??
                                    data['name'] ??
                                    data['email'] ??
                                    uid)
                                .toString()
                                .trim();

                            final rawMembers =
                                data['teamMembers'] ?? data['members'];
                            final List<String> members = [];
                            if (rawMembers is List) {
                              for (final m in rawMembers) {
                                final s = m is Map
                                    ? (m['name'] ?? m['displayName'] ?? '')
                                        .toString()
                                        .trim()
                                    : m.toString().trim();
                                if (s.isNotEmpty && !members.contains(s)) {
                                  members.add(s);
                                }
                              }
                            }

                            // Response counts
                            final respData = _contestantResponsesCache[uid] ?? {};
                            final int correct =
                                (respData['correct'] as num?)?.toInt() ?? 0;
                            final int wrong =
                                (respData['wrong'] as num?)?.toInt() ?? 0;
                            int unanswered =
                                (respData['unanswered'] as num?)?.toInt() ?? 0;
                            final int respContested =
                                (respData['contested'] as num?)?.toInt() ?? 0;
                            final int directContested =
                                contestCountByUid[uid] ?? 0;
                            final int contested = directContested > respContested
                                ? directContested
                                : respContested;

                            final int answeredTotal = correct + wrong + unanswered;
                            if (totalQuizQuestions > answeredTotal) {
                              unanswered +=
                                  (totalQuizQuestions - answeredTotal);
                            }

                            final int respTimeMs =
                                (respData['latestTimeMs'] as num?)?.toInt() ?? 0;

                            int? elimLevel;
                            final rawElim = sData['eliminatedLevel'] ??
                                sData['eliminatedAtLevel'] ??
                                sData['decisionLevel'] ??
                                data['eliminatedLevel'] ??
                                data['eliminatedAtLevel'] ??
                                data['decisionLevel'];
                            if (rawElim is num) {
                              elimLevel = rawElim.toInt();
                            } else if (rawElim != null) {
                              elimLevel = int.tryParse(rawElim.toString());
                            }
                            if (isElim && elimLevel == null) {
                              if (levelPoints.isNotEmpty) {
                                elimLevel = levelPoints.keys
                                    .reduce((a, b) => a > b ? a : b);
                              } else {
                                elimLevel = widget.level > 1
                                    ? widget.level - 1
                                    : 1;
                              }
                            }

                            tallyList.add(
                              ContestantTally(
                                uid: uid,
                                displayName: displayName,
                                teamName: rawTeam,
                                isTeam: isTeam,
                                teamMembers: members,
                                score: score,
                                rank: 1, // Will be computed canonically
                                correctCount: correct,
                                wrongCount: wrong,
                                unansweredCount: unanswered,
                                contestedCount: contested,
                                submissionTimeMs: respTimeMs,
                                isEliminated: isElim,
                                isTied: false,
                                isManualTieBreak: isManualTbAward,
                                levelPoints: levelPoints,
                                eliminatedLevel: elimLevel,
                                tieBreakerScore: tiePts,
                                tieBreakerHistory: tbHistory,
                                bracketKey: CanonicalRankingService.bracketKeyFor(
                                  score,
                                  tbHistory,
                                ),
                              ),
                            );
                          }

                          // 4. Compute canonical rankings & full tie detection across ALL contestants
                          //    using (isEliminated ASC, regularScore DESC, tieBreakerHistory DESC).
                          final sharedBrackets =
                              CanonicalRankingService.parseSharedBrackets(
                            sessionData['sharedTieBrackets'],
                          );
                          final officialRanks =
                              sessionData['publishedWinners'] == true
                                  ? CanonicalRankingService.parseOfficialRanks(
                                      sessionData['officialFinalRanks'],
                                    )
                                  : null;

                          final canonicalResults =
                              CanonicalRankingService.computeRankings(
                            tallyList
                                .map(
                                  (c) => CanonicalRankInput(
                                    uid: c.uid,
                                    name: c.effectiveName,
                                    regularScore: c.regularScore,
                                    tieBreakerScore: c.tieBreakerScore,
                                    tieBreakerHistory: c.tieBreakerHistory,
                                    tieBreakerManualAward: c.isManualTieBreak,
                                    isEliminated: c.isEliminated,
                                    submissionTimeMs: c.submissionTimeMs,
                                  ),
                                )
                                .toList(),
                            officialFinalRanks: officialRanks,
                            sharedTieBrackets: sharedBrackets,
                          );

                          final Map<String, ContestantTally> tallyByUid = {
                            for (final c in tallyList) c.uid: c,
                          };
                          final List<ContestantTally> rankedList = [];
                          bool hasAnyTie = false;
                          bool hasUnresolvedTie = false;

                          for (final res in canonicalResults) {
                            final base = tallyByUid[res.uid];
                            if (base == null) continue;
                            if (res.isTied) {
                              hasAnyTie = true;
                              if (!res.isSharedBracket) {
                                hasUnresolvedTie = true;
                              }
                            }
                            rankedList.add(
                              base.copyWith(
                                rank: res.rank,
                                isTied: res.isTied,
                                isSharedBracket: res.isSharedBracket,
                                bracketKey: res.bracketKey,
                              ),
                            );
                          }

                          // Compute maxLevel across session configuration and contestant scores
                          int maxLevel = widget.level;
                          if (sessionData['levelSettings'] is Map) {
                            for (final k in (sessionData['levelSettings'] as Map).keys) {
                              final m = RegExp(r'(\d+)').firstMatch(k.toString());
                              if (m != null) {
                                final lvl = int.tryParse(m.group(1)!);
                                if (lvl != null && lvl > maxLevel) maxLevel = lvl;
                              }
                            }
                          }
                          if (sessionData['levels'] is List) {
                            for (final item in (sessionData['levels'] as List)) {
                              final m = RegExp(r'(\d+)').firstMatch(item.toString());
                              if (m != null) {
                                final lvl = int.tryParse(m.group(1)!);
                                if (lvl != null && lvl > maxLevel) maxLevel = lvl;
                              }
                            }
                          }
                          final rawTotalLevels = sessionData['totalLevels'] ??
                              sessionData['totalLevel'] ??
                              sessionData['currentLevel'];
                          if (rawTotalLevels is num && rawTotalLevels.toInt() > maxLevel) {
                            maxLevel = rawTotalLevels.toInt();
                          }
                          for (final c in rankedList) {
                            for (final lvl in c.levelPoints.keys) {
                              if (lvl > maxLevel) maxLevel = lvl;
                            }
                          }
                          if (maxLevel < 1) maxLevel = 1;

                          final bool hasAdminTieBreaker =
                              _hasConfiguredTieBreaker(sessionData);
                          // Keep PUBLISH WINNERS disabled until EVERY tie bracket is
                          // either resolved or explicitly marked KEEP SHARED.
                          final bool canPublish = !hasUnresolvedTie;

                          return Column(
                            children: [
                              // Top Summary Banner
                              _buildSummaryBanner(
                                totalContestants: rankedList.length,
                                totalQuestions: totalQuizQuestions,
                                hasAnyTie: hasAnyTie,
                                hasUnresolvedTie: hasUnresolvedTie,
                                hasAdminTieBreaker: hasAdminTieBreaker,
                              ),

                              // Table Area (Scrollable)
                              Expanded(
                                child: rankedList.isEmpty
                                    ? const Center(
                                        child: Text(
                                          'No contestants joined yet.',
                                          style: TextStyle(
                                            color: QuizMasterColors.textMuted,
                                            fontSize: 15,
                                          ),
                                        ),
                                      )
                                    : SingleChildScrollView(
                                        padding: const EdgeInsets.fromLTRB(
                                          14,
                                          4,
                                          14,
                                          20,
                                        ),
                                        child: _buildTableCard(
                                          rankedList,
                                          scoreByUid: scoreByUid,
                                          maxLevel: maxLevel,
                                        ),
                                      ),
                              ),

                              // Bottom Action Bar ("TIE BREAKER" & "FINISH QUIZ")
                              _buildBottomActionBar(
                                rankedList,
                                hasAnyTie: hasAnyTie,
                                canPublish: canPublish,
                              ),
                            ],
                          );
                        },
                      );
                    },
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  // ============================================================
  // SUMMARY BANNER
  // ============================================================

  Widget _buildSummaryBanner({
    required int totalContestants,
    required int totalQuestions,
    required bool hasAnyTie,
    required bool hasUnresolvedTie,
    required bool hasAdminTieBreaker,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: QuizMasterColors.cardBorder),
        boxShadow: [
          BoxShadow(
            color: QuizMasterColors.primaryBlue.withValues(alpha: 0.05),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: QuizMasterColors.primaryBlue.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.assessment_rounded,
                  color: QuizMasterColors.primaryBlue,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'CONTESTANT FINAL TALLY',
                      style: TextStyle(
                        color: QuizMasterColors.darkBlue,
                        fontWeight: FontWeight.w900,
                        fontSize: 14,
                        letterSpacing: 0.5,
                      ),
                    ),
                    Text(
                      '$totalContestants Contestant(s) • ${totalQuestions > 0 ? '$totalQuestions Questions' : 'All Levels'}',
                      style: const TextStyle(
                        color: QuizMasterColors.textMuted,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFFBFDBFE)),
                ),
                child: Text(
                  widget.isFinal ? 'FINAL ROUND' : 'LEVEL ${widget.level}',
                  style: const TextStyle(
                    color: QuizMasterColors.primaryBlue,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          if (hasAnyTie) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFFFFBEB),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.amber.shade300),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.balance_rounded,
                    color: Colors.amber.shade900,
                    size: 17,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      !hasUnresolvedTie
                          ? 'Shared tie bracket(s) approved. You can now tap "${widget.isFinal ? 'PUBLISH WINNERS' : 'LEVEL RESULTS'}" or reopen "TIE BREAKER".'
                          : ((_tieBreakerCheckLoaded && !hasAdminTieBreaker)
                                ? 'Tie detected (no Admin Tie Breaker questions configured). Tap "TIE BREAKER" to resolve manually or mark "KEEP SHARED" before publishing.'
                                : 'Tie detected! Tap "TIE BREAKER" below to resolve each tied bracket or mark "KEEP SHARED" before publishing.'),
                      style: TextStyle(
                        color: Colors.amber.shade900,
                        fontWeight: FontWeight.w700,
                        fontSize: 11.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ============================================================
  // TABLE FORM CARD
  // ============================================================

  int _getContestantLevelScore(
    ContestantTally c,
    int lvl,
    Map<String, dynamic>? sData,
    int maxLevel,
  ) {
    int maxVal = 0;
    if (c.levelPoints.containsKey(lvl)) {
      final p = c.levelPoints[lvl] ?? 0;
      if (p > maxVal) maxVal = p;
    }
    if (sData != null) {
      final levelKey = 'level${lvl}Score';
      final altKey = 'level_$lvl';
      for (final key in [levelKey, altKey]) {
        if (sData.containsKey(key)) {
          final val = sData[key];
          final parsed =
              val is num ? val.toInt() : int.tryParse(val?.toString() ?? '');
          if (parsed != null && parsed > maxVal) maxVal = parsed;
        }
      }
      if (sData['levelScores'] is Map) {
        final map = sData['levelScores'] as Map;
        for (final entry in map.entries) {
          final numStr =
              entry.key.toString().replaceAll(RegExp(r'[^0-9]'), '');
          if (int.tryParse(numStr) == lvl) {
            final val = entry.value;
            final parsed = val is num
                ? val.toInt()
                : int.tryParse(val?.toString() ?? '');
            if (parsed != null && parsed > maxVal) maxVal = parsed;
          }
        }
      }
    }
    return maxVal;
  }

  Widget _buildLevelScoreCell(
    ContestantTally c,
    int lvl,
    Map<String, dynamic>? sData,
    int maxLevel,
  ) {
    // Check if contestant was eliminated in an earlier level
    final bool isEliminatedBeforeThisLevel =
        c.isEliminated && c.eliminatedLevel != null && lvl > c.eliminatedLevel!;

    if (isEliminatedBeforeThisLevel) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        alignment: Alignment.center,
        child: const Text(
          '—',
          style: TextStyle(
            color: QuizMasterColors.textMuted,
            fontWeight: FontWeight.w900,
            fontSize: 16,
          ),
        ),
      );
    }

    final int pts = _getContestantLevelScore(c, lvl, sData, maxLevel);

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 10,
        vertical: 5,
      ),
      decoration: BoxDecoration(
        color: pts > 0 ? const Color(0xFFDCFCE7) : const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: pts > 0 ? const Color(0xFFBBF7D0) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Text(
        pts == 0 ? '0' : '$pts ${pts == 1 ? 'pt' : 'pts'}',
        style: TextStyle(
          color: pts > 0 ? const Color(0xFF15803D) : QuizMasterColors.textMuted,
          fontWeight: FontWeight.w800,
          fontSize: 12.5,
        ),
      ),
    );
  }

  int _getContestantTieBreakerScore(
    ContestantTally c,
    Map<String, dynamic>? sData,
    int maxLevel,
  ) {
    // Authoritatively computed in build() (strictly 1 pt per correct tie-breaker answer)
    return c.tieBreakerScore;
  }

  Widget _buildTieBreakerScoreCell(
    ContestantTally c,
    Map<String, dynamic>? sData,
    int maxLevel,
  ) {
    final int tiePts = _getContestantTieBreakerScore(c, sData, maxLevel);

    if (tiePts <= 0) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        alignment: Alignment.center,
        child: const Text(
          '—',
          style: TextStyle(
            color: QuizMasterColors.textMuted,
            fontWeight: FontWeight.w900,
            fontSize: 16,
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 10,
        vertical: 5,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF3C7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: const Color(0xFFFDE68A),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.bolt_rounded,
            size: 14,
            color: Color(0xFFD97706),
          ),
          const SizedBox(width: 3),
          Text(
            '+$tiePts ${tiePts == 1 ? 'pt' : 'pts'}',
            style: const TextStyle(
              color: Color(0xFFB45309),
              fontWeight: FontWeight.w900,
              fontSize: 12.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTableCard(
    List<ContestantTally> contestants, {
    required Map<String, Map<String, dynamic>> scoreByUid,
    required int maxLevel,
  }) {
    final bool hasAnyTieBreakerScore = contestants.any((c) {
      final sData = scoreByUid[c.uid];
      return _getContestantTieBreakerScore(c, sData, maxLevel) > 0;
    });

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: QuizMasterColors.cardBorder, width: 1.2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: DataTable(
            horizontalMargin: 16,
            columnSpacing: 20,
            headingRowHeight: 46,
            dataRowMinHeight: 56,
            dataRowMaxHeight: 64,
            headingRowColor: WidgetStateProperty.all(const Color(0xFFF1F5F9)),
            border: const TableBorder(
              horizontalInside: BorderSide(
                color: Color(0xFFE2E8F0),
                width: 1,
              ),
            ),
            columns: [
              const DataColumn(
                label: Text(
                  'RANK',
                  style: TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.w800,
                    fontSize: 11.5,
                  ),
                ),
              ),
              const DataColumn(
                label: Text(
                  'CONTESTANT',
                  style: TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.w800,
                    fontSize: 11.5,
                  ),
                ),
              ),
              for (int lvl = 1; lvl <= maxLevel; lvl++)
                DataColumn(
                  label: Text(
                    'LEVEL $lvl',
                    style: const TextStyle(
                      color: QuizMasterColors.darkBlue,
                      fontWeight: FontWeight.w800,
                      fontSize: 11.5,
                    ),
                  ),
                ),
              if (hasAnyTieBreakerScore)
                const DataColumn(
                  label: Text(
                    'TIE BREAKER',
                    style: TextStyle(
                      color: Color(0xFFB45309),
                      fontWeight: FontWeight.w800,
                      fontSize: 11.5,
                    ),
                  ),
                ),
              const DataColumn(
                label: Text(
                  'TOTAL SCORE',
                  style: TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.w800,
                    fontSize: 11.5,
                  ),
                ),
              ),
            ],
            rows: contestants.map((c) {
              final sData = scoreByUid[c.uid];
              return DataRow(
                color: WidgetStateProperty.resolveWith<Color?>((states) {
                  if (c.rank % 2 == 0) {
                    return const Color(0xFFF8FAFC);
                  }
                  return Colors.white;
                }),
                cells: [
                  // Rank Cell
                  DataCell(_buildRankBadge(c.rank, c.isTied)),

                  // Contestant Cell
                  DataCell(_buildContestantCell(c)),

                  // Level Score Cells
                  for (int lvl = 1; lvl <= maxLevel; lvl++)
                    DataCell(_buildLevelScoreCell(c, lvl, sData, maxLevel)),

                  // Tie Breaker Score Cell
                  if (hasAnyTieBreakerScore)
                    DataCell(_buildTieBreakerScoreCell(c, sData, maxLevel)),

                  // Total Score Cell (regular level points + tie-breaker points,
                  // matching Winners Result & Leaderboard; ranking is still
                  // decided by regularScore first, then tie-breaker history)
                  DataCell(
                    Builder(
                      builder: (context) {
                        int rowSum = 0;
                        for (int lvl = 1; lvl <= maxLevel; lvl++) {
                          rowSum +=
                              _getContestantLevelScore(c, lvl, sData, maxLevel);
                        }
                        final int displayTotal =
                            (rowSum > 0 ? rowSum : c.regularScore) +
                            c.tieBreakerScore;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: QuizMasterColors.primaryBlue
                                .withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: QuizMasterColors.primaryBlue
                                  .withValues(alpha: 0.25),
                            ),
                          ),
                          child: Text(
                            '$displayTotal ${displayTotal == 1 ? 'pt' : 'pts'}',
                            style: const TextStyle(
                              color: QuizMasterColors.darkBlue,
                              fontWeight: FontWeight.w900,
                              fontSize: 13,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              );
            }).toList(),
          ),
        ),
      ),
    );
  }

  Widget _buildRankBadge(int rank, bool isTied) {
    Color rankBadgeColor;
    Color rankTextColor;
    Color rankBorderColor;

    if (rank == 1) {
      rankBadgeColor = const Color(0xFFFEF3C7);
      rankTextColor = const Color(0xFFB45309);
      rankBorderColor = const Color(0xFFF59E0B);
    } else if (rank == 2) {
      rankBadgeColor = const Color(0xFFF1F5F9);
      rankTextColor = const Color(0xFF475569);
      rankBorderColor = const Color(0xFF94A3B8);
    } else if (rank == 3) {
      rankBadgeColor = const Color(0xFFFFEDD5);
      rankTextColor = const Color(0xFFC2410C);
      rankBorderColor = const Color(0xFFF97316);
    } else {
      rankBadgeColor = const Color(0xFFF8FAFC);
      rankTextColor = QuizMasterColors.darkBlue;
      rankBorderColor = const Color(0xFFCBD5E1);
    }

    final Widget badgeWidget = Container(
      width: 32,
      height: 32,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: rankBadgeColor,
        shape: BoxShape.circle,
        border: Border.all(color: rankBorderColor, width: 1.5),
      ),
      child: Text(
        '$rank',
        style: TextStyle(
          color: rankTextColor,
          fontSize: 13,
          fontWeight: FontWeight.w900,
          height: 1,
        ),
      ),
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        badgeWidget,
        if (isTied) ...[
          const SizedBox(width: 5),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: Colors.amber.shade100,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: Colors.amber.shade400, width: 0.8),
            ),
            child: Text(
              'TIE',
              style: TextStyle(
                color: Colors.amber.shade900,
                fontSize: 8.5,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildContestantCell(ContestantTally c) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 220),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  c.effectiveName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: QuizMasterColors.darkBlue,
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: c.isTeam
                      ? const Color(0xFFEFF6FF)
                      : const Color(0xFFF3E8FF),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: c.isTeam
                        ? const Color(0xFFBFDBFE)
                        : const Color(0xFFE9D5FF),
                    width: 0.8,
                  ),
                ),
                child: Text(
                  c.isTeam ? 'TEAM' : 'SOLO',
                  style: TextStyle(
                    color: c.isTeam
                        ? QuizMasterColors.primaryBlue
                        : const Color(0xFF7E22CE),
                    fontSize: 9,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              if (c.isEliminated) ...[
                const SizedBox(width: 4),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEE2E2),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: const Color(0xFFFECACA),
                      width: 0.8,
                    ),
                  ),
                  child: const Text(
                    'ELIMINATED',
                    style: TextStyle(
                      color: Color(0xFFDC2626),
                      fontSize: 8.5,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
              ],
              if (c.isTied) ...[
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(
                      color: const Color(0xFFF59E0B),
                      width: 0.8,
                    ),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.balance_rounded,
                        size: 10,
                        color: Color(0xFFB45309),
                      ),
                      SizedBox(width: 2.5),
                      Text(
                        'TIE',
                        style: TextStyle(
                          color: Color(0xFFB45309),
                          fontSize: 8.5,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (c.isTeam && c.teamMembers.isNotEmpty)
            Text(
              'Members: ${c.teamMembers.join(', ')}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: QuizMasterColors.textMuted,
                fontSize: 10.5,
              ),
            ),
        ],
      ),
    );
  }

  // ============================================================
  // BOTTOM ACTION BAR ("TIE BREAKER" & "FINISH QUIZ")
  // ============================================================

  Widget _buildBottomActionBar(
    List<ContestantTally> contestants, {
    required bool hasAnyTie,
    required bool canPublish,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        border: const Border(
          top: BorderSide(color: QuizMasterColors.cardBorder, width: 1.2),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 10,
            offset: const Offset(0, -3),
          ),
        ],
      ),
      child: Row(
        children: [
          // TIE BREAKER BUTTON: Clickable only when there is a tie
          Expanded(
            child: SizedBox(
              height: 48,
              child: OutlinedButton.icon(
                onPressed:
                    hasAnyTie ? () => _handleTieBreaker(contestants) : null,
                icon: Icon(
                  Icons.balance_rounded,
                  color: hasAnyTie
                      ? Colors.amber.shade900
                      : const Color(0xFF94A3B8),
                  size: 20,
                ),
                label: Text(
                  'TIE BREAKER',
                  style: TextStyle(
                    color: hasAnyTie
                        ? Colors.amber.shade900
                        : const Color(0xFF94A3B8),
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                  ),
                ),
                style: OutlinedButton.styleFrom(
                  backgroundColor: hasAnyTie
                      ? const Color(0xFFFFFBEB)
                      : const Color(0xFFF1F5F9),
                  side: BorderSide(
                    color: hasAnyTie
                        ? Colors.amber.shade400
                        : const Color(0xFFCBD5E1),
                    width: 1.5,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),

          // PUBLISH WINNERS BUTTON: Clickable when there is NO tie OR when Admin did not set Tie Breaker questions
          Expanded(
            child: SizedBox(
              height: 48,
              child: ElevatedButton.icon(
                onPressed: canPublish
                    ? (widget.isFinal
                        ? _confirmFinishQuiz
                        : () async {
                            if (widget.onProceedToNextLevel != null) {
                              await widget.onProceedToNextLevel!();
                            }
                            if (!mounted) return;
                            Navigator.of(context).pushReplacement(
                              PageRouteBuilder<void>(
                                pageBuilder: (_, _, _) => FinalRankingScreen(
                                  quizCode: widget.quizCode,
                                  level: widget.level,
                                  isFinal: false,
                                ),
                                transitionDuration: Duration.zero,
                                reverseTransitionDuration: Duration.zero,
                              ),
                            );
                          })
                    : null,
                icon: Icon(
                  widget.isFinal
                      ? Icons.emoji_events_rounded
                      : Icons.skip_next_rounded,
                  size: 20,
                  color: canPublish ? Colors.white : const Color(0xFF94A3B8),
                ),
                label: Text(
                  widget.isFinal ? 'PUBLISH WINNERS' : 'LEVEL RESULTS',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: canPublish ? Colors.white : const Color(0xFF94A3B8),
                  ),
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: canPublish
                      ? QuizMasterColors.primaryBlue
                      : const Color(0xFFE2E8F0),
                  foregroundColor:
                      canPublish ? Colors.white : const Color(0xFF94A3B8),
                  disabledBackgroundColor: const Color(0xFFE2E8F0),
                  disabledForegroundColor: const Color(0xFF94A3B8),
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
