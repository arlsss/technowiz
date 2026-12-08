import 'dart:async';

import 'package:flutter/material.dart';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

// NOTE: i-adjust ang path kung lahi ang folder sa final_ranking_screen.dart
// pananglitan: '../quizmaster/final_ranking_screen.dart'
import 'final_ranking_screen.dart';
import 'final_tally_screen.dart';
import 'contestant_readiness_page.dart';
import 'quizmaster_dashboard.dart';
import 'quizmaster_theme.dart';
import '../../services/canonical_ranking_service.dart';
import '../../services/network_connection_service.dart';
import '../../services/server_clock_service.dart';
import '../../services/tie_breaker_engine.dart';
import '../../utils/refresh_blocker.dart';
import '../../navigation_persistence.dart';

class QuizControlScreen extends StatefulWidget {
  final String quizCode;
  final bool startImmediately;
  final bool isTieBreaker;

  const QuizControlScreen({
    super.key,
    required this.quizCode,
    this.startImmediately = false,
    this.isTieBreaker = false,
  });

  @override
  State<QuizControlScreen> createState() => _QuizControlScreenState();
}

class _QuizControlScreenState extends State<QuizControlScreen> {
  static const Color primaryBlue = Color(0xFF1565D8);
  static const Color darkBlue = Color(0xFF0B2E6B);
  static const Color background = Color(0xFFF7F9FC);

  Timer? _timer;
  Timer? _readyCheckTimer;
  static const int _readyCheckDurationSeconds = 10;
  int _readyCheckSecondsLeft = 0;

  int _secondsLeft = 0;
  // Per-question timer duration configured by Admin for the current level.
  int _configuredTimerSeconds = 30;
  int _currentQuestion = 0;
  int _totalQuestions = 0;
  int _currentLevel = 1;

  bool _isRunning = false;
  bool _isFinished = false;
  bool _isManuallyPaused = false;
  bool _readyCheckActive = false;
  // True after Level 2+ readiness is confirmed and the contestant preparation
  // screen is shown. The Quiz Master must press START in Quiz Control to begin.
  bool _levelPreparedForStart = false;

  int _countdown = 0;

  // Question waiting to be started after all contestants are ready.
  int? _pendingQuestionIndex;
  int? _pendingLevel;

  bool _contestReviewActive = false;
  final Set<String> _busyContestRequestIds = {};
  bool get _contestReviewBusy => _busyContestRequestIds.isNotEmpty;
  int? _contestReviewQuestionIndex;

  String _status = 'waiting';

  // Prevent repeated taps from opening the ranking screen multiple times.
  bool _finalRankingOpening = false;
  // When START NEXT LEVEL is clicked on Final Ranking, replace that route
  // with Contestant Readiness so Quiz Control does not flash in between.
  bool _replaceFinalRankingWithReadiness = false;

  // Prevent overlapping async question transitions and duplicate finish writes.
  bool _isAdvancingQuestion = false;
  bool _isFinishingQuiz = false;

  bool get _isTieBreakerActive =>
      widget.isTieBreaker || _quizData?['tieBreakerActive'] == true;

  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _scoresSubscription;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _joinRequestsSubscription;
  final Map<String, Map<String, dynamic>> _joinRequestsCache = {};
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _latestScoreDocs = const [];
  bool _tieBreakerBroken = false;
  bool _tieBreakerAllResolved = false;
  Map<String, int> _tieBreakerLiveResolvedRanks = {};
  Map<String, bool> _tieBreakerLiveResolvedWinners = {};
  List<String> _tieBreakerLiveActiveUids = [];
  int _tieBreakerLiveTargetRank = 1;
  String? _tieBreakerLeadingName;
  String _lastSyncedLiveStateSignature = '';
  int? _questionEndsAtMs;
  int? _countdownAnchorStartMs;
  int _activeQuestionDurationSeconds = 30;
  int? _pausedRemainingMs;

  final Map<String, Map<int, int>> _levelScoresCache = {};
  final Map<String, int> _tieBreakerScoresCache = {};
  final Map<String, int> _tieBreakerRoundScoresCache = {};
  final Map<String, Map<int, bool>> _tbQuestionCorrectByUid = {};
  final Map<String, Set<int>> _tbQuestionAnsweredByUid = {};
  final ValueNotifier<int> _levelScoresVersion = ValueNotifier<int>(0);
  final Map<String, StreamSubscription> _responseSubs = {};
  String? _lastSyncedQuizCode;

  String get _activeTieBreakerRoundId =>
      (_quizData?['tieBreakerRoundId'] ?? _quizData?['tieBreakerSessionId'] ?? '')
          .toString()
          .trim();

  Set<String> get _usedTieBreakerQuestionIds {
    final raw = _quizData?['usedTieBreakerQuestionIds'];
    if (raw is List) {
      return raw
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toSet();
    }
    return <String>{};
  }

  int _findNextUnusedTieBreakerQuestionIndex({int? startAfter}) {
    if (_questions.isEmpty) return -1;
    final used = _usedTieBreakerQuestionIds;
    final int begin = startAfter != null ? startAfter + 1 : 0;
    for (int i = begin; i < _questions.length; i++) {
      if (!used.contains(_questions[i].id)) return i;
    }
    if (begin > 0) {
      for (int i = 0; i < begin && i < _questions.length; i++) {
        if (!used.contains(_questions[i].id)) return i;
      }
    }
    return -1;
  }

  int _getTieBreakerRoundScoreForUid(
    String uid,
    Map<String, dynamic> scoreData,
  ) {
    final roundId = _activeTieBreakerRoundId;
    int fromScoreDoc = 0;
    if (roundId.isNotEmpty && scoreData['tieBreakerRoundScores'] is Map) {
      final map = scoreData['tieBreakerRoundScores'] as Map;
      fromScoreDoc = _asInt(map[roundId]) ?? 0;
    } else if (roundId.isEmpty) {
      fromScoreDoc = _asInt(scoreData['tieBreakerScore']) ??
          _asInt(scoreData['tie_breaker_score']) ??
          0;
    }
    if (roundId.isNotEmpty && scoreData['scoredQuestions'] is Map) {
      int counted = 0;
      final prefix = 'tb_${roundId}_';
      (scoreData['scoredQuestions'] as Map).forEach((k, v) {
        if (k.toString().startsWith(prefix) && (_asInt(v) ?? 0) > 0) {
          counted++;
        }
      });
      if (counted > fromScoreDoc) fromScoreDoc = counted;
    }
    final int fromResponses = roundId.isNotEmpty
        ? (_tieBreakerRoundScoresCache[uid] ?? 0)
        : (_tieBreakerScoresCache[uid] ?? 0);
    return fromResponses > fromScoreDoc ? fromResponses : fromScoreDoc;
  }

  Map<String, dynamic>? _quizData;

  List<QueryDocumentSnapshot> _questions = [];

  // Once a quiz has started, prevent Android/system back from leaving Quiz
  // Control. The saved startedAt marker also protects this after a refresh.
  bool get _hasQuizStarted {
    if (_quizData?['startedAt'] != null) return true;
    if (_currentQuestion > 0) return true;
    final s = _status
        .toLowerCase()
        .trim()
        .replaceAll('-', '_')
        .replaceAll(' ', '_');
    if (s.isEmpty) return false;
    return s != 'waiting';
  }

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
      _sessionDeletionSubscription;
  bool _isExitingDueToDeletion = false;

  DateTime? _lastBlockedNavNoticeAt;

  void _onBlockedQuizNavigation(String reason) {
    if (!mounted) return;
    final now = DateTime.now();
    if (_lastBlockedNavNoticeAt != null &&
        now.difference(_lastBlockedNavNoticeAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastBlockedNavNoticeAt = now;
    _showMessage(
      reason == 'refresh'
          ? 'Page refresh is blocked while the quiz is ongoing.'
          : 'Back navigation is blocked while the quiz is ongoing.',
    );
  }

  @override
  void initState() {
    super.initState();
    RefreshBlocker.block(onBlockedAttempt: _onBlockedQuizNavigation);
    ServerClockService.instance.sync();
    NetworkConnectionService.instance.addReconnectListener(
      _handleNetworkReconnected,
    );
    _rememberQuizControlPage();
    _listenForSessionDeletion();
    _listenForScores();
    _loadQuiz();
  }

  Future<void> _handleNetworkReconnected() async {
    if (!mounted || _isExitingDueToDeletion) return;
    try {
      await ServerClockService.instance.sync(force: true);
      if (!mounted || _isExitingDueToDeletion) return;

      final snap = await FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .get(const GetOptions(source: Source.server));
      if (!mounted || _isExitingDueToDeletion) return;

      final snapData = snap.data();
      final isDeleted = !snap.exists ||
          snapData?['deleted'] == true ||
          snapData?['isDeleted'] == true ||
          snapData?['status'] == 'deleted';
      if (isDeleted) {
        await _handleQuizDeletedByAdmin();
        return;
      }
      if (snapData == null) return;

      final String rawStatus =
          (snapData['status'] ?? 'waiting').toString().trim().toLowerCase();
      final bool isPaused =
          rawStatus == 'paused' || snapData['manuallyPaused'] == true;
      final int serverQuestion =
          _asInt(snapData['currentQuestion']) ?? _currentQuestion;
      final int serverLevel =
          _asInt(snapData['currentLevel']) ?? _currentLevel;
      final int? authEndsAt =
          ServerClockService.resolveAuthoritativeEndsAtMs(snapData);
      final int? serverDuration = _asInt(snapData['questionDurationSeconds']);
      final int activeDur = (serverDuration != null && serverDuration > 0)
          ? serverDuration
          : (_activeQuestionDurationSeconds > 0
              ? _activeQuestionDurationSeconds
              : _configuredTimerSeconds);

      int syncedSeconds = _secondsLeft;
      if (isPaused) {
        final int pausedRem =
            _asInt(snapData['pausedRemainingSeconds']) ??
            _asInt(snapData['timer']) ??
            _secondsLeft;
        syncedSeconds = pausedRem > 0 ? pausedRem : 0;
      } else if (rawStatus == 'active' && authEndsAt != null && authEndsAt > 0) {
        syncedSeconds = ServerClockService.instance.computeRemainingSeconds(
          endsAtServerMs: authEndsAt,
          maxSeconds: activeDur > 0 ? activeDur : null,
        );
      } else if (rawStatus == 'finished' ||
          rawStatus == 'waiting' ||
          rawStatus == 'level_pause') {
        syncedSeconds = 0;
      }

      setState(() {
        _quizData = snapData;
        _status = isPaused ? 'paused' : rawStatus;
        _isManuallyPaused = isPaused;
        _currentQuestion = serverQuestion;
        _currentLevel = serverLevel;
        _activeQuestionDurationSeconds = activeDur;
        _questionEndsAtMs = (!isPaused && rawStatus == 'active') ? authEndsAt : null;
        _secondsLeft = syncedSeconds;
        _isFinished = rawStatus == 'finished';
        _isRunning = !isPaused && rawStatus == 'active' && syncedSeconds > 0;
      });

      if (_isRunning && !_isFinished) {
        _startTimer();
      } else {
        _timer?.cancel();
        if (!isPaused &&
            !_isFinished &&
            rawStatus == 'active' &&
            authEndsAt != null &&
            syncedSeconds <= 0) {
          _updateSession({
            'timer': 0,
            'timerAnchorAt': FieldValue.delete(),
            'timerAnchorDurationMs': FieldValue.delete(),
            'questionEndsAtServerMs': FieldValue.delete(),
            'questionEndsAtMs': FieldValue.delete(),
            'pausedRemainingSeconds': FieldValue.delete(),
            'pausedRemainingMs': FieldValue.delete(),
            'manuallyPaused': false,
          }).catchError((Object e) {
            debugPrint('RECONNECT TIMER EXPIRY SYNC ERROR: $e');
          });
        }
      }
    } catch (e) {
      debugPrint('QUIZ CONTROL RECONNECT SYNC ERROR: $e');
    }
  }

  void _listenForScores() {
    _joinRequestsSubscription = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('join_requests')
        .snapshots()
        .listen((snap) {
          if (!mounted) return;
          _joinRequestsCache
            ..clear()
            ..addEntries(snap.docs.map((d) => MapEntry(d.id, d.data())));
          if (_latestScoreDocs.isNotEmpty) {
            _updateTieBreakerScoreState(_latestScoreDocs);
          }
        });

    _scoresSubscription = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('scores')
        .snapshots()
        .listen((snap) {
          if (!mounted) return;
          _latestScoreDocs = snap.docs;
          _syncOrFetchLevelScores(
            widget.quizCode,
            snap.docs,
            quizData: _quizData,
          );
          _updateTieBreakerScoreState(snap.docs);
        });
  }

  Map<String, int> get _committedTieBreakerResolvedRanks =>
      TieBreakerEngine.parseResolvedRanks(
        _quizData?['tieBreakerResolvedRanks'],
      );

  Map<String, bool> get _committedTieBreakerResolvedWinners =>
      TieBreakerEngine.parseResolvedWinners(
        _quizData?['tieBreakerResolvedWinners'],
      );

  List<String> get _committedTieBreakerActiveUids {
    final resolved = _committedTieBreakerResolvedRanks;
    final explicit = TieBreakerEngine.parseUidList(
      _quizData?['tieBreakerActiveUids'],
    );
    if (explicit.isNotEmpty) {
      return explicit.where((u) => !resolved.containsKey(u)).toList();
    }
    if (_quizData?['tieBreakerAllResolved'] == true) {
      return const <String>[];
    }
    return TieBreakerEngine.parseUidList(
      _quizData?['tieBreakerContestantUids'],
    ).where((u) => !resolved.containsKey(u)).toList();
  }

  int get _committedTieBreakerTargetRank =>
      _asInt(_quizData?['tieBreakerCurrentTargetRank']) ??
      _asInt(_quizData?['tieBreakerRank']) ??
      1;

  TieBreakerStepOutcome _computeCurrentQuestionTieBreakerOutcome({
    bool forceEvaluate = false,
  }) {
    final committedResolved = _committedTieBreakerResolvedRanks;
    final committedWinners = _committedTieBreakerResolvedWinners;
    final committedActive = _committedTieBreakerActiveUids;
    final committedTarget = _committedTieBreakerTargetRank;

    if (_quizData?['tieBreakerAllResolved'] == true ||
        committedActive.length <= 1) {
      return TieBreakerEngine.evaluateQuestionStep(
        activeUids: committedActive,
        targetRank: committedTarget,
        existingResolvedRanks: committedResolved,
        existingResolvedAsWinner: committedWinners,
        correctByUid: const <String, bool>{},
      );
    }

    final int lastCommittedQ =
        _asInt(_quizData?['tieBreakerLastCommittedQuestion']) ?? -1;
    final bool alreadyCommitted = lastCommittedQ == _currentQuestion;
    final bool questionInPlay =
        _status == 'active' ||
        _status == 'paused' ||
        _status == 'tie_breaker_active';
    final bool timerExpired =
        questionInPlay && !_isRunning && _secondsLeft <= 0;

    // Wait strictly until the synchronized question timer finishes before
    // resolving or splitting ranks so every contestant answers under the
    // exact same flow as the regular quiz (no early lockouts or jumps).
    if (alreadyCommitted || (!forceEvaluate && !timerExpired)) {
      return TieBreakerStepOutcome(
        newlyResolvedRanks: const <String, int>{},
        allResolvedRanks: committedResolved,
        allResolvedAsWinner: committedWinners,
        remainingActiveUids: committedActive,
        nextTargetRank: committedTarget,
        allResolved: false,
        didSplit: false,
        stepVector: const <String, int>{},
      );
    }

    final Map<String, bool> correctByUid = {
      for (final uid in committedActive)
        uid: _tbQuestionCorrectByUid[uid]?[_currentQuestion] == true,
    };

    return TieBreakerEngine.evaluateQuestionStep(
      activeUids: committedActive,
      targetRank: committedTarget,
      existingResolvedRanks: committedResolved,
      existingResolvedAsWinner: committedWinners,
      correctByUid: correctByUid,
    );
  }

  void _updateTieBreakerScoreState(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> scoreDocs,
  ) {
    if (!_isTieBreakerActive) return;
    final tiedUids = TieBreakerEngine.parseUidList(
      _quizData?['tieBreakerContestantUids'],
    );
    if (tiedUids.length < 2) return;

    final rawListedNames = _quizData?['tieBreakerContestantNames'];
    final listedNames = rawListedNames is List
        ? rawListedNames.map((e) => e.toString().trim()).toList()
        : <String>[];
    final scoreById = <String, Map<String, dynamic>>{
      for (final d in scoreDocs) d.id: d.data(),
    };

    final scoresMap = <String, int>{};
    final namesMap = <String, String>{};

    for (int i = 0; i < tiedUids.length; i++) {
      final uid = tiedUids[i];
      final data = scoreById[uid] ?? const <String, dynamic>{};
      final joinData = _joinRequestsCache[uid];
      final listedName = i < listedNames.length ? listedNames[i] : null;
      scoresMap[uid] = _getTieBreakerRoundScoreForUid(uid, data);
      namesMap[uid] = CanonicalRankingService.resolveDisplayName(
        uid: uid,
        scoreData: data,
        joinData: joinData,
        sessionListedName: listedName,
      );
    }

    final outcome = _computeCurrentQuestionTieBreakerOutcome();
    String? topWinnerUid;
    int bestRank = 999999;
    outcome.allResolvedRanks.forEach((uid, rank) {
      if (outcome.allResolvedAsWinner[uid] == true && rank < bestRank) {
        bestRank = rank;
        topWinnerUid = uid;
      }
    });
    final String? topWinnerName =
        topWinnerUid != null ? namesMap[topWinnerUid] : null;

    if (mounted) {
      setState(() {
        _tieBreakerLiveResolvedRanks = outcome.allResolvedRanks;
        _tieBreakerLiveResolvedWinners = outcome.allResolvedAsWinner;
        _tieBreakerLiveActiveUids = outcome.remainingActiveUids;
        _tieBreakerLiveTargetRank = outcome.nextTargetRank;
        _tieBreakerAllResolved = outcome.allResolved;
        _tieBreakerBroken = outcome.allResolved;
        _tieBreakerLeadingName = topWinnerName;
      });
    }

    final sortedResolved = outcome.allResolvedRanks.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final String sig =
        '${sortedResolved.map((e) => '${e.key}:${e.value}:${outcome.allResolvedAsWinner[e.key] == true ? 1 : 0}').join(',')}'
        '|${outcome.remainingActiveUids.join(',')}'
        '|${outcome.nextTargetRank}|${outcome.allResolved}|$topWinnerUid';

    if (sig != _lastSyncedLiveStateSignature) {
      _lastSyncedLiveStateSignature = sig;
      _updateSession({
        'tieBreakerLiveResolvedRanks': outcome.allResolvedRanks,
        'tieBreakerLiveResolvedWinners': outcome.allResolvedAsWinner,
        'tieBreakerLiveActiveUids': outcome.remainingActiveUids,
        'tieBreakerLiveTargetRank': outcome.nextTargetRank,
        'tieBreakerLiveAllResolved': outcome.allResolved,
        'tieBreakerLiveRoundScores': scoresMap,
        if (topWinnerUid != null && topWinnerName != null) ...{
          'tieBreakerLiveWinnerUid': topWinnerUid,
          'tieBreakerLiveWinnerName': topWinnerName,
        } else ...{
          'tieBreakerLiveWinnerUid': FieldValue.delete(),
          'tieBreakerLiveWinnerName': FieldValue.delete(),
        },
      });
    }
  }

  Future<void> _confirmEndTieBreaker({bool isLastQuestionOrLevelDone = false}) async {
    final bool isTimerActive = _isRunning ||
        _status == 'countdown' ||
        (_secondsLeft > 0 &&
            (_status == 'active' ||
                _status == 'paused' ||
                _status == 'tie_breaker_active'));
    if (isTimerActive) {
      _showMessage(
        'Cannot end tie breaker while the question timer is running.',
        isError: true,
      );
      return;
    }

    final hasPendingContest = await _hasPendingContestRequests(_currentQuestion);
    if (hasPendingContest) {
      _showMessage(
        'Please review pending contest requests before ending the tie breaker.',
        isError: true,
      );
      return;
    }

    final bool isFinishedTieBreaker =
        _tieBreakerBroken || isLastQuestionOrLevelDone;

    // Kung nahuman na jud ang tie breaker (naay winner o nahuman ang mga pangutana):
    // Diretso na motapos sa Final Tally nga walay dialog nga mogawas.
    if (isFinishedTieBreaker) {
      _endTieBreakerAndOpenFinalTally();
      return;
    }

    if (!mounted) return;

    // Samtang ongoing pa ang tie breaker ug wala pay winner:
    // Magpakita og confirmation dialog aron malikayan ang aksidente nga pag-undang.
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          title: Row(
            children: const [
              Icon(
                Icons.warning_amber_rounded,
                color: Colors.orange,
                size: 26,
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'End Tie Breaker Early?',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: darkBlue,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            'The tie breaker is still ongoing and no winner has been decided yet.\n\n'
            'Are you sure you want to end the tie breaker now and proceed to Final Tally?',
            style: TextStyle(
              fontSize: 14,
              color: Colors.black87,
              height: 1.4,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('CANCEL'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(dialogContext);
                _endTieBreakerAndOpenFinalTally();
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              child: const Text('END TIE BREAKER'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _endTieBreakerAndOpenFinalTally() async {
    final bool isTimerActive = _isRunning ||
        _status == 'countdown' ||
        (_secondsLeft > 0 &&
            (_status == 'active' ||
                _status == 'paused' ||
                _status == 'tie_breaker_active'));
    if (isTimerActive) {
      _showMessage(
        'Cannot end tie breaker while the question timer is running.',
        isError: true,
      );
      return;
    }

    final hasPendingContest = await _hasPendingContestRequests(_currentQuestion);
    if (hasPendingContest) {
      _showMessage(
        'Please review pending contest requests before ending the tie breaker.',
        isError: true,
      );
      return;
    }

    if (_isFinishingQuiz) return;
    _isFinishingQuiz = true;

    try {
      final quizDoc = await _getQuizSession();
      if (quizDoc != null) {
        final freshQuizData = quizDoc.data() ?? _quizData ?? const <String, dynamic>{};
        final scoresSnap = await quizDoc.reference.collection('scores').get();
        final joinSnap =
            await quizDoc.reference.collection('join_requests').get();
        final Map<String, Map<String, dynamic>> scoreById = {
          for (final d in scoresSnap.docs) d.id: d.data(),
        };
        final Map<String, Map<String, dynamic>> joinById = {
          for (final d in joinSnap.docs) d.id: d.data(),
        };
        final tiedUids = List<String>.from(
          freshQuizData['tieBreakerContestantUids'] ?? [],
        ).map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList();
        final rawListedNames = freshQuizData['tieBreakerContestantNames'];
        final listedNames = rawListedNames is List
            ? rawListedNames.map((e) => e.toString().trim()).toList()
            : <String>[];
        final String roundId =
            (freshQuizData['tieBreakerRoundId'] ??
                    freshQuizData['tieBreakerSessionId'] ??
                    '')
                .toString()
                .trim();
        final String bracketKey =
            (freshQuizData['tieBreakerBracketKey'] ?? '').toString().trim();

        // Compute strictly per-round tie-breaker scores for the active round.
        final Map<String, int> roundScores = {};
        for (final uid in tiedUids) {
          int roundScore = _getTieBreakerRoundScoreForUid(
            uid,
            scoreById[uid] ?? const <String, dynamic>{},
          );
          if (roundId.isNotEmpty) {
            try {
              final respSnap = await quizDoc.reference
                  .collection('answers')
                  .doc(uid)
                  .collection('responses')
                  .get();
              int verifiedCorrect = 0;
              final Set<String> seenQ = {};
              for (final r in respSnap.docs) {
                final rd = r.data();
                final rRound = (rd['tieBreakerRoundId'] ??
                        rd['tieBreakerSessionId'] ??
                        '')
                    .toString()
                    .trim();
                final bool matchesRound = rRound == roundId ||
                    r.id.startsWith('tb_${roundId}_');
                if (!matchesRound) continue;
                final isCorrect = rd['isCorrect'] == true ||
                    (rd['answerStatus'] ?? '').toString().toLowerCase() ==
                        'correct' ||
                    (rd['contestStatus'] ?? '').toString().toLowerCase() ==
                        'approved';
                if (!isCorrect) continue;
                final qKey = (rd['questionId'] ??
                        rd['questionNumber'] ??
                        rd['questionIndex'] ??
                        r.id)
                    .toString();
                if (seenQ.add(qKey)) verifiedCorrect++;
              }
              if (verifiedCorrect > roundScore) {
                roundScore = verifiedCorrect;
              }
            } catch (_) {}
          }
          roundScores[uid] = roundScore;
        }

        final values = roundScores.values.toList();
        final int maxRound = values.isNotEmpty
            ? values.reduce((a, b) => a > b ? a : b)
            : 0;
        final int minRound = values.isNotEmpty
            ? values.reduce((a, b) => a < b ? a : b)
            : 0;
        final bool scoresDiverged = values.length >= 2 && maxRound > minRound;
        final topUids = roundScores.entries
            .where((e) => e.value == maxRound)
            .map((e) => e.key)
            .toList();
        final bool hasUniqueWinner = scoresDiverged && topUids.length == 1;
        final String? winnerUid = hasUniqueWinner ? topUids.first : null;
        String? winnerName;
        if (winnerUid != null) {
          final idx = tiedUids.indexOf(winnerUid);
          winnerName = CanonicalRankingService.resolveDisplayName(
            uid: winnerUid,
            scoreData: scoreById[winnerUid],
            joinData: joinById[winnerUid],
            sessionListedName: (idx >= 0 && idx < listedNames.length)
                ? listedNames[idx]
                : null,
          );
        }

        final Map<String, List<int>> existingSessionHistories =
            CanonicalRankingService.parseSessionHistories(
              freshQuizData['tieBreakerHistories'],
            );
        final Map<String, List<int>> updatedHistories = {
          for (final e in existingSessionHistories.entries)
            e.key: List<int>.from(e.value),
        };

        // Include committed per-question step vectors + evaluate the final
        // question if it hasn't been committed yet.
        final Map<String, List<int>> roundStepHistories =
            CanonicalRankingService.parseSessionHistories(
              freshQuizData['tieBreakerRoundStepHistories'],
            );
        final int lastCommittedQ =
            _asInt(freshQuizData['tieBreakerLastCommittedQuestion']) ?? -1;
        TieBreakerStepOutcome finalOutcome =
            _computeCurrentQuestionTieBreakerOutcome(
              forceEvaluate: lastCommittedQ != _currentQuestion,
            );
        if (lastCommittedQ != _currentQuestion &&
            finalOutcome.didSplit &&
            finalOutcome.stepVector.isNotEmpty) {
          finalOutcome.stepVector.forEach((uid, bit) {
            final prev = roundStepHistories[uid] ?? <int>[];
            roundStepHistories[uid] = [...prev, bit];
          });
        }

        final bool hasStepSplits = roundStepHistories.values.any(
          (h) => h.isNotEmpty,
        );
        final bool anyResolvedDivergence =
            hasStepSplits ||
            scoresDiverged ||
            finalOutcome.allResolvedRanks.isNotEmpty;

        // Determine final winner (lowest rank won via correct answer, or highest round score)
        String? resolvedTopUid = winnerUid;
        String? resolvedTopName = winnerName;
        if (finalOutcome.allResolvedRanks.isNotEmpty) {
          int bestRank = 999999;
          finalOutcome.allResolvedRanks.forEach((uid, rank) {
            if (finalOutcome.allResolvedAsWinner[uid] == true &&
                rank < bestRank) {
              bestRank = rank;
              resolvedTopUid = uid;
            }
          });
          if (resolvedTopUid != null) {
            final idx = tiedUids.indexOf(resolvedTopUid!);
            resolvedTopName = CanonicalRankingService.resolveDisplayName(
              uid: resolvedTopUid!,
              scoreData: scoreById[resolvedTopUid!],
              joinData: joinById[resolvedTopUid!],
              sessionListedName: (idx >= 0 && idx < listedNames.length)
                  ? listedNames[idx]
                  : null,
            );
          }
        }
        final bool effectiveResolved =
            finalOutcome.allResolved ||
            hasUniqueWinner ||
            finalOutcome.allResolvedRanks.isNotEmpty;

        if (hasStepSplits) {
          // Commit the final question's step vector into updatedHistories if
          // it wasn't already appended during _nextQuestion().
          if (lastCommittedQ != _currentQuestion &&
              finalOutcome.didSplit &&
              finalOutcome.stepVector.isNotEmpty) {
            finalOutcome.stepVector.forEach((uid, bit) {
              final sData = scoreById[uid] ?? const <String, dynamic>{};
              final currentHistory = updatedHistories[uid] ??
                  CanonicalRankingService.parseHistory(
                    sData['tieBreakerHistory'],
                    fallbackTieBreakerScore: 0,
                    fallbackWonTieBreaker: false,
                  );
              updatedHistories[uid] = [...currentHistory, bit];
            });
          }
        } else if (scoresDiverged) {
          for (final uid in tiedUids) {
            final sData = scoreById[uid] ?? const <String, dynamic>{};
            final currentHistory = updatedHistories[uid] ??
                CanonicalRankingService.parseHistory(
                  sData['tieBreakerHistory'],
                  fallbackTieBreakerScore: 0,
                  fallbackWonTieBreaker: false,
                );
            updatedHistories[uid] = [...currentHistory, roundScores[uid] ?? 0];
          }
        }

        final batch = FirebaseFirestore.instance.batch();
        final sessionUpdate = <String, dynamic>{
          'tieBreakerActive': false,
          'tieBreakerResolved': effectiveResolved,
          'tieBreakerAllResolved': finalOutcome.allResolved,
          'tieBreakerLiveAllResolved': finalOutcome.allResolved,
          'tieBreakerResolvedRanks': finalOutcome.allResolvedRanks,
          'tieBreakerLiveResolvedRanks': finalOutcome.allResolvedRanks,
          'tieBreakerResolvedWinners': finalOutcome.allResolvedAsWinner,
          'tieBreakerLiveResolvedWinners': finalOutcome.allResolvedAsWinner,
          'tieBreakerActiveUids': finalOutcome.remainingActiveUids,
          'tieBreakerLiveActiveUids': finalOutcome.remainingActiveUids,
          'tieBreakerCurrentTargetRank': finalOutcome.nextTargetRank,
          'tieBreakerLiveTargetRank': finalOutcome.nextTargetRank,
          'tieBreakerLastCommittedQuestion': _currentQuestion,
          'tieBreakerRoundStepHistories': roundStepHistories,
          'tieBreakerEnded': true,
          'showTieBreakerResult': true,
          'status': 'tie_breaker_ended',
          'eventStatus': 'tie_breaker_ended',
          'isFinished': false,
          'finished': false,
          'timer': 0,
          'questionEndsAtMs': FieldValue.delete(),
          'countdownActive': false,
          'readyCheckActive': false,
          'tieBreakerLiveWinnerUid': FieldValue.delete(),
          'tieBreakerLiveWinnerName': FieldValue.delete(),
          'tieBreakerLastRoundScores': roundScores,
          if (anyResolvedDivergence) 'tieBreakerHistories': updatedHistories,
          if (anyResolvedDivergence && bracketKey.isNotEmpty)
            'sharedTieBrackets': FieldValue.arrayRemove([bracketKey]),
          'updatedAt': FieldValue.serverTimestamp(),
        };
        if (resolvedTopUid != null && effectiveResolved) {
          sessionUpdate['tieBreakerWinnerUid'] = resolvedTopUid;
          if (resolvedTopName != null && resolvedTopName.isNotEmpty) {
            sessionUpdate['tieBreakerWinnerName'] = resolvedTopName;
          }
        } else {
          sessionUpdate['tieBreakerWinnerUid'] = FieldValue.delete();
          sessionUpdate['tieBreakerWinnerName'] = FieldValue.delete();
        }
        batch.update(quizDoc.reference, sessionUpdate);

        if (anyResolvedDivergence) {
          for (final uid in tiedUids) {
            final scoreRef = quizDoc.reference.collection('scores').doc(uid);
            final sData = scoreById[uid] ?? const <String, dynamic>{};
            final int regScore =
                _getContestantScoreBreakdown(sData, uid: uid).regularScore;
            final newHistory = updatedHistories[uid] ?? const <int>[];
            final int cachedTotalTb = _tieBreakerScoresCache[uid] ?? 0;
            final int historySum = newHistory.fold<int>(0, (a, b) => a + b);
            final int roundVerified = roundScores[uid] ?? 0;
            final int totalTbWins = [
              cachedTotalTb,
              historySum,
              roundVerified,
            ].reduce((a, b) => a > b ? a : b);
            final int overallScore = regScore + totalTbWins;
            final int? wonRank = finalOutcome.allResolvedRanks[uid];
            batch.set(scoreRef, {
              'regularScore': regScore,
              'score': overallScore,
              'totalScore': overallScore,
              'tieBreakerHistory': newHistory,
              'tieBreakerScore': totalTbWins,
              'tie_breaker_score': totalTbWins,
              'tieBreakerWonRank': ?wonRank,
              if (effectiveResolved && resolvedTopUid != null)
                'tieBreakerWon': uid == resolvedTopUid,
              'tieBreakerResolved': effectiveResolved,
              'updatedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
          }
        }

        await batch.commit();
      }

      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => FinalTallyScreen(
            quizCode: widget.quizCode,
            level: _currentLevel,
            isFinal: true,
            onFinishQuiz: () async {
              await _finishQuiz();
            },
          ),
        ),
      );
    } catch (e) {
      debugPrint('Error ending tie breaker: $e');
      if (mounted) {
        _showMessage('Error ending tie breaker: $e');
      }
    } finally {
      _isFinishingQuiz = false;
    }
  }

  void _listenForSessionDeletion() {
    _sessionDeletionSubscription = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .snapshots()
        .listen((snapshot) {
          final snapData = snapshot.data();
          final isDeleted = !snapshot.exists ||
              snapData?['deleted'] == true ||
              snapData?['isDeleted'] == true ||
              snapData?['status'] == 'deleted';
          if (isDeleted && mounted && !_isExitingDueToDeletion) {
            _handleQuizDeletedByAdmin();
            return;
          }
          if (mounted && snapData != null) {
            _quizData = snapData;
            final qData = (_currentQuestion >= 0 &&
                    _currentQuestion < _questions.length)
                ? (_questions[_currentQuestion].data() as Map<String, dynamic>?)
                : null;
            final freshConfigured =
                ServerClockService.resolveConfiguredTimerSeconds(
              quizData: snapData,
              level: _currentLevel,
              questionData: qData,
              isTieBreaker: _isTieBreakerActive,
            );

            // Snap Quiz Master's running deadline to the exact same Firestore
            // server-stamped `timerAnchorAt + timerAnchorDurationMs` that
            // Contestants use, so Quiz Master and Contestant timers stay locked
            // to the exact same second throughout the quiz and after resume.
            final snapStatus =
                (snapData['status'] ?? '').toString().toLowerCase();
            final bool snapPaused =
                snapStatus == 'paused' || snapData['manuallyPaused'] == true;
            if (snapStatus == 'countdown' &&
                snapData['countdownAnchorAt'] is Timestamp) {
              final int? authCountdownStart =
                  ServerClockService.resolveAuthoritativeCountdownStartMs(
                snapData,
              );
              if (authCountdownStart != null && authCountdownStart > 0) {
                _countdownAnchorStartMs = authCountdownStart;
              }
            }
            if (_isRunning &&
                !_isFinished &&
                !snapPaused &&
                snapStatus == 'active' &&
                snapData['timerAnchorAt'] is Timestamp) {
              final int? authEndsAt =
                  ServerClockService.resolveAuthoritativeEndsAtMs(snapData);
              if (authEndsAt != null &&
                  authEndsAt > 0 &&
                  authEndsAt != _questionEndsAtMs) {
                _questionEndsAtMs = authEndsAt;
                final int syncedSecs = ServerClockService.instance
                    .computeRemainingSeconds(
                  endsAtServerMs: authEndsAt,
                  maxSeconds: _activeQuestionDurationSeconds > 0
                      ? _activeQuestionDurationSeconds
                      : null,
                );
                if (syncedSecs != _secondsLeft) {
                  setState(() {
                    _secondsLeft = syncedSecs;
                  });
                }
              }
            }

            if (freshConfigured != _configuredTimerSeconds) {
              setState(() {
                _configuredTimerSeconds = freshConfigured;
              });
            }
          }
        });
  }

  Future<void> _handleQuizDeletedByAdmin() async {
    if (_isExitingDueToDeletion) return;
    _isExitingDueToDeletion = true;
    _timer?.cancel();
    _readyCheckTimer?.cancel();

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

  Future<void> _rememberQuizControlPage() async {
    try {
      await QuizMasterNavPersistence.savePage(
        'quiz_control',
        quizCode: widget.quizCode,
        controlIsTieBreaker: _isTieBreakerActive,
      );
    } catch (e) {
      debugPrint('Quiz Master control page save error: $e');
    }
  }

  @override
  void dispose() {
    NetworkConnectionService.instance.removeReconnectListener(
      _handleNetworkReconnected,
    );
    RefreshBlocker.unblock();
    _sessionDeletionSubscription?.cancel();
    _scoresSubscription?.cancel();
    _joinRequestsSubscription?.cancel();
    for (final sub in _responseSubs.values) {
      sub.cancel();
    }
    _responseSubs.clear();
    _levelScoresVersion.dispose();
    _timer?.cancel();
    _readyCheckTimer?.cancel();
    super.dispose();
  }

  // ============================================================
  // GET LEVEL FROM SELECTED QUESTION
  //
  // ADMIN'S SELECTED QUESTIONS USE:
  // sessionLevel: "Level 1" / "Level 2" / "Level 3"
  // ============================================================

  int _getQuestionLevel(QueryDocumentSnapshot question) {
    final data = question.data() as Map<String, dynamic>;

    // 1. Check if the question is assigned to a specific level in levelQuestions mapping
    final qId = question.id;
    final rawLevelQuestions = _quizData?['levelQuestions'];
    if (rawLevelQuestions is Map) {
      for (final entry in rawLevelQuestions.entries) {
        if (entry.value is List && (entry.value as List).contains(qId)) {
          final m = RegExp(r'(\d+)').firstMatch(entry.key.toString());
          if (m != null) {
            final parsed = int.tryParse(m.group(1)!);
            if (parsed != null && parsed > 0) return parsed;
          }
        }
      }
    }

    // 2. Check sessionLevel explicitly
    final rawSessionLevel = data['sessionLevel'];
    if (rawSessionLevel is num && rawSessionLevel.toInt() > 0) {
      return rawSessionLevel.toInt();
    }
    if (rawSessionLevel != null) {
      final text = rawSessionLevel.toString().trim();
      final m = RegExp(r'(\d+)').firstMatch(text);
      if (m != null) {
        final parsed = int.tryParse(m.group(1)!);
        if (parsed != null && parsed > 0) return parsed;
      }
    }

    // 3. Fallback to question's level
    final value = data['level'] ?? _currentLevel;
    if (value is num) {
      final numericLevel = value.toInt();
      return numericLevel > 0 ? numericLevel : 1;
    }

    final text = value.toString().trim();
    final match = RegExp(r'(\d+)').firstMatch(text);
    final parsedLevel = match == null ? null : int.tryParse(match.group(1)!);
    return (parsedLevel != null && parsedLevel > 0) ? parsedLevel : 1;
  }

  // ============================================================
  // GET LEVEL FROM QUESTION INDEX
  // ============================================================

  int _getLevel(int questionIndex) {
    if (_questions.isEmpty ||
        questionIndex < 0 ||
        questionIndex >= _questions.length) {
      return _currentLevel;
    }

    return _getQuestionLevel(_questions[questionIndex]);
  }

  // ============================================================
  // DISPLAY QUESTION NUMBER WITHIN ITS LEVEL
  // ============================================================

  int _getQuestionNumberWithinLevel(int questionIndex) {
    if (_questions.isEmpty ||
        questionIndex < 0 ||
        questionIndex >= _questions.length) {
      return 0;
    }

    final level = _getLevel(questionIndex);
    var number = 0;

    for (int i = 0; i <= questionIndex; i++) {
      if (_getQuestionLevel(_questions[i]) == level) {
        number++;
      }
    }

    return number;
  }

  // ============================================================
  // GET FIRST QUESTION INDEX OF LEVEL
  // ============================================================

  int? _getFirstQuestionIndexForLevel(int level) {
    for (int i = 0; i < _questions.length; i++) {
      if (_getQuestionLevel(_questions[i]) == level) {
        return i;
      }
    }

    return null;
  }

  // ============================================================
  // GET LAST QUESTION INDEX OF LEVEL
  // ============================================================

  int? _getLastQuestionIndexForLevel(int level) {
    int? lastIndex;

    for (int i = 0; i < _questions.length; i++) {
      if (_getQuestionLevel(_questions[i]) == level) {
        lastIndex = i;
      }
    }

    return lastIndex;
  }

  // ============================================================
  // CHECK IF LEVEL EXISTS
  // ============================================================

  bool _hasLevel(int level) {
    if (_getFirstQuestionIndexForLevel(level) != null) return true;
    for (int i = 0; i < _questions.length; i++) {
      if (_getQuestionLevel(_questions[i]) >= level) return true;
    }
    return false;
  }

  // ============================================================
  // SORT SELECTED QUESTIONS
  //
  // Already selected by Admin and copied into:
  // quiz_sessions/{quizCode}/questions
  // We only sort them by Admin's "order" field.
  // ============================================================

  List<QueryDocumentSnapshot> _sortSelectedQuestions(
    List<QueryDocumentSnapshot> docs,
  ) {
    final isTieBreakerActive = _isTieBreakerActive;
    final filtered = docs.where((doc) {
      final data = doc.data() as Map<String, dynamic>;
      final isTB = data['isTieBreaker'] == true;
      final sessionLevel =
          (data['sessionLevel'] ?? '').toString().trim().toLowerCase();
      final isTieLevel = sessionLevel == 'tie breaker';
      if (isTieBreakerActive) {
        return isTB || isTieLevel;
      }
      if (isTB || isTieLevel) return false;
      return true;
    }).toList();

    final result = (isTieBreakerActive && filtered.isEmpty) ? docs : filtered;

    if (isTieBreakerActive) {
      final rawTbIds = _quizData?['tieBreakerQuestionIds'] ??
          _quizData?['levelQuestions']?['Tie Breaker'] ??
          _quizData?['levelQuestions']?['tie breaker'];
      final List<String> tbIdOrder = [];
      if (rawTbIds is List) {
        for (final item in rawTbIds) {
          final s = item.toString().trim();
          if (s.isNotEmpty && !tbIdOrder.contains(s)) {
            tbIdOrder.add(s);
          }
        }
      }

      int? getOrder(QueryDocumentSnapshot doc) {
        final raw = (doc.data() as Map<String, dynamic>)['order'];
        if (raw is num) return raw.toInt();
        return int.tryParse(raw?.toString() ?? '');
      }

      DateTime? getCreatedAt(QueryDocumentSnapshot doc) {
        final raw = (doc.data() as Map<String, dynamic>)['createdAt'];
        if (raw is Timestamp) return raw.toDate();
        return null;
      }

      result.sort((a, b) {
        if (tbIdOrder.isNotEmpty) {
          final aIdx = tbIdOrder.indexOf(a.id);
          final bIdx = tbIdOrder.indexOf(b.id);
          if (aIdx != -1 && bIdx != -1) return aIdx.compareTo(bIdx);
          if (aIdx != -1) return -1;
          if (bIdx != -1) return 1;
        }

        final aOrder = getOrder(a);
        final bOrder = getOrder(b);
        if (aOrder != null && bOrder != null && aOrder != bOrder) {
          return aOrder.compareTo(bOrder);
        }
        if (aOrder != null && bOrder == null) return -1;
        if (aOrder == null && bOrder != null) return 1;

        final aCreated = getCreatedAt(a);
        final bCreated = getCreatedAt(b);
        if (aCreated != null && bCreated != null) {
          final dateCompare = aCreated.compareTo(bCreated);
          if (dateCompare != 0) return dateCompare;
        } else if (aCreated != null) {
          return -1;
        } else if (bCreated != null) {
          return 1;
        }

        return a.id.compareTo(b.id);
      });

      return result;
    }

    int getLevel(QueryDocumentSnapshot doc) {
      // Use the same level parser used by the question screen and level flow,
      // so missing/alternate level values cannot sort differently from display.
      return _getQuestionLevel(doc);
    }

    int? getOrder(QueryDocumentSnapshot doc) {
      final raw = (doc.data() as Map<String, dynamic>)['order'];
      if (raw is num) return raw.toInt();
      return int.tryParse(raw?.toString() ?? '');
    }

    DateTime? getCreatedAt(QueryDocumentSnapshot doc) {
      final raw = (doc.data() as Map<String, dynamic>)['createdAt'];
      if (raw is Timestamp) return raw.toDate();
      return null;
    }

    result.sort((a, b) {
      final levelCompare = getLevel(a).compareTo(getLevel(b));
      if (levelCompare != 0) return levelCompare;

      final aOrder = getOrder(a);
      final bOrder = getOrder(b);
      if (aOrder != null && bOrder != null && aOrder != bOrder) {
        return aOrder.compareTo(bOrder);
      }
      if (aOrder != null && bOrder == null) return -1;
      if (aOrder == null && bOrder != null) return 1;

      final aCreated = getCreatedAt(a);
      final bCreated = getCreatedAt(b);
      if (aCreated != null && bCreated != null) {
        final dateCompare = aCreated.compareTo(bCreated);
        if (dateCompare != 0) return dateCompare;
      } else if (aCreated != null) {
        return -1;
      } else if (bCreated != null) {
        return 1;
      }

      return a.id.compareTo(b.id);
    });

    return result;
  }

  // ============================================================
  // FIND QUIZ SESSION
  // ============================================================

  Future<DocumentSnapshot<Map<String, dynamic>>?> _getQuizSession() async {
    // Prefer the quizCode document ID because the Quiz Master readiness
    // StreamBuilders listen to quiz_sessions/{quizCode}/join_requests.
    final directDoc = await FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .get();

    if (directDoc.exists) {
      return directDoc;
    }

    // Backward-compatible fallback for sessions whose document ID differs
    // from quizCode but whose quizCode field matches.
    final query = await FirebaseFirestore.instance
        .collection('quiz_sessions')
        .where('quizCode', isEqualTo: widget.quizCode)
        .limit(1)
        .get();

    if (query.docs.isNotEmpty) {
      return query.docs.first;
    }

    return null;
  }

  // ============================================================
  // LOAD QUIZ
  // ============================================================

  Future<void> _loadQuiz() async {
    try {
      final quizDoc = await _getQuizSession();

      if (quizDoc == null || !quizDoc.exists) {
        if (!mounted) return;

        setState(() {
          _quizData = {'title': 'Quiz', 'status': 'waiting'};
          _status = 'waiting';
          _questions = [];
          _totalQuestions = 0;
        });

        return;
      }

      // LOAD ONLY ADMIN-SELECTED QUESTIONS
      final questionsSnapshot = await quizDoc.reference
          .collection('questions')
          .get();

      final quizData = quizDoc.data() ?? {};
      _quizData = quizData;

      final sortedQuestions = _sortSelectedQuestions(questionsSnapshot.docs);

      final status = quizData['status']?.toString().toLowerCase() ?? 'waiting';

      final savedQuestion = quizData['currentQuestion'];
      final savedLevel = quizData['currentLevel'];
      final savedTimer = quizData['timer'];

      // A quiz with status 'paused' is always a manual pause.
      final savedManualPause =
          quizData['manuallyPaused'] == true || status == 'paused';
      // Normalize a persisted manual pause even if status was left as
      // 'active' by an earlier version. This keeps RESUME available after refresh.
      final restoredStatus = savedManualPause ? 'paused' : status;

      final savedReadyCheck = quizData['readyCheckActive'] == true;
      final savedCountdown = quizData['countdown'];
      final savedCountdownActive = quizData['countdownActive'] == true;

      // Restore the explicit START LEVEL button after the readiness page
      // prepares a new level. This marker is persisted in Firestore so the
      // button does not become disabled if Quiz Control rebuilds or reopens.
      final savedLevelPreparedForStart =
          status == 'waiting' &&
          quizData['readyCheckType']?.toString() == 'level' &&
          (quizData['eventStatus']?.toString() == 'preparing_to_begin' ||
              quizData['levelStartedAt'] != null);

      int restoredQuestion = 0;

      if (savedQuestion is num) {
        final savedIndex = savedQuestion.toInt();

        if (savedIndex >= 0 && savedIndex < sortedQuestions.length) {
          restoredQuestion = savedIndex;
        }
      }

      // The selected question's level is the source of truth.
      // A stale/mismatched Firestore currentLevel must not override the
      // level assigned to the actual question at currentQuestion.
      int restoredLevel = 1;

      if (sortedQuestions.isNotEmpty) {
        restoredLevel = _getQuestionLevel(sortedQuestions[restoredQuestion]);
      } else if (savedLevel is num) {
        final savedLevelNumber = savedLevel.toInt();
        if (savedLevelNumber >= 1) {
          restoredLevel = savedLevelNumber;
        }
      }

      int restoredTimer = 0;
      int restoredCountdown = 0;

      if (savedCountdown is num) {
        restoredCountdown = savedCountdown.toInt().clamp(0, 3).toInt();
      }

      final savedPausedRem = quizData['pausedRemainingSeconds'];
      if (restoredStatus == 'paused' &&
          savedPausedRem is num &&
          savedPausedRem.toInt() > 0) {
        restoredTimer = savedPausedRem.toInt();
      } else if (savedTimer is num) {
        final timerValue = savedTimer.toInt();
        if (timerValue >= 0) {
          restoredTimer = timerValue;
        }
      }

      // Never show a running timer before the Quiz Master starts the question.
      if (restoredStatus == 'waiting' ||
          restoredStatus == 'countdown' ||
          (restoredStatus == 'level_pause' && !savedManualPause) ||
          restoredStatus == 'contest_review' ||
          restoredStatus == 'finished') {
        restoredTimer = 0;
      } else if ((restoredStatus == 'active' || restoredStatus == 'paused') &&
          restoredTimer <= 0) {
        restoredTimer = await _getLevelTimerSeconds(
          restoredLevel,
          questionData: sortedQuestions.length > restoredQuestion
              ? (sortedQuestions[restoredQuestion].data()
                  as Map<String, dynamic>?)
              : null,
        );
      }

      final configuredTimerSeconds = await _getLevelTimerSeconds(
        restoredLevel,
        questionData: sortedQuestions.length > restoredQuestion
            ? (sortedQuestions[restoredQuestion].data()
                as Map<String, dynamic>?)
            : null,
      );
      if (!mounted) return;

      await ServerClockService.instance.sync();
      if (!mounted) return;

      int? restoredEndsAtMs;
      int restoredActiveDuration = configuredTimerSeconds;
      final int? resolvedEndsAtMs =
          ServerClockService.resolveAuthoritativeEndsAtMs(quizData);
      final rawDur = _asInt(quizData['questionDurationSeconds']);
      if (rawDur != null && rawDur > 0) {
        restoredActiveDuration = rawDur;
      }
      if (restoredStatus == 'active' &&
          resolvedEndsAtMs != null &&
          resolvedEndsAtMs > 0) {
        restoredEndsAtMs = resolvedEndsAtMs;
        restoredTimer = ServerClockService.instance.computeRemainingSeconds(
          endsAtServerMs: restoredEndsAtMs,
          maxSeconds: restoredActiveDuration,
        );
      }

      setState(() {
        _quizData = quizData;
        _configuredTimerSeconds = configuredTimerSeconds;
        _activeQuestionDurationSeconds = restoredActiveDuration;
        _questions = sortedQuestions;
        _totalQuestions = sortedQuestions.length;
        _currentQuestion = restoredQuestion;
        _currentLevel = restoredLevel;
        _secondsLeft = restoredTimer;
        _questionEndsAtMs = restoredEndsAtMs;
        _isManuallyPaused =
            savedManualPause || (status == 'level_pause' && restoredTimer > 0);
        _readyCheckActive = savedReadyCheck;
        _countdown = restoredCountdown;

        if ((savedReadyCheck ||
                savedCountdownActive ||
                savedLevelPreparedForStart) &&
            sortedQuestions.isNotEmpty) {
          _pendingQuestionIndex = restoredQuestion;
          _pendingLevel = restoredLevel;
        } else {
          _pendingQuestionIndex = null;
          _pendingLevel = null;
        }

        _levelPreparedForStart = savedLevelPreparedForStart;

        // Old manual pauses were saved as 'level_pause' + manuallyPaused.
        // Treat them as 'paused' so the Resume button shows up.
        _status =
            (restoredStatus == 'level_pause' &&
                (savedManualPause || restoredTimer > 0))
            ? 'paused'
            : restoredStatus;
        _isRunning = restoredStatus == 'active' && restoredTimer > 0;
        _isFinished = restoredStatus == 'finished';
      });

      // RESUME TIMER ONLY IF ACTIVE
      if (_isRunning && !_isFinished) {
        _startTimer();
      } else if (!_isFinished &&
          restoredStatus == 'active' &&
          restoredEndsAtMs != null &&
          restoredTimer <= 0) {
        // The question expired while this screen was reloading: sync the
        // expired state so contestants move on to the result screen.
        _updateSession({
          'timer': 0,
          'timerAnchorAt': FieldValue.delete(),
          'timerAnchorDurationMs': FieldValue.delete(),
          'questionEndsAtServerMs': FieldValue.delete(),
          'questionEndsAtMs': FieldValue.delete(),
          'pausedRemainingSeconds': FieldValue.delete(),
          'pausedRemainingMs': FieldValue.delete(),
          'manuallyPaused': false,
        }).catchError((Object e) {
          debugPrint('RESTORE EXPIRED TIMER SYNC ERROR: $e');
        });
        if (_isTieBreakerActive) {
          _updateTieBreakerScoreState(_latestScoreDocs);
        }
      } else if (!_isFinished &&
          restoredStatus == 'countdown' &&
          sortedQuestions.isNotEmpty &&
          restoredQuestion >= 0 &&
          restoredQuestion < sortedQuestions.length) {
        // Refreshed in the middle of the synchronized countdown: restart the
        // countdown so the question is always activated for everyone.
        await _startQuestionCountdown(
          questionIndex: restoredQuestion,
          level: restoredLevel,
        );
      } else if (widget.startImmediately &&
          status == 'waiting' &&
          sortedQuestions.isNotEmpty) {
        // START NOW! has already checked that every approved contestant is
        // READY. Verify against Firestore again before starting Question 1.
        final everyoneReady = await _allApprovedContestantsReady();
        if (!mounted) return;

        if (!everyoneReady) {
          _showMessage(
            'Not all approved contestants are READY yet. Please run Ready Check again.',
          );
          return;
        }

        final firstQuestion = _getFirstQuestionIndexForLevel(1);
        if (firstQuestion == null) {
          _showMessage('No Level 1 questions were selected.');
          return;
        }

        await _startQuestionCountdown(
          questionIndex: firstQuestion,
          level: _getLevel(firstQuestion),
        );
      }
    } catch (e) {
      if (!mounted) return;

      showQuizMasterTopNotification(
        context,
        'Unable to load quiz: $e',
        isError: true,
      );
    }
  }

  // ============================================================
  // START BUTTON: BEGIN LEVEL 1 COUNTDOWN
  // ============================================================

  bool _startingFromMainButton = false;

  Future<void> _startInitialCountdownFromButton() async {
    if (_startingFromMainButton || _isFinished || _isRunning) return;

    _startingFromMainButton = true;
    try {
      if (_isTieBreakerActive) {
        if (_questions.isEmpty) {
          _showMessage('No tie breaker questions available.');
          return;
        }
        final used = _usedTieBreakerQuestionIds;
        int targetIndex = _currentQuestion;
        if (targetIndex < 0 ||
            targetIndex >= _questions.length ||
            used.contains(_questions[targetIndex].id)) {
          targetIndex = _findNextUnusedTieBreakerQuestionIndex();
        }
        if (targetIndex < 0) {
          _showMessage(
            'All prepared tie-breaker questions have already been used. Tap END TIE BREAKER to return to Final Tally and resolve remaining ties manually or keep shared.',
            isError: true,
          );
          return;
        }
        await _startQuestionCountdown(
          questionIndex: targetIndex,
          level: _getLevel(targetIndex),
        );
        return;
      }

      // If a readiness dialog was closed before starting, reuse the pending
      // question instead of accidentally returning to Question 1.
      final targetQuestion =
          _pendingQuestionIndex ?? _getFirstQuestionIndexForLevel(1);
      if (targetQuestion == null) {
        _showMessage('No questions are ready to start.');
        return;
      }
      final targetLevel = _pendingLevel ?? _getLevel(targetQuestion);

      // Initial Level 1 and a level already prepared through the
      // Contestant Readiness page must start directly after verifying READY.
      // Do not call _openReadyCheck here: _openReadyCheck resets every
      // approved contestant to ready=false, which would undo their Level 2+
      // confirmations and leave Quiz Control waiting again.
      final bool canStartPreparedLevel =
          _status == 'waiting' &&
          (targetLevel == 1 ||
              (_levelPreparedForStart && targetLevel == _currentLevel));

      if (canStartPreparedLevel) {
        final everyoneReady = await _allApprovedContestantsReady();
        if (!mounted) return;

        if (!everyoneReady) {
          _showMessage(
            'Not all approved contestants are READY yet. Please check the contestant list.',
          );
          return;
        }

        setState(() => _levelPreparedForStart = false);

        await _startQuestionCountdown(
          questionIndex: targetQuestion,
          level: targetLevel,
        );
      } else {
        await _openReadyCheck(
          levelStart: targetLevel > _currentLevel,
          questionIndex: targetQuestion,
          level: targetLevel,
        );
      }
    } catch (e) {
      debugPrint('START READY CHECK ERROR: $e');
      if (mounted) {
        _showMessage('Unable to start the readiness check. Please try again.');
      }
    } finally {
      _startingFromMainButton = false;
    }
  }

  // ============================================================
  // READY CHECK
  // ============================================================

  Future<void> _startReadyCheck({
    int? questionIndex,
    int? level,
    bool levelStart = false,
  }) async {
    if (_isFinished || (_status != 'waiting' && _status != 'level_pause')) {
      return;
    }

    try {
      final quizDoc = await _getQuizSession();

      if (quizDoc == null) {
        _showMessage('Quiz session not found.');
        return;
      }

      final requests = await quizDoc.reference
          .collection('join_requests')
          .get();
      final scores = await quizDoc.reference.collection('scores').get();
      final eliminatedScoreIds = <String>{
        for (final s in scores.docs)
          if (s.data()['eliminated'] == true ||
              s.data()['isEliminated'] == true ||
              s.data()['status']?.toString().toLowerCase() == 'eliminated')
            s.id,
      };

      final activeRequests = requests.docs.where((doc) {
        final data = doc.data();
        final status = (data['status'] ?? '').toString().trim().toLowerCase();
        if (status != 'approved' &&
            status != 'proceeding' &&
            status.isNotEmpty) {
          return false;
        }
        return !_isDocEliminated(doc, eliminatedScoreIds);
      }).toList();

      if (activeRequests.isEmpty) {
        _showMessage('No active approved contestants yet.');
        return;
      }

      final targetQuestion =
          questionIndex ?? _pendingQuestionIndex ?? _currentQuestion;

      final targetLevel = level ?? _pendingLevel ?? _getLevel(targetQuestion);

      if (_questions.isEmpty ||
          targetQuestion < 0 ||
          targetQuestion >= _questions.length) {
        _showMessage('No question is ready to start.');
        return;
      }

      final readyCheckId =
          '${DateTime.now().millisecondsSinceEpoch}_${targetQuestion}_$targetLevel';

      final batch = FirebaseFirestore.instance.batch();

      for (final doc in activeRequests) {
        batch.update(doc.reference, {
          'ready': false,
          'readyResponded': false,
          'readyAt': null,
          'readyCheckId': readyCheckId,
          'resultConfirmed': false,
          'nextQuestionReady': false,
        });
      }

      batch.update(quizDoc.reference, {
        'readyCheckActive': true,
        'readyCheckType': levelStart ? 'level' : 'question',
        'readyCheckTitle': levelStart
            ? 'Level $targetLevel is about to begin'
            : 'Question ${targetQuestion + 1} is about to begin',
        'readyCheckMessage': levelStart
            ? 'Please review Level $targetLevel instructions and confirm that you are ready.'
            : 'The next question is about to begin. Please confirm that you are ready.',
        'readyCheckId': readyCheckId,
        'readyCheckStartedAt': FieldValue.serverTimestamp(),
        'readyCheckDeadline': Timestamp.fromDate(
          DateTime.now().add(
            const Duration(seconds: _readyCheckDurationSeconds),
          ),
        ),
        'readyCheckDurationSeconds': _readyCheckDurationSeconds,
        'readyCheckExpired': false,
        'countdownActive': false,
        'countdown': 0,
        'status': 'waiting',
        'currentQuestion': targetQuestion,
        if (targetQuestion >= 0 && targetQuestion < _questions.length) ...{
          'currentQuestionId': _questions[targetQuestion].id,
          'currentQuestionDocId': _questions[targetQuestion].id,
        },
        'currentLevel': targetLevel,
        'timer': 0,
        if (!widget.isTieBreaker) ...{
          'tieBreakerActive': false,
          'tieBreakerEnded': false,
          'tieBreakerResolved': false,
          'showTieBreakerResult': false,
        },
      });

      await batch.commit();

      _startReadyCheckTimer(
        quizRef: quizDoc.reference,
        readyCheckId: readyCheckId,
      );

      if (!mounted) return;

      setState(() {
        _readyCheckActive = true;
        _status = 'waiting';
        _isRunning = false;
        _pendingQuestionIndex = targetQuestion;
        _pendingLevel = targetLevel;
        _currentQuestion = targetQuestion;
        _currentLevel = targetLevel;
        _countdown = 0;
        _secondsLeft = 0;
      });

      // Readiness is shown directly on the Quiz Master screen
      // below the controls. It updates in real time.
    } catch (e) {
      debugPrint('START READY CHECK ERROR: $e');

      _showMessage('Unable to start ready check.');
    }
  }

  void _startReadyCheckTimer({
    required DocumentReference<Map<String, dynamic>> quizRef,
    required String readyCheckId,
  }) {
    _readyCheckTimer?.cancel();
    if (!mounted) return;

    setState(() => _readyCheckSecondsLeft = _readyCheckDurationSeconds);

    _readyCheckTimer = Timer.periodic(const Duration(seconds: 1), (
      timer,
    ) async {
      if (!mounted) {
        timer.cancel();
        return;
      }

      if (_readyCheckSecondsLeft > 1) {
        setState(() => _readyCheckSecondsLeft--);
        return;
      }

      timer.cancel();
      setState(() => _readyCheckSecondsLeft = 0);

      try {
        final requests = await quizRef.collection('join_requests').get();
        final scores = await quizRef.collection('scores').get();
        final eliminatedScoreIds = <String>{
          for (final s in scores.docs)
            if (s.data()['eliminated'] == true ||
                s.data()['isEliminated'] == true ||
                s.data()['status']?.toString().toLowerCase() == 'eliminated')
              s.id,
        };

        final activeRequests = requests.docs.where((doc) {
          final data = doc.data();
          final status = (data['status'] ?? '').toString().trim().toLowerCase();
          if (status != 'approved' &&
              status != 'proceeding' &&
              status.isNotEmpty) {
            return false;
          }
          return !_isDocEliminated(doc, eliminatedScoreIds);
        }).toList();

        final batch = FirebaseFirestore.instance.batch();
        for (final doc in activeRequests) {
          final data = doc.data();
          // Do not overwrite a newer readiness check.
          if (data['readyCheckId'] == readyCheckId && data['ready'] != true) {
            batch.update(doc.reference, {
              'ready': true,
              'readyResponded': true,
              'readyAt': FieldValue.serverTimestamp(),
              'readyAutomatically': true,
            });
          }
        }

        batch.set(quizRef, {
          'readyCheckActive': true,
          'readyCheckExpired': true,
          'readyCheckEndedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));

        await batch.commit();
        if (mounted) {
          _showMessage(
            'Readiness time expired. All approved contestants are now marked READY.',
          );
        }
      } catch (e) {
        debugPrint('AUTO-MARK READY ERROR: $e');
      }
    });
  }

  Future<bool> _allApprovedContestantsReady() async {
    final quizDoc = await _getQuizSession();

    if (quizDoc == null) return false;

    final requests = await quizDoc.reference.collection('join_requests').get();
    final scores = await quizDoc.reference.collection('scores').get();
    final eliminatedScoreIds = <String>{
      for (final s in scores.docs)
        if (s.data()['eliminated'] == true ||
            s.data()['isEliminated'] == true ||
            s.data()['status']?.toString().toLowerCase() == 'eliminated')
          s.id,
    };

    final eligibleDocs = requests.docs.where((doc) {
      if (eliminatedScoreIds.contains(doc.id)) return false;
      final data = doc.data();
      final status = (data['status'] ?? '').toString().trim().toLowerCase();
      final decision = (data['contestantDecision'] ?? '')
          .toString()
          .trim()
          .toLowerCase();

      if (status == 'left' ||
          status == 'rejected' ||
          status == 'declined' ||
          data['leftQuiz'] == true) {
        return false;
      }
      if (status == 'pending') {
        return false;
      }
      if (decision == 'eliminated' ||
          status == 'eliminated' ||
          data['eliminated'] == true ||
          data['isEliminated'] == true) {
        return false;
      }
      if (decision == 'proceeding' || status == 'proceeding') {
        return true;
      }
      return status == 'approved' || status.isEmpty;
    }).toList();

    if (eligibleDocs.isEmpty) return false;

    return eligibleDocs.every((doc) => doc.data()['ready'] == true);
  }

  Future<void> _resetReadyCheck() async {
    _readyCheckTimer?.cancel();
    if (mounted) setState(() => _readyCheckSecondsLeft = 0);
    try {
      final quizDoc = await _getQuizSession();

      if (quizDoc == null) return;

      final requests = await quizDoc.reference
          .collection('join_requests')
          .where('status', isEqualTo: 'approved')
          .get();

      final batch = FirebaseFirestore.instance.batch();

      for (final doc in requests.docs) {
        batch.update(doc.reference, {
          'ready': false,
          'readyResponded': false,
          'readyAt': null,
        });
      }

      batch.update(quizDoc.reference, {
        'readyCheckActive': false,
        'countdownActive': false,
        'readyCheckEndedAt': FieldValue.serverTimestamp(),
      });

      await batch.commit();

      if (!mounted) return;

      setState(() {
        _readyCheckActive = false;
      });
    } catch (_) {}
  }

  Future<void> _startQuestionCountdown({
    required int questionIndex,
    required int level,
    Map<String, dynamic>? extraSessionUpdates,
  }) async {
    if (_isFinished) return;

    _timer?.cancel();
    _readyCheckTimer?.cancel();
    _pausedRemainingMs = null;

    await ServerClockService.instance.sync();

    final configuredSeconds = await _getLevelTimerSeconds(
      level,
      questionData: _questions.length > questionIndex
          ? (_questions[questionIndex].data() as Map<String, dynamic>?)
          : null,
    );

    final quizDoc = await _getQuizSession();

    if (quizDoc == null) {
      _showMessage('Quiz session not found.');
      return;
    }

    final String? currentQId =
        (questionIndex >= 0 && questionIndex < _questions.length)
            ? _questions[questionIndex].id
            : null;

    // Shared authoritative server-clock schedule:
    // Firestore stamps `countdownAnchorAt` when this write commits ->
    // +600ms propagation lead-in so every Contestant receives it BEFORE 3 begins ->
    // 3s countdown (3, 2, 1) -> 1s GO! -> zero-lag pre-committed active question!
    const int countdownDurationSeconds = 3;
    const int countdownLeadInMs = 600;
    final int fallbackCountdownStartMs =
        ServerClockService.instance.nowMs + countdownLeadInMs;
    final int fallbackQuestionStartMs =
        fallbackCountdownStartMs + (countdownDurationSeconds + 1) * 1000;
    _countdownAnchorStartMs = null;

    await quizDoc.reference.update({
      'status': 'countdown',
      'eventStatus': 'countdown',
      'preparedLevel': FieldValue.delete(),
      'endedLevel': FieldValue.delete(),
      'levelEndedEarly': FieldValue.delete(),
      'levelEndedAt': FieldValue.delete(),
      'currentQuestion': questionIndex,
      if (_isTieBreakerActive) ...{
        'tieBreakerQuestionIndex': questionIndex,
        if (currentQId != null)
          'usedTieBreakerQuestionIds': FieldValue.arrayUnion([currentQId]),
      },
      if (currentQId != null) ...{
        'currentQuestionId': currentQId,
        'currentQuestionDocId': currentQId,
      },
      'currentLevel': level,
      'countdown': countdownDurationSeconds,
      'countdownDurationSeconds': countdownDurationSeconds,
      'countdownAnchorAt': FieldValue.serverTimestamp(),
      'countdownLeadInMs': countdownLeadInMs,
      'countdownStartServerMs': fallbackCountdownStartMs,
      'questionStartServerMs': fallbackQuestionStartMs,
      'questionStartsAtServerMs': FieldValue.delete(),
      'questionDurationSeconds': configuredSeconds,
      'configuredTimerSeconds': configuredSeconds,
      'countdownActive': true,
      'timer': 0,
      'timerAnchorAt': FieldValue.delete(),
      'timerLeadInMs': FieldValue.delete(),
      'timerAnchorDurationMs': FieldValue.delete(),
      'questionEndsAtServerMs': FieldValue.delete(),
      'questionEndsAtMs': FieldValue.delete(),
      'pausedRemainingSeconds': FieldValue.delete(),
      'pausedRemainingMs': FieldValue.delete(),
      'readyCheckActive': false,
      'manuallyPaused': false,
      // Reset sa elimination announcement para sa bag-ong question/level
      'eliminationPublished': false,
      if (!_isTieBreakerActive) ...{
        'tieBreakerActive': false,
        'tieBreakerEnded': false,
        'tieBreakerResolved': false,
        'showTieBreakerResult': false,
      },
      ...?extraSessionUpdates,
    });

    if (_isTieBreakerActive && currentQId != null) {
      final existingUsed = _usedTieBreakerQuestionIds.toList();
      if (!existingUsed.contains(currentQId)) {
        existingUsed.add(currentQId);
      }
      _quizData = {
        ...?_quizData,
        'usedTieBreakerQuestionIds': existingUsed,
        'tieBreakerQuestionIndex': questionIndex,
      };
    }

    if (!mounted) return;

    // If snapshot already delivered the server-stamped countdownAnchorAt, adopt it immediately.
    if (_quizData?['countdownAnchorAt'] is Timestamp) {
      _countdownAnchorStartMs =
          ServerClockService.resolveAuthoritativeCountdownStartMs(_quizData);
    }

    setState(() {
      _status = 'countdown';
      _isRunning = false;
      _currentQuestion = questionIndex;
      _currentLevel = level;
      _configuredTimerSeconds = configuredSeconds;
      _activeQuestionDurationSeconds = configuredSeconds;
      _countdown = countdownDurationSeconds;
      _secondsLeft = 0;
      _questionEndsAtMs = null;
      _readyCheckActive = false;
    });

    int lastPublishedCountdown = countdownDurationSeconds;
    bool preCommitStarted = false;
    bool preCommitCompleted = false;
    int? committedQuestionStartMs;
    int? committedQuestionEndsAtMs;

    Future<void> preCommitActiveQuestion(int targetStartMs) async {
      final int targetEndsAtMs = targetStartMs + configuredSeconds * 1000;
      bool activated = false;
      for (int attempt = 0; attempt < 5 && !activated; attempt++) {
        try {
          await quizDoc.reference.update({
            'status': 'active',
            'countdown': 0,
            'countdownActive': false,
            'timer': configuredSeconds,
            'questionDurationSeconds': configuredSeconds,
            'configuredTimerSeconds': configuredSeconds,
            'questionStartsAtServerMs': targetStartMs,
            'timerAnchorAt': Timestamp.fromMillisecondsSinceEpoch(targetStartMs),
            'timerLeadInMs': 0,
            'timerAnchorDurationMs': configuredSeconds * 1000,
            'questionStartedAtMs': targetStartMs,
            'questionEndsAtServerMs': targetEndsAtMs,
            'questionEndsAtMs': targetEndsAtMs,
            'pausedRemainingSeconds': FieldValue.delete(),
            'pausedRemainingMs': FieldValue.delete(),
            'manuallyPaused': false,
            'startedAt': FieldValue.serverTimestamp(),
          });
          activated = true;
        } catch (e) {
          debugPrint('QUESTION ACTIVATION RETRY ${attempt + 1}: $e');
          await Future<void>.delayed(
            Duration(milliseconds: 350 * (attempt + 1)),
          );
          if (!mounted) return;
        }
      }
      if (!activated) {
        if (mounted) {
          _timer?.cancel();
          _showMessage(
            'Unable to start the question timer. Please check your connection and tap the button again.',
            isError: true,
          );
        }
        return;
      }
      committedQuestionStartMs = targetStartMs;
      committedQuestionEndsAtMs = targetEndsAtMs;
      preCommitCompleted = true;
    }

    _timer = Timer.periodic(const Duration(milliseconds: 50), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }

      final int activeCountdownStartMs =
          _countdownAnchorStartMs ?? fallbackCountdownStartMs;
      final int activeQuestionStartMs =
          committedQuestionStartMs ??
          (activeCountdownStartMs + (countdownDurationSeconds + 1) * 1000);
      final int nowServerMs = ServerClockService.instance.nowMs;

      // Pre-commit `status: active` 500ms before GO! finishes so every
      // Contestant already receives the active question + exact future
      // `questionStartsAtServerMs` BEFORE GO! ends (zero network handoff lag!).
      if (!preCommitStarted && nowServerMs >= activeQuestionStartMs - 500) {
        preCommitStarted = true;
        committedQuestionStartMs = activeQuestionStartMs;
        preCommitActiveQuestion(activeQuestionStartMs);
      }

      if (nowServerMs >= activeQuestionStartMs && preCommitCompleted) {
        timer.cancel();
        final int effectiveEndsAtMs =
            committedQuestionEndsAtMs ??
            (activeQuestionStartMs + configuredSeconds * 1000);
        final int initialRem = ServerClockService.instance
            .computeRemainingSeconds(
              endsAtServerMs: effectiveEndsAtMs,
              maxSeconds: configuredSeconds,
            );

        setState(() {
          _status = 'active';
          _isRunning = true;
          _countdown = 0;
          _secondsLeft = initialRem > 0 ? initialRem : configuredSeconds;
          _activeQuestionDurationSeconds = configuredSeconds;
          _questionEndsAtMs = effectiveEndsAtMs;
        });

        _startTimer();
        return;
      }

      final int computedCountdown = ServerClockService.instance
          .computeCountdownValue(
            startServerMs: activeCountdownStartMs,
            durationSeconds: countdownDurationSeconds,
          );

      if (computedCountdown != _countdown) {
        setState(() => _countdown = computedCountdown);
      }

      // Fire-and-forget Firestore countdown update for backward compatibility
      // without ever blocking or introducing lag into the synchronized ticker.
      if (!preCommitStarted && computedCountdown != lastPublishedCountdown) {
        lastPublishedCountdown = computedCountdown;
        quizDoc.reference
            .update({'countdown': computedCountdown})
            .catchError((_) {});
      }
    });
  }

  // ============================================================
  // END CURRENT LEVEL AND OPEN ELIMINATION DIRECTLY
  // ============================================================

  Future<void> _endLevelAndOpenElimination({bool endedEarly = false}) async {
    if (_isFinished || _isAdvancingQuestion || _finalRankingOpening) return;

    ScaffoldMessenger.of(context).clearSnackBars();

    // Only notify contestants with the "Level Has Ended" screen if the
    // Quiz Master ended the level early before all questions were finished.
    final int levelBeingEnded = _getLevel(_currentQuestion);
    try {
      final quizDoc = await _getQuizSession();
      if (quizDoc != null) {
        await quizDoc.reference.update({
          'endedLevel': endedEarly ? levelBeingEnded : FieldValue.delete(),
          'levelEndedEarly': endedEarly ? true : FieldValue.delete(),
          'currentLevel': levelBeingEnded,
          'levelEndedAt': endedEarly
              ? FieldValue.serverTimestamp()
              : FieldValue.delete(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
    } catch (e) {
      debugPrint('END LEVEL SYNC ERROR: $e');
    }

    // Auto-elimination disabled: The Quiz Master manually clicks
    // Proceed or Eliminate on the Final Ranking screen.

    if (!mounted) return;
    await _openFinalRanking();
  }

  // ============================================================
  // START NEXT LEVEL
  // ============================================================

  Future<void> _startNextLevel() async {
    if (_isFinished) return;

    try {
      final quizDoc = await _getQuizSession();
      if (quizDoc == null) {
        _showMessage('Quiz session not found.');
        return;
      }
      if (!mounted) return;

      // Use the latest saved level as a fallback if the local Quiz Control
      // state is stale after returning from Final Ranking.
      final quizData = quizDoc.data() ?? <String, dynamic>{};
      final rawSavedLevel = quizData['currentLevel'] ?? quizData['level'];
      int savedLevel = _currentLevel;
      if (rawSavedLevel is num) {
        savedLevel = rawSavedLevel.toInt();
      } else if (rawSavedLevel != null) {
        final parsed = int.tryParse(
          rawSavedLevel.toString().replaceAll(RegExp(r'[^0-9]'), ''),
        );
        if (parsed != null) savedLevel = parsed;
      }
      final int nextLevel = savedLevel > _currentLevel
          ? savedLevel
          : _currentLevel + 1;

      // Refresh the session questions so any newly configured level is included.
      final freshQuestionsSnap = await quizDoc.reference
          .collection('questions')
          .get();
      final freshSortedQuestions = _sortSelectedQuestions(
        freshQuestionsSnap.docs,
      );
      if (mounted && freshSortedQuestions.isNotEmpty) {
        setState(() {
          _questions = freshSortedQuestions;
          _totalQuestions = freshSortedQuestions.length;
        });
      }

      // Continue dynamically for every configured level. The quiz ends only
      // when there is no next-level question in the selected question list.
      final nextQuestion = _getFirstQuestionIndexForLevel(nextLevel);

      if (nextQuestion == null) {
        _replaceFinalRankingWithReadiness = false;
        await _finishQuiz();
        return;
      }

      // Prepare the next level without starting its countdown.
      // Contestants who press NEXT LEVEL report READY while reviewing
      // that level's instructions. The Quiz Master starts the announcement.
      await quizDoc.reference.update({
        'status': 'waiting',
        'eventStatus': 'waiting_for_readiness',
        'preparedLevel': FieldValue.delete(),
        'endedLevel': FieldValue.delete(),
        'levelEndedEarly': FieldValue.delete(),
        'levelEndedAt': FieldValue.delete(),
        'currentQuestion': nextQuestion,
        'currentLevel': nextLevel,
        'level': nextLevel,
        'timer': 0,
        'countdown': 0,
        'countdownActive': false,
        'readyCheckActive': false,
        'readyCheckType': 'level',
        'readyCheckTitle': 'Level $nextLevel is about to begin',
        'readyCheckMessage':
            'Please review Level $nextLevel instructions and get ready.',
        'manuallyPaused': false,
      });

      if (!mounted) return;
      setState(() {
        _status = 'waiting';
        _isRunning = false;
        _isManuallyPaused = false;
        _secondsLeft = 0;
        _countdown = 0;
        _readyCheckActive = false;
        _currentQuestion = nextQuestion;
        _currentLevel = nextLevel;
        _pendingQuestionIndex = nextQuestion;
        _pendingLevel = nextLevel;
      });

      // Remember that the Quiz Master is on the readiness page for this event.
      await QuizMasterNavPersistence.savePage(
        'participant_readiness',
        quizCode: widget.quizCode,
        readinessLevel: nextLevel,
        readinessIsTieBreaker: false,
      );

      if (!mounted) return;

      // Reuse the existing readiness page. Start the next level only after
      // that page confirms all approved contestants are READY.
      final readinessRoute = PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => ContestantReadinessPage(
          quizCode: widget.quizCode,
          startLevel: nextLevel,
          closeParentPagesOnStart: false,
          onStartQuiz: () async {
            final everyoneReady = await _allApprovedContestantsReady();
            if (!everyoneReady) {
              _showMessage('All approved contestants must be READY first.');
              return;
            }

            // Tell the contestant Waiting Room to show the green
            // "QUIZ IS ABOUT TO BEGIN!" screen for this level.
            // This is a preparation state, not a new Ready Check, so do
            // not set readyCheckActive=true (that would reopen the popup).
            final latestQuizDoc = await _getQuizSession();
            if (latestQuizDoc == null) {
              _showMessage('Quiz session not found.');
              return;
            }

            await latestQuizDoc.reference.update({
              'status': 'waiting',
              'eventStatus': 'preparing_to_begin',
              'preparedLevel': nextLevel,
              'endedLevel': FieldValue.delete(),
              'levelEndedAt': FieldValue.delete(),
              'preparationStartedAt': FieldValue.serverTimestamp(),
              // Fresh level-start marker so the contestant Waiting Room can
              // detect this preparation command for every level.
              'levelStartedAt': FieldValue.serverTimestamp(),
              'readyCheckActive': false,
              'readyCheckType': 'level',
              'readyCheckTitle': 'Level $nextLevel is about to begin',
              'readyCheckMessage':
                  'Please get ready. Level $nextLevel will begin shortly.',
              'countdownActive': false,
              'countdown': 0,
              'timer': 0,
              'currentQuestion': nextQuestion,
              'currentLevel': nextLevel,
            });

            // This click only announces preparation to contestants. Do not
            // start the countdown here: return the Quiz Master to Quiz Control
            // so START is the explicit trigger for the synchronized countdown.
            if (!mounted) return;
            setState(() {
              _levelPreparedForStart = true;
              _status = 'waiting';
              _isRunning = false;
              _readyCheckActive = false;
              _currentQuestion = nextQuestion;
              _currentLevel = nextLevel;
              _pendingQuestionIndex = nextQuestion;
              _pendingLevel = nextLevel;
              _countdown = 0;
              _secondsLeft = 0;
            });
            Navigator.of(context).pop();
          },
        ),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        transitionsBuilder: (_, animation, secondaryAnimation, child) => child,
      );

      final replaceFinalRanking = _replaceFinalRankingWithReadiness;
      _replaceFinalRankingWithReadiness = false;

      if (replaceFinalRanking) {
        // Replace Final Ranking in-place. Quiz Control stays underneath, so
        // there is no visible return to its dashboard before readiness opens.
        await Navigator.of(context).pushReplacement(readinessRoute);
      } else {
        await Navigator.of(context).push(readinessRoute);
      }

      // Restore the saved page marker if the Quiz Master returns to controls.
      await _rememberQuizControlPage();
    } catch (e, stackTrace) {
      _replaceFinalRankingWithReadiness = false;
      debugPrint('START NEXT LEVEL ERROR: $e');
      debugPrintStack(stackTrace: stackTrace);

      if (mounted) {
        _showMessage('Unable to start next level: $e');
      }
    }
  }

  // ============================================================
  // TIMER
  // ============================================================

  void _startTimer() {
    _timer?.cancel();
    _questionEndsAtMs ??=
        ServerClockService.instance.nowMs + _secondsLeft * 1000;

    _timer = Timer.periodic(const Duration(milliseconds: 50), (timer) {
      if (!_isRunning || _isFinished) {
        timer.cancel();
        return;
      }

      // Freeze local countdown ticks while offline so the page stays frozen
      // in place and never writes offline timer expiry mutations.
      if (NetworkConnectionService.instance.isOffline) {
        return;
      }

      final int endsAt = _questionEndsAtMs ?? 0;
      final int computedSeconds = ServerClockService.instance
          .computeRemainingSeconds(
            endsAtServerMs: endsAt,
            maxSeconds: _activeQuestionDurationSeconds,
          );

      if (computedSeconds <= 0) {
        timer.cancel();
        _questionEndsAtMs = null;

        if (mounted) {
          setState(() {
            _secondsLeft = 0;
            _isRunning = false;
          });
        }

        _updateSession({
          'timer': 0,
          'timerAnchorAt': FieldValue.delete(),
          'timerAnchorDurationMs': FieldValue.delete(),
          'questionEndsAtServerMs': FieldValue.delete(),
          'questionEndsAtMs': FieldValue.delete(),
          'pausedRemainingSeconds': FieldValue.delete(),
          'pausedRemainingMs': FieldValue.delete(),
          'manuallyPaused': false,
        }).catchError((Object e) {
          debugPrint('TIMER EXPIRY SYNC ERROR: $e');
        });

        if (_isTieBreakerActive) {
          _updateTieBreakerScoreState(_latestScoreDocs);
        }

        return;
      }

      if (mounted && computedSeconds != _secondsLeft) {
        setState(() {
          _secondsLeft = computedSeconds;
        });
      }
    });
  }

  // ============================================================
  // PAUSE MANUALLY
  //
  // FIX: uses its own 'paused' status so it is no longer confused
  // with 'level_pause' (which means "level finished").
  // NOTE: the Contestant app must also handle status == 'paused'.
  // ============================================================

  Future<void> _pauseQuiz() async {
    if (_isFinished || _status == 'paused' || _secondsLeft <= 0) return;
    if (_questionEndsAtMs != null &&
        _questionEndsAtMs! - ServerClockService.instance.nowMs <= 0) {
      // Timer already expired - treat as expiry instead of pausing at 0s.
      return;
    }

    _timer?.cancel();
    // Freeze at the exact displayed whole second (e.g. pausing at 00:05 saves
    // a full 5000ms so resuming starts cleanly at 00:05 on BOTH Quiz Master
    // and Contestant instead of losing a second during Firestore propagation).
    final int currentDisplayed = _questionEndsAtMs != null
        ? ServerClockService.instance.computeRemainingSeconds(
            endsAtServerMs: _questionEndsAtMs!,
            maxSeconds: _activeQuestionDurationSeconds > 0
                ? _activeQuestionDurationSeconds
                : null,
          )
        : _secondsLeft;
    final int pausedSeconds =
        currentDisplayed > 0 ? currentDisplayed : _secondsLeft;
    if (pausedSeconds <= 0) return;
    final int pausedMs = pausedSeconds * 1000;
    _questionEndsAtMs = null;
    _pausedRemainingMs = pausedMs;

    if (mounted) {
      setState(() {
        _status = 'paused';
        _isRunning = false;
        _isManuallyPaused = true;
        _secondsLeft = pausedSeconds;
      });
    }

    await _updateSession({
      'status': 'paused',
      'timer': pausedSeconds,
      'timerAnchorAt': FieldValue.delete(),
      'timerLeadInMs': FieldValue.delete(),
      'timerAnchorDurationMs': FieldValue.delete(),
      'questionStartsAtServerMs': FieldValue.delete(),
      'questionEndsAtServerMs': FieldValue.delete(),
      'questionEndsAtMs': FieldValue.delete(),
      'pausedRemainingSeconds': pausedSeconds,
      'pausedRemainingMs': pausedMs,
      'pausedAt': FieldValue.serverTimestamp(),
      'currentQuestion': _currentQuestion,
      'currentLevel': _currentLevel,
      'manuallyPaused': true,
    });
  }

  // ============================================================
  // RESUME SAME QUESTION
  // ============================================================

  Future<void> _resumeQuiz() async {
    if (_isFinished) return;

    try {
      await ServerClockService.instance.sync();

      // Re-read the saved pause state so Resume still works after refresh,
      // even if this screen's local timer state was not restored correctly.
      final quizDoc = await _getQuizSession();
      if (quizDoc == null || !quizDoc.exists) {
        _showMessage('Quiz session not found. Please reopen Quiz Control.');
        return;
      }

      final data = quizDoc.data() ?? <String, dynamic>{};
      final rawPaused = data['pausedRemainingSeconds'];
      final rawPausedMs = data['pausedRemainingMs'];
      final rawTimer = data['timer'];

      // Always resume from the exact whole second where the quiz was paused
      // (so pausing at 00:05 resumes cleanly at 00:05 on both devices).
      var remaining = rawPaused is num && rawPaused.toInt() > 0
          ? rawPaused.toInt()
          : (_secondsLeft > 0
                ? _secondsLeft
                : (_pausedRemainingMs != null && _pausedRemainingMs! > 0
                      ? ((_pausedRemainingMs! + 999) ~/ 1000)
                      : (rawPausedMs is num && rawPausedMs.toInt() > 0
                            ? ((rawPausedMs.toInt() + 999) ~/ 1000)
                            : (rawTimer is num ? rawTimer.toInt() : 0))));
      if (remaining <= 0) {
        remaining = await _getLevelTimerSeconds(
          _currentLevel,
          questionData: _questions.length > _currentQuestion
              ? (_questions[_currentQuestion].data()
                  as Map<String, dynamic>?)
              : null,
        );
      }
      final int remainingMs = remaining * 1000;

      final String? currentQId =
          (_currentQuestion >= 0 && _currentQuestion < _questions.length)
              ? _questions[_currentQuestion].id
              : null;

      const int resumeLeadInMs = 400;
      final int nowServerMs = ServerClockService.instance.nowMs;
      final int fallbackEndsAtServerMs =
          nowServerMs + resumeLeadInMs + remainingMs;
      _pausedRemainingMs = null;

      await quizDoc.reference.update({
        'status': 'active',
        'timer': remaining,
        'questionDurationSeconds': remaining,
        'questionStartsAtServerMs': FieldValue.delete(),
        'timerAnchorAt': FieldValue.serverTimestamp(),
        'timerLeadInMs': resumeLeadInMs,
        'timerAnchorDurationMs': remainingMs,
        'questionStartedAtMs': nowServerMs + resumeLeadInMs,
        'questionEndsAtServerMs': fallbackEndsAtServerMs,
        'questionEndsAtMs': fallbackEndsAtServerMs,
        'pausedRemainingSeconds': FieldValue.delete(),
        'pausedRemainingMs': FieldValue.delete(),
        'startedAt': FieldValue.serverTimestamp(),
        'resumedAt': FieldValue.serverTimestamp(),
        'resumeCount': FieldValue.increment(1),
        'currentQuestion': _currentQuestion,
        if (_isTieBreakerActive) 'tieBreakerQuestionIndex': _currentQuestion,
        if (currentQId != null) ...{
          'currentQuestionId': currentQId,
          'currentQuestionDocId': currentQId,
        },
        'currentLevel': _currentLevel,
        'manuallyPaused': false,
      });

      if (!mounted) return;
      final int? authEndsFromSnap =
          ServerClockService.resolveAuthoritativeEndsAtMs(_quizData);
      final int effectiveEndsAtMs =
          (_quizData?['timerAnchorAt'] is Timestamp &&
                  authEndsFromSnap != null &&
                  authEndsFromSnap > 0)
              ? authEndsFromSnap
              : (ServerClockService.instance.nowMs +
                    resumeLeadInMs +
                    remainingMs);

      setState(() {
        _status = 'active';
        _secondsLeft = remaining;
        _activeQuestionDurationSeconds = remaining;
        _questionEndsAtMs = effectiveEndsAtMs;
        _isRunning = true;
        _isManuallyPaused = false;
        _quizData = {
          ...?_quizData,
          ...data,
          'status': 'active',
          'timer': remaining,
          'questionDurationSeconds': remaining,
          'timerLeadInMs': resumeLeadInMs,
          'timerAnchorDurationMs': remainingMs,
          'questionEndsAtServerMs': effectiveEndsAtMs,
          'questionEndsAtMs': effectiveEndsAtMs,
          'manuallyPaused': false,
        };
      });

      _startTimer();
    } catch (e) {
      debugPrint('RESUME QUIZ ERROR: $e');
      _showMessage('Unable to resume quiz. Please try again.');
    }
  }

  // ============================================================
  // CONTEST REVIEW
  // ============================================================

  Future<List<QueryDocumentSnapshot<Map<String, dynamic>>>>
  _getContestRequestsForQuestion(int questionIndex) async {
    final quizDoc = await _getQuizSession();

    if (quizDoc == null) {
      return [];
    }

    final snapshot = await quizDoc.reference
        .collection('contest_requests')
        .get();

    final requests = snapshot.docs.where((doc) {
      final data = doc.data();

      final questionNumber = data['questionNumber'];
      final status = data['status']?.toString().toLowerCase() ?? '';

      int? number;
      if (questionNumber is num) {
        number = questionNumber.toInt();
      } else {
        number = int.tryParse(questionNumber?.toString() ?? '');
      }

      return number == questionIndex + 1 &&
          _contestMatchesCurrentMode(data) &&
          (status == 'pending' ||
              status == 'approved' ||
              status == 'rejected' ||
              status == 'declined' ||
              status == 'invalid');
    }).toList();

    requests.sort((a, b) {
      final aCreated = a.data()['createdAt'];
      final bCreated = b.data()['createdAt'];

      if (aCreated is Timestamp && bCreated is Timestamp) {
        return aCreated.compareTo(bCreated);
      }

      return a.id.compareTo(b.id);
    });

    return requests;
  }

  bool _contestMatchesCurrentMode(Map<String, dynamic> data) {
    final bool isTbRequest = data['isTieBreaker'] == true ||
        (data['responseDocId']?.toString().startsWith('tb_') ?? false);
    if (isTbRequest != _isTieBreakerActive) return false;
    if (!_isTieBreakerActive) return true;
    final roundId = _activeTieBreakerRoundId;
    if (roundId.isEmpty) return true;
    final reqRound = (data['tieBreakerRoundId'] ?? '').toString().trim();
    if (reqRound.isNotEmpty) return reqRound == roundId;
    final respId = (data['responseDocId'] ?? '').toString();
    if (respId.startsWith('tb_question_')) return true;
    return respId.startsWith('tb_${roundId}_');
  }

  Future<bool> _hasPendingContestRequests(int questionIndex) async {
    final requests = await _getContestRequestsForQuestion(questionIndex);

    return requests.any(
      (doc) => doc.data()['status']?.toString().toLowerCase() == 'pending',
    );
  }

  Future<void> _reviewContestRequest({
    required DocumentSnapshot<Map<String, dynamic>> request,
    required bool approve,
  }) async {
    final requestId = request.id;
    if (_busyContestRequestIds.contains(requestId)) {
      return;
    }

    String? comment;

    if (approve) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          title: const Row(
            children: [
              Icon(Icons.check_circle_rounded, color: Colors.green, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Approve Contest Request?',
                  style: TextStyle(
                    color: darkBlue,
                    fontWeight: FontWeight.bold,
                    fontSize: 16.5,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            'Are you sure you want to approve this contest request?\n\n'
            'The contestant\'s answer will be accepted and points will be awarded.',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.4,
              color: Colors.black87,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('CANCEL'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.green,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('CONFIRM'),
            ),
          ],
        ),
      );

      if (confirmed != true) return;
    } else {
      final commentController = TextEditingController();
      final result = await showDialog<Map<String, dynamic>>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          title: const Row(
            children: [
              Icon(Icons.cancel_rounded, color: Colors.red, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Reject Contest Request',
                  style: TextStyle(
                    color: darkBlue,
                    fontWeight: FontWeight.bold,
                    fontSize: 16.5,
                  ),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Enter comments or reason why this contest request was not approved:',
                style: TextStyle(color: Colors.black87, fontSize: 13.5),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: commentController,
                maxLines: 3,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: 'Enter reason or comment for rejection...',
                  hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 13),
                  filled: true,
                  fillColor: Colors.grey.shade50,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide(color: Colors.grey.shade300),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: const BorderSide(color: Colors.red, width: 1.5),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, null),
              child: const Text('CANCEL'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () {
                Navigator.pop(dialogContext, {
                  'confirmed': true,
                  'comment': commentController.text.trim(),
                });
              },
              child: const Text('CONFIRM'),
            ),
          ],
        ),
      );

      if (result == null || result['confirmed'] != true) return;
      comment = (result['comment'] as String?)?.trim();
    }

    setState(() {
      _busyContestRequestIds.add(requestId);
    });

    try {
      final status = approve ? 'approved' : 'rejected';
      final updateData = <String, dynamic>{
        'status': status,
        'reviewedAt': FieldValue.serverTimestamp(),
        'reviewedBy': FirebaseAuth.instance.currentUser?.uid,
        'scoreApplied': false,
        'updatedAt': FieldValue.serverTimestamp(),
      };

      if (!approve && comment != null && comment.isNotEmpty) {
        updateData['comment'] = comment;
        updateData['quizmasterComment'] = comment;
        updateData['rejectionReason'] = comment;
      }

      // Also update the contestant's responses document if it exists so real-time sync is immediate
      final reqData = request.data();
      bool requestWritten = false;
      final contestantUid = reqData?['contestantUid']?.toString();
      final questionNumber = reqData?['questionNumber'];
      final qIndex = questionNumber is num
          ? (questionNumber.toInt() - 1)
          : (int.tryParse(questionNumber?.toString() ?? '') != null
              ? int.parse(questionNumber.toString()) - 1
              : null);

      if (contestantUid != null && qIndex != null && qIndex >= 0) {
        final bool isTb = reqData?['isTieBreaker'] == true ||
            _isTieBreakerActive ||
            (_quizData?['status']?.toString().toLowerCase().startsWith('tie_breaker') == true);
        final String tbRoundId = isTb
            ? ((reqData?['tieBreakerRoundId'] ??
                        reqData?['tieBreakerSessionId'] ??
                        _activeTieBreakerRoundId)
                    .toString()
                    .trim())
            : '';
        final String? storedRespId =
            reqData?['responseDocId']?.toString().trim();
        final respDocId = (storedRespId != null && storedRespId.isNotEmpty)
            ? storedRespId
            : (isTb
                  ? (tbRoundId.isNotEmpty
                        ? 'tb_${tbRoundId}_q_$qIndex'
                        : 'tb_question_$qIndex')
                  : 'question_$qIndex');
        final respRef = FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(widget.quizCode)
            .collection('answers')
            .doc(contestantUid)
            .collection('responses')
            .doc(respDocId);

        final respUpdate = <String, dynamic>{
          'contestStatus': status,
          'answerStatus': approve ? 'correct' : 'wrong',
          'isCorrect': approve,
          'updatedAt': FieldValue.serverTimestamp(),
        };
        if (!approve && comment != null && comment.isNotEmpty) {
          respUpdate['contestComment'] = comment;
          respUpdate['quizmasterComment'] = comment;
          respUpdate['rejectionReason'] = comment;
        }
        // When approved, award points directly to the contestant's score
        if (approve) {
          final qLevel = _getLevel(qIndex);
          final int adminLevelPts = _getAdminPointsForLevel(qLevel, _quizData);
          final int pointsToAward = isTb
              ? 1
              : (adminLevelPts > 0 ? adminLevelPts : 1);

          respUpdate['points'] = pointsToAward;

          final scoreRef = FirebaseFirestore.instance
              .collection('quiz_sessions')
              .doc(widget.quizCode)
              .collection('scores')
              .doc(contestantUid);

          final String questionScoreKey = isTb
              ? (tbRoundId.isNotEmpty
                    ? 'tb_${tbRoundId}_q${qIndex + 1}'
                    : 'tb_q${qIndex + 1}')
              : 'lvl_${qLevel}_q${qIndex + 1}';

          bool alreadyScored = false;
          try {
            await FirebaseFirestore.instance.runTransaction((transaction) async {
              final scoreDoc = await transaction.get(scoreRef);
              final scoreData = scoreDoc.data() ?? {};

              final Map<String, dynamic> scoredQuestions = {};
              if (scoreData['scoredQuestions'] is Map) {
                (scoreData['scoredQuestions'] as Map).forEach((k, v) {
                  scoredQuestions[k.toString()] = v;
                });
              }
              // Duplicate-approval guard: never award the same question twice.
              if ((int.tryParse(
                        scoredQuestions[questionScoreKey]?.toString() ?? '',
                      ) ??
                      0) >
                  0) {
                alreadyScored = true;
                return;
              }
              scoredQuestions[questionScoreKey] = pointsToAward;

              int oldLevelScore = 0;
              final dynamic rawLvl = scoreData['level${qLevel}Score'] ??
                  scoreData['level_$qLevel'] ??
                  (scoreData['levelScores'] is Map
                      ? scoreData['levelScores']['Level $qLevel']
                      : null);
              if (rawLvl != null) {
                oldLevelScore = int.tryParse(rawLvl.toString()) ?? 0;
              }

              int calculatedLevelFromScored = 0;
              for (final entry in scoredQuestions.entries) {
                if (entry.key.startsWith('lvl_${qLevel}_')) {
                  calculatedLevelFromScored +=
                      int.tryParse(entry.value.toString()) ?? 0;
                }
              }

              final int incremented = oldLevelScore + pointsToAward;
              final int newLevelScore = isTb
                  ? oldLevelScore
                  : (calculatedLevelFromScored > incremented
                      ? calculatedLevelFromScored
                      : incremented);

              final Map<String, dynamic> mergedLevelScores = {};
              if (scoreData['levelScores'] is Map) {
                (scoreData['levelScores'] as Map).forEach((k, v) {
                  mergedLevelScores[k.toString()] = v;
                });
              }
              if (!isTb) {
                mergedLevelScores['Level $qLevel'] = newLevelScore;
              }

              int sumOfLevels = 0;
              for (int l = 1; l <= 20; l++) {
                if (!isTb && l == qLevel) {
                  sumOfLevels += newLevelScore;
                } else {
                  final dynamic r = scoreData['level${l}Score'] ??
                      scoreData['level_$l'] ??
                      mergedLevelScores['Level $l'] ??
                      mergedLevelScores['$l'];
                  if (r != null) {
                    sumOfLevels += int.tryParse(r.toString()) ?? 0;
                  }
                }
              }

              final Set<String> countedTbQuestions = {};
              int roundTbCount = 0;
              for (final entry in scoredQuestions.entries) {
                if (entry.key.startsWith('tb_')) {
                  final val = int.tryParse(entry.value.toString()) ?? 0;
                  if (val > 0) {
                    // Keep the full key so identical question numbers from
                    // different tie-breaker rounds are never collapsed.
                    countedTbQuestions.add(entry.key);
                    if (tbRoundId.isNotEmpty &&
                        entry.key.startsWith('tb_${tbRoundId}_')) {
                      roundTbCount++;
                    }
                  }
                }
              }

              final int oldTieBreaker =
                  int.tryParse(scoreData['tieBreakerScore']?.toString() ?? '') ?? 0;
              final int newTieBreaker = isTb
                  ? (countedTbQuestions.isNotEmpty
                      ? countedTbQuestions.length
                      : (oldTieBreaker + 1))
                  : (countedTbQuestions.isNotEmpty
                      ? countedTbQuestions.length
                      : oldTieBreaker);
              final int effectiveScore = sumOfLevels + newTieBreaker;

              final Map<String, dynamic> scoreUpdate = {
                'regularScore': sumOfLevels,
                'score': effectiveScore,
                'totalScore': effectiveScore,
                'tieBreakerScore': newTieBreaker,
                'tie_breaker_score': newTieBreaker,
                'currentLevel': qLevel,
                'scoredQuestions': scoredQuestions,
                'updatedAt': FieldValue.serverTimestamp(),
              };
              if (!isTb) {
                scoreUpdate['level${qLevel}Score'] = newLevelScore;
                scoreUpdate['levelScores'] = mergedLevelScores;
              }
              if (isTb && tbRoundId.isNotEmpty) {
                final Map<String, dynamic> roundScores = {};
                if (scoreData['tieBreakerRoundScores'] is Map) {
                  (scoreData['tieBreakerRoundScores'] as Map).forEach((k, v) {
                    roundScores[k.toString()] = v;
                  });
                }
                roundScores[tbRoundId] = roundTbCount;
                scoreUpdate['tieBreakerRoundScores'] = roundScores;
              }

              transaction.set(scoreRef, scoreUpdate, SetOptions(merge: true));
            });
          } catch (e) {
            debugPrint("CONTEST APPROVAL SCORE UPDATE TRANSACTION ERROR: $e");
            // Fallback non-transactional increment (nested map so the key is
            // stored correctly - dot notation is not interpreted by set()).
            final fallbackUpdate = <String, dynamic>{
              'score': FieldValue.increment(pointsToAward),
              'totalScore': FieldValue.increment(pointsToAward),
              'scoredQuestions': {questionScoreKey: pointsToAward},
              'updatedAt': FieldValue.serverTimestamp(),
            };
            if (isTb) {
              fallbackUpdate['tieBreakerScore'] = FieldValue.increment(pointsToAward);
              fallbackUpdate['tie_breaker_score'] =
                  FieldValue.increment(pointsToAward);
              if (tbRoundId.isNotEmpty) {
                fallbackUpdate['tieBreakerRoundScores'] = {
                  tbRoundId: FieldValue.increment(pointsToAward),
                };
              }
            } else {
              fallbackUpdate['regularScore'] = FieldValue.increment(pointsToAward);
              fallbackUpdate['level${qLevel}Score'] = FieldValue.increment(pointsToAward);
              fallbackUpdate['levelScores'] = {
                'Level $qLevel': FieldValue.increment(pointsToAward),
              };
            }
            await scoreRef.set(fallbackUpdate, SetOptions(merge: true));
          }

          // Response doc must reflect the correct answer BEFORE the contest
          // request flips to approved so contestants never see a stale score.
          await respRef.set(respUpdate, SetOptions(merge: true));

          updateData['scoreApplied'] = true;
          updateData['awardedPoints'] = alreadyScored ? 0 : pointsToAward;
          if (alreadyScored) updateData['duplicateApproval'] = true;
          await request.reference.update(updateData);
          requestWritten = true;
        } else {
          await respRef.set(respUpdate, SetOptions(merge: true));
        }
      }

      if (!requestWritten) {
        await request.reference.update(updateData);
      }

      if (mounted) {
        _showMessage(
          approve
              ? 'Contest approved.'
              : 'Contest rejected.',
        );
      }
    } catch (e) {
      debugPrint('REVIEW CONTEST ERROR: $e');

      if (mounted) {
        _showMessage('Unable to review this contest.');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busyContestRequestIds.remove(requestId);
        });
      }
    }
  }

  Future<void> _continueAfterContestReview() async {
    if (_contestReviewQuestionIndex == null || _contestReviewBusy) {
      return;
    }

    final questionIndex = _contestReviewQuestionIndex!;

    final hasPending = await _hasPendingContestRequests(questionIndex);

    if (hasPending) {
      _showMessage(
        'Please review all contestant contest requests before continuing.',
      );
      return;
    }

    if (!mounted) return;

    setState(() {
      _contestReviewActive = false;
      _contestReviewQuestionIndex = null;
    });

    await _nextQuestion(
      ignoreContestReview: true,
      skipReadyCheck: _isTieBreakerActive,
    );
  }

  Widget _contestReviewCard() {
    if (!_contestReviewActive || _contestReviewQuestionIndex == null) {
      return const SizedBox.shrink();
    }

    final questionIndex = _contestReviewQuestionIndex!;
    final int reviewLevel = _getLevel(questionIndex);
    final int reviewWithinLevel = _getQuestionNumberWithinLevel(questionIndex);
    final int reviewDisplayNumber = _isTieBreakerActive
        ? (questionIndex + 1)
        : (reviewWithinLevel > 0 ? reviewWithinLevel : (questionIndex + 1));
    final String reviewQuestionLabel = _isTieBreakerActive
        ? 'TIE BREAKER - QUESTION $reviewDisplayNumber'
        : 'LEVEL $reviewLevel - QUESTION $reviewDisplayNumber';
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sessionRef.collection('join_requests').snapshots(),
      builder: (context, joinSnap) {
        final joinDocs = joinSnap.data?.docs ?? [];
        final Map<String, Map<String, dynamic>> joinByUid = {
          for (final j in joinDocs) j.id: j.data(),
        };

        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: sessionRef.collection('contest_requests').snapshots(),
          builder: (context, snapshot) {
            final docs = (snapshot.data?.docs ?? []).where((doc) {
              final data = doc.data();
              final questionNumber = data['questionNumber'];

              int? number;
              if (questionNumber is num) {
                number = questionNumber.toInt();
              } else {
                number = int.tryParse(questionNumber?.toString() ?? '');
              }

              final status = data['status']?.toString().toLowerCase() ?? '';

              return number == questionIndex + 1 &&
                  _contestMatchesCurrentMode(data) &&
                  (status == 'pending' ||
                      status == 'approved' ||
                      status == 'rejected' ||
                      status == 'declined' ||
                      status == 'invalid');
            }).toList();

            docs.sort((a, b) {
              final aCreated = a.data()['createdAt'];
              final bCreated = b.data()['createdAt'];

              if (aCreated is Timestamp && bCreated is Timestamp) {
                return aCreated.compareTo(bCreated);
              }

              return a.id.compareTo(b.id);
            });

            final pending = docs.where((doc) {
              return doc.data()['status']?.toString().toLowerCase() ==
                  'pending';
            }).length;

            return Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 20),
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: Colors.orange.shade200),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(
                          Icons.gavel_rounded,
                          color: Colors.orange,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          'CONTEST REVIEW — $reviewQuestionLabel',
                          style: const TextStyle(
                            color: darkBlue,
                            fontSize: 17,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    pending > 0
                        ? '$pending contestant contest request(s) need review.'
                        : 'All contest requests for this question have been reviewed.',
                    style: const TextStyle(color: Colors.black54, height: 1.35),
                  ),
                  const SizedBox(height: 14),
                  if (docs.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        'No contest requests were submitted.',
                        style: TextStyle(color: Colors.black54),
                      ),
                    )
                  else
                    ...docs.map((doc) {
                      final data = doc.data();
                      final uid =
                          (data['contestantUid'] ?? doc.id.split('_').first)
                              .toString();
                      final jData = joinByUid[uid];

                      final rawTeam =
                          (data['teamName'] ?? jData?['teamName'] ?? '')
                              .toString()
                              .trim();
                      final contestantType =
                          (data['contestantType'] ??
                                  jData?['contestantType'] ??
                                  '')
                              .toString()
                              .trim()
                              .toLowerCase();
                      final bool isTeam =
                          data['isTeam'] == true ||
                          contestantType == 'team' ||
                          jData?['isTeam'] == true ||
                          rawTeam.isNotEmpty;

                      final personalName =
                          (jData?['realName'] ??
                                  jData?['fullName'] ??
                                  jData?['displayName'] ??
                                  jData?['name'] ??
                                  data['realName'] ??
                                  data['contestantName'] ??
                                  data['displayName'] ??
                                  data['name'] ??
                                  data['email'] ??
                                  uid)
                              .toString()
                              .trim();

                      final teamName = rawTeam.isNotEmpty
                          ? rawTeam
                          : (isTeam ? personalName : '');
                      final displayName = isTeam
                          ? (teamName.isNotEmpty ? teamName : personalName)
                          : (personalName.isNotEmpty
                                ? personalName
                                : 'Contestant');

                      final rawMembers =
                          data['teamMembers'] ??
                          data['members'] ??
                          jData?['teamMembers'] ??
                          jData?['members'];
                      final List<String> teamMembers = [];
                      if (rawMembers is List) {
                        for (final m in rawMembers) {
                          final s = m is Map
                              ? (m['name'] ?? m['displayName'] ?? '')
                                    .toString()
                                    .trim()
                              : m.toString().trim();
                          if (s.isNotEmpty && !teamMembers.contains(s)) {
                            teamMembers.add(s);
                          }
                        }
                      }

                      final answer =
                          data['contestantAnswer']?.toString().trim() ?? '';
                      final expected =
                          data['expectedAnswer']?.toString().trim() ?? '';
                      final explanation =
                          data['explanation']?.toString().trim() ?? '';
                      final status =
                          data['status']?.toString().toLowerCase() ?? 'pending';

                      final isPending = status == 'pending';
                      final isApproved = status == 'approved';
                      final requestId = doc.id;
                      final bool isThisRequestBusy =
                          _busyContestRequestIds.contains(requestId);

                      return Container(
                        key: ValueKey('review_contest_$requestId'),
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: background,
                          borderRadius: BorderRadius.circular(15),
                          border: Border.all(
                            color: isPending
                                ? Colors.orange.shade200
                                : Colors.blue.shade100,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(
                                  isTeam
                                      ? Icons.groups_rounded
                                      : Icons.person_rounded,
                                  color: primaryBlue,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              displayName,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                                color: darkBlue,
                                                fontSize: 14,
                                              ),
                                            ),
                                          ),
                                          if (isTeam) ...[
                                            const SizedBox(width: 6),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: primaryBlue.withValues(
                                                  alpha: 0.10,
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: const Text(
                                                'TEAM',
                                                style: TextStyle(
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.bold,
                                                  color: primaryBlue,
                                                  letterSpacing: 0.5,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                      if (isTeam && teamMembers.isNotEmpty)
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 3,
                                          ),
                                          child: Text(
                                            'Members: ${teamMembers.join(', ')}',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: Colors.grey.shade600,
                                              fontWeight: FontWeight.w500,
                                            ),
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isPending
                                        ? Colors.orange.withValues(alpha: 0.10)
                                        : isApproved
                                        ? Colors.green.withValues(alpha: 0.10)
                                        : Colors.red.withValues(alpha: 0.10),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    isPending
                                        ? 'PENDING'
                                        : isApproved
                                        ? 'CHECKED'
                                        : 'REJECTED',
                                    style: TextStyle(
                                      color: isPending
                                          ? Colors.orange
                                          : isApproved
                                          ? Colors.green
                                          : Colors.red,
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              'Contestant Answer',
                              style: TextStyle(
                                color: Colors.grey.shade700,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              answer.isEmpty ? 'No answer provided.' : answer,
                              style: const TextStyle(
                                color: darkBlue,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 9),
                            Text(
                              'Expected Answer',
                              style: TextStyle(
                                color: Colors.grey.shade700,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              expected.isEmpty ? 'Not available.' : expected,
                              style: const TextStyle(color: darkBlue),
                            ),
                            const SizedBox(height: 9),
                            Text(
                              'Explanation',
                              style: TextStyle(
                                color: Colors.grey.shade700,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              explanation.isEmpty
                                  ? 'No explanation provided.'
                                  : explanation,
                              style: const TextStyle(
                                color: darkBlue,
                                height: 1.35,
                              ),
                            ),
                            if (isPending) ...[
                              const SizedBox(height: 13),
                              Row(
                                children: [
                                  Expanded(
                                    child: OutlinedButton.icon(
                                      onPressed: isThisRequestBusy
                                          ? null
                                          : () => _reviewContestRequest(
                                              request: doc,
                                              approve: false,
                                            ),
                                      icon: const Icon(Icons.close_rounded),
                                      label: const Text('REJECT'),
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.red,
                                        side: const BorderSide(
                                          color: Colors.red,
                                        ),
                                        disabledForegroundColor:
                                            Colors.red.withValues(alpha: 0.5),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 11,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: ElevatedButton.icon(
                                      onPressed: isThisRequestBusy
                                          ? null
                                          : () => _reviewContestRequest(
                                              request: doc,
                                              approve: true,
                                            ),
                                      icon: isThisRequestBusy
                                          ? const SizedBox(
                                              width: 16,
                                              height: 16,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Colors.white,
                                              ),
                                            )
                                          : const Icon(Icons.check_rounded),
                                      label: Text(
                                        isThisRequestBusy ? 'APPROVING...' : 'APPROVE',
                                      ),
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: Colors.green,
                                        foregroundColor: Colors.white,
                                        disabledBackgroundColor:
                                            Colors.green.withValues(alpha: 0.7),
                                        disabledForegroundColor: Colors.white,
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 11,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      );
                    }),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton.icon(
                      onPressed: pending == 0 && !_contestReviewBusy
                          ? _continueAfterContestReview
                          : null,
                      icon: const Icon(Icons.arrow_forward_rounded),
                      label: const Text(
                        'CONTINUE TO NEXT QUESTION',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryBlue,
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: Colors.grey.shade300,
                        disabledForegroundColor: Colors.grey.shade600,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(15),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ============================================================
  // LEVEL TIMER SETTINGS
  // Reads the timer configured by Admin in:
  // quiz_sessions/{quizCode}.levelSettings["Level X"].timerSeconds
  // ============================================================

  Future<int> _getLevelTimerSeconds(
    int level, {
    dynamic questionData,
  }) async {
    try {
      final quizDoc = await _getQuizSession();
      final data = quizDoc?.data() ?? _quizData ?? const <String, dynamic>{};
      if (quizDoc?.data() != null) {
        _quizData = quizDoc!.data();
      }
      final qMap = questionData is Map
          ? Map<String, dynamic>.from(questionData)
          : null;
      return ServerClockService.resolveConfiguredTimerSeconds(
        quizData: data,
        level: level,
        questionData: qMap,
        isTieBreaker: _isTieBreakerActive,
      );
    } catch (e) {
      debugPrint('GET LEVEL TIMER ERROR: $e');
      return 30;
    }
  }

  // ============================================================
  // NEXT QUESTION
  //
  // Detects the actual last selected question of the current level
  // and pauses there (level_pause) before the next level.
  // ============================================================

  Future<void> _nextQuestion({
    bool ignoreContestReview = false,
    bool skipReadyCheck = false,
    bool showLevelFinishedMessage = true,
  }) async {
    if (_totalQuestions == 0 || _isAdvancingQuestion || _isFinished) return;

    // Only one question transition may run at a time.
    _isAdvancingQuestion = true;
    _readyCheckTimer?.cancel();
    if (mounted) setState(() {});
    try {
      if (!ignoreContestReview) {
        final hasPendingContest = await _hasPendingContestRequests(
          _currentQuestion,
        );

        if (hasPendingContest) {
          _timer?.cancel();
          _readyCheckTimer?.cancel();

          await _updateSession({
            'status': 'contest_review',
            'timer': 0,
            'countdown': 0,
            'countdownActive': false,
            'readyCheckActive': false,
          });

          if (!mounted) return;

          setState(() {
            _status = 'contest_review';
            _isRunning = false;
            _contestReviewActive = true;
            _contestReviewQuestionIndex = _currentQuestion;
            _secondsLeft = 0;
          });

          return;
        }
      }

      if (_isTieBreakerActive) {
        // First evaluate & commit the current question's multi-way split
        // (e.g., 1st Place winner locks out; remaining tied contestants
        // continue to the next question for 2nd Place).
        final outcome = _computeCurrentQuestionTieBreakerOutcome(
          forceEvaluate: true,
        );
        if (outcome.allResolved) {
          await _clearContestReviewStatusIfNeeded();
          _showMessage(
            'All tie-breaker ranks are resolved! Tap END TIE BREAKER to finish.',
          );
          return;
        }

        // In tie-breaker mode, pick the next unused prepared TB question
        // instead of wrapping into level_pause or finishing the quiz.
        final int nextUnused =
            _findNextUnusedTieBreakerQuestionIndex(startAfter: _currentQuestion);
        if (nextUnused < 0) {
          await _clearContestReviewStatusIfNeeded();
          _showMessage(
            'All prepared tie-breaker questions have been used. Tap END TIE BREAKER to return to Final Tally and resolve remaining ties manually or keep shared.',
            isError: true,
          );
          return;
        }
        final int nextLevel = _getLevel(nextUnused);
        _timer?.cancel();
        _questionEndsAtMs = null;

        final Map<String, List<int>> existingHistories =
            CanonicalRankingService.parseSessionHistories(
              _quizData?['tieBreakerHistories'],
            );
        final Map<String, List<int>> nextHistories = {
          for (final e in existingHistories.entries)
            e.key: List<int>.from(e.value),
        };
        final Map<String, List<int>> roundStepHistories =
            CanonicalRankingService.parseSessionHistories(
              _quizData?['tieBreakerRoundStepHistories'],
            );
        final int lastCommittedQ =
            _asInt(_quizData?['tieBreakerLastCommittedQuestion']) ?? -1;

        if (lastCommittedQ != _currentQuestion &&
            outcome.didSplit &&
            outcome.stepVector.isNotEmpty) {
          final scoreById = <String, Map<String, dynamic>>{
            for (final d in _latestScoreDocs) d.id: d.data(),
          };
          outcome.stepVector.forEach((uid, bit) {
            final sData = scoreById[uid] ?? const <String, dynamic>{};
            final cur = nextHistories[uid] ??
                CanonicalRankingService.parseHistory(
                  sData['tieBreakerHistory'],
                  fallbackTieBreakerScore: 0,
                  fallbackWonTieBreaker: false,
                );
            nextHistories[uid] = [...cur, bit];
            final rPrev = roundStepHistories[uid] ?? <int>[];
            roundStepHistories[uid] = [...rPrev, bit];
          });
        }

        // Reset ready flags ONLY for remaining active contestants.
        try {
          final sessionRef = FirebaseFirestore.instance
              .collection('quiz_sessions')
              .doc(widget.quizCode);
          final resetBatch = FirebaseFirestore.instance.batch();
          for (final activeUid in outcome.remainingActiveUids) {
            resetBatch.set(
              sessionRef.collection('join_requests').doc(activeUid),
              {
                'tieBreakerReady': false,
                'resultConfirmed': false,
                'nextQuestionReady': false,
              },
              SetOptions(merge: true),
            );
            resetBatch.set(
              sessionRef.collection('scores').doc(activeUid),
              {
                'tieBreakerReady': false,
                'resultConfirmed': false,
                'nextQuestionReady': false,
              },
              SetOptions(merge: true),
            );
          }
          // Lock won rank on resolved contestants' score docs right away.
          outcome.newlyResolvedRanks.forEach((resolvedUid, rank) {
            resetBatch.set(
              sessionRef.collection('scores').doc(resolvedUid),
              {
                'tieBreakerWonRank': rank,
                if (nextHistories.containsKey(resolvedUid))
                  'tieBreakerHistory': nextHistories[resolvedUid],
                'updatedAt': FieldValue.serverTimestamp(),
              },
              SetOptions(merge: true),
            );
          });
          await resetBatch.commit();
        } catch (e) {
          debugPrint('RESET TIE BREAKER READY FLAGS ERROR: $e');
        }

        if (!mounted) return;
        setState(() {
          _isManuallyPaused = false;
          _pendingQuestionIndex = nextUnused;
          _pendingLevel = nextLevel;
          _tieBreakerLiveResolvedRanks = outcome.allResolvedRanks;
          _tieBreakerLiveResolvedWinners = outcome.allResolvedAsWinner;
          _tieBreakerLiveActiveUids = outcome.remainingActiveUids;
          _tieBreakerLiveTargetRank = outcome.nextTargetRank;
          _tieBreakerAllResolved = false;
          _tieBreakerBroken = false;
          _lastSyncedLiveStateSignature = '';
        });

        final tbTransitionFields = <String, dynamic>{
          'tieBreakerResolvedRanks': outcome.allResolvedRanks,
          'tieBreakerLiveResolvedRanks': outcome.allResolvedRanks,
          'tieBreakerResolvedWinners': outcome.allResolvedAsWinner,
          'tieBreakerLiveResolvedWinners': outcome.allResolvedAsWinner,
          'tieBreakerActiveUids': outcome.remainingActiveUids,
          'tieBreakerLiveActiveUids': outcome.remainingActiveUids,
          'tieBreakerCurrentTargetRank': outcome.nextTargetRank,
          'tieBreakerLiveTargetRank': outcome.nextTargetRank,
          'tieBreakerAllResolved': false,
          'tieBreakerLiveAllResolved': false,
          'tieBreakerLastCommittedQuestion': _currentQuestion,
          if (outcome.didSplit) ...{
            'tieBreakerHistories': nextHistories,
            'tieBreakerRoundStepHistories': roundStepHistories,
          },
        };

        if (skipReadyCheck) {
          // Commit the tie-breaker split atomically together with the fresh
          // synchronized 3-2-1-GO countdown so all continuing contestants
          // transition together without flashing an intermediate waiting state.
          await _startQuestionCountdown(
            questionIndex: nextUnused,
            level: nextLevel,
            extraSessionUpdates: tbTransitionFields,
          );
          return;
        }

        await _updateSession({
          'status': 'waiting',
          'timer': 0,
          'countdownStartServerMs': FieldValue.delete(),
          'questionStartServerMs': FieldValue.delete(),
          'questionEndsAtServerMs': FieldValue.delete(),
          'questionEndsAtMs': FieldValue.delete(),
          'pausedRemainingSeconds': FieldValue.delete(),
          'pausedRemainingMs': FieldValue.delete(),
          'countdown': 0,
          'countdownActive': false,
          'readyCheckActive': false,
          'manuallyPaused': false,
          'currentQuestion': nextUnused,
          'tieBreakerQuestionIndex': nextUnused,
          'currentQuestionId': _questions[nextUnused].id,
          'currentQuestionDocId': _questions[nextUnused].id,
          'currentLevel': nextLevel,
          ...tbTransitionFields,
        });

        if (!mounted) return;
        setState(() {
          _status = 'waiting';
          _isRunning = false;
          _secondsLeft = 0;
          _currentQuestion = nextUnused;
          _currentLevel = nextLevel;
          _pendingQuestionIndex = nextUnused;
          _pendingLevel = nextLevel;
        });

        await _openReadyCheck(questionIndex: nextUnused, level: nextLevel);
        return;
      }

      if (_currentQuestion < 0 || _currentQuestion >= _questions.length) {
        await _finishQuiz();
        return;
      }

      final currentLevel = _getLevel(_currentQuestion);

      final lastQuestionOfCurrentLevel = _getLastQuestionIndexForLevel(
        currentLevel,
      );

      // CURRENT LEVEL FINISHED
      if (lastQuestionOfCurrentLevel != null &&
          _currentQuestion >= lastQuestionOfCurrentLevel) {
        _timer?.cancel();

        // Auto-elimination disabled: The Quiz Master manually clicks
        // Proceed or Eliminate on the Final Ranking screen.

        final nextLevel = currentLevel + 1;

        final nextQuestion = _getFirstQuestionIndexForLevel(nextLevel);

        if (nextQuestion == null) {
          await _finishQuiz();
          return;
        }

        await _updateSession({
          'status': 'level_pause',
          'currentQuestion': _currentQuestion,
          'currentLevel': currentLevel,
          'timer': 0,
          'countdown': 0,
          'countdownActive': false,
          'readyCheckActive': false,
          'manuallyPaused': false,
        });

        if (!mounted) return;

        setState(() {
          _status = 'level_pause';
          _isRunning = false;
          _isManuallyPaused = false;
          _currentLevel = currentLevel;
          _secondsLeft = 0;
          _pendingQuestionIndex = nextQuestion;
          _pendingLevel = nextLevel;
        });

        if (showLevelFinishedMessage) {
          _showMessage(
            'Level $currentLevel finished. '
            'Press START LEVEL $nextLevel to continue.',
          );
        }

        return;
      }

      // NORMAL NEXT QUESTION
      // Start a fresh readiness round before each question transition.
      final next = _currentQuestion + 1;

      if (next >= _totalQuestions) {
        await _finishQuiz();
        return;
      }

      final nextLevel = _getLevel(next);

      _timer?.cancel();

      if (!mounted) return;

      setState(() {
        _isManuallyPaused = false;
        _pendingQuestionIndex = next;
        _pendingLevel = nextLevel;
      });

      final nextConfiguredTimer = await _getLevelTimerSeconds(
        nextLevel,
        questionData: next >= 0 && next < _questions.length
            ? (_questions[next].data() as Map<String, dynamic>?)
            : null,
      );

      // Switch back to waiting before opening a fresh readiness round.
      // The NEXT QUESTION flow stays in Quiz Control; the question countdown
      // starts only after every approved contestant is READY.
      await _updateSession({
        'status': 'waiting',
        'timer': 0,
        'countdown': 0,
        'countdownActive': false,
        'countdownStartServerMs': FieldValue.delete(),
        'questionStartServerMs': FieldValue.delete(),
        'questionEndsAtServerMs': FieldValue.delete(),
        'questionEndsAtMs': FieldValue.delete(),
        'readyCheckActive': false,
        'manuallyPaused': false,
        'currentQuestion': next,
        if (next >= 0 && next < _questions.length) ...{
          'currentQuestionId': _questions[next].id,
          'currentQuestionDocId': _questions[next].id,
        },
        'currentLevel': nextLevel,
      });

      if (!mounted) return;
      setState(() {
        _status = 'waiting';
        _isRunning = false;
        _secondsLeft = 0;
        _questionEndsAtMs = null;
        _configuredTimerSeconds = nextConfiguredTimer;
        _pendingQuestionIndex = next;
        _pendingLevel = nextLevel;
      });

      if (skipReadyCheck) {
        // Quiz Master explicitly chose to continue even if contestants have
        // not confirmed readiness. Start the synchronized countdown directly.
        await _startQuestionCountdown(questionIndex: next, level: nextLevel);
      } else {
        await _openReadyCheck(questionIndex: next, level: nextLevel);
      }
    } finally {
      _isAdvancingQuestion = false;
      if (mounted) setState(() {});
    }
  }

  // ============================================================
  // FINISH QUIZ
  // ============================================================

  Future<void> _finishQuiz() async {
    if (_isFinishingQuiz) return;
    _isFinishingQuiz = true;
    _timer?.cancel();
    _readyCheckTimer?.cancel();

    try {
      final quizDoc = await _getQuizSession();

      if (quizDoc == null) {
        _showMessage('Quiz session not found.', isError: true);
        return;
      }

      final quizRef = quizDoc.reference;

      final data = quizDoc.data() ?? {};

      final String quizTitle =
          data['title']?.toString().trim().isNotEmpty == true
          ? data['title'].toString().trim()
          : 'Quiz';

      final existingOfficial = CanonicalRankingService.parseOfficialRanks(
        data['officialFinalRanks'] ?? data['officialRanks'],
      );
      final bool alreadyPublishedCanonical =
          data['publishedWinners'] == true && existingOfficial.isNotEmpty;

      // Keep session control fields finished immediately without publishing
      // winners prematurely before officialFinalRanks are computed & attached.
      await quizRef.update({
        'status': 'finished',
        'isFinished': true,
        'countdownActive': false,
        'readyCheckActive': false,
        'manuallyPaused': false,
        'currentQuestion': _currentQuestion,
        'currentLevel': _getLevel(_currentQuestion),
        'finishedAt': FieldValue.serverTimestamp(),
        'timer': 0,
      });

      // Compute canonical final rankings ONLY if Winners have not already been
      // published by FinalTallyScreen._executeFinishQuiz (which writes exact
      // bracket-scoped / shared officialFinalRanks).
      try {
        if (!alreadyPublishedCanonical) {
          final scoresSnap = await quizRef.collection('scores').get();
          final requestsSnap = await quizRef.collection('join_requests').get();
          final sessionHistories = CanonicalRankingService.parseSessionHistories(
            data['tieBreakerHistories'],
          );
          final sharedBrackets = CanonicalRankingService.parseSharedBrackets(
            data['sharedTieBrackets'],
          );
          final scoreById = {for (final d in scoresSnap.docs) d.id: d.data()};
          final reqById = {for (final d in requestsSnap.docs) d.id: d.data()};
          final allUids = <String>{...scoreById.keys, ...reqById.keys};

          final inputs = <CanonicalRankInput>[];
          for (final uid in allUids) {
            final sData = scoreById[uid] ?? const <String, dynamic>{};
            final rData = reqById[uid] ?? const <String, dynamic>{};
            final rStatus = (rData['status'] ?? '').toString().trim().toLowerCase();
            if (rStatus == 'pending' ||
                rStatus == 'rejected' ||
                rStatus == 'denied' ||
                rStatus == 'declined' ||
                rStatus == 'left') {
              continue;
            }
            final breakdown = _getContestantScoreBreakdown(sData, uid: uid);
            final bool isElim = sData['eliminated'] == true ||
                sData['isEliminated'] == true ||
                sData['status']?.toString().toLowerCase() == 'eliminated' ||
                rData['eliminated'] == true ||
                rData['isEliminated'] == true ||
                rStatus == 'eliminated';
            final history = sessionHistories[uid] ??
                CanonicalRankingService.parseHistory(
                  sData['tieBreakerHistory'],
                  fallbackTieBreakerScore: breakdown.tieBreakerScore,
                  fallbackWonTieBreaker: sData['tieBreakerWon'] == true,
                );
            final displayName = CanonicalRankingService.resolveDisplayName(
              uid: uid,
              scoreData: sData,
              joinData: rData,
            );
            inputs.add(
              CanonicalRankInput(
                uid: uid,
                name: displayName,
                regularScore: breakdown.regularScore,
                isEliminated: isElim,
                tieBreakerScore: breakdown.tieBreakerScore,
                tieBreakerHistory: history,
              ),
            );
          }

          final ranked = CanonicalRankingService.computeRankings(
            inputs,
            sharedTieBrackets: sharedBrackets,
          );
          final ranksByUid = <String, int>{
            for (final r in ranked) r.uid: r.rank,
          };
          final regularScoresByUid = <String, int>{
            for (final r in ranked) r.uid: r.regularScore,
          };
          final tbScoresByUid = <String, int>{
            for (final r in ranked) r.uid: r.tieBreakerScore,
          };
          final overallScoresByUid = <String, int>{
            for (final r in ranked) r.uid: r.regularScore + r.tieBreakerScore,
          };

          if (ranked.isNotEmpty) {
            final batch = FirebaseFirestore.instance.batch();
            for (final req in requestsSnap.docs) {
              if (!ranksByUid.containsKey(req.id)) continue;
              final int assignedRank = ranksByUid[req.id]!;
              final int regScore = regularScoresByUid[req.id] ?? 0;
              final int tbScore = tbScoresByUid[req.id] ?? 0;
              final int overallScore = overallScoresByUid[req.id] ?? regScore;
              batch.set(req.reference, {
                'quizFinished': true,
                'quizEnded': true,
                'finalRank': assignedRank,
                'rank': assignedRank,
                'levelRank': assignedRank,
                'currentRank': assignedRank,
                'finalScore': overallScore,
                'regularScore': regScore,
                'tieBreakerScore': tbScore,
                'score': overallScore,
                'totalScore': overallScore,
                'rankUpdatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
            }
            for (final doc in scoresSnap.docs) {
              if (!ranksByUid.containsKey(doc.id)) continue;
              final int assignedRank = ranksByUid[doc.id]!;
              final int regScore = regularScoresByUid[doc.id] ?? 0;
              final int tbScore = tbScoresByUid[doc.id] ?? 0;
              final int overallScore = overallScoresByUid[doc.id] ?? regScore;
              batch.set(doc.reference, {
                'finalRank': assignedRank,
                'rank': assignedRank,
                'levelRank': assignedRank,
                'currentRank': assignedRank,
                'finalScore': overallScore,
                'regularScore': regScore,
                'tieBreakerScore': tbScore,
                'tie_breaker_score': tbScore,
                'score': overallScore,
                'totalScore': overallScore,
              }, SetOptions(merge: true));
            }
            batch.set(quizRef, {
              'officialFinalRanks': ranksByUid,
              'officialRanks': ranksByUid,
              'officialFinalScores': overallScoresByUid,
              'officialRegularScores': regularScoresByUid,
              'officialTieBreakerScores': tbScoresByUid,
              'publishedWinners': true,
              'publishedWinnersAt': FieldValue.serverTimestamp(),
              'publishedWinnersToken': DateTime.now().millisecondsSinceEpoch,
            }, SetOptions(merge: true));
            await batch.commit();
          } else {
            await quizRef.set({
              'publishedWinners': true,
              'publishedWinnersAt': FieldValue.serverTimestamp(),
              'publishedWinnersToken': DateTime.now().millisecondsSinceEpoch,
            }, SetOptions(merge: true));
          }
        }
      } catch (e) {
        debugPrint('UPDATE FINAL RANKS ON FINISH ERROR: $e');
        if (!alreadyPublishedCanonical) {
          await quizRef.set({
            'publishedWinners': true,
            'publishedWinnersAt': FieldValue.serverTimestamp(),
            'publishedWinnersToken': DateTime.now().millisecondsSinceEpoch,
          }, SetOptions(merge: true)).catchError((_) {});
        }
      }

      try {
        await FirebaseFirestore.instance.collection('notifications').add({
          'type': 'quiz_ended',
          'title': 'Quiz Ended',
          'message': '$quizTitle has ended.',
          'quizCode': widget.quizCode,
          'quizTitle': quizTitle,
          'createdAt': FieldValue.serverTimestamp(),
          'isRead': false,
        });
      } catch (e) {
        debugPrint('NOTIFICATION ADD ERROR: $e');
      }

      await QuizMasterNavPersistence.savePage(
        'ranking',
        quizCode: widget.quizCode,
        rankingLevel: _currentLevel,
        rankingIsFinal: true,
      );

      if (!mounted) return;

      setState(() {
        _status = 'finished';
        _isRunning = false;
        _isFinished = true;
        _isManuallyPaused = false;
        _secondsLeft = 0;
        _quizData = {...?_quizData, 'status': 'finished', 'isFinished': true};
      });

      _showMessage('Quiz finished.', isSuccess: true);
    } catch (e) {
      debugPrint('FINISH QUIZ ERROR: $e');
      _showMessage('Unable to finish quiz.', isError: true);
    } finally {
      _isFinishingQuiz = false;
    }
  }

  // ============================================================
  // FIRESTORE UPDATE
  // ============================================================

  Future<void> _updateSession(Map<String, dynamic> data) async {
    final quizDoc = await _getQuizSession();

    if (quizDoc == null) return;

    await quizDoc.reference.update(data);
  }

  /// If the session is still flagged as `contest_review` (e.g. the Quiz Master
  /// returned early from a tie-breaker transition), restore it to a finished
  /// question state so contestants are never stuck on the review screen.
  Future<void> _clearContestReviewStatusIfNeeded() async {
    final latestStatus =
        (_quizData?['status'] ?? _status).toString().toLowerCase();
    if (_status != 'contest_review' && latestStatus != 'contest_review') {
      return;
    }
    try {
      await _updateSession({
        'status': 'active',
        'timer': 0,
        'countdown': 0,
        'countdownActive': false,
      });
      if (mounted) {
        setState(() {
          _status = 'active';
          _isRunning = false;
          _secondsLeft = 0;
        });
      }
    } catch (e) {
      debugPrint('CLEAR CONTEST REVIEW STATUS ERROR: $e');
    }
  }

  // ============================================================
  // MESSAGE
  // ============================================================

  void _showMessage(
    String message, {
    bool isError = false,
    bool isSuccess = false,
    bool isWarning = false,
  }) {
    if (!mounted) return;

    showQuizMasterTopNotification(
      context,
      message,
      isError: isError,
      isSuccess: isSuccess,
      isWarning: isWarning,
    );
  }

  // ============================================================
  // OPEN FINAL TALLY (TABLE FORM WITH CONTESTANT STATS & TIE BREAKER)
  // ============================================================

  Future<void> _openFinalTally({bool isFinal = false}) async {
    if (!mounted || _finalRankingOpening) return;

    _finalRankingOpening = true;
    try {
      await Navigator.of(context).push<void>(
        PageRouteBuilder<void>(
          pageBuilder: (_, _, _) => FinalTallyScreen(
            quizCode: widget.quizCode,
            level: _currentLevel,
            isFinal: isFinal,
            onFinishQuiz: () async {
              await _finishQuiz();
            },
            onProceedToNextLevel: () async {},
          ),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        ),
      );
      if (mounted) {
        await _rememberQuizControlPage();
      }
    } finally {
      _finalRankingOpening = false;
    }
  }

  // ============================================================
  // OPEN PARTIAL RANKING & ELIMINATION SCREEN
  // ============================================================

  Future<void> _openFinalRanking({bool isFinal = false}) async {
    if (!mounted || _finalRankingOpening) return;

    _finalRankingOpening = true;
    try {
      await Navigator.of(context).push<void>(
        PageRouteBuilder<void>(
          pageBuilder: (_, _, _) => FinalRankingScreen(
            quizCode: widget.quizCode,
            level: _currentLevel,
            isFinal: isFinal,
            onStartNextLevel: isFinal
                ? null
                : () async {
                    // Keep the result route visible until _startNextLevel replaces it
                    // with Contestant Readiness. This avoids flashing the dashboard.
                    if (!mounted) return;
                    _replaceFinalRankingWithReadiness = true;
                    await _startNextLevel();
                  },
          ),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        ),
      );
      if (mounted) {
        await _rememberQuizControlPage();
      }
    } finally {
      _finalRankingOpening = false;
    }
  }

  // ============================================================
  // FORMAT TIMER
  // ============================================================

  String _formatTimer(int seconds) {
    final minutes = seconds ~/ 60;
    final secs = seconds % 60;

    return '${minutes.toString().padLeft(2, '0')}:'
        '${secs.toString().padLeft(2, '0')}';
  }

  // ============================================================
  // GET CURRENT QUESTION
  // ============================================================

  // Total questions assigned to the currently selected level by Admin.
  int get _currentLevelQuestionCount {
    return _questions
        .where((question) => _getQuestionLevel(question) == _currentLevel)
        .length;
  }

  String get _questionText {
    if (_questions.isEmpty ||
        _currentQuestion < 0 ||
        _currentQuestion >= _questions.length) {
      return 'No question available.';
    }

    final data = _questions[_currentQuestion].data() as Map<String, dynamic>;

    return data['question']?.toString() ?? 'No question text.';
  }

  // ============================================================
  // GET CURRENT QUESTION TYPE
  // ============================================================

  String get _questionType {
    if (_questions.isEmpty ||
        _currentQuestion < 0 ||
        _currentQuestion >= _questions.length) {
      return 'Multiple Choice';
    }

    final data = _questions[_currentQuestion].data() as Map<String, dynamic>;

    return data['questionType']?.toString() ?? 'Multiple Choice';
  }

  String get _correctAnswerText {
    if (_questions.isEmpty ||
        _currentQuestion < 0 ||
        _currentQuestion >= _questions.length) {
      return 'No answer available.';
    }

    final data = _questions[_currentQuestion].data() as Map<String, dynamic>;
    final qType = (data['questionType'] ?? data['type'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    if (qType == 'identification') {
      final all = <String>[];
      final seen = <String>{};
      void addVal(dynamic v) {
        if (v == null) return;
        if (v is List) {
          for (final item in v) {
            addVal(item);
          }
          return;
        }
        final t = v.toString().trim();
        if (t.isNotEmpty && seen.add(t)) {
          all.add(t);
        }
      }

      addVal(data['correctAnswers']);
      addVal(data['acceptedAnswers']);
      addVal(data['correctAnswer']);
      addVal(data['answer']);
      if (all.isNotEmpty) {
        return all.join(' / ');
      }
    }

    if (qType.contains('fill')) {
      final rawFill = (data['correctAnswer'] ?? data['answer'] ?? '')
          .toString()
          .trim();
      final upper = rawFill.toUpperCase();
      if (['A', 'B', 'C', 'D'].contains(upper)) {
        final opt = (data['option$upper'] ?? data['option_${upper.toLowerCase()}'])
            ?.toString()
            .trim();
        if (opt != null && opt.isNotEmpty) return opt;
      }
      if (rawFill.isNotEmpty) return rawFill;
      final list = data['correctAnswers'] ?? data['acceptedAnswers'];
      if (list is List && list.isNotEmpty) {
        final first = list.first.toString().trim();
        if (first.isNotEmpty) return first;
      }
    }

    final value =
        data['correctAnswer'] ?? data['correctAnswers'] ?? data['answer'];

    if (value == null) return 'No answer available.';

    String clean(dynamic item) => item?.toString().trim() ?? '';

    // Resolve a stored option letter (A/B/C/D) to the actual option text.
    // Question documents can store choices as a list, a map, or separate fields.
    String optionText(String letter) {
      final upper = letter.trim().toUpperCase();
      if (!RegExp(r'^[A-Z]$').hasMatch(upper)) return '';

      final index = upper.codeUnitAt(0) - 'A'.codeUnitAt(0);

      for (final key in ['options', 'choices', 'answers', 'answerOptions']) {
        final options = data[key];

        if (options is List && index >= 0 && index < options.length) {
          final item = options[index];
          if (item is Map) {
            final text = clean(
              item['text'] ?? item['label'] ?? item['answer'] ?? item['value'],
            );
            if (text.isNotEmpty) return text;
          } else {
            final text = clean(item);
            if (text.isNotEmpty) return text;
          }
        }

        if (options is Map) {
          final item = options[upper] ?? options[upper.toLowerCase()];
          if (item != null) {
            if (item is Map) {
              final text = clean(
                item['text'] ??
                    item['label'] ??
                    item['answer'] ??
                    item['value'],
              );
              if (text.isNotEmpty) return text;
            } else {
              final text = clean(item);
              if (text.isNotEmpty) return text;
            }
          }
        }
      }

      final number = index + 1;
      final candidateKeys = [
        'option$upper',
        'option_${upper.toLowerCase()}',
        'choice$upper',
        'choice_${upper.toLowerCase()}',
        'answer$upper',
        'answer_${upper.toLowerCase()}',
        'option$number',
        'choice$number',
        'answer$number',
        upper,
        upper.toLowerCase(),
      ];

      for (final key in candidateKeys) {
        final text = clean(data[key]);
        if (text.isNotEmpty) return text;
      }

      return '';
    }

    if (value is List) {
      return value
          .map((item) {
            final raw = clean(item);
            final resolved = optionText(raw);
            return resolved.isNotEmpty ? resolved : raw;
          })
          .where((item) => item.isNotEmpty)
          .join(', ');
    }

    final answer = clean(value);
    if (answer.isEmpty) return 'No answer available.';

    final resolved = optionText(answer);
    return resolved.isNotEmpty ? resolved : answer;
  }

  // ============================================================
  // READY CHECK UI
  // ============================================================

  Future<void> _openReadyCheck({
    bool levelStart = false,
    int? questionIndex,
    int? level,
  }) async {
    if (_isFinished) return;

    // This method is called only when the Quiz Master explicitly presses
    // the Ready Check control. Start a fresh check here even if Firestore
    // contains a stale readyCheckActive=true value from an earlier attempt.
    // This also resets each approved contestant's readiness for this check.
    await _startReadyCheck(
      questionIndex: questionIndex,
      level: level,
      levelStart: levelStart,
    );

    if (!mounted) return;

    // If no approved contestants or no valid question is available,
    // _startReadyCheck shows a message and leaves the check inactive.
    if (!_readyCheckActive) return;

    // Keep the readiness list in a popup. For the initial event check,
    // the next action opens a level-specific readiness check. For a level
    // check, the level starts only after all approved participants are ready.
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) {
        return Dialog(
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(22),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 650),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .doc(widget.quizCode)
                    .collection('join_requests')
                    .where('status', isEqualTo: 'approved')
                    .snapshots(),
                builder: (context, snapshot) {
                  final docs = snapshot.data?.docs ?? [];
                  final readyCount = docs
                      .where((doc) => doc.data()['ready'] == true)
                      .length;
                  final allReady = docs.isNotEmpty && readyCount == docs.length;

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              color: primaryBlue.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: const Icon(
                              Icons.groups_rounded,
                              color: primaryBlue,
                              size: 26,
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text(
                              'CONTESTANT STATUS',
                              style: TextStyle(
                                color: darkBlue,
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Close',
                            onPressed: () => Navigator.pop(dialogContext),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          allReady
                              ? 'All contestants are ready. You can start the quiz.'
                              : 'Waiting for all approved contestants to confirm.',
                          style: const TextStyle(
                            color: Colors.black54,
                            height: 1.35,
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: _readyCheckSecondsLeft > 0
                              ? Colors.orange.withValues(alpha: 0.10)
                              : Colors.green.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.timer_outlined,
                              color: _readyCheckSecondsLeft > 0
                                  ? Colors.orange
                                  : Colors.green,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _readyCheckSecondsLeft > 0
                                    ? 'Readiness confirmation ends in $_readyCheckSecondsLeft seconds.'
                                    : 'Readiness confirmation period has ended.',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  color: darkBlue,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: allReady
                              ? Colors.green.withValues(alpha: 0.08)
                              : background,
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              allReady
                                  ? Icons.check_circle_rounded
                                  : Icons.hourglass_top_rounded,
                              color: allReady ? Colors.green : Colors.orange,
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                '$readyCount / ${docs.length} CONTESTANTS READY',
                                style: TextStyle(
                                  color: allReady ? Colors.green : darkBlue,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Flexible(
                        child: docs.isEmpty
                            ? const Center(
                                child: Padding(
                                  padding: EdgeInsets.all(24),
                                  child: Text(
                                    'No approved contestants found. Approve contestants in the Waiting Room first.',
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                shrinkWrap: true,
                                itemCount: docs.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 7),
                                itemBuilder: (context, index) {
                                  final doc = docs[index];
                                  final data = doc.data();
                                  final ready = data['ready'] == true;
                                  final name =
                                      (data['displayName'] ??
                                              data['name'] ??
                                              data['email'] ??
                                              doc.id)
                                          .toString();

                                  return Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 10,
                                    ),
                                    decoration: BoxDecoration(
                                      border: Border.all(
                                        color: ready
                                            ? Colors.green.shade100
                                            : Colors.orange.shade100,
                                      ),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          ready
                                              ? Icons.check_circle_rounded
                                              : Icons.hourglass_empty_rounded,
                                          color: ready
                                              ? Colors.green
                                              : Colors.orange,
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(
                                            name,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          ready ? 'READY' : 'WAITING',
                                          style: TextStyle(
                                            color: ready
                                                ? Colors.green
                                                : Colors.orange,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        height: 50,
                        child: ElevatedButton.icon(
                          onPressed: allReady
                              ? () async {
                                  // Do not proceed before the readiness
                                  // countdown has expired.
                                  if (_readyCheckSecondsLeft > 0) {
                                    _showMessage(
                                      'Please wait until the readiness countdown ends.',
                                    );
                                    return;
                                  }

                                  // Re-check Firestore directly before proceeding.
                                  // The StreamBuilder can briefly display a stale snapshot.
                                  final everyoneReady =
                                      await _allApprovedContestantsReady();
                                  if (!everyoneReady) {
                                    _showMessage(
                                      'Not all approved contestants are READY yet.',
                                    );
                                    return;
                                  }

                                  if (!dialogContext.mounted) return;
                                  Navigator.pop(dialogContext);

                                  if (levelStart || questionIndex != null) {
                                    final targetQuestion =
                                        questionIndex ??
                                        _pendingQuestionIndex ??
                                        _getFirstQuestionIndexForLevel(
                                          level ?? _pendingLevel ?? 1,
                                        );
                                    final targetLevel =
                                        level ??
                                        _pendingLevel ??
                                        (targetQuestion == null
                                            ? 1
                                            : _getLevel(targetQuestion));

                                    if (targetQuestion != null) {
                                      // START LEVEL 1 / START LEVEL 2 from the
                                      // readiness page only announces preparation.
                                      // The separate Quiz Control START button is
                                      // the sole trigger for the synchronized countdown.
                                      final latestQuizDoc =
                                          await _getQuizSession();
                                      if (latestQuizDoc == null) {
                                        _showMessage('Quiz session not found.');
                                        return;
                                      }
                                      await _resetReadyCheck();
                                      await latestQuizDoc.reference.update({
                                        'status': 'waiting',
                                        'eventStatus': 'preparing_to_begin',
                                        'preparedLevel': targetLevel,
                                        'preparationStartedAt':
                                            FieldValue.serverTimestamp(),
                                        // Refresh the explicit level-start marker
                                        // for the contestant Waiting Room listener.
                                        'levelStartedAt':
                                            FieldValue.serverTimestamp(),
                                        'readyCheckActive': false,
                                        'readyCheckType': 'level',
                                        'currentQuestion': targetQuestion,
                                        'currentLevel': targetLevel,
                                        'countdownActive': false,
                                        'countdown': 0,
                                        'timer': 0,
                                      });
                                      if (!mounted) return;
                                      setState(() {
                                        _levelPreparedForStart = true;
                                        _status = 'waiting';
                                        _isRunning = false;
                                        _readyCheckActive = false;
                                        _currentQuestion = targetQuestion;
                                        _currentLevel = targetLevel;
                                        _pendingQuestionIndex = targetQuestion;
                                        _pendingLevel = targetLevel;
                                        _countdown = 0;
                                        _secondsLeft = 0;
                                      });
                                    }
                                  } else {
                                    // Initial event readiness completed:
                                    // start the Level 1 readiness round.
                                    final firstQuestion =
                                        _getFirstQuestionIndexForLevel(1);
                                    if (firstQuestion == null) {
                                      _showMessage(
                                        'No Level 1 questions were selected.',
                                      );
                                      return;
                                    }
                                    await _openReadyCheck(
                                      levelStart: true,
                                      questionIndex: firstQuestion,
                                      level: 1,
                                    );
                                  }
                                }
                              : null,
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(
                            levelStart
                                ? 'START LEVEL ${level ?? _pendingLevel ?? 1}'
                                : questionIndex != null
                                ? 'START QUESTION ${questionIndex + 1}'
                                : 'START LEVEL 1',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryBlue,
                            foregroundColor: Colors.white,
                            disabledBackgroundColor: Colors.grey.shade300,
                            disabledForegroundColor: Colors.grey.shade600,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _contestantReadinessCard() {
    if ((!_readyCheckActive && _status != 'waiting') || _isFinished) {
      return const SizedBox.shrink();
    }

    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sessionRef.collection('join_requests').snapshots(),
      builder: (context, requestsSnapshot) {
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: sessionRef.collection('scores').snapshots(),
          builder: (context, scoresSnapshot) {
            final rawRequests = requestsSnapshot.data?.docs ?? [];
            final scoreDocs = scoresSnapshot.data?.docs ?? [];

            final eliminatedScoreIds = <String>{
              for (final s in scoreDocs)
                if (s.data()['eliminated'] == true ||
                    s.data()['isEliminated'] == true ||
                    s.data()['status']?.toString().toLowerCase() ==
                        'eliminated')
                  s.id,
            };

            final isTB = _isTieBreakerActive;
            final rawTiedUids = _quizData?['tieBreakerContestantUids'];
            final tiedUids = rawTiedUids is List
                ? rawTiedUids.map((e) => e.toString()).toSet()
                : <String>{};

            final docs = rawRequests.where((doc) {
              if (isTB && !tiedUids.contains(doc.id)) {
                return false;
              }
              final data = doc.data();
              final status = (data['status'] ?? '')
                  .toString()
                  .trim()
                  .toLowerCase();
              if (status != 'approved' &&
                  status != 'proceeding' &&
                  status.isNotEmpty) {
                return false;
              }
              return !_isDocEliminated(doc, eliminatedScoreIds);
            }).toList();

            final readyCount = docs
                .where((doc) => doc.data()['ready'] == true)
                .length;
            final allReady = docs.isNotEmpty && readyCount == docs.length;

            return Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: allReady
                      ? Colors.green.shade200
                      : Colors.blue.shade100,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: allReady
                              ? Colors.green.withValues(alpha: 0.10)
                              : primaryBlue.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          allReady
                              ? Icons.check_circle_rounded
                              : Icons.people_alt_rounded,
                          color: allReady ? Colors.green : primaryBlue,
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'CONTESTANT READINESS',
                          style: TextStyle(
                            color: darkBlue,
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    allReady
                        ? (_currentQuestion == 0
                              ? 'All contestants are ready. Use START in Quiz Controls to begin.'
                              : 'All contestants are ready. Use the Quiz Controls to continue.')
                        : (_currentQuestion == 0
                              ? 'Waiting for contestants to confirm they are ready.'
                              : 'Waiting for contestants to confirm they are ready. The quiz controls will proceed when everyone is READY.'),
                    style: const TextStyle(color: Colors.black54, fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: allReady
                          ? Colors.green.withValues(alpha: 0.08)
                          : background,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          allReady
                              ? Icons.play_circle_fill_rounded
                              : Icons.hourglass_empty_rounded,
                          color: allReady ? Colors.green : Colors.orange,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '$readyCount / ${docs.length} CONTESTANTS READY',
                          style: TextStyle(
                            color: allReady ? Colors.green : darkBlue,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  ...docs.map((doc) {
                    final data = doc.data();
                    final ready = data['ready'] == true;
                    final name =
                        (data['displayName'] ??
                                data['name'] ??
                                data['email'] ??
                                doc.id)
                            .toString();

                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: [
                          Icon(
                            ready
                                ? Icons.check_circle_rounded
                                : Icons.hourglass_empty_rounded,
                            color: ready ? Colors.green : Colors.orange,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            ready ? 'READY' : 'WAITING',
                            style: TextStyle(
                              color: ready ? Colors.green : Colors.orange,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                  // This card is status-only. START is handled in Quiz Controls.
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ============================================================
  // LIVE CONTEST REQUESTS
  //
  // Shows pending contest requests for the CURRENT question in real
  // time (while the quiz is running or paused), each with
  // REJECT / APPROVE buttons.
  // ============================================================

  Widget _liveContestRequestsCard() {
    if (_isFinished || _contestReviewActive || _questions.isEmpty) {
      return const SizedBox.shrink();
    }

    final questionNumber = _currentQuestion + 1;
    final int currentLevel = _getLevel(_currentQuestion);
    final int withinLevelNum = _getQuestionNumberWithinLevel(_currentQuestion);
    final int displayQuestionNumber = _isTieBreakerActive
        ? questionNumber
        : (withinLevelNum > 0 ? withinLevelNum : questionNumber);
    final String questionLabel = _isTieBreakerActive
        ? 'Tie Breaker - Question $displayQuestionNumber'
        : 'Level $currentLevel - Question $displayQuestionNumber';
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sessionRef.collection('join_requests').snapshots(),
      builder: (context, joinSnap) {
        final joinDocs = joinSnap.data?.docs ?? [];
        final Map<String, Map<String, dynamic>> joinByUid = {
          for (final j in joinDocs) j.id: j.data(),
        };

        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: sessionRef.collection('contest_requests').snapshots(),
          builder: (context, snapshot) {
            final docs = (snapshot.data?.docs ?? []).where((doc) {
              final data = doc.data();
              final raw = data['questionNumber'];

              final number = raw is num
                  ? raw.toInt()
                  : int.tryParse(raw?.toString() ?? '');

              final status = data['status']?.toString().toLowerCase() ?? '';

              return number == questionNumber && status == 'pending';
            }).toList();

            docs.sort((a, b) {
              final aCreated = a.data()['createdAt'];
              final bCreated = b.data()['createdAt'];

              if (aCreated is Timestamp && bCreated is Timestamp) {
                return aCreated.compareTo(bCreated);
              }

              return a.id.compareTo(b.id);
            });

            // No contest: still show the card with a message.
            if (docs.isEmpty) {
              return Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 14),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.blue.shade100),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: Colors.grey.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.gavel_rounded,
                        color: Colors.grey,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'CONTEST REQUESTS',
                            style: TextStyle(
                              color: darkBlue,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'No contest for $questionLabel.',
                            style: const TextStyle(
                              color: Colors.black54,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }

            return Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: Colors.orange.shade200),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(
                          Icons.gavel_rounded,
                          color: Colors.orange,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'CONTEST REQUESTS (${docs.length})',
                          style: const TextStyle(
                            color: darkBlue,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '$questionLabel — a contestant is contesting.',
                    style: const TextStyle(color: Colors.black54, fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  ...docs.map((doc) {
                    final data = doc.data();
                    final uid =
                        (data['contestantUid'] ?? doc.id.split('_').first)
                            .toString();
                    final jData = joinByUid[uid];

                    final rawTeam =
                        (data['teamName'] ?? jData?['teamName'] ?? '')
                            .toString()
                            .trim();
                    final contestantType =
                        (data['contestantType'] ??
                                jData?['contestantType'] ??
                                '')
                            .toString()
                            .trim()
                            .toLowerCase();
                    final bool isTeam =
                        data['isTeam'] == true ||
                        contestantType == 'team' ||
                        jData?['isTeam'] == true ||
                        rawTeam.isNotEmpty;

                    final personalName =
                        (jData?['realName'] ??
                                jData?['fullName'] ??
                                jData?['displayName'] ??
                                jData?['name'] ??
                                data['realName'] ??
                                data['contestantName'] ??
                                data['displayName'] ??
                                data['name'] ??
                                data['email'] ??
                                uid)
                            .toString()
                            .trim();

                    final teamName = rawTeam.isNotEmpty
                        ? rawTeam
                        : (isTeam ? personalName : '');
                    final displayName = isTeam
                        ? (teamName.isNotEmpty ? teamName : personalName)
                        : (personalName.isNotEmpty
                              ? personalName
                              : 'Contestant');

                    final rawMembers =
                        data['teamMembers'] ??
                        data['members'] ??
                        jData?['teamMembers'] ??
                        jData?['members'];
                    final List<String> teamMembers = [];
                    if (rawMembers is List) {
                      for (final m in rawMembers) {
                        final s = m is Map
                            ? (m['name'] ?? m['displayName'] ?? '')
                                  .toString()
                                  .trim()
                            : m.toString().trim();
                        if (s.isNotEmpty && !teamMembers.contains(s)) {
                          teamMembers.add(s);
                        }
                      }
                    }

                    final answer =
                        data['contestantAnswer']?.toString().trim() ?? '';
                    final expected =
                        data['expectedAnswer']?.toString().trim() ?? '';
                    final explanation =
                        data['explanation']?.toString().trim() ?? '';
                    final requestId = doc.id;
                    final bool isThisRequestBusy =
                        _busyContestRequestIds.contains(requestId);

                    return Container(
                      key: ValueKey('live_contest_$requestId'),
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: background,
                        borderRadius: BorderRadius.circular(15),
                        border: Border.all(color: Colors.orange.shade200),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                isTeam
                                    ? Icons.groups_rounded
                                    : Icons.person_rounded,
                                color: primaryBlue,
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            displayName,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              color: darkBlue,
                                              fontSize: 14,
                                            ),
                                          ),
                                        ),
                                        if (isTeam) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: primaryBlue.withValues(
                                                alpha: 0.10,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                            ),
                                            child: const Text(
                                              'TEAM',
                                              style: TextStyle(
                                                fontSize: 9,
                                                fontWeight: FontWeight.bold,
                                                color: primaryBlue,
                                                letterSpacing: 0.5,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (isTeam && teamMembers.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 3),
                                        child: Text(
                                          'Members: ${teamMembers.join(', ')}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: Colors.grey.shade600,
                                            fontWeight: FontWeight.w500,
                                          ),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Text(
                            'Contestant Answer',
                            style: TextStyle(
                              color: Colors.grey.shade700,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            answer.isEmpty ? 'No answer provided.' : answer,
                            style: const TextStyle(
                              color: darkBlue,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 9),
                          Text(
                            'Expected Answer',
                            style: TextStyle(
                              color: Colors.grey.shade700,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            expected.isEmpty ? 'Not available.' : expected,
                            style: const TextStyle(color: darkBlue),
                          ),
                          const SizedBox(height: 9),
                          Text(
                            'Explanation',
                            style: TextStyle(
                              color: Colors.grey.shade700,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            explanation.isEmpty
                                ? 'No explanation provided.'
                                : explanation,
                            style: const TextStyle(
                              color: darkBlue,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 13),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: isThisRequestBusy
                                      ? null
                                      : () => _reviewContestRequest(
                                          request: doc,
                                          approve: false,
                                        ),
                                  icon: const Icon(Icons.close_rounded),
                                  label: const Text('REJECT'),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.red,
                                    side: const BorderSide(color: Colors.red),
                                    disabledForegroundColor:
                                        Colors.red.withValues(alpha: 0.5),
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 11,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: ElevatedButton.icon(
                                  onPressed: isThisRequestBusy
                                      ? null
                                      : () => _reviewContestRequest(
                                          request: doc,
                                          approve: true,
                                        ),
                                  icon: isThisRequestBusy
                                      ? const SizedBox(
                                          width: 16,
                                          height: 16,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.white,
                                          ),
                                        )
                                      : const Icon(Icons.check_rounded),
                                  label: Text(
                                    isThisRequestBusy ? 'APPROVING...' : 'APPROVE',
                                  ),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.green,
                                    foregroundColor: Colors.white,
                                    disabledBackgroundColor:
                                        Colors.green.withValues(alpha: 0.7),
                                    disabledForegroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 11,
                                    ),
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
              ),
            );
          },
        );
      },
    );
  }

  // ============================================================
  // CONFIRMED CHECK
  //
  // A contestant counts as confirmed when:
  //  - Ready Check phase (status 'waiting'): join_requests.ready == true
  //  - Result phase (running / paused): the contestant app saved
  //    resultConfirmed == true for the CURRENT question.
  // ============================================================

  int? _asInt(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  bool _isConfirmed(Map<String, dynamic> data) {
    if (_status == 'waiting') {
      return data['ready'] == true;
    }

    final confirmedQ = _asInt(data['resultConfirmedQuestion']);
    final isResultConfirmed =
        data['resultConfirmed'] == true || data['nextQuestionReady'] == true;
    if (isResultConfirmed && confirmedQ == _currentQuestion) {
      return true;
    }
    return false;
  }

  bool _isDocEliminated(
    DocumentSnapshot<Map<String, dynamic>> doc,
    Set<String> eliminatedScoreIds,
  ) {
    if (eliminatedScoreIds.contains(doc.id)) return true;
    final data = doc.data() ?? {};
    final status = (data['status'] ?? '').toString().trim().toLowerCase();
    final decision = (data['contestantDecision'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    return data['eliminated'] == true ||
        data['isEliminated'] == true ||
        status == 'eliminated' ||
        decision == 'eliminated' ||
        status == 'left' ||
        status == 'rejected' ||
        status == 'declined' ||
        data['leftQuiz'] == true;
  }

  int _getAdminPointsForLevel(int level, Map<String, dynamic>? quizData) {
    if (level < 1) return 1;
    final effectiveData = quizData ?? _quizData;
    if (effectiveData == null) return level;

    int? parsePts(dynamic val) {
      if (val is num && val > 0) return val.toInt();
      if (val != null) {
        final p = int.tryParse(val.toString().trim());
        if (p != null && p > 0) return p;
      }
      return null;
    }

    final dataSources = <Map<String, dynamic>>[
      effectiveData,
      if (effectiveData['settings'] is Map)
        Map<String, dynamic>.from(effectiveData['settings'] as Map),
      if (effectiveData['quizSettings'] is Map)
        Map<String, dynamic>.from(effectiveData['quizSettings'] as Map),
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

    // Fallback: check session questions for this level if available
    for (final q in _questions) {
      final qData = q.data() as Map<String, dynamic>?;
      if (qData != null) {
        final qLvl = int.tryParse(qData['level']?.toString() ?? '');
        if (qLvl == level) {
          final pts = parsePts(qData['points']);
          if (pts != null) return pts;
        }
      }
    }

    return level;
  }

  int _resolveResponseQuestionLevel(
    String docId,
    Map<String, dynamic> rData,
    Map<String, dynamic>? quizData,
  ) {
    final effectiveQuizData = quizData ?? _quizData;
    final rawLevelQuestions = effectiveQuizData?['levelQuestions'] ??
        effectiveQuizData?['level_questions'];

    // 1. Check by questionId in levelQuestions
    final qId = (rData['questionId'] ?? rData['id'] ?? '').toString().trim();
    if (qId.isNotEmpty && rawLevelQuestions is Map) {
      for (final entry in rawLevelQuestions.entries) {
        if (entry.value is List && (entry.value as List).contains(qId)) {
          final m = RegExp(r'(\d+)').firstMatch(entry.key.toString());
          if (m != null) {
            final p = int.tryParse(m.group(1)!);
            if (p != null && p > 0) return p;
          }
        }
      }
    }

    // 2. Check by question index from docId or questionNumber
    final matchQ = RegExp(r'question_(\d+)').firstMatch(docId);
    int qIndex = matchQ != null ? (int.tryParse(matchQ.group(1)!) ?? -1) : -1;
    if (qIndex < 0 && rData['questionNumber'] is num) {
      qIndex = (rData['questionNumber'] as num).toInt() - 1;
    }

    if (qIndex >= 0) {
      if (rawLevelQuestions is Map) {
        int accumulated = 0;
        for (int l = 1; l <= 20; l++) {
          final target = 'level$l';
          int count = 0;
          for (final entry in rawLevelQuestions.entries) {
            final norm = entry.key
                .toString()
                .toLowerCase()
                .replaceAll(RegExp(r'[^a-z0-9]'), '');
            if ((norm == target || norm == '$l') && entry.value is List) {
              count = (entry.value as List).length;
              break;
            }
          }
          if (count > 0) {
            if (qIndex < accumulated + count) {
              return l;
            }
            accumulated += count;
          }
        }
      }
      if (qIndex < _questions.length) {
        return _getLevel(qIndex);
      }
    }

    // 3. Fallback to sessionLevel or level in rData
    final rawLvl = rData['sessionLevel'] ?? rData['level'];
    if (rawLvl is num) {
      final v = rawLvl.toInt();
      if (v > 0) return v;
    } else if (rawLvl != null) {
      final m = RegExp(r'(\d+)').firstMatch(rawLvl.toString());
      if (m != null) {
        final v = int.tryParse(m.group(1)!);
        if (v != null && v > 0) return v;
      }
    }

    return 1;
  }

  bool _isTieBreakerResponse(String docId, Map<String, dynamic> rData) {
    if (rData['isTieBreaker'] == true || docId.startsWith('tb_')) {
      return true;
    }
    final rawLvl = rData['level'] ?? rData['sessionLevel'];
    if (rawLvl is num && rawLvl.toInt() == 0) return true;
    if (rawLvl != null) {
      final s = rawLvl.toString().trim().toLowerCase();
      if (s == '0' || s.contains('tie')) return true;
    }
    return false;
  }

  int _getResponseQuestionPoints(
    String docId,
    Map<String, dynamic> rData,
    int level,
    Map<String, dynamic>? quizData,
  ) {
    if (_isTieBreakerResponse(docId, rData) || level <= 0) {
      return 1;
    }
    final adminPts = _getAdminPointsForLevel(level, quizData ?? _quizData);
    if (adminPts > 0) return adminPts;
    final rawPts = rData['points'];
    if (rawPts is num && rawPts.toInt() > 0) return rawPts.toInt();
    if (rawPts != null) {
      final parsed = int.tryParse(rawPts.toString().trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    return 1;
  }

  int _getQuestionNumberWithinLevelForResponse(
    int globalIndex,
    int level,
    Map<String, dynamic>? quizData,
  ) {
    if (globalIndex < 0) return 1;
    final effectiveData = quizData ?? _quizData;
    final rawLevelQuestions =
        effectiveData?['levelQuestions'] ?? effectiveData?['level_questions'];
    if (rawLevelQuestions is Map) {
      int offset = 0;
      for (int l = 1; l < level; l++) {
        final target = 'level$l';
        for (final entry in rawLevelQuestions.entries) {
          final norm = entry.key
              .toString()
              .toLowerCase()
              .replaceAll(RegExp(r'[^a-z0-9]'), '');
          if ((norm == target || norm == '$l') && entry.value is List) {
            offset += (entry.value as List).length;
            break;
          }
        }
      }
      final numInLevel = globalIndex - offset + 1;
      if (numInLevel > 0) return numInLevel;
    }
    if (_questions.isNotEmpty && globalIndex < _questions.length) {
      int count = 0;
      for (int i = 0; i <= globalIndex && i < _questions.length; i++) {
        if (_getLevel(i) == level) count++;
      }
      if (count > 0) return count;
    }
    return globalIndex + 1;
  }

  void _syncOrFetchLevelScores(
    String quizCode,
    List<QueryDocumentSnapshot> scoreDocs, {
    Map<String, dynamic>? quizData,
    Iterable<String> extraUids = const [],
  }) {
    if (quizCode.isEmpty) return;

    if (_lastSyncedQuizCode != quizCode) {
      _lastSyncedQuizCode = quizCode;
      _levelScoresCache.clear();
      _tieBreakerScoresCache.clear();
      for (final sub in _responseSubs.values) {
        sub.cancel();
      }
      _responseSubs.clear();
    }

    final Set<String> targetUids = {
      for (final doc in scoreDocs)
        ((doc.data() as Map<String, dynamic>)['uid'] ?? doc.id).toString(),
      ...extraUids,
    };

    for (final uid in targetUids) {
      if (uid.trim().isEmpty) continue;

      if (!_responseSubs.containsKey(uid)) {
        final sub = FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(quizCode)
            .collection('answers')
            .doc(uid)
            .collection('responses')
            .snapshots()
            .listen((responsesSnap) {
          if (!mounted) return;
          final Map<int, int> userLevelScores = {};
          int tbScoreCount = 0;
          int tbRoundScoreCount = 0;
          final String activeRoundId = _activeTieBreakerRoundId;
          final Set<String> seenRoundQ = {};
          final Set<int> tbAnsweredQs = {};
          final Map<int, bool> tbCorrectByQ = {};

          for (final r in responsesSnap.docs) {
            final rData = r.data();
            final isCorrect = rData['isCorrect'] == true ||
                (rData['answerStatus'] ?? '').toString().toLowerCase() ==
                    'correct' ||
                (rData['contestStatus'] ?? '').toString().toLowerCase() ==
                    'approved';
            final bool isTB = _isTieBreakerResponse(r.id, rData);

            // Track ALL tie-breaker responses (both correct and wrong) per
            // questionIndex so multi-way sudden-death evaluation knows when
            // every active contestant has answered.
            if (isTB) {
              final rRound = (rData['tieBreakerRoundId'] ??
                      rData['tieBreakerSessionId'] ??
                      '')
                  .toString()
                  .trim();
              final bool matchesActiveRound = activeRoundId.isEmpty ||
                  rRound == activeRoundId ||
                  r.id.startsWith('tb_${activeRoundId}_');
              if (matchesActiveRound) {
                int? qIdx = _asInt(rData['questionIndex']);
                if (qIdx == null) {
                  final qNum = _asInt(rData['questionNumber']);
                  if (qNum != null && qNum > 0) qIdx = qNum - 1;
                }
                if (qIdx == null) {
                  final m = RegExp(r'(?:question|q)_(\d+)$').firstMatch(r.id);
                  if (m != null) qIdx = int.tryParse(m.group(1)!);
                }
                if (qIdx != null && qIdx >= 0) {
                  tbAnsweredQs.add(qIdx);
                  tbCorrectByQ[qIdx] = isCorrect;
                }
              }
            }

            if (!isCorrect) continue;

            if (isTB) {
              tbScoreCount += 1;
              if (activeRoundId.isNotEmpty) {
                final rRound = (rData['tieBreakerRoundId'] ??
                        rData['tieBreakerSessionId'] ??
                        '')
                    .toString()
                    .trim();
                if (rRound == activeRoundId ||
                    r.id.startsWith('tb_${activeRoundId}_')) {
                  final qKey = (rData['questionId'] ??
                          rData['questionNumber'] ??
                          rData['questionIndex'] ??
                          r.id)
                      .toString();
                  if (seenRoundQ.add(qKey)) {
                    tbRoundScoreCount += 1;
                  }
                }
              }
            } else {
              final int lvl = _resolveResponseQuestionLevel(
                r.id,
                rData,
                quizData ?? _quizData,
              );
              final int pts = _getResponseQuestionPoints(
                r.id,
                rData,
                lvl,
                quizData ?? _quizData,
              );
              userLevelScores[lvl] = (userLevelScores[lvl] ?? 0) + pts;
            }
          }

          setState(() {
            _levelScoresCache[uid] = userLevelScores;
            _tieBreakerScoresCache[uid] = tbScoreCount;
            _tieBreakerRoundScoresCache[uid] = tbRoundScoreCount;
            _tbQuestionAnsweredByUid[uid] = tbAnsweredQs;
            _tbQuestionCorrectByUid[uid] = tbCorrectByQ;
          });
          _levelScoresVersion.value++;
          _updateTieBreakerScoreState(_latestScoreDocs);
        }, onError: (_) {});
        _responseSubs[uid] = sub;
      }
    }
  }

  ({int regularScore, int tieBreakerScore, int totalScore})
      _getContestantScoreBreakdown(
    Map<String, dynamic> sData, {
    String? uid,
  }) {
    final int storedTiePts = _asInt(sData['tieBreakerScore']) ??
        _asInt(sData['tie_breaker_score']) ??
        0;

    // Prefer exact per-question response calculation whenever live responses
    // have been loaded for this contestant so Current Standings always matches
    // the sum of earned question points.
    if (uid != null && _levelScoresCache.containsKey(uid)) {
      final int regFromResponses = _levelScoresCache[uid]!
          .values
          .fold<int>(0, (acc, val) => acc + val);
      final int tbFromResponses = _tieBreakerScoresCache[uid] ?? 0;
      final int effectiveTie =
          tbFromResponses > 0 ? tbFromResponses : storedTiePts;
      return (
        regularScore: regFromResponses,
        tieBreakerScore: effectiveTie,
        totalScore: regFromResponses + effectiveTie,
      );
    }

    final storedReg = _asInt(sData['regularScore']);
    final stored = _asInt(sData['totalScore']) ?? _asInt(sData['score']) ?? 0;

    final Map<int, int> levelPointsMap = {};
    if (sData['levelScores'] is Map) {
      (sData['levelScores'] as Map).forEach((k, v) {
        final m = RegExp(r'\d+').firstMatch(k.toString());
        final lvlNum = m != null ? int.tryParse(m.group(0)!) ?? 0 : 0;
        final p = _asInt(v) ?? 0;
        if (lvlNum > 0 &&
            p > 0 &&
            (!levelPointsMap.containsKey(lvlNum) ||
                levelPointsMap[lvlNum]! < p)) {
          levelPointsMap[lvlNum] = p;
        }
      });
    }

    for (int l = 1; l <= 20; l++) {
      final val = _asInt(sData['level${l}Score']) ??
          _asInt(sData['level_$l']) ??
          _asInt(sData['level$l']) ??
          0;
      if (val > 0 &&
          (!levelPointsMap.containsKey(l) || levelPointsMap[l]! < val)) {
        levelPointsMap[l] = val;
      }
    }

    final int sumOfLevels =
        levelPointsMap.values.fold<int>(0, (acc, val) => acc + val);
    final int effectiveReg = sumOfLevels > 0
        ? sumOfLevels
        : (storedReg ?? (stored - storedTiePts).clamp(0, stored));

    return (
      regularScore: effectiveReg,
      tieBreakerScore: storedTiePts,
      totalScore: effectiveReg + storedTiePts,
    );
  }

  // ============================================================
  // NEXT QUESTION CARD
  //
  // Same look as the CONTESTANT READINESS card: shows who has
  // confirmed the result. The main Quiz Controls button handles
  // START / NEXT QUESTION; this card keeps the confirmation list.
  // ============================================================

  Widget _nextQuestionButton() {
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    if (_isTieBreakerActive) {
      final rawTiedUids = _quizData?['tieBreakerContestantUids'];
      final tiedUids = rawTiedUids is List
          ? rawTiedUids.map((e) => e.toString()).toList()
          : <String>[];
      final rawTiedNames = _quizData?['tieBreakerContestantNames'];
      final tiedNames = rawTiedNames is List
          ? rawTiedNames.map((e) => e.toString()).toList()
          : <String>[];

      return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: sessionRef.collection('join_requests').snapshots(),
        builder: (context, requestsSnapshot) {
          return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: sessionRef.collection('scores').snapshots(),
            builder: (context, scoresSnapshot) {
              final reqDocs = requestsSnapshot.data?.docs ?? [];
              final scoreDocs = scoresSnapshot.data?.docs ?? [];

              final tiedData = <Map<String, dynamic>>[];
              for (int i = 0; i < tiedUids.length; i++) {
                final uid = tiedUids[i];
                final fallbackName =
                    (i < tiedNames.length && tiedNames[i].trim().isNotEmpty)
                        ? tiedNames[i].trim()
                        : 'Contestant ${i + 1}';

                final reqDoc = reqDocs.where((d) {
                  final data = d.data();
                  if (d.id == uid) return true;
                  if ((data['uid'] ?? '').toString() == uid) return true;
                  if ((data['userId'] ?? '').toString() == uid) return true;
                  if (fallbackName.isNotEmpty) {
                    final target = fallbackName.toLowerCase();
                    final dName = (data['teamName'] ??
                            data['displayName'] ??
                            data['realName'] ??
                            data['name'] ??
                            '')
                        .toString()
                        .trim()
                        .toLowerCase();
                    if (dName.isNotEmpty && dName == target) return true;
                  }
                  return false;
                }).firstOrNull;
                final req = reqDoc?.data() ?? {};

                final scDoc = scoreDocs.where((d) {
                  final data = d.data();
                  if (d.id == uid) return true;
                  if ((data['uid'] ?? '').toString() == uid) return true;
                  if ((data['userId'] ?? '').toString() == uid) return true;
                  if (fallbackName.isNotEmpty) {
                    final target = fallbackName.toLowerCase();
                    final dName = (data['teamName'] ??
                            data['displayName'] ??
                            data['realName'] ??
                            data['name'] ??
                            data['contestantName'] ??
                            '')
                        .toString()
                        .trim()
                        .toLowerCase();
                    if (dName.isNotEmpty && dName == target) return true;
                  }
                  return false;
                }).firstOrNull;
                final sc = scDoc?.data() ?? {};

                final rawTeam =
                    (sc['teamName'] ?? req['teamName'] ?? '').toString().trim();
                final contestantType =
                    (sc['contestantType'] ?? req['contestantType'] ?? '')
                        .toString()
                        .trim()
                        .toLowerCase();
                final bool isTeam = sc['isTeam'] == true ||
                    req['isTeam'] == true ||
                    contestantType == 'team' ||
                    rawTeam.isNotEmpty;

                final String personalFullName = [
                  req['realName'],
                  req['fullName'],
                  req['displayName'],
                  req['name'],
                  sc['realName'],
                  sc['fullName'],
                  sc['displayName'],
                  sc['name'],
                  sc['contestantName'],
                  req['email'],
                  sc['email'],
                  fallbackName,
                ].firstWhere(
                  (v) => v != null && v.toString().trim().isNotEmpty,
                  orElse: () => fallbackName,
                ).toString().trim();

                final String finalTeamName = rawTeam.isNotEmpty
                    ? rawTeam
                    : (isTeam ? personalFullName : '');

                final String displayName = isTeam
                    ? (finalTeamName.isNotEmpty
                        ? finalTeamName
                        : personalFullName)
                    : (personalFullName.isNotEmpty
                        ? personalFullName
                        : fallbackName);

                final rawMembers = sc['teamMembers'] ??
                    sc['members'] ??
                    req['teamMembers'] ??
                    req['members'];
                final List<String> teamMembers = [];
                if (rawMembers is List) {
                  for (final m in rawMembers) {
                    final s = m is Map
                        ? (m['name'] ?? m['displayName'] ?? '')
                            .toString()
                            .trim()
                        : m.toString().trim();
                    if (s.isNotEmpty && !teamMembers.contains(s)) {
                      teamMembers.add(s);
                    }
                  }
                }

                final roundScore = _getTieBreakerRoundScoreForUid(uid, sc);
                final isReady = _isConfirmed(req) || _isConfirmed(sc);
                tiedData.add({
                  'uid': uid,
                  'name': displayName,
                  'isTeam': isTeam,
                  'teamName': finalTeamName,
                  'personalFullName': personalFullName,
                  'teamMembers': teamMembers,
                  'score': roundScore,
                  'isReady': isReady,
                });
              }

              final liveResolvedRanks = _tieBreakerLiveResolvedRanks.isNotEmpty
                  ? _tieBreakerLiveResolvedRanks
                  : _committedTieBreakerResolvedRanks;
              final liveResolvedWinners =
                  _tieBreakerLiveResolvedWinners.isNotEmpty
                      ? _tieBreakerLiveResolvedWinners
                      : _committedTieBreakerResolvedWinners;
              final activeRemainingUids = _tieBreakerLiveActiveUids.isNotEmpty
                  ? _tieBreakerLiveActiveUids
                  : _committedTieBreakerActiveUids;
              final int targetRank = _tieBreakerLiveTargetRank > 0
                  ? _tieBreakerLiveTargetRank
                  : _committedTieBreakerTargetRank;
              final bool allResolved = _tieBreakerAllResolved ||
                  _quizData?['tieBreakerAllResolved'] == true ||
                  (liveResolvedRanks.isNotEmpty &&
                      activeRemainingUids.length <= 1);
              final bool hasPartialWin =
                  liveResolvedRanks.isNotEmpty && !allResolved;

              final activeItems = tiedData
                  .where((t) => !liveResolvedRanks.containsKey(t['uid']))
                  .toList();
              final int readyActiveCount =
                  activeItems.where((t) => t['isReady'] == true).length;

              // Sort resolved contestants first by rank, then continuing tied contestants.
              tiedData.sort((a, b) {
                final ra = liveResolvedRanks[a['uid']];
                final rb = liveResolvedRanks[b['uid']];
                if (ra != null && rb != null) return ra.compareTo(rb);
                if (ra != null) return -1;
                if (rb != null) return 1;
                return (b['score'] as int).compareTo(a['score'] as int);
              });

              final String claimedSummary = liveResolvedRanks.entries
                  .map((e) {
                    final match = tiedData
                        .where((t) => t['uid'] == e.key)
                        .firstOrNull;
                    final n = (match?['name'] ?? 'Contestant').toString();
                    return '${TieBreakerEngine.ordinal(e.value)}: $n';
                  })
                  .join(' • ');

              return Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 14),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: allResolved
                        ? Colors.green.shade400
                        : Colors.amber.shade400,
                    width: 2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (allResolved ? Colors.green : Colors.amber)
                          .withValues(alpha: 0.08),
                      blurRadius: 10,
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
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: (allResolved ? Colors.green : Colors.amber)
                                .shade100,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            allResolved
                                ? Icons.emoji_events_rounded
                                : Icons.balance_rounded,
                            color: allResolved
                                ? Colors.green.shade800
                                : Colors.amber.shade900,
                            size: 22,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                allResolved
                                    ? 'ALL TIE-BREAKER RANKS RESOLVED!'
                                    : (hasPartialWin
                                        ? 'CONTINUING FOR ${TieBreakerEngine.rankPlaceUpper(targetRank)} ($readyActiveCount/${activeItems.length} READY)'
                                        : 'TIE BREAKER — ${TieBreakerEngine.rankPlaceUpper(targetRank)} ($readyActiveCount/${activeItems.length} READY)'),
                                style: TextStyle(
                                  color: allResolved
                                      ? Colors.green.shade900
                                      : Colors.amber.shade900,
                                  fontWeight: FontWeight.w900,
                                  fontSize: 13.5,
                                  letterSpacing: 0.3,
                                ),
                              ),
                              Text(
                                allResolved
                                    ? '$claimedSummary • Tap END TIE BREAKER to save placements and return to Final Tally.'
                                    : (hasPartialWin
                                        ? 'Secured: $claimedSummary • Wait for remaining tied contestants to confirm Ready, then tap NEXT QUESTION.'
                                        : 'Waiting for tied contestants to confirm Ready, then tap NEXT QUESTION.'),
                                style: const TextStyle(
                                  color: Colors.black54,
                                  fontSize: 11.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ...tiedData.map((item) {
                      final itemUid = item['uid'] as String;
                      final name = item['name'] as String;
                      final isReady = item['isReady'] as bool;
                      final isTeam = item['isTeam'] == true;
                      final teamMembers =
                          (item['teamMembers'] as List<String>?) ?? [];
                      final int? wonRank = liveResolvedRanks[itemUid];
                      final bool isResolved = wonRank != null;
                      final bool isResolvedWinner =
                          isResolved && liveResolvedWinners[itemUid] == true;

                      return Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: isResolved
                              ? (isResolvedWinner
                                    ? const Color(0xFFF0FDF4)
                                    : const Color(0xFFFFFBEB))
                              : const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: isResolved
                                ? (isResolvedWinner
                                      ? Colors.green.shade300
                                      : Colors.amber.shade300)
                                : const Color(0xFFE2E8F0),
                            width: isResolved ? 1.5 : 1,
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Icon(
                              isResolved
                                  ? (isResolvedWinner
                                        ? Icons.emoji_events_rounded
                                        : Icons.flag_rounded)
                                  : (isReady
                                      ? Icons.check_circle_rounded
                                      : Icons.hourglass_empty_rounded),
                              color: isResolved
                                  ? (isResolvedWinner
                                        ? Colors.green.shade700
                                        : Colors.amber.shade800)
                                  : (isReady ? Colors.green : Colors.orange),
                              size: 18,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontWeight: isResolved
                                                ? FontWeight.w900
                                                : FontWeight.w700,
                                            color: isResolved
                                                ? Colors.green.shade900
                                                : darkBlue,
                                            fontSize: 13.5,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      if (isTeam)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 1.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: primaryBlue.withValues(
                                              alpha: 0.10,
                                            ),
                                            borderRadius:
                                                BorderRadius.circular(5),
                                            border: Border.all(
                                              color: primaryBlue.withValues(
                                                alpha: 0.25,
                                              ),
                                            ),
                                          ),
                                          child: const Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.groups_rounded,
                                                size: 10,
                                                color: primaryBlue,
                                              ),
                                              SizedBox(width: 2.5),
                                              Text(
                                                'TEAM',
                                                style: TextStyle(
                                                  color: primaryBlue,
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.w700,
                                                  letterSpacing: 0.3,
                                                ),
                                              ),
                                            ],
                                          ),
                                        )
                                      else
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 1.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF10B981)
                                                .withValues(alpha: 0.10),
                                            borderRadius:
                                                BorderRadius.circular(5),
                                            border: Border.all(
                                              color: const Color(0xFF10B981)
                                                .withValues(alpha: 0.25),
                                            ),
                                          ),
                                          child: const Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.person_rounded,
                                                size: 10,
                                                color: Color(0xFF059669),
                                              ),
                                              SizedBox(width: 2.5),
                                              Text(
                                                'SOLO',
                                                style: TextStyle(
                                                  color: Color(0xFF059669),
                                                  fontSize: 9,
                                                  fontWeight: FontWeight.w700,
                                                  letterSpacing: 0.3,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                  if (isTeam && teamMembers.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 2.5),
                                      child: Text(
                                        'Members: ${teamMembers.join(', ')}',
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: Color(0xFF5B7A9C),
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (isResolved)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: isResolvedWinner
                                      ? Colors.green.shade100
                                      : Colors.amber.shade100,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: isResolvedWinner
                                        ? Colors.green.shade300
                                        : Colors.amber.shade300,
                                  ),
                                ),
                                child: Text(
                                  isResolvedWinner
                                      ? 'WON ${TieBreakerEngine.rankPlaceUpper(wonRank)}'
                                      : 'PLACED ${TieBreakerEngine.rankPlaceUpper(wonRank)}',
                                  style: TextStyle(
                                    color: isResolvedWinner
                                        ? Colors.green.shade900
                                        : Colors.amber.shade900,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                              )
                            else
                              Text(
                                isReady ? 'READY ✓' : 'WAITING',
                                style: TextStyle(
                                  color: isReady
                                      ? Colors.green
                                      : Colors.orange,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              );
            },
          );
        },
      );
    }

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sessionRef.collection('join_requests').snapshots(),
      builder: (context, requestsSnapshot) {
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: sessionRef.collection('scores').snapshots(),
          builder: (context, scoresSnapshot) {
            final rawRequests = requestsSnapshot.data?.docs ?? [];
            final scoreDocs = scoresSnapshot.data?.docs ?? [];

            final eliminatedScoreIds = <String>{
              for (final s in scoreDocs)
                if (s.data()['eliminated'] == true ||
                    s.data()['isEliminated'] == true ||
                    s.data()['status']?.toString().toLowerCase() ==
                        'eliminated')
                  s.id,
            };

            final isTB = _isTieBreakerActive;
            final rawTiedUids = _quizData?['tieBreakerContestantUids'];
            final tiedUids = rawTiedUids is List
                ? rawTiedUids.map((e) => e.toString()).toSet()
                : <String>{};

            final docs = rawRequests.where((doc) {
              if (isTB && !tiedUids.contains(doc.id)) {
                return false;
              }
              final data = doc.data();
              final status = (data['status'] ?? '')
                  .toString()
                  .trim()
                  .toLowerCase();
              if (status != 'approved' &&
                  status != 'proceeding' &&
                  status.isNotEmpty) {
                return false;
              }
              return !_isDocEliminated(doc, eliminatedScoreIds);
            }).toList();

            final confirmed = docs
                .where((doc) => _isConfirmed(doc.data()))
                .length;
            final allConfirmed = docs.isNotEmpty && confirmed == docs.length;

            return Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 14),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: allConfirmed
                      ? Colors.green.shade200
                      : Colors.blue.shade100,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: allConfirmed
                              ? Colors.green.withValues(alpha: 0.10)
                              : primaryBlue.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          allConfirmed
                              ? Icons.check_circle_rounded
                              : Icons.people_alt_rounded,
                          color: allConfirmed ? Colors.green : primaryBlue,
                        ),
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'CONTESTANT CONFIRMATION',
                          style: TextStyle(
                            color: darkBlue,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    allConfirmed
                        ? 'All contestants confirmed. You can continue.'
                        : 'Waiting for contestants to confirm the result. '
                              'You can continue anytime.',
                    style: const TextStyle(color: Colors.black54, fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: allConfirmed
                          ? Colors.green.withValues(alpha: 0.08)
                          : background,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          allConfirmed
                              ? Icons.check_circle_rounded
                              : Icons.hourglass_empty_rounded,
                          color: allConfirmed ? Colors.green : Colors.orange,
                          size: 21,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '$confirmed / ${docs.length} CONTESTANTS CONFIRMED',
                          style: TextStyle(
                            color: allConfirmed ? Colors.green : darkBlue,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  ...docs.map((doc) {
                    final data = doc.data();
                    final isConfirmed = _isConfirmed(data);
                    final name =
                        (data['displayName'] ??
                                data['name'] ??
                                data['email'] ??
                                doc.id)
                            .toString();

                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          Icon(
                            isConfirmed
                                ? Icons.check_circle_rounded
                                : Icons.hourglass_empty_rounded,
                            color: isConfirmed ? Colors.green : Colors.orange,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            isConfirmed ? 'CONFIRMED' : 'WAITING',
                            style: TextStyle(
                              color: isConfirmed ? Colors.green : Colors.orange,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                  // The NEXT QUESTION action is kept in the main Quiz Controls.
                  // This card remains dedicated to the contestant confirmation list.
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ============================================================
  // NEXT QUESTION CONFIRMATION (CANCEL / CONFIRM)
  // ============================================================

  Future<void> _confirmNextQuestion() async {
    if (_isAdvancingQuestion || _isFinished) return;

    if (_isTieBreakerActive &&
        (_isRunning ||
            _status == 'countdown' ||
            (_secondsLeft > 0 &&
                (_status == 'active' ||
                    _status == 'paused' ||
                    _status == 'tie_breaker_active')))) {
      _showMessage(
        'Please wait for the question timer to finish before proceeding to the next question.',
        isError: true,
      );
      return;
    }

    try {
      final quizDoc = await _getQuizSession();
      if (quizDoc == null || !mounted) return;

      final requests = await quizDoc.reference
          .collection('join_requests')
          .get();
      final scores = await quizDoc.reference.collection('scores').get();

      if (!mounted) return;

      final eliminatedScoreIds = <String>{
        for (final s in scores.docs)
          if (s.data()['eliminated'] == true ||
              s.data()['isEliminated'] == true ||
              s.data()['status']?.toString().toLowerCase() == 'eliminated')
            s.id,
      };

      final List<QueryDocumentSnapshot<Map<String, dynamic>>> activeDocs;
      if (_isTieBreakerActive) {
        final activeUids = _tieBreakerLiveActiveUids.isNotEmpty
            ? _tieBreakerLiveActiveUids.toSet()
            : _committedTieBreakerActiveUids.toSet();
        activeDocs = requests.docs.where((doc) {
          if (!activeUids.contains(doc.id)) return false;
          return !_isDocEliminated(doc, eliminatedScoreIds);
        }).toList();
      } else {
        activeDocs = requests.docs.where((doc) {
          final data = doc.data();
          final status = (data['status'] ?? '').toString().trim().toLowerCase();
          if (status != 'approved' &&
              status != 'proceeding' &&
              status.isNotEmpty) {
            return false;
          }
          return !_isDocEliminated(doc, eliminatedScoreIds);
        }).toList();
      }

      final scoreByUid = <String, Map<String, dynamic>>{
        for (final s in scores.docs) s.id: s.data(),
      };

      final unconfirmedDocs = activeDocs
          .where((doc) => !_isConfirmed(doc.data()))
          .toList();
      final unconfirmedCount = unconfirmedDocs.length;

      if (unconfirmedCount <= 0 || activeDocs.isEmpty) {
        await _nextQuestion(skipReadyCheck: true);
        return;
      }

      final unconfirmedNames = unconfirmedDocs
          .map(
            (doc) => CanonicalRankingService.resolveDisplayName(
              joinData: doc.data(),
              scoreData: scoreByUid[doc.id],
              uid: doc.id,
            ),
          )
          .toList();

      if (!mounted) return;

      showDialog<void>(
        context: context,
        builder: (dialogContext) {
          return AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: Row(
              children: [
                const Icon(
                  Icons.warning_amber_rounded,
                  color: Colors.orange,
                  size: 26,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Proceed to Next Question?',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: darkBlue,
                    ),
                  ),
                ),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Are you sure you want to proceed to the next question? '
                      '$unconfirmedCount ${unconfirmedCount == 1 ? "contestant is" : "contestants are"} not ready:',
                      style: const TextStyle(
                        fontSize: 14,
                        color: Colors.black87,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ...unconfirmedNames.map(
                      (name) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          '- $name',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: darkBlue,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actionsPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 12,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text(
                  'CANCEL',
                  style: TextStyle(
                    color: Colors.grey,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              ElevatedButton(
                onPressed: () {
                  Navigator.pop(dialogContext);
                  _nextQuestion(skipReadyCheck: true);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryBlue,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                ),
                child: const Text(
                  'CONFIRM',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          );
        },
      );
    } catch (e) {
      debugPrint('CHECK CONTESTANT CONFIRMATION ERROR: $e');
      if (mounted) {
        _showMessage(
          'Unable to check contestant confirmation. Please try again.',
        );
      }
      return;
    }
  }

  // ============================================================
  // FINISH QUIZ -> GO DIRECTLY TO ELIMINATION PAGE
  // ============================================================

  Future<void> _finishQuizAndOpenFinalRanking({bool endedEarly = false}) async {
    if (_finalRankingOpening) return;

    ScaffoldMessenger.of(context).clearSnackBars();

    // Only notify contestants with the "Level Has Ended" screen if the
    // Quiz Master ended the final level early before all questions finished.
    final int levelBeingEnded = _getLevel(_currentQuestion);
    try {
      final quizDoc = await _getQuizSession();
      if (quizDoc != null) {
        await quizDoc.reference.update({
          'endedLevel': endedEarly ? levelBeingEnded : FieldValue.delete(),
          'levelEndedEarly': endedEarly ? true : FieldValue.delete(),
          'currentLevel': levelBeingEnded,
          'levelEndedAt': endedEarly
              ? FieldValue.serverTimestamp()
              : FieldValue.delete(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      }
    } catch (e) {
      debugPrint('END FINAL LEVEL SYNC ERROR: $e');
    }

    if (!mounted) return;
    await _openFinalTally(isFinal: true);
  }

  Future<void> _confirmFinishQuiz() async {
    if (_isTieBreakerActive) {
      _confirmEndTieBreaker();
      return;
    }

    try {
      if (await _hasPendingContestRequests(_currentQuestion)) {
        _showMessage(
          'Please review all pending contest requests before ending the level.',
          isError: true,
        );
        return;
      }
    } catch (e) {
      debugPrint('PENDING CONTEST CHECK ERROR: $e');
    }
    if (!mounted) return;

    final bool isTimerActive =
        _status == 'countdown' ||
        (_secondsLeft > 0 &&
            (_isRunning ||
                _status == 'active' ||
                _status == 'paused' ||
                _status == 'tie_breaker_active'));
    if (isTimerActive) {
      _showMessage(
        'Cannot end level while the question timer is running.',
        isError: true,
      );
      return;
    }

    final currentLevel = _getLevel(_currentQuestion);
    final isLastQuestionOfLevel =
        _getLastQuestionIndexForLevel(currentLevel) == _currentQuestion;
    final bool isLastQuestionCompleted =
        isLastQuestionOfLevel &&
        _status != 'waiting' &&
        _status != 'countdown' &&
        !(_isRunning && _secondsLeft > 0);
    final hasNextLevel = _hasLevel(currentLevel + 1);
    final isFinalQuestionOfQuiz =
        isLastQuestionCompleted &&
        !hasNextLevel &&
        (_totalQuestions == 0 || _currentQuestion >= _totalQuestions - 1);

    // 1. All questions of an intermediate level are finished -> no early-end notice.
    if (isLastQuestionCompleted && hasNextLevel) {
      _endLevelAndOpenElimination(endedEarly: false);
      return;
    }

    // 2. All questions of the final level are finished -> no early-end notice.
    if (isFinalQuestionOfQuiz) {
      _finishQuizAndOpenFinalRanking(endedEarly: false);
      return;
    }

    // 3. If clicked early (questions still remain or last question not yet completed):
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: Text(
            hasNextLevel
                ? 'End Level $currentLevel Early?'
                : 'Finish Quiz Early?',
            style: const TextStyle(
              color: darkBlue,
              fontWeight: FontWeight.bold,
            ),
          ),
          content: Text(
            hasNextLevel
                ? 'There are still remaining questions in Level $currentLevel.\n\n'
                    'Do you want to end Level $currentLevel now and proceed to level results?'
                : 'There are still remaining questions or levels in this quiz.\n\n'
                    'Do you want to end the quiz now and proceed directly to Final Tally?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('CANCEL'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(dialogContext);
                if (hasNextLevel) {
                  _endLevelAndOpenElimination(endedEarly: true);
                } else {
                  _finishQuizAndOpenFinalRanking(endedEarly: true);
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              child: const Text('END LEVEL'),
            ),
          ],
        );
      },
    );
  }

  // ============================================================
  // QUIZ INFORMATION MENU
  // ============================================================

  void _showQuizInfoMenu() {
    // Overlay a compact panel from the right instead of opening a bottom sheet.
    // The Quiz Control screen remains mounted underneath, so its timer/state
    // continues running while this menu is open.
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close quiz information menu',
      barrierColor: Colors.black38,
      transitionDuration: const Duration(milliseconds: 180),
      pageBuilder: (dialogContext, animation, secondaryAnimation) {
        final screenWidth = MediaQuery.of(dialogContext).size.width;
        final panelWidth = screenWidth < 420 ? screenWidth * 0.88 : 360.0;

        return SafeArea(
          child: Align(
            alignment: Alignment.centerRight,
            child: Material(
              color: Colors.white,
              elevation: 12,
              borderRadius: const BorderRadius.horizontal(
                left: Radius.circular(20),
              ),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: panelWidth,
                height: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(18, 18, 10, 12),
                      child: Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'QUIZ INFORMATION',
                              style: TextStyle(
                                color: darkBlue,
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Close',
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(
                                  Icons.leaderboard_outlined,
                                  color: primaryBlue,
                                  size: 23,
                                ),
                                const SizedBox(width: 9),
                                const Expanded(
                                  child: Text(
                                    'Current Standings',
                                    style: TextStyle(
                                      color: darkBlue,
                                      fontWeight: FontWeight.w700,
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _currentStandingsView(),
                            const SizedBox(height: 22),
                            const Divider(height: 1),
                            const SizedBox(height: 16),
                            Row(
                              children: [
                                const Icon(
                                  Icons.checklist_rounded,
                                  color: primaryBlue,
                                  size: 23,
                                ),
                                const SizedBox(width: 9),
                                const Expanded(
                                  child: Text(
                                    'Contestant Answers',
                                    style: TextStyle(
                                      color: darkBlue,
                                      fontWeight: FontWeight.w700,
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _participantAnswersView(),
                          ],
                        ),
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.all(14),
                      child: Text(
                        'Quiz remains ongoing while viewing information.',
                        style: TextStyle(color: Colors.black54, fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final slide =
            Tween<Offset>(
              begin: const Offset(0.12, 0),
              end: Offset.zero,
            ).animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
            );
        return SlideTransition(position: slide, child: child);
      },
    );
  }

  Widget _participantAnswersView() {
    final quizRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    // QuizScreen saves each contestant's actual answer records at:
    // quiz_sessions/{quizCode}/answers/{uid}/responses/question_{index}
    // Count those records directly rather than relying on the unused
    // submitted_answers collection, so the totals match saved answer results.
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: quizRef.collection('join_requests').snapshots(),
      builder: (context, contestantsSnapshot) {
        if (contestantsSnapshot.hasError) {
          return const Text('Unable to load contestants.');
        }
        if (contestantsSnapshot.connectionState == ConnectionState.waiting &&
            !contestantsSnapshot.hasData) {
          return const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          );
        }

        final contestants = [...?contestantsSnapshot.data?.docs];
        contestants.sort((a, b) {
          final aData = a.data();
          final bData = b.data();
          final aRawTeam = (aData['teamName'] ?? '').toString().trim();
          final aType = (aData['contestantType'] ?? '').toString().trim().toLowerCase();
          final bool aIsTeam = aData['isTeam'] == true || aType == 'team' || aRawTeam.isNotEmpty;
          final aName = aIsTeam && aRawTeam.isNotEmpty
              ? aRawTeam
              : (aData['realName'] ?? aData['fullName'] ?? aData['displayName'] ?? aData['name'] ?? aData['email'] ?? a.id).toString();

          final bRawTeam = (bData['teamName'] ?? '').toString().trim();
          final bType = (bData['contestantType'] ?? '').toString().trim().toLowerCase();
          final bool bIsTeam = bData['isTeam'] == true || bType == 'team' || bRawTeam.isNotEmpty;
          final bName = bIsTeam && bRawTeam.isNotEmpty
              ? bRawTeam
              : (bData['realName'] ?? bData['fullName'] ?? bData['displayName'] ?? bData['name'] ?? bData['email'] ?? b.id).toString();

          return aName.toLowerCase().compareTo(bName.toLowerCase());
        });

        if (contestants.isEmpty) {
          return const Text(
            'No contestants found for this quiz yet.',
            style: TextStyle(color: Colors.black54),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: contestants.map((contestantDoc) {
            final contestant = contestantDoc.data();
            final rawTeam = (contestant['teamName'] ?? '').toString().trim();
            final contestantType = (contestant['contestantType'] ?? '').toString().trim().toLowerCase();
            final bool isTeam = contestant['isTeam'] == true ||
                contestantType == 'team' ||
                rawTeam.isNotEmpty;
            final personalFullName = (contestant['realName'] ??
                    contestant['fullName'] ??
                    contestant['displayName'] ??
                    contestant['name'] ??
                    contestant['email'] ??
                    contestantDoc.id)
                .toString()
                .trim();
            final teamName = rawTeam.isNotEmpty
                ? rawTeam
                : (isTeam ? personalFullName : '');
            final name = isTeam
                ? (teamName.isNotEmpty ? teamName : personalFullName)
                : (personalFullName.isNotEmpty ? personalFullName : 'Contestant');

            final rawMembers =
                contestant['teamMembers'] ?? contestant['members'];
            final List<String> teamMembers = [];
            if (rawMembers is List) {
              for (final m in rawMembers) {
                final s = m is Map
                    ? (m['name'] ?? m['displayName'] ?? '').toString().trim()
                    : m.toString().trim();
                if (s.isNotEmpty && !teamMembers.contains(s)) teamMembers.add(s);
              }
            }

            final responsesRef = quizRef
                .collection('answers')
                .doc(contestantDoc.id)
                .collection('responses');

            return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: responsesRef.snapshots(),
              builder: (context, responsesSnapshot) {
                if (responsesSnapshot.hasError) {
                  return Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: background,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.red.shade100),
                    ),
                    child: Text(
                      '$name\nUnable to load saved answer results.',
                      style: const TextStyle(color: Colors.red),
                    ),
                  );
                }

                final responseDocs = responsesSnapshot.data?.docs ?? [];
                var correctCount = 0;
                var wrongCount = 0;
                var unansweredCount = 0;
                var pendingContestCount = 0;
                var earnedPoints = 0;

                for (final responseDoc in responseDocs) {
                  final data = responseDoc.data();
                  final answerStatus = (data['answerStatus'] ?? '')
                      .toString()
                      .toLowerCase();
                  final rawCorrect = data['isCorrect'];
                  final contestStatus = (data['contestStatus'] ?? '')
                      .toString()
                      .toLowerCase();

                  final bool isApproved = contestStatus == 'approved';
                  final bool isRejected = contestStatus == 'rejected' ||
                      contestStatus == 'declined' ||
                      contestStatus == 'invalid';
                  final bool isPending = contestStatus == 'pending' ||
                      (answerStatus == 'contested' &&
                          !isApproved &&
                          !isRejected);

                  if (isPending) {
                    pendingContestCount++;
                  }

                  if (isApproved ||
                      answerStatus == 'correct' ||
                      rawCorrect == true) {
                    correctCount++;
                    final bool isTB =
                        _isTieBreakerResponse(responseDoc.id, data);
                    final int lvl = isTB
                        ? 0
                        : _resolveResponseQuestionLevel(
                            responseDoc.id,
                            data,
                            _quizData,
                          );
                    earnedPoints += _getResponseQuestionPoints(
                      responseDoc.id,
                      data,
                      lvl,
                      _quizData,
                    );
                  } else if (isRejected ||
                      answerStatus == 'wrong' ||
                      isPending ||
                      (answerStatus.isEmpty && rawCorrect == false)) {
                    wrongCount++;
                  } else if (answerStatus == 'unanswered') {
                    unansweredCount++;
                  }
                }

                final isLoading =
                    responsesSnapshot.connectionState ==
                        ConnectionState.waiting &&
                    !responsesSnapshot.hasData;

                return Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      _showContestantAnswersDialog(
                        context: context,
                        uid: contestantDoc.id,
                        name: name,
                        isTeam: isTeam,
                        teamMembers: teamMembers,
                        responseDocs: responseDocs,
                      );
                    },
                    child: Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: background,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.blue.shade100),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                isTeam
                                    ? Icons.groups_rounded
                                    : Icons.person_rounded,
                                color: primaryBlue,
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      name,
                                      style: const TextStyle(
                                        color: darkBlue,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    if (isTeam && teamMembers.isNotEmpty)
                                      Text(
                                        'Members: ${teamMembers.join(', ')}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Color(0xFF5B7A9C),
                                          fontSize: 10.5,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 6),
                              if (contestant['eliminated'] == true ||
                                  contestant['isEliminated'] == true ||
                                  (contestant['status'] ?? '')
                                          .toString()
                                          .trim()
                                          .toLowerCase() ==
                                      'eliminated' ||
                                  contestant['eliminationConfirmed'] ==
                                      true) ...[
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF2F2),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: const Color(0xFFFCA5A5),
                                    ),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.cancel_rounded,
                                        size: 11,
                                        color: Color(0xFFDC2626),
                                      ),
                                      SizedBox(width: 3),
                                      Text(
                                        'ELIMINATED',
                                        style: TextStyle(
                                          color: Color(0xFFDC2626),
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.3,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              if (!isLoading) ...[
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: const Color(0xFFBFDBFE),
                                    ),
                                  ),
                                  child: Text(
                                    '$earnedPoints ${earnedPoints == 1 ? 'pt' : 'pts'}',
                                    style: const TextStyle(
                                      color: darkBlue,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              if (isTeam)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: primaryBlue.withValues(alpha: 0.10),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color:
                                          primaryBlue.withValues(alpha: 0.25),
                                    ),
                                  ),
                                  child: const Text(
                                    'TEAM',
                                    style: TextStyle(
                                      color: primaryBlue,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                )
                              else
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF10B981).withValues(
                                      alpha: 0.10,
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: const Color(0xFF10B981).withValues(
                                        alpha: 0.25,
                                      ),
                                    ),
                                  ),
                                  child: const Text(
                                    'SOLO',
                                    style: TextStyle(
                                      color: Color(0xFF059669),
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              const SizedBox(width: 6),
                              const Icon(
                                Icons.open_in_new_rounded,
                                size: 14,
                                color: Color(0xFF94A3B8),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          if (isLoading)
                            const LinearProgressIndicator(minHeight: 2)
                          else ...[
                            Row(
                              children: [
                                Expanded(
                                  child: _answerCountChip(
                                    icon: Icons.check_circle_rounded,
                                    label: 'Correct: $correctCount',
                                    color: Colors.green,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Expanded(
                                  child: _answerCountChip(
                                    icon: Icons.cancel_rounded,
                                    label: 'Wrong: $wrongCount',
                                    color: Colors.red,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Expanded(
                                  child: _answerCountChip(
                                    icon: Icons.help_outline_rounded,
                                    label: 'Unanswered: $unansweredCount',
                                    color: Colors.orange,
                                  ),
                                ),
                              ],
                            ),
                            if (pendingContestCount > 0) ...[
                              const SizedBox(height: 6),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.amber.shade50,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: Colors.amber.shade300,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.hourglass_top_rounded,
                                      size: 12,
                                      color: Colors.amber.shade900,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      '$pendingContestCount contest pending review',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: Colors.amber.shade900,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          }).toList(),
        );
      },
    );
  }

  void _showContestantAnswersDialog({
    required BuildContext context,
    required String uid,
    required String name,
    required bool isTeam,
    required List<String> teamMembers,
    required List<QueryDocumentSnapshot<Map<String, dynamic>>> responseDocs,
  }) {
    showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        String filter = 'all';

        return StatefulBuilder(
          builder: (context, setDialogState) {
            final List<Map<String, dynamic>> items = [];

            for (final doc in responseDocs) {
              final data = doc.data();
              final bool isTB = _isTieBreakerResponse(doc.id, data);
              final idxMatch =
                  RegExp(r'(?:question|q)_(\d+)$').firstMatch(doc.id);
              final int qIdx = (idxMatch != null
                      ? int.tryParse(idxMatch.group(1)!)
                      : null) ??
                  ((data['questionNumber'] as num?)?.toInt() ?? 1) - 1;
              final int level = isTB
                  ? 0
                  : _resolveResponseQuestionLevel(doc.id, data, _quizData);
              final int numInLevel = isTB
                  ? (qIdx >= 0 ? qIdx + 1 : 1)
                  : _getQuestionNumberWithinLevelForResponse(
                      qIdx,
                      level,
                      _quizData,
                    );
              final int questionPoints = _getResponseQuestionPoints(
                doc.id,
                data,
                level,
                _quizData,
              );

              final answerStatus = (data['answerStatus'] ?? '')
                  .toString()
                  .toLowerCase();
              final rawCorrect = data['isCorrect'];
              final contestStatus = (data['contestStatus'] ?? '')
                  .toString()
                  .toLowerCase();

              final bool isApproved = contestStatus == 'approved';
              final bool isRejected = contestStatus == 'rejected' ||
                  contestStatus == 'declined' ||
                  contestStatus == 'invalid';
              final bool isPendingContest = contestStatus == 'pending' ||
                  (answerStatus == 'contested' && !isApproved && !isRejected);

              final bool isCheck = isApproved ||
                  answerStatus == 'correct' ||
                  rawCorrect == true;
              final bool isUnanswered = answerStatus == 'unanswered';
              final bool isWrong = !isCheck && !isUnanswered;
              final int earnedPts = isCheck ? questionPoints : 0;

              String questionText = (data['questionText'] ??
                      data['question'] ??
                      '')
                  .toString();
              String expectedAnswer = (data['expectedAnswer'] ??
                      data['correctAnswer'] ??
                      data['answer'] ??
                      '')
                  .toString();

              if (!isTB && qIdx >= 0 && qIdx < _questions.length) {
                final qDocData =
                    _questions[qIdx].data() as Map<String, dynamic>;
                if (questionText.isEmpty) {
                  questionText = (qDocData['questionText'] ??
                          qDocData['question'] ??
                          qDocData['text'] ??
                          '')
                      .toString();
                }
                if (expectedAnswer.isEmpty) {
                  expectedAnswer = (qDocData['correctAnswer'] ??
                          qDocData['answer'] ??
                          '')
                      .toString();
                }
              }

              final contestantAnswer = (data['selectedAnswer'] ??
                      data['contestantAnswer'] ??
                      data['answer'] ??
                      (isUnanswered ? 'No answer' : ''))
                  .toString();

              items.add({
                'qIndex': qIdx,
                'isTB': isTB,
                'level': level,
                'qLabel': isTB
                    ? 'Tie Breaker • Q$numInLevel'
                    : 'Level $level • Q$numInLevel',
                'questionPoints': questionPoints,
                'earnedPoints': earnedPts,
                'questionText': questionText,
                'contestantAnswer': contestantAnswer,
                'expectedAnswer': expectedAnswer,
                'isCheck': isCheck,
                'isWrong': isWrong,
                'isUnanswered': isUnanswered,
                'isApproved': isApproved,
                'isRejected': isRejected,
                'isPendingContest': isPendingContest,
                'contestStatus': contestStatus,
                'contestComment': (data['contestComment'] ??
                        data['quizmasterComment'] ??
                        data['rejectionReason'] ??
                        '')
                    .toString(),
              });
            }

            items.sort((a, b) {
              final tbCmp = ((a['isTB'] == true) ? 1 : 0)
                  .compareTo((b['isTB'] == true) ? 1 : 0);
              if (tbCmp != 0) return tbCmp;
              final lvlCmp = (a['level'] as int).compareTo(b['level'] as int);
              if (lvlCmp != 0) return lvlCmp;
              return (a['qIndex'] as int).compareTo(b['qIndex'] as int);
            });

            final int totalEarnedPoints = items.fold<int>(
              0,
              (acc, item) => acc + (item['earnedPoints'] as int),
            );

            final filteredItems = items.where((item) {
              if (filter == 'correct') return item['isCheck'] == true;
              if (filter == 'wrong') return item['isWrong'] == true;
              if (filter == 'unanswered') return item['isUnanswered'] == true;
              if (filter == 'contested') {
                return item['isApproved'] == true ||
                    item['isRejected'] == true ||
                    item['isPendingContest'] == true;
              }
              return true;
            }).toList();

            final int correctTotal =
                items.where((i) => i['isCheck'] == true).length;
            final int wrongTotal =
                items.where((i) => i['isWrong'] == true).length;
            final int unansweredTotal =
                items.where((i) => i['isUnanswered'] == true).length;
            final int contestedTotal = items.where((i) =>
                i['isApproved'] == true ||
                i['isRejected'] == true ||
                i['isPendingContest'] == true).length;

            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 24,
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 580,
                  maxHeight: 680,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Header
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: primaryBlue.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              isTeam
                                  ? Icons.groups_rounded
                                  : Icons.person_rounded,
                              color: primaryBlue,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  name,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                    color: darkBlue,
                                  ),
                                ),
                                if (isTeam && teamMembers.isNotEmpty)
                                  Text(
                                    'Members: ${teamMembers.join(', ')}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.black54,
                                      fontSize: 11,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFEFF6FF),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: const Color(0xFF93C5FD),
                              ),
                            ),
                            child: Text(
                              'Total: $totalEarnedPoints ${totalEarnedPoints == 1 ? 'pt' : 'pts'}',
                              style: const TextStyle(
                                color: darkBlue,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => Navigator.pop(dialogCtx),
                            tooltip: 'Close',
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),

                      // Filter chips row
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _buildDialogFilterChip(
                              label: 'ALL (${items.length})',
                              isSelected: filter == 'all',
                              color: primaryBlue,
                              onTap: () =>
                                  setDialogState(() => filter = 'all'),
                            ),
                            const SizedBox(width: 6),
                            _buildDialogFilterChip(
                              label: '✔ CHECK ($correctTotal)',
                              isSelected: filter == 'correct',
                              color: Colors.green,
                              onTap: () =>
                                  setDialogState(() => filter = 'correct'),
                            ),
                            const SizedBox(width: 6),
                            _buildDialogFilterChip(
                              label: '✖ WRONG ($wrongTotal)',
                              isSelected: filter == 'wrong',
                              color: Colors.red,
                              onTap: () =>
                                  setDialogState(() => filter = 'wrong'),
                            ),
                            const SizedBox(width: 6),
                            if (unansweredTotal > 0) ...[
                              _buildDialogFilterChip(
                                label: '? UNANSWERED ($unansweredTotal)',
                                isSelected: filter == 'unanswered',
                                color: Colors.orange,
                                onTap: () => setDialogState(
                                    () => filter = 'unanswered'),
                              ),
                              const SizedBox(width: 6),
                            ],
                            if (contestedTotal > 0) ...[
                              _buildDialogFilterChip(
                                label: '⚡ CONTESTS ($contestedTotal)',
                                isSelected: filter == 'contested',
                                color: Colors.purple,
                                onTap: () => setDialogState(
                                    () => filter = 'contested'),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Divider(height: 1),
                      const SizedBox(height: 10),

                      // Answer items list
                      Expanded(
                        child: filteredItems.isEmpty
                            ? Center(
                                child: Text(
                                  'No answers found for filter "$filter".',
                                  style: const TextStyle(
                                    color: Colors.black54,
                                  ),
                                ),
                              )
                            : ListView.separated(
                                itemCount: filteredItems.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 8),
                                itemBuilder: (context, idx) {
                                  final item = filteredItems[idx];
                                  final qLabel =
                                      (item['qLabel'] ?? 'Q${idx + 1}')
                                          as String;
                                  final int questionPoints =
                                      (item['questionPoints'] as int?) ?? 1;
                                  final int earnedPts =
                                      (item['earnedPoints'] as int?) ?? 0;
                                  final isCheck = item['isCheck'] == true;
                                  final isApproved = item['isApproved'] == true;
                                  final isRejected = item['isRejected'] == true;
                                  final isPending =
                                      item['isPendingContest'] == true;
                                  final isUnanswered =
                                      item['isUnanswered'] == true;
                                  final qText = item['questionText'] as String;
                                  final userAns =
                                      item['contestantAnswer'] as String;
                                  final correctAns =
                                      item['expectedAnswer'] as String;
                                  final comment =
                                      item['contestComment'] as String;

                                  final Color statusColor = isCheck
                                      ? Colors.green
                                      : (isPending
                                          ? Colors.orange
                                          : (isUnanswered
                                              ? Colors.grey
                                              : Colors.red));

                                  final String badgeLabel = isApproved
                                      ? '✔ CHECK (CONTEST APPROVED)'
                                      : (isRejected
                                          ? '✖ WRONG (CONTEST REJECTED)'
                                          : (isPending
                                              ? '⚡ CONTEST PENDING'
                                              : (isCheck
                                                  ? '✔ CORRECT'
                                                  : (isUnanswered
                                                      ? '? UNANSWERED'
                                                      : '✖ WRONG'))));

                                  final String ptsLabel = earnedPts > 0
                                      ? '+$earnedPts ${earnedPts == 1 ? 'pt' : 'pts'}'
                                      : '0 / $questionPoints ${questionPoints == 1 ? 'pt' : 'pts'}';

                                  return Container(
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color:
                                          statusColor.withValues(alpha: 0.05),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(
                                        color:
                                            statusColor.withValues(alpha: 0.25),
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 7,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: primaryBlue
                                                    .withValues(alpha: 0.1),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: Text(
                                                qLabel,
                                                style: const TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                  color: primaryBlue,
                                                  fontSize: 11,
                                                ),
                                              ),
                                            ),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 7,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: statusColor
                                                    .withValues(alpha: 0.12),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: Text(
                                                badgeLabel,
                                                style: TextStyle(
                                                  fontWeight: FontWeight.w900,
                                                  color: statusColor,
                                                  fontSize: 10,
                                                  letterSpacing: 0.3,
                                                ),
                                              ),
                                            ),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 7,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: earnedPts > 0
                                                    ? const Color(0xFFDCFCE7)
                                                    : const Color(0xFFF1F5F9),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                                border: Border.all(
                                                  color: earnedPts > 0
                                                      ? const Color(0xFF86EFAC)
                                                      : const Color(0xFFCBD5E1),
                                                ),
                                              ),
                                              child: Text(
                                                ptsLabel,
                                                style: TextStyle(
                                                  fontWeight: FontWeight.w900,
                                                  color: earnedPts > 0
                                                      ? const Color(0xFF15803D)
                                                      : const Color(0xFF64748B),
                                                  fontSize: 10.5,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        if (qText.isNotEmpty) ...[
                                          const SizedBox(height: 6),
                                          Text(
                                            qText,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 12.5,
                                              color: darkBlue,
                                            ),
                                          ),
                                        ],
                                        const SizedBox(height: 6),
                                        Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            const Text(
                                              'Answer: ',
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                color: Colors.black54,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            Expanded(
                                              child: Text(
                                                userAns.isNotEmpty
                                                    ? userAns
                                                    : '(No answer)',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: isCheck
                                                      ? Colors.green.shade800
                                                      : Colors.red.shade800,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        if (correctAns.isNotEmpty &&
                                            !isCheck) ...[
                                          const SizedBox(height: 2),
                                          Row(
                                            crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                            children: [
                                              const Text(
                                                'Correct: ',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: Colors.black54,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                              Expanded(
                                                child: Text(
                                                  correctAns,
                                                  style: const TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.bold,
                                                    color: Color(0xFF15803D),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                        if (isRejected &&
                                            comment.isNotEmpty) ...[
                                          const SizedBox(height: 4),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.red.shade50,
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              border: Border.all(
                                                color: Colors.red.shade200,
                                              ),
                                            ),
                                            child: Text(
                                              'Rejection Reason: $comment',
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: Colors.red.shade900,
                                                fontStyle: FontStyle.italic,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildDialogFilterChip({
    required String label,
    required bool isSelected,
    required Color color,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: isSelected ? color : color.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? color : color.withValues(alpha: 0.3),
            width: 1.2,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w800,
            color: isSelected ? Colors.white : color,
          ),
        ),
      ),
    );
  }

  Widget _answerCountChip({
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: TextStyle(
                color: color,
                fontSize: 10,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _currentStandingsView() {
    final quizRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return ValueListenableBuilder<int>(
      valueListenable: _levelScoresVersion,
      builder: (context, _, _) {
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: quizRef.collection('join_requests').snapshots(),
          builder: (context, requestsSnapshot) {
            return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: quizRef.collection('scores').snapshots(),
              builder: (context, scoresSnapshot) {
                if (scoresSnapshot.hasError || requestsSnapshot.hasError) {
                  return const Text('Unable to load current standings.');
                }
                if ((scoresSnapshot.connectionState ==
                            ConnectionState.waiting &&
                        !scoresSnapshot.hasData) &&
                    (requestsSnapshot.connectionState ==
                            ConnectionState.waiting &&
                        !requestsSnapshot.hasData)) {
                  return const Center(child: CircularProgressIndicator());
                }

                final requestDocs = requestsSnapshot.data?.docs ?? [];
                final scoreDocs = scoresSnapshot.data?.docs ?? [];

                _syncOrFetchLevelScores(
                  widget.quizCode,
                  scoreDocs,
                  quizData: _quizData,
                  extraUids: requestDocs.map((d) => d.id),
                );

            final Map<String, Map<String, dynamic>> joinByUid = {};
            final Map<String, Map<String, dynamic>> joinByName = {};

            for (final doc in requestDocs) {
              final d = doc.data();
              joinByUid[doc.id] = d;
              final dName = (d['displayName'] ??
                      d['name'] ??
                      d['teamName'] ??
                      d['realName'] ??
                      d['fullName'] ??
                      '')
                  .toString()
                  .trim()
                  .toLowerCase();
              if (dName.isNotEmpty) {
                joinByName[dName] = d;
              }
            }

            final Map<String, Map<String, dynamic>> participants = {};

            // 1. Process join requests (approved or participating)
            for (final doc in requestDocs) {
              final d = doc.data();
              final status =
                  (d['status'] ?? '').toString().trim().toLowerCase();
              if (status == 'rejected' || status == 'pending') continue;
              participants[doc.id] = {
                'id': doc.id,
                'jData': d,
                'sData': <String, dynamic>{},
              };
            }

            // 2. Process score docs
            for (final doc in scoreDocs) {
              final s = doc.data();
              if (participants.containsKey(doc.id)) {
                participants[doc.id]!['sData'] = s;
              } else {
                final sName = (s['name'] ??
                        s['displayName'] ??
                        s['contestantName'] ??
                        '')
                    .toString()
                    .trim()
                    .toLowerCase();
                final matchedJoin =
                    sName.isNotEmpty ? joinByName[sName] : null;
                participants[doc.id] = {
                  'id': doc.id,
                  'jData': matchedJoin ?? <String, dynamic>{},
                  'sData': s,
                };
              }
            }

            final rows = <Map<String, dynamic>>[];

            for (final entry in participants.values) {
              final id = entry['id'] as String;
              final jData = (entry['jData'] as Map<String, dynamic>?) ?? {};
              final sData = (entry['sData'] as Map<String, dynamic>?) ?? {};

              final rawTeam =
                  (sData['teamName'] ?? jData['teamName'] ?? '')
                      .toString()
                      .trim();
              final contestantType =
                  (sData['contestantType'] ?? jData['contestantType'] ?? '')
                      .toString()
                      .trim()
                      .toLowerCase();
              final bool isTeam =
                  sData['isTeam'] == true ||
                  contestantType == 'team' ||
                  jData['isTeam'] == true ||
                  rawTeam.isNotEmpty;

              final String personalFullName = (jData['realName'] ??
                      jData['fullName'] ??
                      jData['displayName'] ??
                      jData['name'] ??
                      sData['realName'] ??
                      sData['fullName'] ??
                      sData['displayName'] ??
                      sData['name'] ??
                      sData['contestantName'] ??
                      id)
                  .toString()
                  .trim();

              final String finalTeamName =
                  rawTeam.isNotEmpty
                      ? rawTeam
                      : (isTeam ? personalFullName : '');

              final String displayName =
                  isTeam
                      ? (finalTeamName.isNotEmpty
                          ? finalTeamName
                          : personalFullName)
                      : (personalFullName.isNotEmpty
                          ? personalFullName
                          : 'Contestant');

              final rawMembers =
                  sData['teamMembers'] ??
                  sData['members'] ??
                  jData['teamMembers'] ??
                  jData['members'];
              final List<String> teamMembers = [];
              if (rawMembers is List) {
                for (final m in rawMembers) {
                  final s =
                      m is Map
                          ? (m['name'] ?? m['displayName'] ?? '')
                              .toString()
                              .trim()
                          : m.toString().trim();
                  if (s.isNotEmpty && !teamMembers.contains(s)) {
                    teamMembers.add(s);
                  }
                }
              }

              final scoreBreakdown = _getContestantScoreBreakdown(
                sData,
                uid: id,
              );
              final score = scoreBreakdown.totalScore;
              final regularScore = scoreBreakdown.regularScore;
              final tieBreakerScore = scoreBreakdown.tieBreakerScore;

              final bool isEliminated =
                  sData['eliminated'] == true ||
                  sData['isEliminated'] == true ||
                  (sData['status'] ?? '').toString().trim().toLowerCase() == 'eliminated' ||
                  sData['eliminationConfirmed'] == true ||
                  jData['eliminated'] == true ||
                  jData['isEliminated'] == true ||
                  (jData['status'] ?? '').toString().trim().toLowerCase() == 'eliminated' ||
                  jData['eliminationConfirmed'] == true;

              rows.add({
                'id': id,
                'name': displayName,
                'isTeam': isTeam,
                'teamName': finalTeamName,
                'personalFullName': personalFullName,
                'teamMembers': teamMembers,
                'score': score,
                'regularScore': regularScore,
                'tieBreakerScore': tieBreakerScore,
                'isEliminated': isEliminated,
              });
            }

            rows.sort((a, b) {
              final regComp = (b['regularScore'] as int).compareTo(
                a['regularScore'] as int,
              );
              if (regComp != 0) return regComp;
              final tbComp = (b['tieBreakerScore'] as int).compareTo(
                a['tieBreakerScore'] as int,
              );
              if (tbComp != 0) return tbComp;
              return (a['name'] as String).toLowerCase().compareTo(
                (b['name'] as String).toLowerCase(),
              );
            });

            if (rows.isEmpty) {
              return const Text(
                'Standings will appear when contestant scores are recorded.',
              );
            }

            // Assign ranks (equal regularScore & tieBreakerScore = equal rank)
            for (int i = 0; i < rows.length; i++) {
              if (i > 0 &&
                  rows[i]['regularScore'] == rows[i - 1]['regularScore'] &&
                  rows[i]['tieBreakerScore'] == rows[i - 1]['tieBreakerScore']) {
                rows[i]['rank'] = rows[i - 1]['rank'];
              } else {
                rows[i]['rank'] = i + 1;
              }
            }

            // Check if Question 2 has submissions/answers or if past Question 1:
            // Rank numbers only appear after Question 2 submissions and score updates.
            bool hasQuestion2Submission = false;
            for (final doc in scoreDocs) {
              final sData = doc.data();
              final lq = _asInt(sData['lastQuestion']) ?? 0;
              if (lq >= 2) {
                hasQuestion2Submission = true;
                break;
              }
            }

            final bool hasAnyScore = rows.any((r) => (r['score'] as int) > 0);
            bool showRankNumbers = false;

            if (hasAnyScore) {
              if (_currentLevel > 1 || _currentQuestion >= 2) {
                showRankNumbers = true;
              } else if (hasQuestion2Submission) {
                showRankNumbers = true;
              } else if (_currentQuestion >= 1 &&
                  (_status == 'contest_review' ||
                      _status == 'level_pause' ||
                      _status == 'review' ||
                      _isFinished)) {
                showRankNumbers = true;
              }
            }

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (!showRankNumbers)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: const Row(
                      children: [
                        Icon(
                          Icons.info_outline_rounded,
                          size: 15,
                          color: Color(0xFF64748B),
                        ),
                        SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            'Rankings will be declared after Question 2 submissions.',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFF64748B),
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                for (int i = 0; i < rows.length; i++)
                  ListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    leading: CircleAvatar(
                      radius: 15,
                      backgroundColor: rows[i]['isEliminated'] == true
                          ? const Color(0xFFFEE2E2)
                          : (showRankNumbers
                              ? Colors.blue.shade50
                              : const Color(0xFFF1F5F9)),
                      child: Text(
                        showRankNumbers ? '${rows[i]['rank']}' : '-',
                        style: TextStyle(
                          color: rows[i]['isEliminated'] == true
                              ? const Color(0xFFDC2626)
                              : (showRankNumbers
                                  ? primaryBlue
                                  : const Color(0xFF94A3B8)),
                          fontWeight: FontWeight.bold,
                          fontSize: showRankNumbers ? 12 : 14,
                        ),
                      ),
                    ),
                    title: Row(
                      children: [
                        Expanded(
                          child: Text(
                            rows[i]['name'] as String,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: rows[i]['isEliminated'] == true
                                  ? const Color(0xFF991B1B)
                                  : darkBlue,
                              fontWeight: FontWeight.w700,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        if (rows[i]['isEliminated'] == true) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFEF2F2),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: const Color(0xFFFCA5A5),
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.cancel_rounded,
                                  size: 11,
                                  color: Color(0xFFDC2626),
                                ),
                                SizedBox(width: 3),
                                Text(
                                  'ELIMINATED',
                                  style: TextStyle(
                                    color: Color(0xFFDC2626),
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                        ],
                        if (rows[i]['isTeam'] == true)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: primaryBlue.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: primaryBlue.withValues(alpha: 0.25),
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.groups_rounded,
                                  size: 11,
                                  color: primaryBlue,
                                ),
                                SizedBox(width: 3),
                                Text(
                                  'TEAM',
                                  style: TextStyle(
                                    color: primaryBlue,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ],
                            ),
                          )
                        else
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF10B981).withValues(
                                alpha: 0.10,
                              ),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: const Color(0xFF10B981).withValues(
                                  alpha: 0.25,
                                ),
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.person_rounded,
                                  size: 11,
                                  color: Color(0xFF059669),
                                ),
                                SizedBox(width: 3),
                                Text(
                                  'SOLO',
                                  style: TextStyle(
                                    color: Color(0xFF059669),
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if ((rows[i]['teamMembers'] as List<String>?)?.isNotEmpty ?? false)
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              'Members: ${(rows[i]['teamMembers'] as List<String>).join(', ')}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 10.5,
                                color: Color(0xFF5B7A9C),
                              ),
                            ),
                          ),
                        if (rows[i]['isEliminated'] == true)
                          const Padding(
                            padding: EdgeInsets.only(top: 2),
                            child: Text(
                              'Eliminated from quiz',
                              style: TextStyle(
                                fontSize: 10,
                                color: Color(0xFFDC2626),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                    trailing: Builder(
                      builder: (context) {
                        final int sc = (rows[i]['score'] as int?) ?? 0;
                        final String label = sc == 0
                            ? '0'
                            : (sc == 1 ? '1 pt' : '$sc pts');
                        return Text(
                          label,
                          style: TextStyle(
                            color: rows[i]['isEliminated'] == true
                                ? const Color(0xFFDC2626)
                                : darkBlue,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        );
                      },
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
      },
    );
  }

  // ============================================================
  // BUILD
  // ============================================================

  @override
  Widget build(BuildContext context) {
    // A real "level finished" always has timer = 0.
    // If level_pause still has time left, it is a manual pause.
    final bool isPaused =
        !_isFinished &&
        (_status == 'paused' ||
            (_isManuallyPaused && _secondsLeft > 0) ||
            (_status == 'level_pause' && _secondsLeft > 0));
    final bool isLevelPause = _status == 'level_pause' && !isPaused;
    final bool isWaiting = _status == 'waiting' ||
        _status == 'tie_breaker_preparation' ||
        _status == 'tie_breaker_invite';
    final bool isCountdown = _status == 'countdown';

    // Keep the timer hidden until the Quiz Master starts the question.
    // Once started, keep it visible during active play and manual pause.

    final isWideLayout = MediaQuery.of(context).size.width >= 1000;

    return PopScope<Object?>(
      canPop: !_hasQuizStarted,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _hasQuizStarted) {
          _showMessage('The quiz is in progress. Back navigation is disabled.');
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF1F8FE),
        appBar: AppBar(
          backgroundColor: Colors.white,
          foregroundColor: const Color(0xFF26364D),
          elevation: 0,
          toolbarHeight: 78,
          centerTitle: false,
          automaticallyImplyLeading: false,
          titleSpacing: 16,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const QuizMasterBadge(
                label: 'TECHNOWIZ • QUIZ CONTROL COMMAND',
                icon: Icons.tune_rounded,
              ),
              const SizedBox(height: 4),
              const Text(
                'Quiz Control',
                style: TextStyle(
                  color: Color(0xFF0F172A),
                  fontWeight: FontWeight.w800,
                  fontSize: 20,
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: isPaused
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF16A34A),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    isPaused ? 'PAUSED' : 'ONGOING',
                    style: TextStyle(
                      color: isPaused
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF16A34A),
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
            ],
          ),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(1),
            child: Container(
              height: 1,
              color: QuizMasterColors.borderBlue.withValues(alpha: 0.4),
            ),
          ),
          actions: [
            IconButton(
              tooltip: 'Open quiz information menu',
              icon: const Icon(Icons.playlist_add_check_rounded, size: 28),
              onPressed: _showQuizInfoMenu,
            ),
            const SizedBox(width: 6),
          ],
        ),
        body: QuizMasterCircuitBackground(
          child: SafeArea(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.all(isWideLayout ? 20 : 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (_isTieBreakerActive) ...[
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 14),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                colors: [Color(0xFF9A3412), Color(0xFFEA580C)],
                              ),
                              borderRadius: BorderRadius.circular(16),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.orange.withValues(alpha: 0.3),
                                  blurRadius: 8,
                                  offset: const Offset(0, 3),
                                ),
                              ],
                            ),
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.2),
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(
                                    Icons.bolt_rounded,
                                    color: Colors.white,
                                    size: 24,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        '⚡ TIE BREAKER SHOWDOWN ACTIVE',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w900,
                                          fontSize: 14,
                                          letterSpacing: 0.8,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _tieBreakerAllResolved &&
                                                _tieBreakerLeadingName != null
                                            ? 'All ranks resolved! Top winner: $_tieBreakerLeadingName • Tap END TIE BREAKER'
                                            : (_tieBreakerLiveResolvedRanks.isNotEmpty
                                                ? '${_tieBreakerLiveResolvedRanks.length} rank${_tieBreakerLiveResolvedRanks.length == 1 ? '' : 's'} secured • Continuing for ${TieBreakerEngine.rankPlaceLabel(_tieBreakerLiveTargetRank)}'
                                                : 'Contesting ${TieBreakerEngine.rankPlaceLabel(_committedTieBreakerTargetRank)}: ${(_quizData?['tieBreakerContestantNames'] as List?)?.join(' vs ') ?? 'Tied Contestants'}'),
                                        style: TextStyle(
                                          color: Colors.white.withValues(
                                            alpha: 0.9,
                                          ),
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        // ==================================================
                        // MANUAL PAUSE MESSAGE
                        // ==================================================
                        if (isPaused && !_isFinished)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(18),
                            decoration: BoxDecoration(
                              color: Colors.orange.shade50,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: Colors.orange.shade200),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.pause_circle_filled,
                                  color: Colors.orange.shade700,
                                  size: 38,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    'QUIZ PAUSED\n'
                                    'Press RESUME QUIZ to continue from '
                                    '${_formatTimer(_secondsLeft)}.',
                                    style: TextStyle(
                                      color: Colors.orange.shade900,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),

                        if (isPaused && !_isFinished)
                          const SizedBox(height: 20),

                        // ==================================================
                        // LEVEL PAUSE MESSAGE
                        // ==================================================
                        if (isLevelPause && !_isTieBreakerActive)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(18),
                            decoration: BoxDecoration(
                              color: Colors.orange.shade50,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: Colors.orange.shade200),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.pause_circle_filled,
                                  color: Colors.orange.shade700,
                                  size: 38,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    'LEVEL $_currentLevel FINISHED\n'
                                    'Waiting for the next level to start.',
                                    style: TextStyle(
                                      color: Colors.orange.shade900,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),

                        if (isLevelPause && !_isTieBreakerActive) const SizedBox(height: 20),

                        // ==================================================
                        // LEVEL INFO  (blue icon square removed)
                        // ==================================================
                        if (!_isTieBreakerActive)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: Colors.blue.shade100),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Text(
                                  'LEVEL $_currentLevel',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: darkBlue,
                                    fontSize: 20,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  'Question ${_getQuestionNumberWithinLevel(_currentQuestion)} of $_currentLevelQuestionCount',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.black54,
                                    fontSize: 10,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'Type: $_questionType',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: Colors.black54,
                                    fontSize: 10,
                                  ),
                                ),
                              ],
                            ),
                          ),

                        // Admin-configured timer for the currently selected level.
                        // Displayed as a circle between the level summary and question.
                        Padding(
                          padding: const EdgeInsets.only(top: 12, bottom: 12),
                          child: Center(
                            child: Container(
                              width: 116,
                              height: 116,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.orange.shade50,
                                border: Border.all(
                                  color: Colors.orange.shade300,
                                  width: 1.8,
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    isCountdown
                                        ? Icons.hourglass_top_rounded
                                        : Icons.timer_outlined,
                                    color: isCountdown
                                        ? primaryBlue
                                        : Colors.orange.shade800,
                                    size: 25,
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    isCountdown
                                        ? (_countdown > 0
                                              ? '$_countdown'
                                              : 'GO!')
                                        : (_isRunning || isPaused)
                                        ? _formatTimer(_secondsLeft)
                                        : _quizData == null
                                        ? '...'
                                        : '$_configuredTimerSeconds',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      color: isCountdown
                                          ? primaryBlue
                                          : Colors.orange.shade900,
                                      fontSize: isCountdown ? 24 : 19,
                                      fontWeight: FontWeight.bold,
                                      height: 1,
                                    ),
                                  ),
                                  Text(
                                    isCountdown
                                        ? 'GET READY'
                                        : (_isRunning || isPaused)
                                        ? 'remaining'
                                        : 'sec',
                                    style: TextStyle(
                                      color: isCountdown
                                          ? primaryBlue
                                          : Colors.orange.shade800,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),

                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(18),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: Colors.blue.shade100),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'QUESTION ${_getQuestionNumberWithinLevel(_currentQuestion)}',
                                style: const TextStyle(
                                  color: primaryBlue,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                              const SizedBox(height: 15),
                              Text(
                                _questionText,
                                style: const TextStyle(
                                  color: darkBlue,
                                  fontSize: 17,
                                  fontWeight: FontWeight.w600,
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.blue.shade50,
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                child: Text(
                                  _questionType,
                                  style: const TextStyle(
                                    color: primaryBlue,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 14),
                              const Text(
                                'CORRECT ANSWER',
                                style: TextStyle(
                                  color: Colors.grey,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: Colors.green.shade50,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: Colors.green.shade200,
                                  ),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Icon(
                                      Icons.check_circle_rounded,
                                      color: Colors.green,
                                      size: 20,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _correctAnswerText,
                                        style: const TextStyle(
                                          color: Colors.green,
                                          fontSize: 15,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 20),

                        // ==================================================
                        // QUIZ CONTROLS
                        // ==================================================
                        const Text(
                          'Quiz Controls',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: darkBlue,
                          ),
                        ),

                        const SizedBox(height: 12),

                        // --------------------------------------------------
                        // COMPACT RESPONSIVE QUIZ CONTROLS
                        // --------------------------------------------------
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final currentLevel = _getLevel(_currentQuestion);
                            final lastQuestionOfCurrentLevel =
                                _getLastQuestionIndexForLevel(currentLevel) ==
                                _currentQuestion;
                            final isLastQuestionOrLevelDone =
                                lastQuestionOfCurrentLevel ||
                                (_totalQuestions > 0 &&
                                    _currentQuestion >= _totalQuestions - 1);

                            // When tie breaker is active and tie is broken (or questions done),
                            // do not show the green END QUESTION button.
                            // The red END TIE BREAKER button is the only action needed to finalize.
                            final bool tbAwaitingStart = _isTieBreakerActive &&
                                (isWaiting ||
                                    _status == 'tie_breaker_invite' ||
                                    _status == 'tie_breaker_preparation');
                            final bool hasMoreUnusedTb = _isTieBreakerActive &&
                                _findNextUnusedTieBreakerQuestionIndex(
                                      startAfter: _currentQuestion,
                                    ) >=
                                    0;
                            final bool hideTieBreakerMainButton =
                                _isTieBreakerActive &&
                                    (_tieBreakerBroken ||
                                        (!tbAwaitingStart && !hasMoreUnusedTb));

                            final compact = constraints.maxWidth < 560;
                            final columns = compact ? 2 : (hideTieBreakerMainButton ? 3 : 4);
                            const gap = 8.0;
                            final buttonWidth =
                                (constraints.maxWidth - gap * (columns - 1)) /
                                columns;

                            return Wrap(
                              spacing: gap,
                              runSpacing: gap,
                              children: [
                                if (!hideTieBreakerMainButton)
                                  SizedBox(
                                    width: buttonWidth,
                                    child: _compactControlButton(
                                      icon: _isTieBreakerActive
                                          ? (tbAwaitingStart
                                              ? Icons.play_arrow_rounded
                                              : Icons.skip_next_rounded)
                                          : (_currentQuestion == 0 &&
                                                  isWaiting &&
                                                  _quizData?['startedAt'] == null)
                                              ? Icons.play_arrow_rounded
                                              : Icons.skip_next_rounded,
                                      label: _isTieBreakerActive
                                          ? (tbAwaitingStart
                                              ? 'START QUESTION'
                                              : 'NEXT QUESTION')
                                          : _levelPreparedForStart
                                              ? 'START LEVEL $_currentLevel'
                                              : (_currentQuestion == 0 &&
                                                      isWaiting &&
                                                      _quizData?['startedAt'] ==
                                                          null)
                                                  ? 'START'
                                                  : 'NEXT QUESTION',
                                      color: _isTieBreakerActive
                                          ? (tbAwaitingStart
                                              ? Colors.green
                                              : primaryBlue)
                                          : _levelPreparedForStart ||
                                                  (_currentQuestion == 0 &&
                                                      isWaiting &&
                                                      _quizData?['startedAt'] ==
                                                          null)
                                              ? Colors.green
                                              : isLastQuestionOrLevelDone
                                                  ? Colors.grey
                                                  : primaryBlue,
                                      enabled: !_isFinished &&
                                          !_isAdvancingQuestion &&
                                          !_startingFromMainButton &&
                                          (_isTieBreakerActive
                                              ? ((tbAwaitingStart)
                                                  ? true
                                                  : (!isWaiting &&
                                                      !isCountdown &&
                                                      !_isRunning &&
                                                      _secondsLeft <= 0 &&
                                                      !_contestReviewActive &&
                                                      !_isManuallyPaused))
                                              : (_levelPreparedForStart ||
                                                  ((_currentQuestion == 0 &&
                                                          isWaiting &&
                                                          _quizData?['startedAt'] ==
                                                              null)
                                                      ? isWaiting
                                                      : (!isLastQuestionOrLevelDone &&
                                                          !isWaiting &&
                                                          !isCountdown &&
                                                          !_contestReviewActive &&
                                                          !_isManuallyPaused)))),
                                      // One primary control starts the next question or level.
                                      onTap: _isTieBreakerActive
                                          ? ((tbAwaitingStart)
                                              ? _startInitialCountdownFromButton
                                              : _confirmNextQuestion)
                                          : _levelPreparedForStart
                                              ? () async {
                                                  final targetQuestion =
                                                      _pendingQuestionIndex ??
                                                          _currentQuestion;
                                                  final targetLevel =
                                                      _pendingLevel ??
                                                          _currentLevel;
                                                  setState(
                                                    () => _levelPreparedForStart =
                                                        false,
                                                  );
                                                  await _startQuestionCountdown(
                                                    questionIndex: targetQuestion,
                                                    level: targetLevel,
                                                  );
                                                }
                                              : (_currentQuestion == 0 &&
                                                      isWaiting &&
                                                      _quizData?['startedAt'] ==
                                                          null)
                                                  ? _startInitialCountdownFromButton
                                                  : _confirmNextQuestion,
                                    ),
                                  ),
                                SizedBox(
                                  width: buttonWidth,
                                  child: _compactControlButton(
                                    icon: Icons.pause_rounded,
                                    label: 'PAUSE',
                                    color: Colors.orange,
                                    // Restore clickability after browser refresh:
                                    // the Firestore status/remaining time can be active
                                    // even if the local periodic timer flag has not
                                    // resumed yet. Do not enable PAUSE in waiting,
                                    // countdown, paused, level-finished, or review states.
                                    enabled:
                                        !_isFinished &&
                                        !isPaused &&
                                        !isWaiting &&
                                        !isCountdown &&
                                        !isLevelPause &&
                                        !_contestReviewActive &&
                                        _secondsLeft > 0 &&
                                        (_isRunning ||
                                            _status == 'active'),
                                    onTap: _pauseQuiz,
                                  ),
                                ),
                                SizedBox(
                                  width: buttonWidth,
                                  child: _compactControlButton(
                                    icon: Icons.play_circle_outline_rounded,
                                    label: 'RESUME',
                                    color: Colors.teal,
                                    enabled: isPaused && !_isFinished,
                                    onTap: _resumeQuiz,
                                  ),
                                ),
                                SizedBox(
                                  width: (compact && hideTieBreakerMainButton)
                                      ? constraints.maxWidth
                                      : buttonWidth,
                                  child: _compactControlButton(
                                    icon: Icons.flag_rounded,
                                    label: _isTieBreakerActive
                                        ? 'END TIE BREAKER'
                                        : 'END LEVEL',
                                    color: Colors.red,
                                    enabled: !_isFinished &&
                                        !_isFinishingQuiz &&
                                        !isPaused &&
                                        !isCountdown &&
                                        !_contestReviewActive &&
                                        !(_isRunning && _secondsLeft > 0),
                                    onTap: _isTieBreakerActive
                                        ? () => _confirmEndTieBreaker(
                                              isLastQuestionOrLevelDone:
                                                  isLastQuestionOrLevelDone,
                                            )
                                        : _confirmFinishQuiz,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),

                        // --------------------------------------------------
                        // PAUSE / RESUME  +  FINISH
                        //
                        // FIX: the first button toggles between PAUSE QUIZ
                        // (while running) and RESUME QUIZ (while paused).
                        // --------------------------------------------------
                        const SizedBox(height: 14),

                        // --------------------------------------------------
                        // LIVE CONTEST REQUESTS (REJECT / APPROVE)
                        // --------------------------------------------------
                        _liveContestRequestsCard(),

                        // --------------------------------------------------
                        // CONTEST REVIEW (before moving to next question)
                        // --------------------------------------------------
                        _contestReviewCard(),

                        // --------------------------------------------------
                        // NEXT QUESTION
                        // --------------------------------------------------
                        if (!_isFinished &&
                            !isWaiting &&
                            !isCountdown &&
                            !_contestReviewActive &&
                            _questions.isNotEmpty) ...[
                          _nextQuestionButton(),
                          const SizedBox(height: 14),
                        ],

                        // --------------------------------------------------
                        // FINISHED
                        // --------------------------------------------------
                        if (_isFinished)
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(18),
                            decoration: BoxDecoration(
                              color: Colors.grey.shade100,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                const Row(
                                  children: [
                                    Icon(
                                      Icons.check_circle,
                                      color: Colors.green,
                                      size: 30,
                                    ),
                                    SizedBox(width: 12),
                                    Expanded(
                                      child: Text(
                                        'This quiz has already finished.',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: darkBlue,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                SizedBox(
                                  height: 48,
                                  child: ElevatedButton.icon(
                                    onPressed: () async {
                                      await QuizMasterNavPersistence.savePage('dashboard');
                                      if (!context.mounted) return;
                                      Navigator.of(context).pushAndRemoveUntil(
                                        MaterialPageRoute(
                                          builder: (_) =>
                                              const QuizMasterDashboard(
                                            restoreLastPage: false,
                                          ),
                                        ),
                                        (route) => false,
                                      );
                                    },
                                    icon: const Icon(Icons.dashboard_rounded),
                                    label: const Text(
                                      'BACK TO DASHBOARD',
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: primaryBlue,
                                      foregroundColor: Colors.white,
                                      elevation: 0,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),

                        const SizedBox(height: 10),

                        if (isWaiting) ...[
                          _contestantReadinessCard(),
                          const SizedBox(height: 25),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ), // SafeArea
        ), // QuizMasterCircuitBackground
      ), // Scaffold
    ); // PopScope
  }

  // ============================================================
  // SUBMITTED ANSWERS POPUP (live Firestore updates)
  // ============================================================
  // ============================================================
  // ELIMINATION POPUP (contestants eliminated in any level)
  // ============================================================


  // ============================================================
  // INFO CHIP
  // ============================================================

  // ============================================================
  // COMPACT RESPONSIVE CONTROL BUTTON
  // ============================================================

  Widget _compactControlButton({
    required IconData icon,
    required String label,
    required Color color,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return SizedBox(
      height: 48,
      child: ElevatedButton(
        onPressed: enabled ? onTap : null,
        style: ElevatedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          backgroundColor: color,
          foregroundColor: Colors.white,
          disabledBackgroundColor: Colors.grey.shade300,
          disabledForegroundColor: Colors.grey.shade600,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18),
              const SizedBox(height: 2),
              Text(
                label,
                maxLines: 1,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
