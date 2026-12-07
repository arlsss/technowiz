import 'dart:async';

import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'competitor_dashboard.dart';
import 'quiz_instructions_screen.dart';
import 'quiz_preparation_screen.dart';
import 'quiz_countdown_screen.dart';
import 'technowiz_theme.dart';
import 'contestant_overall_tally_screen.dart';
import 'published_winners_dialog.dart';
import '../../navigation_persistence.dart';
import '../../services/canonical_ranking_service.dart';
import '../../services/network_connection_service.dart';
import '../../services/server_clock_service.dart';
import '../../services/tie_breaker_engine.dart';
import '../../widgets/celebration_party_poppers.dart';
import '../../utils/refresh_blocker.dart';
import '../../widgets/urgent_timer_edge_flash.dart';

class QuizScreen extends StatefulWidget {
  final String quizCode;

  const QuizScreen({super.key, required this.quizCode});

  @override
  State<QuizScreen> createState() => _QuizScreenState();
}

class _QuizScreenState extends State<QuizScreen> with WidgetsBindingObserver {
  Timer? timer;
  int? _questionEndsAtMs;
  int _activeQuestionDurationSeconds = 0;
  int _lastHandledCountdownStartMs = 0;
  String? _lastActiveTieBreakerRoundId;
  String? _cachedProfileUid;
  String _cachedUserName = '';
  String _cachedTeamName = '';
  List<String> _cachedTeamMembers = const [];
  final Map<String, int> _localTieBreakerRoundPoints = {};

  String get _activeTieBreakerRoundId =>
      (_latestQuizData['tieBreakerRoundId'] ??
              _latestQuizData['tieBreakerSessionId'] ??
              '')
          .toString()
          .trim();

  Timer? _scheduledRevealTimer;
  int _scheduledRevealTargetMs = 0;

  void _scheduleQuestionStartReveal(int targetServerMs) {
    if (_scheduledRevealTargetMs == targetServerMs &&
        (_scheduledRevealTimer?.isActive ?? false)) {
      return;
    }
    _scheduledRevealTimer?.cancel();
    _scheduledRevealTargetMs = targetServerMs;
    _scheduledRevealTimer = Timer.periodic(
      const Duration(milliseconds: 30),
      (t) {
        if (!mounted) {
          t.cancel();
          return;
        }
        if (ServerClockService.instance.nowMs >= targetServerMs) {
          t.cancel();
          _scheduledRevealTimer = null;
          _scheduledRevealTargetMs = 0;
          setState(() {});
        }
      },
    );
  }

  void _syncTimerFromEndsAt() {
    if (!mounted ||
        wasPaused ||
        _hasExitedToDashboard ||
        NetworkConnectionService.instance.isOffline) {
      return;
    }
    final int? endsAt = _questionEndsAtMs;
    if (endsAt == null) return;
    final int computed = ServerClockService.instance.computeRemainingSeconds(
      endsAtServerMs: endsAt,
      maxSeconds: _activeQuestionDurationSeconds > 0
          ? _activeQuestionDurationSeconds
          : null,
    );
    if (computed != timeLeft) {
      setState(() {
        timeLeft = computed;
        if (timeLeft <= 5 && timeLeft > 0 && !answered) {
          showHurryUp = true;
        }
      });
    }
    if (computed <= 0 && !resultRevealed) {
      timer?.cancel();
      if (!answered && !submitting) {
        saveAnswer(currentQuestion, "", timedOut: true);
      } else if (answered) {
        revealResult();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      ServerClockService.instance.sync().then((_) => _syncTimerFromEndsAt());
    }
  }

  /// Called automatically when the user recovers from an Unstable Network state.
  /// Re-syncs the authoritative server clock and pulls the freshest session and
  /// decision docs straight from Cloud Firestore server so the contestant
  /// immediately catches up to wherever the Quiz Master and other contestants
  /// currently are (and locks any question whose timer expired while offline as
  /// No Answer).
  Future<void> _handleNetworkReconnected() async {
    if (!mounted || _isExitingDueToDeletion) return;
    try {
      await ServerClockService.instance.sync(force: true);
      if (!mounted || _isExitingDueToDeletion) return;

      final sessionSnap = await FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .get(const GetOptions(source: Source.server));
      if (!mounted || _isExitingDueToDeletion) return;

      if (!sessionSnap.exists || sessionSnap.data() == null) {
        await _handleQuizDeletedByAdmin();
        return;
      }

      final freshQuizData = sessionSnap.data()!;
      _latestQuizData = freshQuizData;

      if (!_hasLoadedSessionQuestions || _sortedSessionQuestions.isEmpty) {
        _loadSessionQuestions();
      }

      // Also refresh this contestant's join_requests doc from server so any
      // proceeding / eliminated / quizFinished decision made while offline
      // takes effect immediately.
      final user = FirebaseAuth.instance.currentUser;
      if (user != null) {
        try {
          final joinSnap = await _joinRequestRef(user.uid).get(
            const GetOptions(source: Source.server),
          );
          if (!mounted) return;
          final jData = joinSnap.data();
          if (jData != null) {
            if (jData['quizFinished'] == true ||
                jData['quizEnded'] == true ||
                jData['status'] == 'finished') {
              _handleQuizFinishedAndExit();
              return;
            }
          }
        } catch (_) {}
      }

      // Recompute remaining seconds against the fresh server deadline.
      final int? freshEndsAt = ServerClockService.resolveAuthoritativeEndsAtMs(
        freshQuizData,
      );
      if (freshEndsAt != null && freshEndsAt > 0) {
        _questionEndsAtMs = freshEndsAt;
      }

      if (mounted) {
        setState(() {});
        _syncTimerFromEndsAt();
      }
    } catch (e) {
      debugPrint('QUIZ SCREEN RECONNECT SYNC ERROR: ');
    }
  }

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _contestantDecisionSubscription;
  String? _contestantDecision;
  int? _contestantDecisionLevel;
  int? _contestantDecisionRank;
  bool _showNextLevelInstructions = false;
  int? _nextLevelInstructionsLevel;

  // ==========================================================
  // CONTESTANT QUIZ PAGE PERSISTENCE
  // ==========================================================

  static const String _contestantLastPageKey = 'contestant_last_page';
  static const String _contestantQuizCodeKey = 'contestant_current_quiz_code';
  static const String _contestantQuizInstructionsKey =
      'contestant_quiz_instructions_viewed';
  static const String _contestantQuizNextReadyKey =
      'contestant_quiz_next_ready';
  String get _contestantLastProceededLevelKey =>
      'contestant_last_proceeded_level_${widget.quizCode}';
  String get _contestantNextInstructionsLevelKey =>
      'contestant_next_instructions_level_${widget.quizCode}';
  String get _contestantCongratsTabKey =>
      'contestant_quiz_congrats_tab_${widget.quizCode}';
  String get _contestantTieBreakerSpectatorTabKey =>
      'contestant_quiz_tb_spectator_tab_${widget.quizCode}';

  int? _lastProceededDecisionLevel;
  bool _hasExitedToDashboard = false;
  bool _quizFinishedForContestant = false;
  int _finishedCongratulationsTabIndex = 0; // 0: My Result, 1: Overall Tally
  bool _hasCelebrationPopperPlayed = false;
  int _lastPublishedCelebrationToken = 0;
  int _tieBreakerSpectatorTabIndex = 0; // 0: Live Showdown, 1: Standings
  bool _showTieBreakerOverallTally = false;
  bool _tieBreakerNextQuestionConfirmed = false;

  void _handleQuizFinishedAndExit() {
    if (_hasExitedToDashboard) return;
    _hasExitedToDashboard = true;
    RefreshBlocker.unblock();
    timer?.cancel();
    answered = true;
    submitting = false;
    if (mounted) {
      setState(() {
        _quizFinishedForContestant = true;
      });
    }
  }

  int timeLeft = 0;
  int previousQuestion = -1;

  int get currentQuestion {
    if (timerStartedForQuestion >= 0) {
      return timerStartedForQuestion;
    }
    final raw = int.tryParse(
      _latestQuizData['currentQuestion']?.toString() ?? '',
    );
    if (raw != null && raw >= 0) {
      return raw;
    }
    if (previousQuestion >= 0) {
      return previousQuestion;
    }
    return 0;
  }

  // Fetch questions when QuizScreen opens and refresh if needed.
  late Future<QuerySnapshot> _questionsFuture;
  List<QueryDocumentSnapshot> _sortedSessionQuestions = const [];
  Map<String, dynamic> _latestQuizData = const {};
  bool _loadingSessionQuestions = false;
  bool _hasLoadedSessionQuestions = false;
  int _rawSessionQuestionCount = 0;
  String _loadedQuestionIdsKey = '';

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _sessionDeletionSubscription;
  bool _isExitingDueToDeletion = false;

  void _listenForSessionDeletion() {
    _sessionDeletionSubscription = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .snapshots()
        .listen((snapshot) {
          if (!snapshot.exists && mounted && !_isExitingDueToDeletion) {
            _handleQuizDeletedByAdmin();
          }
        });
  }

  Future<void> _handleQuizDeletedByAdmin() async {
    if (_isExitingDueToDeletion) return;
    _isExitingDueToDeletion = true;
    RefreshBlocker.unblock();
    timer?.cancel();
    answered = true;
    submitting = false;

    await _clearQuizScreenPersistence();
    await CompetitorNavPersistence.savePage('dashboard', clearQuiz: true);

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('This quiz was deleted by the Admin.'),
        backgroundColor: Colors.red,
        duration: Duration(seconds: 4),
      ),
    );

    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) => const CompetitorDashboard(initialPage: 'dashboard'),
      ),
      (route) => false,
    );
  }

  DateTime? _lastBlockedNavNoticeAt;

  void _onBlockedQuizNavigation(String reason) {
    if (!mounted) return;
    final now = DateTime.now();
    if (_lastBlockedNavNoticeAt != null &&
        now.difference(_lastBlockedNavNoticeAt!) < const Duration(seconds: 2)) {
      return;
    }
    _lastBlockedNavNoticeAt = now;
    showTopSnackBar(
      context,
      SnackBar(
        content: Text(
          reason == 'refresh'
              ? 'Page refresh is blocked while the quiz is ongoing.'
              : 'Back navigation is blocked while the quiz is ongoing.',
        ),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    RefreshBlocker.block(onBlockedAttempt: _onBlockedQuizNavigation);
    PublishedWinnersTracker.registerActiveQuizScreen(widget.quizCode);
    WidgetsBinding.instance.addObserver(this);
    ServerClockService.instance.addSyncListener(_syncTimerFromEndsAt);
    NetworkConnectionService.instance.addReconnectListener(
      _handleNetworkReconnected,
    );
    ServerClockService.instance.sync().then((_) => _syncTimerFromEndsAt());
    _localLevelPoints.clear();
    _scoredQuestionKeys.clear();
    currentScore = 0;
    // Start loading questions immediately when this screen is opened,
    // including while the synchronized countdown is still running.
    _loadSessionQuestions();
    _rememberQuizScreen();
    _restoreQuizLocalState();
    _listenForContestantDecision();
    _listenForSessionDeletion();
  }

  @override
  void reassemble() {
    super.reassemble();
    if (_sortedSessionQuestions.isEmpty) {
      _loadSessionQuestions();
    }
  }

  void _loadSessionQuestions() {
    if (_loadingSessionQuestions) return;
    _loadingSessionQuestions = true;
    final rawQIds = _latestQuizData['questionIds'];
    final idsSnapshotKey = rawQIds is List
        ? rawQIds.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).join(',')
        : '';

    FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .get()
        .then((doc) {
          if (doc.exists && doc.data() != null) {
            _latestQuizData = doc.data()!;
          }
        })
        .catchError((_) {});

    _questionsFuture =
        FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(widget.quizCode)
            .collection('questions')
            .get()
          ..then((snapshot) {
            _loadingSessionQuestions = false;
            _hasLoadedSessionQuestions = true;
            _rawSessionQuestionCount = snapshot.docs.length;
            _loadedQuestionIdsKey = idsSnapshotKey;
            final sorted = sortSessionQuestions(snapshot.docs);
            if (!mounted) return;
            setState(() {
              _sortedSessionQuestions = sorted;
            });
          }).catchError((Object e) {
            _loadingSessionQuestions = false;
            debugPrint('LOAD SESSION QUESTIONS ERROR: $e');
          });
  }

  void _listenForContestantDecision() {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    _contestantDecisionSubscription = _joinRequestRef(user.uid).snapshots().listen(
      (snapshot) async {
        final data = snapshot.data();
        if (data?['quizFinished'] == true ||
            data?['quizEnded'] == true ||
            data?['status'] == 'finished') {
          _handleQuizFinishedAndExit();
          return;
        }
        final decision = data?['contestantDecision']?.toString();

        final decisionLevel = int.tryParse(
          data?['decisionLevel']?.toString() ?? '',
        );

        final rawRank =
            data?['rank'] ??
            data?['levelRank'] ??
            data?['currentRank'] ??
            data?['rankAtProceed'] ??
            data?['rankAtElimination'];
        final int? assignedRank = rawRank is num
            ? rawRank.toInt()
            : int.tryParse(rawRank?.toString() ?? '');

        final int currentSessionLevel =
            int.tryParse(_latestQuizData['currentLevel']?.toString() ?? '') ??
            1;

        final sessionStatus =
            _latestQuizData['status']?.toString().toLowerCase() ?? '';
        final isCountdown =
            _latestQuizData['countdownActive'] == true ||
            sessionStatus == 'countdown';
        final isActive = sessionStatus == 'active';
        final bool targetLevelIsActivelyPlaying =
            decisionLevel != null &&
            currentSessionLevel > decisionLevel &&
            (isActive || isCountdown);

        // Kung ang contestant nakapadayon na para ani nga decision level sa kasamtangang run,
        // ayaw na sila ibalik sa decision screen o i-reset ang instructions.
        final bool alreadyProceededForLevel =
            decisionLevel != null &&
            _lastProceededDecisionLevel != null &&
            _lastProceededDecisionLevel! >= decisionLevel &&
            _showNextLevelInstructions;

        if (decision != 'proceeding' && decision != 'eliminated') {
          return;
        }

        if (decision == 'proceeding' && alreadyProceededForLevel) {
          if (!mounted) return;
          // If the target level has already actively begun playing, do NOT reopen instructions!
          if (targetLevelIsActivelyPlaying) {
            setState(() {
              _contestantDecision = null;
              _showNextLevelInstructions = false;
              _nextLevelInstructionsLevel = null;
            });
            return;
          }
          final targetNext = decisionLevel + 1;
          setState(() {
            _contestantDecision = null;
            _showNextLevelInstructions = true;
            _nextLevelInstructionsLevel = targetNext;
            _showLocalLevelResults = false;
            _endedLevelToView = null;
            answered = false;
            resultRevealed = false;
          });
          return;
        }

        // Show the decision immediately when Firestore publishes it.
        // Also retire the completed level's last question result/waiting
        // state so it cannot reappear when transitioning to the next level.
        if (!mounted) return;
        setState(() {
          _contestantDecision = decision;
          _contestantDecisionLevel = decisionLevel;
          if (assignedRank != null && assignedRank > 0) {
            _contestantDecisionRank = assignedRank;
            currentRank = assignedRank;
          }
          _showNextLevelInstructions = false;
          _showLocalLevelResults = false;
          _endedLevelToView = null;
          answered = false;
          submitting = false;
          resultRevealed = false;
          nextReadyConfirmed = false;
          nextQuestionConfirmed = false;
          confirmedQuestionIndex = -1;
        });
        timer?.cancel();

        SharedPreferences.getInstance().then((prefs) async {
          if (prefs.getString(_contestantQuizCodeKey) == widget.quizCode) {
            await prefs.setBool(_contestantQuizNextReadyKey, false);
            await prefs.remove('contestant_quiz_confirmed_question');
          }
        });

        // Rank refresh is secondary UI data; it must never delay the
        // contestant's Proceeding/Eliminated decision screen.
        try {
          if (assignedRank == null || assignedRank <= 0) {
            final sessionSnap = await _sessionRef.get();
            final officialRanks = sessionSnap.data()?['officialRanks'];
            if (officialRanks is Map && officialRanks.containsKey(user.uid)) {
              final offRank = officialRanks[user.uid];
              final sRank = offRank is num
                  ? offRank.toInt()
                  : int.tryParse(offRank?.toString() ?? '');
              if (sRank != null && sRank > 0 && mounted) {
                setState(() {
                  _contestantDecisionRank = sRank;
                  currentRank = sRank;
                });
              }
            }

            if (_contestantDecisionRank == null ||
                _contestantDecisionRank! <= 0) {
              final scoreSnap = await _sessionRef
                  .collection('scores')
                  .doc(user.uid)
                  .get();
              if (scoreSnap.exists) {
                final sData = scoreSnap.data();
                final sRaw =
                    sData?['rank'] ??
                    sData?['levelRank'] ??
                    sData?['currentRank'] ??
                    sData?['rankAtProceed'];
                final int? sRank = sRaw is num
                    ? sRaw.toInt()
                    : int.tryParse(sRaw?.toString() ?? '');
                if (sRank != null && sRank > 0 && mounted) {
                  setState(() {
                    _contestantDecisionRank = sRank;
                    currentRank = sRank;
                  });
                }
              }
            }
          }
          await updateLiveRank();
        } catch (e) {
          debugPrint('REFRESH LIVE RANK AFTER DECISION ERROR: $e');
        }
      },
      onError: (Object error) {
        debugPrint('CONTESTANT DECISION LISTENER ERROR: $error');
      },
    );
  }

  Widget _contestantDecisionScreen({
    required bool eliminated,
    required int nextLevel,
    int? officialRank,
  }) {
    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          automaticallyImplyLeading: false,
          centerTitle: true,
          elevation: 0,
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
        ),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TechArenaBadge(
                      label: eliminated
                          ? 'TECHNOWIZ • STAGE RESULT'
                          : 'TECHNOWIZ • ADVANCING TO LEVEL $nextLevel',
                      icon: eliminated
                          ? Icons.flag_rounded
                          : Icons.military_tech_rounded,
                    ),
                    const SizedBox(height: 24),
                    Container(
                      width: 120,
                      height: 120,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: eliminated
                            ? const Color(0xFFFEE2E2)
                            : const Color(0xFFDCFCE7),
                        border: Border.all(
                          color: eliminated
                              ? const Color(0xFFFCA5A5)
                              : const Color(0xFF86EFAC),
                          width: 3.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color:
                                (eliminated
                                        ? Colors.red
                                        : const Color(0xFF16A34A))
                                    .withValues(alpha: 0.22),
                            blurRadius: 30,
                            spreadRadius: 3,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Center(
                        child: Container(
                          width: 90,
                          height: 90,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              colors: eliminated
                                  ? const [Color(0xFFEF4444), Color(0xFFB91C1C)]
                                  : const [
                                      Color(0xFF22C55E),
                                      Color(0xFF15803D),
                                    ],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                          ),
                          child: Icon(
                            eliminated
                                ? Icons.sentiment_dissatisfied_rounded
                                : Icons.emoji_events_rounded,
                            color: Colors.white,
                            size: 52,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      eliminated
                          ? "YOU'VE BEEN ELIMINATED"
                          : "CONGRATULATIONS!",
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: eliminated ? const Color(0xFF991B1B) : darkGreen,
                        fontSize: 27,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.5,
                      ),
                    ),
                    if (eliminated) ...[
                      const SizedBox(height: 8),
                      Text(
                        "Thank you for participating! We appreciate your great effort and dedication.",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.grey.shade600,
                          fontSize: 14.5,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 28),
                      SizedBox(
                        width: double.infinity,
                        height: 54,
                        child: ElevatedButton.icon(
                          onPressed: () async {
                            timer?.cancel();
                            await _clearQuizScreenPersistence();
                            if (!mounted) return;
                            Navigator.of(context).pushAndRemoveUntil(
                              MaterialPageRoute<void>(
                                builder: (_) => const CompetitorDashboard(),
                              ),
                              (route) => false,
                            );
                          },
                          icon: const Icon(Icons.dashboard_rounded, size: 20),
                          label: const Text(
                            'BACK TO DASHBOARD',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.4,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryGreen,
                            foregroundColor: Colors.white,
                            elevation: 3,
                            shadowColor: primaryGreen.withValues(alpha: 0.35),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (!eliminated) ...[
                      const SizedBox(height: 10),
                      Text(
                        "You proceed to Level $nextLevel",
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: darkGreen,
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 0.3,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        "You have successfully qualified for the next round!",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.grey.shade600,
                          fontSize: 14,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 24),
                      SizedBox(
                        width: double.infinity,
                        height: 54,
                        child: ElevatedButton.icon(
                          onPressed: () async {
                            if (!mounted) return;

                            final nextLevel =
                                (_contestantDecisionLevel ?? 1) + 1;
                            final currentDecisionLevel =
                                _contestantDecisionLevel ?? 1;
                            final user = FirebaseAuth.instance.currentUser;

                            // Pressing PROCEED means this contestant
                            // has moved on and is ready while reading the
                            // next level's instructions. This lets the
                            // Quiz Master's readiness list update live.
                            if (user != null) {
                              try {
                                await _joinRequestRef(user.uid).set({
                                  'ready': true,
                                  'readyResponded': true,
                                  'readyAt': FieldValue.serverTimestamp(),
                                  'readyForLevel': nextLevel,
                                  'status': 'approved',
                                  'eliminated': false,
                                  'isEliminated': false,
                                  // Clear the completed level's decision
                                  // so the listener cannot replay the old
                                  // Congratulations page after moving on.
                                  'contestantDecision': FieldValue.delete(),
                                  'decisionLevel': FieldValue.delete(),
                                  'nextLevel': FieldValue.delete(),
                                  'decisionMessage': FieldValue.delete(),
                                  'decisionAt': FieldValue.delete(),
                                }, SetOptions(merge: true));
                              } catch (e) {
                                debugPrint('SAVE NEXT LEVEL READY ERROR: $e');
                                if (!mounted) return;
                                showTopSnackBar(
                                  context,
                                  const SnackBar(
                                    content: Text(
                                      'Unable to save your Level readiness. Please try again.',
                                    ),
                                  ),
                                );
                                return;
                              }
                            }

                            if (!mounted) return;
                            setState(() {
                              _lastProceededDecisionLevel =
                                  currentDecisionLevel;
                              _nextLevelInstructionsLevel = nextLevel;
                              _showNextLevelInstructions = true;
                              _showLocalLevelResults = false;
                              _endedLevelToView = null;
                              _contestantDecision = null;
                              contestantReady = true;
                              answered = false;
                              submitting = false;
                              resultRevealed = false;
                              nextReadyConfirmed = false;
                              nextQuestionConfirmed = false;
                              confirmedQuestionIndex = -1;
                              previousQuestion = currentQuestion;
                            });
                            SharedPreferences.getInstance().then((prefs) async {
                              if (prefs.getString(_contestantQuizCodeKey) ==
                                  widget.quizCode) {
                                await prefs.setBool(
                                  _contestantQuizNextReadyKey,
                                  false,
                                );
                                await prefs.remove(
                                  'contestant_quiz_confirmed_question',
                                );
                                await prefs.setInt(
                                  _contestantLastProceededLevelKey,
                                  currentDecisionLevel,
                                );
                                await prefs.setInt(
                                  _contestantNextInstructionsLevelKey,
                                  nextLevel,
                                );
                              }
                            });
                          },
                          icon: const Icon(
                            Icons.arrow_forward_rounded,
                            size: 20,
                          ),
                          label: Text(
                            'PROCEED TO LEVEL $nextLevel',
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.7,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryGreen,
                            foregroundColor: Colors.white,
                            elevation: 3,
                            shadowColor: primaryGreen.withValues(alpha: 0.35),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 20),
                    const Text(
                      "TechNoWiz • Competition Arena",
                      style: TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _rememberQuizScreen() async {
    await CompetitorNavPersistence.savePage(
      'quiz_screen',
      quizCode: widget.quizCode,
    );
  }

  Future<void> _restoreQuizLocalState() async {
    final prefs = await SharedPreferences.getInstance();
    final savedQuizCode = prefs.getString(_contestantQuizCodeKey);

    if (savedQuizCode != widget.quizCode || !mounted) {
      return;
    }

    final instructionsViewed =
        prefs.getBool(_contestantQuizInstructionsKey) ?? false;
    final savedConfirmedQuestion =
        prefs.getInt('contestant_quiz_confirmed_question') ?? -1;
    final nextReady =
        (prefs.getBool(_contestantQuizNextReadyKey) ?? false) &&
        (savedConfirmedQuestion == currentQuestion);
    final savedProceededLevel = prefs.getInt(_contestantLastProceededLevelKey);
    final savedInstructionsLevel = prefs.getInt(
      _contestantNextInstructionsLevelKey,
    );
    final savedCongratsTab = prefs.getInt(_contestantCongratsTabKey);
    final savedSpectatorTab = prefs.getInt(
      _contestantTieBreakerSpectatorTabKey,
    );

    if (!mounted) return;

    setState(() {
      instructionsShownThisSession = instructionsViewed;
      nextReadyConfirmed = nextReady;
      confirmedQuestionIndex = nextReady ? currentQuestion : -1;
      if (savedProceededLevel != null) {
        _lastProceededDecisionLevel = savedProceededLevel;
      }
      if (savedInstructionsLevel != null && savedInstructionsLevel > 1) {
        _nextLevelInstructionsLevel = savedInstructionsLevel;
      }
      if (_lastPublishedCelebrationToken == 0 &&
          _latestQuizData['publishedWinners'] != true &&
          savedCongratsTab != null &&
          (savedCongratsTab == 0 || savedCongratsTab == 1)) {
        _finishedCongratulationsTabIndex = savedCongratsTab;
      }
      if (savedSpectatorTab != null &&
          (savedSpectatorTab == 0 || savedSpectatorTab == 1)) {
        _tieBreakerSpectatorTabIndex = savedSpectatorTab;
      }
    });
  }

  Future<void> _saveQuizTabIndex(String key, int index) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(key, index);
    } catch (_) {}
  }

  Future<void> _clearQuizScreenPersistence() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(_contestantLastPageKey);
    await prefs.remove(_contestantQuizCodeKey);
    await prefs.remove(_contestantQuizInstructionsKey);
    await prefs.remove(_contestantQuizNextReadyKey);
    await prefs.remove('contestant_quiz_confirmed_question');
    await prefs.remove(_contestantLastProceededLevelKey);
    await prefs.remove(_contestantNextInstructionsLevelKey);
    await prefs.remove(_contestantCongratsTabKey);
    await prefs.remove(_contestantTieBreakerSpectatorTabKey);
    await prefs.remove('contestant_last_proceeded_level');
    await prefs.remove('contestant_next_instructions_level');
    await prefs.setString(_contestantLastPageKey, 'dashboard');
  }

  bool answered = false;
  bool submitting = false;
  bool showHurryUp = false;

  // Prevent a timer-expiry race when an answer is still being saved.
  bool _timerExpiredWhileSubmitting = false;

  // Set to true while the Quiz Master has the quiz manually paused.
  // Used to restart the question timer from the remaining seconds
  // when the Quiz Master resumes.
  bool wasPaused = false;
  int _pausedRemainingSeconds = 0;
  int? _lastHandledResumeCount;
  DateTime? _localResumeStartedAt;
  int _localResumeQuestionIndex = -1;
  int _localResumeInitialSeconds = 0;

  // ==========================================================
  // RESULT STATE
  // ==========================================================

  // The result is revealed as soon as the contestant submits an answer
  // (or when the timer reaches 0 if the contestant did not answer).
  bool resultRevealed = false;

  bool currentAnswerTimedOut = false;

  // ==========================================================
  // CONTEST STATE
  // ==========================================================

  bool lastAnswerCorrect = false;
  bool contestSubmitting = false;
  bool contestProcessingApproval = false;

  String contestStatus = "none";
  String? contestRequestId;
  String contestRejectComment = "";

  String? selectedAnswer;
  String currentCorrectAnswer = "";
  String currentQuestionType = "Multiple Choice";

  // The question currently being controlled by Quizmaster.
  // This always comes from quiz_sessions/{quizCode}/questions.
  Map<String, dynamic>? currentQuestionData;
  String? currentQuestionDocId;

  final TextEditingController answerInputController = TextEditingController();

  final TextEditingController contestExplanationController =
      TextEditingController();

  int currentScore = 0;
  int currentRank = 0;
  int totalPlayers = 0;

  // Cached level position for the result screen, which is rendered
  // before the questions FutureBuilder in build().
  int _currentLevelQuestionNumber = 0;
  int _currentLevelQuestionTotal = 0;
  int _currentQuestionLevel = 1;
  final Map<int, int> _localLevelPoints = {};
  final Set<String> _scoredQuestionKeys = <String>{};
  bool _showLocalLevelResults = false;
  int? _endedLevelToView;

  // ==========================================================
  // READY CHECK / SYNCHRONIZED COUNTDOWN STATE
  // ==========================================================

  bool readyCheckDialogShown = false;
  bool contestantReady = false;
  String? lastReadyCheckId;

  // Shows the instructions only once during this quiz session.
  // Ready Check repeats for every question, but the instructions do not.
  bool showQuizInstructions = false;
  bool instructionsShownThisSession = false;

  // Internal flag: true when the contestant is allowed to move on from
  // the result screen to the next question. It is set automatically
  // when the Quiz Master moves on (next question / level pause / finish).
  bool nextQuestionConfirmed = false;
  String? nextQuestionReadySavedForId;
  String? readyStatusSavedForId;
  String? currentReadyCheckId;

  // NEW: true after the contestant presses CONFIRM on the result screen
  // ("YOU ARE READY?" card). CANCEL sets it back to false.
  bool nextReadyConfirmed = false;
  int confirmedQuestionIndex = -1;
  bool _tieBreakerInviteConfirmed = false;
  String? _confirmedTieBreakerSessionId;
  bool _refreshedQuestionsForTieBreaker = false;

  // Prevent the 30-second question timer from starting while
  // the Quiz Master is still running the ready check/countdown.
  int timerStartedForQuestion = -1;

  // Displayed countdown value coming from Firestore.
  int synchronizedCountdown = 0;

  // Keeps the GO screen visible during the short Firestore hand-off after
  // countdownActive becomes false, so the waiting room cannot flash briefly.
  bool _countdownWasActive = false;

  // First question only: once the initial countdown has started, do not send
  // the contestant back to Waiting Room while Firestore updates the first
  // question's status/timer in separate snapshots.
  bool _firstQuestionCountdownHandoff = false;

  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color darkGreen = Color(0xFF166534);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color softGreen = Color(0xFFE8F7EC);
  static const Color borderGreen = Color(0xFFDCEFE1);
  static const Color textDark = Color(0xFF172033);

  // ==========================================================
  // LEVEL / POINTS
  // ==========================================================

  int getLevelFromQuestionNumber(int questionNumber) {
    if (questionNumber <= 0) return 1;
    return ((questionNumber - 1) ~/ 10) + 1;
  }

  int getLevelFromSessionQuestion(
    Map<String, dynamic> question, {
    int fallbackQuestionNumber = 1,
    String? docId,
  }) {
    // 1. Check if the question is assigned to a specific level in levelQuestions mapping
    final qId =
        (docId ??
                question['questionId'] ??
                question['id'] ??
                question['docId'] ??
                '')
            .toString()
            .trim();
    final rawLevelQuestions = _latestQuizData['levelQuestions'];
    if (qId.isNotEmpty && rawLevelQuestions is Map) {
      for (final entry in rawLevelQuestions.entries) {
        if (entry.value is List) {
          final list = entry.value as List;
          final bool containsId = list.any(
            (item) => item.toString().trim() == qId,
          );
          if (containsId) {
            final m = RegExp(r'(\d+)').firstMatch(entry.key.toString());
            if (m != null) {
              final parsed = int.tryParse(m.group(1)!);
              if (parsed != null && parsed > 0) return parsed;
            }
          }
        }
      }
    }

    // 2. Check sessionLevel explicitly (e.g. "Level 1" or 1)
    final rawSessionLevel = question['sessionLevel'];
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

    // 3. If the active quiz is currently running a specific level, use it
    final activeLevel =
        int.tryParse(_latestQuizData['currentLevel']?.toString() ?? '') ?? 0;
    if (activeLevel > 0) {
      return activeLevel;
    }

    // 4. Fallback to question['level']
    final raw = question['level'];
    if (raw is num) {
      final value = raw.toInt();
      if (value > 0) return value;
    }

    final text = raw?.toString().trim() ?? '';
    final match = RegExp(r'(\d+)').firstMatch(text);

    if (match != null) {
      final value = int.tryParse(match.group(1)!);
      if (value != null && value > 0) return value;
    }

    return getLevelFromQuestionNumber(fallbackQuestionNumber);
  }

  int? _parsePoints(dynamic source) {
    if (source == null) return null;
    if (source is num && source > 0) return source.toInt();
    if (source is! Map) {
      final parsed = int.tryParse(source.toString().trim());
      if (parsed != null && parsed > 0) return parsed;
      return null;
    }

    const keys = [
      'pointsPerCorrectAnswer',
      'points_per_correct_answer',
      'pointsPerQuestion',
      'points_per_question',
      'pointsPerCorrect',
      'points',
      'point',
      'pointValue',
      'point_value',
      'pts',
      'correctAnswerPoints',
      'scorePerQuestion',
      'scoreValue',
      'questionPoints',
    ];

    for (final key in keys) {
      final value = source[key];
      if (value is num && value > 0) return value.toInt();
      if (value != null) {
        final parsed = int.tryParse(value.toString().trim());
        if (parsed != null && parsed > 0) return parsed;
      }
    }
    return null;
  }

  int getPointsForLevel(
    int level, {
    Map<String, dynamic>? question,
    Map<String, dynamic>? sessionData,
    bool? isTieBreaker,
  }) {
    final quizData = sessionData ?? _latestQuizData;
    final bool isTb =
        isTieBreaker == true ||
        (isTieBreaker == null &&
            (_isCurrentlyInTieBreaker() ||
                quizData['tieBreakerActive'] == true ||
                level == 0));
    if (isTb) {
      return 1;
    }

    final int effectiveLevel = level > 0
        ? level
        : (int.tryParse(quizData['currentLevel']?.toString() ?? '') ?? 1);

    // 1. Check quiz session levelSettings configured by Admin FIRST!
    final rawLevelSettings =
        quizData['levelSettings'] ??
        quizData['levels'] ??
        (quizData['settings'] is Map
            ? quizData['settings']['levelSettings']
            : null) ??
        (quizData['quizSettings'] is Map
            ? quizData['quizSettings']['levelSettings']
            : null);
    if (rawLevelSettings is Map) {
      final target = 'level$effectiveLevel';
      for (final entry in rawLevelSettings.entries) {
        final norm = entry.key.toString().toLowerCase().replaceAll(
          RegExp(r'[^a-z0-9]'),
          '',
        );
        if (norm == target || norm == '$effectiveLevel') {
          if (entry.value is Map) {
            final lp = _parsePoints(
              Map<String, dynamic>.from(entry.value as Map),
            );
            if (lp != null && lp > 0) return lp;
          } else if (entry.value is num && (entry.value as num) > 0) {
            return (entry.value as num).toInt();
          } else if (entry.value != null) {
            final p = int.tryParse(entry.value.toString().trim());
            if (p != null && p > 0) return p;
          }
        }
      }
    } else if (rawLevelSettings is List) {
      for (final item in rawLevelSettings) {
        if (item is Map) {
          final lvlVal =
              item['level'] ?? item['levelNumber'] ?? item['sessionLevel'];
          final m = RegExp(r'(\d+)').firstMatch(lvlVal?.toString() ?? '');
          final lvlNum = m != null ? int.tryParse(m.group(1)!) : null;
          if (lvlNum == effectiveLevel) {
            final lp = _parsePoints(item);
            if (lp != null && lp > 0) return lp;
          }
        }
      }
    }

    // 2. Check top-level session keys configured by Admin
    for (final key in [
      'level${effectiveLevel}Points',
      'level${effectiveLevel}PointsPerCorrectAnswer',
      'level${effectiveLevel}PointsPerQuestion',
      'level${effectiveLevel}PointValue',
      'pointsLevel$effectiveLevel',
      'pointsPerQuestionLevel$effectiveLevel',
      'level_${effectiveLevel}_points',
      'level_${effectiveLevel}_pts',
      'level${effectiveLevel}_points_per_correct_answer',
    ]) {
      final v = quizData[key];
      final p = _parsePoints(v);
      if (p != null && p > 0) return p;
    }

    // 3. Check question-level points if explicitly set on question
    if (question != null) {
      final qp = _parsePoints(question);
      if (qp != null && qp > 0) return qp;
    }

    // 4. Check if any question in this level has configured points
    if (_sortedSessionQuestions.isNotEmpty) {
      for (final qDoc in _sortedSessionQuestions) {
        final qData = qDoc.data() as Map<String, dynamic>?;
        if (qData != null &&
            getLevelFromSessionQuestion(qData) == effectiveLevel) {
          final p = _parsePoints(qData);
          if (p != null && p > 0) return p;
        }
      }
    }

    // 5. Fallback default based on level (Level 1 = 1, Level 2 = 2, Level 3 = 3)
    switch (effectiveLevel) {
      case 1:
        return 1;
      case 2:
        return 2;
      case 3:
        return 3;
      default:
        return effectiveLevel > 0 ? effectiveLevel : 1;
    }
  }

  // ==========================================================
  // USER PROFILE CACHE FOR LIVE RANKING
  // ==========================================================
  static final Map<String, Map<String, dynamic>> _userProfileCache = {};

  void _prefetchUserProfile(String uid) {
    if (uid.isEmpty || _userProfileCache.containsKey(uid)) return;
    _userProfileCache[uid] = const {};
    FirebaseFirestore.instance
        .collection('users')
        .doc(uid)
        .get()
        .then((snap) {
          if (snap.exists && snap.data() != null) {
            _userProfileCache[uid] = snap.data()!;
            if (mounted) setState(() {});
          }
        })
        .catchError((e) {
          debugPrint("PREFETCH USER ERROR: $e");
        });
  }

  // ==========================================================
  // USER NAME
  // ==========================================================

  Future<void> _ensureMyProfileCached(String uid) async {
    if (uid.isEmpty || _cachedProfileUid == uid) return;
    _cachedProfileUid = uid;
    try {
      final cached = _userProfileCache[uid];
      Map<String, dynamic>? userData = (cached != null && cached.isNotEmpty)
          ? cached
          : null;
      if (userData == null) {
        final doc = await FirebaseFirestore.instance
            .collection('users')
            .doc(uid)
            .get();
        if (doc.exists && doc.data() != null) {
          userData = doc.data()!;
          _userProfileCache[uid] = userData;
        }
      }
      if (userData != null) {
        _cachedTeamName = (userData['teamName'] ?? '').toString().trim();
        final rawMembers = userData['teamMembers'] ?? userData['members'];
        if (rawMembers is List) {
          _cachedTeamMembers = rawMembers
              .map(
                (e) => e is Map
                    ? (e['name'] ?? '').toString().trim()
                    : e.toString().trim(),
              )
              .where((s) => s.isNotEmpty)
              .toList();
        }
        _cachedUserName = CanonicalRankingService.resolveDisplayName(
          uid: uid,
          userData: userData,
        );
      }
    } catch (e) {
      debugPrint("CACHE PROFILE ERROR: $e");
    }
    if (_cachedUserName.isEmpty) {
      final dn = FirebaseAuth.instance.currentUser?.displayName?.trim() ?? '';
      _cachedUserName =
          (dn.isNotEmpty &&
              !CanonicalRankingService.looksLikeRawUid(dn, knownUid: uid))
          ? dn
          : 'Contestant';
    }
  }

  Future<String> getUserName(String uid) async {
    await _ensureMyProfileCached(uid);
    if (_cachedProfileUid == uid && _cachedUserName.isNotEmpty) {
      return _cachedUserName;
    }
    try {
      final cached = _userProfileCache[uid];
      if (cached != null && cached.isNotEmpty) {
        return CanonicalRankingService.resolveDisplayName(
          uid: uid,
          userData: cached,
        );
      }
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .get();
      if (doc.exists && doc.data() != null) {
        _userProfileCache[uid] = doc.data()!;
        return CanonicalRankingService.resolveDisplayName(
          uid: uid,
          userData: doc.data(),
        );
      }
    } catch (e) {
      debugPrint("GET USER NAME ERROR: $e");
    }
    return 'Contestant';
  }

  // ==========================================================
  // NORMALIZE & MATCH HELPERS
  // ==========================================================

  String normalizeAnswer(String value) {
    return value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[\u2010-\u2015]'), '-')
        .replaceAll(RegExp(r'[\u2018\u2019]'), "'")
        .replaceAll(RegExp(r'[\u201C\u201D]'), '"')
        .replaceAll(RegExp(r'\[|\{'), '(')
        .replaceAll(RegExp(r'\]|\}'), ')')
        .replaceAll(RegExp(r'\s*\(\s*'), ' ( ')
        .replaceAll(RegExp(r'\s*\)\s*'), ' ) ')
        .replaceAll(RegExp(r'\s*:\s*'), ' : ')
        .replaceAll(RegExp(r'\s*-\s*'), ' - ')
        .replaceAll(RegExp(r'\s*/\s*'), ' / ')
        .replaceAll(RegExp(r'\s*,\s*'), ' , ')
        .replaceAll(RegExp(r'(?<=\w)\.(?=\s|$)'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  String _stripPunctuation(String value) {
    return value
        .toLowerCase()
        .replaceAll(RegExp(r'[\u2010-\u2015]'), ' ')
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  String _sortTokens(String value) {
    final tokens = _stripPunctuation(
      value,
    ).split(' ').where((t) => t.isNotEmpty).toList();
    tokens.sort();
    return tokens.join(' ');
  }

  List<String> getExpandedAnswerVariants(String rawAnswer) {
    final variants = <String>{};
    final trimmed = rawAnswer.trim();
    if (trimmed.isEmpty) return [];

    variants.add(trimmed);

    // 1. Parentheses/brackets: e.g. "DNS (Domain Name System)" or "DNS(Domain Name System)"
    final parenMatch = RegExp(
      r'^(.*?)\s*[\(\[\{](.*?)[\)\]\}]\s*$',
    ).firstMatch(trimmed);
    if (parenMatch != null) {
      final part1 = parenMatch.group(1)?.trim() ?? '';
      final part2 = parenMatch.group(2)?.trim() ?? '';
      if (part1.isNotEmpty && part2.isNotEmpty) {
        variants.add('$part1 ($part2)');
        variants.add('$part2 ($part1)');
        variants.add('$part1 - $part2');
        variants.add('$part2 - $part1');
        variants.add('$part1 $part2');
        variants.add('$part2 $part1');
        // Do NOT add part1 or part2 alone. The complete answer is required!
      }
    }

    // 2. Dash, colon, or slash: e.g. "DNS - Domain Name System"
    final delimMatch = RegExp(r'^(.*?)\s*[:\-\/]\s*(.*?)$').firstMatch(trimmed);
    if (delimMatch != null) {
      final part1 = delimMatch.group(1)?.trim() ?? '';
      final part2 = delimMatch.group(2)?.trim() ?? '';
      if (part1.isNotEmpty && part2.isNotEmpty) {
        variants.add('$part1 ($part2)');
        variants.add('$part2 ($part1)');
        variants.add('$part1 - $part2');
        variants.add('$part2 - $part1');
        variants.add('$part1 $part2');
        variants.add('$part2 $part1');
      }
    }

    return variants.toList();
  }

  bool _isAnswerMatch(String submitted, String accepted) {
    final subTrim = submitted.trim();
    final accTrim = accepted.trim();
    if (subTrim.isEmpty || accTrim.isEmpty) return false;

    // 1. Exact case-insensitive match
    if (subTrim.toLowerCase() == accTrim.toLowerCase()) {
      return true;
    }

    // 2. Spacing around delimiters normalized match
    final normSub = normalizeAnswer(subTrim);
    final normAcc = normalizeAnswer(accTrim);
    if (normSub == normAcc) {
      return true;
    }

    // 3. Punctuation stripped match
    final stripSub = _stripPunctuation(subTrim);
    final stripAcc = _stripPunctuation(accTrim);
    if (stripSub.isNotEmpty && stripSub == stripAcc) {
      return true;
    }

    // 4. Token-sorted match (handles "Domain Name System (DNS)" vs "DNS (Domain Name System)")
    final sortSub = _sortTokens(subTrim);
    final sortAcc = _sortTokens(accTrim);
    if (sortSub.isNotEmpty && sortSub == sortAcc) {
      return true;
    }

    return false;
  }

  // ==========================================================
  // QUESTION TYPE
  // ==========================================================

  String getQuestionType(Map<String, dynamic> question) {
    final type = question['questionType']?.toString().trim();

    if (type != null && type.isNotEmpty) {
      final lower = type.toLowerCase();
      if (lower == 'true/false' || lower == 'true or false') {
        return "True or False";
      }
      if (lower.contains('identif')) return "Identification";
      if (lower.contains('enum')) return "Enumeration";
      if (lower == 'multiple choice' || lower == 'mcq') {
        return "Multiple Choice";
      }
      if (lower.contains('fill in the blank') ||
          lower.contains('fill-in-the-blank') ||
          lower.contains('fill blank')) {
        return "Fill in the Blank";
      }
      return type;
    }

    // Admin's assigned-session copy keeps the original answer/options
    // data even on older sessions where questionType was not copied.
    // Infer the type so the contestant still sees the correct UI.
    final options = question['options'];
    if (options is List && options.isNotEmpty) {
      return "Multiple Choice";
    }

    final rawCorrect = question['correctAnswer'];

    if (rawCorrect is List) {
      return "Enumeration";
    }

    final correctText = rawCorrect?.toString().trim().toLowerCase() ?? '';

    if (correctText == 'true' || correctText == 'false') {
      return "True or False";
    }

    return "Identification";
  }

  // ==========================================================
  // SESSION QUESTION ORDER
  //
  // IMPORTANT:
  // Only questions assigned by Admin to this quiz are used.
  // The Admin stores them in:
  // quiz_sessions/{quizCode}/questions/{questionId}
  // with sessionLevel + order.
  // ==========================================================

  List<QueryDocumentSnapshot> sortSessionQuestions(
    List<QueryDocumentSnapshot> docs,
  ) {
    // MUST match QuizControlScreen._sortSelectedQuestions exactly:
    // level -> order -> createdAt -> document ID.
    // currentQuestion is a global index into this sorted list.
    final isTieBreakerActive = _latestQuizData['tieBreakerActive'] == true;
    final filtered = docs.where((doc) {
      final data = doc.data() as Map<String, dynamic>;
      final isTB = data['isTieBreaker'] == true;
      final sessionLevel = (data['sessionLevel'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final isTieLevel = sessionLevel == 'tie breaker';
      if (isTieBreakerActive) {
        return isTB || isTieLevel;
      }
      if (isTB || isTieLevel) return false;
      return true;
    }).toList();
    final sourceDocs = (isTieBreakerActive && filtered.isEmpty)
        ? docs
        : filtered;
    final sorted = [...sourceDocs];
    if (isTieBreakerActive) {
      final rawTbIds =
          _latestQuizData['tieBreakerQuestionIds'] ??
          _latestQuizData['levelQuestions']?['Tie Breaker'] ??
          _latestQuizData['levelQuestions']?['tie breaker'];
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

      sorted.sort((a, b) {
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

      return sorted;
    }

    int getLevel(QueryDocumentSnapshot doc) {
      final data = doc.data() as Map<String, dynamic>;

      // 1. Check if the question is assigned to a specific level in levelQuestions mapping
      final qId = doc.id;
      final rawLevelQuestions = _latestQuizData['levelQuestions'];
      if (rawLevelQuestions is Map) {
        for (final entry in rawLevelQuestions.entries) {
          if (entry.value is List) {
            final list = entry.value as List;
            if (list.any((item) => item.toString().trim() == qId)) {
              final m = RegExp(r'(\d+)').firstMatch(entry.key.toString());
              if (m != null) {
                final parsed = int.tryParse(m.group(1)!);
                if (parsed != null && parsed > 0) return parsed;
              }
            }
          }
        }
      }

      final raw = data['sessionLevel'] ?? data['level'];

      if (raw is num && raw.toInt() > 0) return raw.toInt();

      final text = raw?.toString().trim().toLowerCase() ?? '';
      final match = RegExp(r'\d+').firstMatch(text);
      if (match != null) {
        final parsed = int.tryParse(match.group(0)!);
        if (parsed != null && parsed > 0) return parsed;
      }

      // Keep missing levels at the end, as in QuizControlScreen.
      return 999999;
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

    sorted.sort((a, b) {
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

    return sorted;
  }

  // ==========================================================
  // QUESTION OPTIONS
  // ==========================================================

  List<String> getQuestionOptions(Map<String, dynamic> question) {
    final rawOptions = question['options'];

    if (rawOptions is List) {
      return rawOptions
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }

    return [
      question['optionA']?.toString().trim() ?? '',
      question['optionB']?.toString().trim() ?? '',
      question['optionC']?.toString().trim() ?? '',
      question['optionD']?.toString().trim() ?? '',
    ].where((e) => e.isNotEmpty).toList();
  }

  // ==========================================================
  // CORRECT ANSWER
  // ==========================================================

  bool _isTextInputQuestion(String type) {
    return type == "Identification" ||
        type == "Enumeration" ||
        type == "Fill in the Blank";
  }

  String getCorrectAnswer(Map<String, dynamic> question) {
    final qType = getQuestionType(question).toLowerCase();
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

      addVal(question['correctAnswers']);
      addVal(question['acceptedAnswers']);
      addVal(question['alternateAnswers']);
      addVal(question['correctAnswer']);
      addVal(question['answer']);
      if (all.isNotEmpty) {
        return all.join(' / ');
      }
    }

    if (qType == 'fill in the blank') {
      final rawFill =
          (question['correctAnswer'] ?? question['answer'] ?? '')
              .toString()
              .trim();
      final options = getQuestionOptions(question);
      if (options.isNotEmpty) {
        switch (rawFill.toUpperCase()) {
          case 'A':
            return options[0];
          case 'B':
            if (options.length > 1) return options[1];
            break;
          case 'C':
            if (options.length > 2) return options[2];
            break;
          case 'D':
            if (options.length > 3) return options[3];
            break;
        }
      }
      if (rawFill.isNotEmpty) return rawFill;
      final list = question['correctAnswers'] ?? question['acceptedAnswers'];
      if (list is List && list.isNotEmpty) {
        final first = list.first.toString().trim();
        if (first.isNotEmpty) return first;
      }
    }

    final rawValue = question['correctAnswer'];

    if (rawValue is List) {
      return rawValue
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .join(', ');
    }

    final rawCorrect = rawValue?.toString().trim() ?? '';
    final options = getQuestionOptions(question);

    switch (rawCorrect.toUpperCase()) {
      case 'A':
        return options.isNotEmpty ? options[0] : rawCorrect;
      case 'B':
        return options.length > 1 ? options[1] : rawCorrect;
      case 'C':
        return options.length > 2 ? options[2] : rawCorrect;
      case 'D':
        return options.length > 3 ? options[3] : rawCorrect;
    }

    for (final option in options) {
      if (rawCorrect.toLowerCase() == option.toLowerCase()) {
        return option;
      }
    }

    return rawCorrect;
  }

  // ==========================================================
  // ACCEPTED ANSWERS
  // ==========================================================

  List<String> getAcceptedAnswers(Map<String, dynamic> question) {
    // IMPORTANT:
    // Always include the Admin's main correctAnswer and expanded variants.
    // Handles parentheses (e.g. "DNS (Domain Name System)"), acronyms,
    // swapped word orders, and punctuation-spacing variations.
    final accepted = <String>{};

    void addAnswer(dynamic value) {
      if (value == null) return;
      if (value is List) {
        for (final item in value) {
          addAnswer(item);
        }
        return;
      }

      final raw = value.toString().trim();
      if (raw.isEmpty) return;

      final variants = getExpandedAnswerVariants(raw);
      for (final v in variants) {
        final normalized = normalizeAnswer(v);
        if (normalized.isNotEmpty) {
          accepted.add(normalized);
        }
      }
    }

    // Main Admin answer — MUST be accepted first.
    addAnswer(question['correctAnswer']);

    // Also accept the resolved/displayed answer.
    final resolvedCorrectAnswer = getCorrectAnswer(question);
    if (resolvedCorrectAnswer.isNotEmpty) {
      addAnswer(resolvedCorrectAnswer);
    }

    // Additional accepted/alternate answers, if Admin stored them.
    addAnswer(question['correctAnswers']);
    addAnswer(question['answer']);
    addAnswer(question['acceptedAnswers']);
    addAnswer(question['alternateAnswers']);

    return accepted.toList();
  }

  List<String> _rawAcceptedAnswersList(Map<String, dynamic> question) {
    final items = <String>[];
    final seen = <String>{};
    void addRaw(dynamic value) {
      if (value == null) return;
      if (value is List) {
        for (final item in value) {
          addRaw(item);
        }
        return;
      }
      final raw = value.toString().trim();
      if (raw.isNotEmpty && seen.add(raw)) {
        items.add(raw);
      }
    }

    addRaw(question['correctAnswers']);
    addRaw(question['acceptedAnswers']);
    addRaw(question['alternateAnswers']);
    addRaw(question['correctAnswer']);
    addRaw(question['answer']);
    return items;
  }

  // ==========================================================
  // ENUMERATION
  // ==========================================================

  List<String> parseEnumerationAnswers(String input) {
    return input
        .split(RegExp(r'[,;\n]'))
        .map((s) => s.trim())
        .where((answer) => answer.isNotEmpty)
        .toList();
  }

  List<String> getEnumerationCorrectItems(Map<String, dynamic> question) {
    final items = <String>[];
    void extract(dynamic val) {
      if (val == null) return;
      if (val is List) {
        for (final item in val) {
          extract(item);
        }
        return;
      }
      final str = val.toString().trim();
      if (str.isEmpty) return;
      if (str.contains(',') || str.contains(';') || str.contains('\n')) {
        final split = str
            .split(RegExp(r'[,;\n]'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty);
        items.addAll(split);
      } else {
        items.add(str);
      }
    }

    extract(question['correctAnswer']);
    if (items.isEmpty) {
      extract(question['correctAnswers']);
    }
    return items;
  }

  // ==========================================================
  // CHECK ANSWER
  // ==========================================================

  bool isAnswerCorrect(Map<String, dynamic> question, String submittedAnswer) {
    if (submittedAnswer.trim().isEmpty) {
      return false;
    }

    final questionType = getQuestionType(question);

    if (questionType == "Enumeration") {
      final submittedAnswers = parseEnumerationAnswers(submittedAnswer);
      final correctItems = getEnumerationCorrectItems(question);

      if (submittedAnswers.isEmpty || correctItems.isEmpty) {
        return false;
      }

      if (submittedAnswers.length != correctItems.length) {
        return false;
      }

      final matchedIndices = <int>{};
      for (final sub in submittedAnswers) {
        int found = -1;
        for (int i = 0; i < correctItems.length; i++) {
          if (!matchedIndices.contains(i)) {
            final variants = getExpandedAnswerVariants(correctItems[i]);
            bool match = _isAnswerMatch(sub, correctItems[i]);
            if (!match) {
              for (final v in variants) {
                if (_isAnswerMatch(sub, v)) {
                  match = true;
                  break;
                }
              }
            }
            if (match) {
              found = i;
              break;
            }
          }
        }
        if (found != -1) {
          matchedIndices.add(found);
        } else {
          return false;
        }
      }

      return matchedIndices.length == correctItems.length;
    }

    if (questionType == "Identification") {
      // Identification is strictly exact & case-sensitive against the
      // Admin-configured accepted answers (e.g., "CPU" != "cpu").
      // Mismatched casing is marked wrong so the contestant can contest it.
      final sub = submittedAnswer.trim();
      final rawAcceptedList = _rawAcceptedAnswersList(question);
      if (rawAcceptedList.isEmpty) {
        final fallback = getCorrectAnswer(question).trim();
        return fallback.isNotEmpty && sub == fallback;
      }
      for (final rawAccepted in rawAcceptedList) {
        if (sub == rawAccepted.trim()) {
          return true;
        }
      }
      return false;
    }

    if (questionType == "Fill in the Blank") {
      // Fill in the Blank has one single typed answer (no choices).
      final singleCorrect = getCorrectAnswer(question).trim();
      if (singleCorrect.isEmpty) return false;
      return _isAnswerMatch(submittedAnswer, singleCorrect);
    }

    // Check every Admin-configured accepted answer directly first
    // (critical for Identification questions with multiple accepted answers).
    for (final rawAccepted in _rawAcceptedAnswersList(question)) {
      if (_isAnswerMatch(submittedAnswer, rawAccepted)) {
        return true;
      }
      for (final variant in getExpandedAnswerVariants(rawAccepted)) {
        if (_isAnswerMatch(submittedAnswer, variant)) {
          return true;
        }
      }
    }

    // Direct check against resolved correct answer (handles options text, normalization)
    final correctAnswer = getCorrectAnswer(question);
    if (_isAnswerMatch(submittedAnswer, correctAnswer)) {
      return true;
    }

    if (questionType == "True or False") {
      final sub = submittedAnswer.trim().toLowerCase();
      final cor = correctAnswer.trim().toLowerCase();
      if (sub == cor) return true;
      if ((sub == "true" || sub == "t") && (cor == "true" || cor == "t")) {
        return true;
      }
      if ((sub == "false" || sub == "f") && (cor == "false" || cor == "f")) {
        return true;
      }
      return _isAnswerMatch(submittedAnswer, cor);
    }

    final acceptedList = getAcceptedAnswers(question);
    for (final accepted in acceptedList) {
      if (_isAnswerMatch(submittedAnswer, accepted)) {
        return true;
      }
    }

    return false;
  }

  // ==========================================================
  // START TIMER
  //
  // IMPORTANT:
  // The timer belongs to the current question.
  //
  // Submitting an answer stops the timer and the result is
  // revealed right away. If the contestant does not answer, the
  // result is revealed when the timer reaches 0.
  //
  // startFrom lets the timer continue from the remaining seconds
  // after the Quiz Master resumes a manual pause.
  // ==========================================================

  void startTimer({
    int startFrom = 0,
    int? endsAtMs,
    int? maxDurationSeconds,
  }) {
    timer?.cancel();
    if (_hasExitedToDashboard) return;

    previousQuestion = currentQuestion;
    nextQuestionConfirmed = false;
    nextReadyConfirmed = false;
    confirmedQuestionIndex = -1;

    final int nowServerMs = ServerClockService.instance.nowMs;
    final int resolvedEndsAt = (endsAtMs != null && endsAtMs > 0)
        ? endsAtMs
        : (nowServerMs + startFrom * 1000);
    final int resolvedMax = (maxDurationSeconds != null && maxDurationSeconds > 0)
        ? maxDurationSeconds
        : (startFrom > 0 ? startFrom : 0);
    _questionEndsAtMs = resolvedEndsAt;
    _activeQuestionDurationSeconds = resolvedMax;
    timeLeft = ServerClockService.instance.computeRemainingSeconds(
      endsAtServerMs: resolvedEndsAt,
      maxSeconds: resolvedMax > 0 ? resolvedMax : null,
    );
    showHurryUp = timeLeft <= 5 && timeLeft > 0 && !answered;

    if (mounted) {
      setState(() {});
    }

    timer = Timer.periodic(const Duration(milliseconds: 50), (timer) async {
      if (!mounted) {
        timer.cancel();
        return;
      }

      // Never tick or auto-timeout while the quiz is manually paused.
      if (wasPaused ||
          _latestQuizData['status']?.toString().toLowerCase() == 'paused' ||
          _latestQuizData['manuallyPaused'] == true) {
        timer.cancel();
        return;
      }

      // Freeze local countdown ticks right where connection dropped; on
      // reconnect, ServerClockService recalculates exact remaining seconds so
      // any question whose timer elapsed while offline locks as No Answer.
      if (NetworkConnectionService.instance.isOffline) {
        return;
      }

      final int targetEndsAt = _questionEndsAtMs ?? 0;
      final int computedLeft = ServerClockService.instance
          .computeRemainingSeconds(
            endsAtServerMs: targetEndsAt,
            maxSeconds: _activeQuestionDurationSeconds > 0
                ? _activeQuestionDurationSeconds
                : null,
          );

      if (computedLeft > 0) {
        if (computedLeft != timeLeft ||
            (computedLeft <= 5 && !showHurryUp && !answered)) {
          setState(() {
            timeLeft = computedLeft;
            if (timeLeft <= 5 && !answered) {
              showHurryUp = true;
            }
          });
        }
        return;
      }

      // ======================================================
      // TIME IS FINISHED
      // ======================================================

      timer.cancel();
      _questionEndsAtMs = null;
      if (mounted && timeLeft != 0) {
        setState(() {
          timeLeft = 0;
        });
      }

      if (!answered && submitting) {
        // The contestant submitted just as the timer reached zero.
        // Wait for saveAnswer() to finish, then reveal the saved result.
        _timerExpiredWhileSubmitting = true;
        return;
      }

      if (!answered) {
        // No answer was saved before time expired. Save an unanswered
        // response and let saveAnswer() reveal the result after the write.
        await saveAnswer(currentQuestion, "", timedOut: true);
      } else {
        revealResult();
      }
    });
  }

  // ==========================================================
  // REVEAL RESULT
  // ==========================================================

  void revealResult() {
    if (!mounted) return;

    timer?.cancel();

    setState(() {
      previousQuestion = currentQuestion;
      resultRevealed = true;
      showHurryUp = false;
      nextQuestionConfirmed = false;
      nextReadyConfirmed = false;
      confirmedQuestionIndex = -1;
    });

    updateLiveRank();

    // Result is visible, but the contestant has NOT confirmed yet.
    // Only the CONFIRM button sets resultConfirmed to true.
    saveResultConfirmed(false);
  }

  // ==========================================================
  // HURRY UP
  // ==========================================================

  Widget hurryUpBanner() {
    if (!showHurryUp || answered) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      color: Colors.red,
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.warning_rounded, color: Colors.white, size: 25),
          SizedBox(width: 9),
          Text(
            "HURRY! ONLY 5 SECONDS LEFT!",
            style: TextStyle(
              color: Colors.white,
              fontSize: 15,
              fontWeight: FontWeight.bold,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // READY CHECK / SYNCHRONIZED COUNTDOWN
  // ==========================================================

  DocumentReference<Map<String, dynamic>> get _sessionRef => FirebaseFirestore
      .instance
      .collection('quiz_sessions')
      .doc(widget.quizCode);

  DocumentReference<Map<String, dynamic>> _joinRequestRef(String uid) =>
      _sessionRef.collection('join_requests').doc(uid);

  Future<void> saveReadyStatus({
    required bool ready,
    required String readyCheckId,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) return;

    try {
      await _joinRequestRef(user.uid).set({
        'ready': ready,
        'readyCheckId': readyCheckId,
        'status': 'approved',
        'readyAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (!mounted) return;

      setState(() {
        contestantReady = ready;
      });
    } catch (e) {
      debugPrint("SAVE READY STATUS ERROR: $e");

      if (!mounted) return;

      showTopSnackBar(
        context,
        SnackBar(
          content: Text("Unable to save ready status: $e"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // ==========================================================
  // RESULT CONFIRMED
  //
  // Saved AUTOMATICALLY as soon as the contestant sees the
  // result (no button needed). The Quiz Master shows a green check
  // once this is true for the current question.
  // ==========================================================

  Future<void> saveResultConfirmed(bool confirmed) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) return;

    try {
      await _joinRequestRef(user.uid).set({
        'resultConfirmed': confirmed,
        'nextQuestionReady': confirmed,
        'resultConfirmedQuestion': previousQuestion,
        'resultConfirmedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      await _sessionRef.collection('scores').doc(user.uid).set({
        'resultConfirmed': confirmed,
        'nextQuestionReady': confirmed,
        'resultConfirmedQuestion': previousQuestion,
        'resultConfirmedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint("SAVE RESULT CONFIRMED ERROR: $e");
    }
  }

  // ==========================================================
  // NEXT QUESTION READY (CONFIRM / CANCEL ON RESULT SCREEN)
  //
  // CONFIRM -> nextQuestionReady: true
  // CANCEL  -> nextQuestionReady: false
  //
  // Quiz Master side can read:
  //   join_requests/{uid}.nextQuestionReady == true
  //   join_requests/{uid}.nextQuestionReadyFor == currentQuestion + 1
  // ==========================================================

  Future<void> setNextQuestionReady(bool ready) async {
    setState(() {
      nextReadyConfirmed = ready;
      confirmedQuestionIndex = ready ? currentQuestion : -1;
    });

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_contestantLastPageKey, 'quiz_screen');
    await prefs.setString(_contestantQuizCodeKey, widget.quizCode);
    await prefs.setBool(_contestantQuizNextReadyKey, ready);
    await prefs.setInt(
      'contestant_quiz_confirmed_question',
      ready ? currentQuestion : -1,
    );

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      await _joinRequestRef(user.uid).set({
        'nextQuestionReady': ready,
        // 0-based index of the next question
        'nextQuestionReadyFor': previousQuestion + 1,
        'nextQuestionReadyAt': FieldValue.serverTimestamp(),
        // The Quiz Master's "CONTESTANT CONFIRMATION" card reads these.
        'resultConfirmed': ready,
        'resultConfirmedQuestion': previousQuestion,
        'resultConfirmedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint("SAVE NEXT READY ERROR: $e");

      if (!mounted) return;

      setState(() {
        nextReadyConfirmed = !ready; // revert if it failed
        confirmedQuestionIndex = !ready ? currentQuestion : -1;
      });

      showTopSnackBar(
        context,
        SnackBar(
          content: Text("Unable to save ready status: $e"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // ==========================================================
  // CANCEL ON RESULT SCREEN
  //
  // The contestant does NOT continue to the next question.
  // They are taken back to the contestant dashboard.
  // ==========================================================

  Future<void> cancelAndLeave() async {
    await _leaveQuizAndRequireApproval();
  }

  /// Records a real departure from this quiz before navigating away.
  /// The join-request / admin approval flow must treat status == "left"
  /// as requiring a fresh request and explicit approval.
  Future<void> _leaveQuizAndRequireApproval() async {
    if (!mounted) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text('Please sign in again before leaving the quiz.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    timer?.cancel();

    try {
      await _joinRequestRef(user.uid).set({
        'status': 'left',
        'approved': false,
        'leftQuiz': true,
        'leftAt': FieldValue.serverTimestamp(),
        'ready': false,
        'nextQuestionReady': false,
        'resultConfirmed': false,
        'cancelledNextQuestion': true,
        'cancelledAfterQuestion': previousQuestion + 1,
        'contestantDecision': FieldValue.delete(),
        'decisionLevel': FieldValue.delete(),
      }, SetOptions(merge: true));

      await _clearQuizScreenPersistence();

      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute<void>(builder: (_) => const CompetitorDashboard()),
        (route) => false,
      );
    } catch (e) {
      debugPrint('LEAVE QUIZ ERROR: $e');
      if (!mounted) return;

      showTopSnackBar(
        context,
        const SnackBar(
          content: Text(
            'Could not leave the quiz safely. Please check your connection and try again.',
          ),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<bool> hasViewedInstructions() async {
    // IMPORTANT:
    // This local flag is the source of truth for the current quiz session.
    // It prevents the instructions from appearing again on Question 2,
    // Question 3, and all succeeding questions.
    return instructionsShownThisSession;
  }

  Future<void> markInstructionsViewed() async {
    // Mark immediately in local state. Do NOT reset this when a new
    // Ready Check starts, because the instructions are one-time only.
    instructionsShownThisSession = true;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_contestantLastPageKey, 'quiz_screen');
    await prefs.setString(_contestantQuizCodeKey, widget.quizCode);
    await prefs.setBool(_contestantQuizInstructionsKey, true);

    // Keep the Firestore flag as metadata, but it does not control the
    // one-time display during the current QuizScreen session.
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) return;

    try {
      await _joinRequestRef(user.uid).set({
        'instructionsViewed': true,
        'instructionsViewedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint("SAVE INSTRUCTIONS ERROR: $e");
      // Do not block the quiz if this metadata save fails.
    }
  }

  Future<void> showReadyCheckDialog({required String readyCheckId}) async {
    // Deprecated: contestants no longer receive the old "Are You Ready?"
    // popup. Readiness is handled by the Instructions/result CONFIRM flow.
    currentReadyCheckId = readyCheckId;
  }

  String _currentReadyCheckId() {
    return currentReadyCheckId?.trim() ?? '';
  }

  Widget readyWaitingScreen({
    required int currentQuestion,
    bool levelStart = false,
    int currentLevel = 1,
    Map<String, dynamic>? quizData,
  }) {
    timer?.cancel();

    // The CONFIRM + Instructions screens are for Question 1 ONLY.
    // From Question 2 on, contestants see the result (with CONFIRM / CANCEL)
    // and then wait for the Quiz Master's countdown.
    final bool isFirstQuestion = currentQuestion == 0;

    // A level start uses a waiting page without a readiness button.
    // The Quiz Master's existing readiness timeout/countdown remains unchanged.
    if (levelStart) {
      return TechCircuitBackground(
        baseColor: lightGreen,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            centerTitle: true,
            automaticallyImplyLeading: false,
            title: const Text(
              "Get Ready",
              style: TextStyle(color: textDark, fontWeight: FontWeight.bold),
            ),
          ),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 115,
                    height: 115,
                    decoration: const BoxDecoration(
                      color: softGreen,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.rocket_launch_rounded,
                      color: primaryGreen,
                      size: 62,
                    ),
                  ),
                  const SizedBox(height: 25),
                  const Text(
                    "QUIZ IS ABOUT TO START!",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: darkGreen,
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    "Level $currentLevel is about to begin. Please get ready!",
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.grey,
                      fontSize: 16,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // ==========================================================
    // FIRST READY CHECK: CONFIRM FIRST, THEN INSTRUCTIONS
    // ==========================================================
    // When the Quiz Master sends the first Ready Check, the contestant
    // must first press CONFIRM. Only after that click are the quiz
    // instructions shown. There is NO second instruction confirmation.
    if (isFirstQuestion &&
        !instructionsShownThisSession &&
        !showQuizInstructions) {
      return TechCircuitBackground(
        baseColor: lightGreen,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            centerTitle: true,
            automaticallyImplyLeading: false,
            title: const Text(
              "Ready Check",
              style: TextStyle(color: textDark, fontWeight: FontWeight.bold),
            ),
          ),
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 115,
                    height: 115,
                    decoration: const BoxDecoration(
                      color: softGreen,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.check_circle_outline_rounded,
                      color: primaryGreen,
                      size: 68,
                    ),
                  ),
                  const SizedBox(height: 25),
                  const Text(
                    "YOU ARE READY?",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: darkGreen,
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    "Press CONFIRM to continue. Quiz instructions will appear before Question 1.",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.grey,
                      fontSize: 16,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 28),
                  SizedBox(
                    width: double.infinity,
                    height: 54,
                    child: ElevatedButton.icon(
                      onPressed: () async {
                        final readyCheckId = _currentReadyCheckId();
                        if (readyCheckId.isEmpty) return;

                        // This first CONFIRM is the only confirmation before
                        // the Instructions. No second button is required.
                        await saveReadyStatus(
                          ready: true,
                          readyCheckId: readyCheckId,
                        );
                        await markInstructionsViewed();

                        if (!mounted) return;
                        setState(() {
                          showQuizInstructions = true;
                          contestantReady = true;
                          readyStatusSavedForId = readyCheckId;
                          lastReadyCheckId = readyCheckId;
                        });
                      },
                      icon: const Icon(Icons.check_circle_outline_rounded),
                      label: const Text(
                        "CONFIRM",
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryGreen,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    // ==========================================================
    // QUIZ INSTRUCTIONS (QUESTION 1 ONLY)
    // ==========================================================

    if (isFirstQuestion && showQuizInstructions) {
      return QuizInstructionsScreen(
        quizData: quizData ?? <String, dynamic>{},
        level: currentLevel,
        quizCode: widget.quizCode,
      );
    }

    // ==========================================================
    // PLEASE WAIT FOR QUIZ MASTER
    // ==========================================================

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          surfaceTintColor: Colors.transparent,
          centerTitle: true,
          automaticallyImplyLeading: false,
          title: const Text(
            "Waiting",
            style: TextStyle(color: textDark, fontWeight: FontWeight.bold),
          ),
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 115,
                  height: 115,
                  decoration: const BoxDecoration(
                    color: softGreen,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.hourglass_top_rounded,
                    color: primaryGreen,
                    size: 68,
                  ),
                ),
                const SizedBox(height: 25),
                const Text(
                  "PLEASE WAIT",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: darkGreen,
                    fontSize: 28,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  "Please wait for the Quiz Master to start the quiz.",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.grey,
                    fontSize: 16,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 25),
                const CircularProgressIndicator(color: primaryGreen),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget synchronizedCountdownScreen(int countdown, {int questionNumber = 1}) {
    timer?.cancel();
    final bool isTieBreaker = _latestQuizData['tieBreakerActive'] == true;
    int activeLevel = _currentQuestionLevel;
    if (activeLevel <= 0 && previousQuestion >= 0) {
      final pos = _getLevelPositionForGlobalIndex(previousQuestion);
      activeLevel = pos.level;
    }
    if (activeLevel <= 0) {
      final parsed = int.tryParse(
        _latestQuizData['currentLevel']?.toString() ?? '',
      );
      if (parsed != null && parsed > 0) activeLevel = parsed;
    }
    if (activeLevel <= 0) activeLevel = 1;

    final int? parsedCurrentQ = int.tryParse(
      _latestQuizData['currentQuestion']?.toString() ?? '',
    );
    final int? parsedTbQ = int.tryParse(
      _latestQuizData['tieBreakerQuestionIndex']?.toString() ?? '',
    );
    final int effectiveQuestionNumber = isTieBreaker
        ? (questionNumber > 0
              ? questionNumber
              : ((parsedCurrentQ != null && parsedCurrentQ >= 0)
                    ? (parsedCurrentQ + 1)
                    : ((parsedTbQ != null && parsedTbQ >= 0)
                          ? (parsedTbQ + 1)
                          : 1)))
        : questionNumber;

    final int? countdownStartServerMs =
        ServerClockService.resolveAuthoritativeCountdownStartMs(_latestQuizData);
    final int countdownDurationSeconds =
        int.tryParse(
          _latestQuizData['countdownDurationSeconds']?.toString() ?? '',
        ) ??
        3;

    return QuizCountdownScreen(
      countdown: countdown,
      questionNumber: effectiveQuestionNumber,
      currentLevel: isTieBreaker ? null : activeLevel,
      isTieBreaker: isTieBreaker,
      countdownStartServerMs: countdownStartServerMs,
      countdownDurationSeconds: countdownDurationSeconds,
    );
  }

  // ==========================================================
  // RESET CONTEST STATE
  // ==========================================================

  void resetContestState() {
    contestStatus = "none";
    contestRequestId = null;
    contestRejectComment = "";
    lastAnswerCorrect = false;
    contestSubmitting = false;
    contestProcessingApproval = false;
    nextReadyConfirmed = false; // NEW: reset CONFIRM state per question
  }

  // ==========================================================
  // RESPONSE DOCUMENT ID HELPER
  // ==========================================================

  String _getResponseDocId(int questionIndex, {bool isTieBreaker = false}) {
    final bool isTB =
        isTieBreaker ||
        _latestQuizData['tieBreakerActive'] == true ||
        _isCurrentlyInTieBreaker();
    if (!isTB) return 'question_$questionIndex';
    final roundId = _activeTieBreakerRoundId;
    return roundId.isNotEmpty
        ? 'tb_${roundId}_q_$questionIndex'
        : 'tb_question_$questionIndex';
  }

  // ==========================================================
  // LOAD EXISTING RESPONSE
  // ==========================================================

  Future<void> loadExistingResponse(int questionIndex) async {
    final currentUser = FirebaseAuth.instance.currentUser;

    if (currentUser == null) {
      return;
    }

    try {
      final isTB = _latestQuizData['tieBreakerActive'] == true;
      final responseDocId = _getResponseDocId(
        questionIndex,
        isTieBreaker: isTB,
      );
      final responseRef = FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .collection('answers')
          .doc(currentUser.uid)
          .collection('responses')
          .doc(responseDocId);

      final responseSnapshot = await responseRef.get();

      if (!responseSnapshot.exists || !mounted) {
        return;
      }

      final data = responseSnapshot.data();

      if (data == null) {
        return;
      }

      final savedContestStatus = data['contestStatus']?.toString() ?? "none";

      final savedAnswerStatus = data['answerStatus']?.toString() ?? "";

      final savedAnswer = data['selectedAnswer']?.toString() ?? '';

      bool isCurrentlyCorrect =
          data['isCorrect'] == true || savedAnswerStatus == "correct";

      final qDoc =
          (questionIndex >= 0 && questionIndex < _sortedSessionQuestions.length)
          ? _sortedSessionQuestions[questionIndex]
          : null;
      final Map<String, dynamic>? questionForEval = qDoc != null
          ? Map<String, dynamic>.from(qDoc.data() as Map)
          : (currentQuestionData != null
                ? Map<String, dynamic>.from(currentQuestionData!)
                : null);
      if (questionForEval != null && qDoc != null) {
        questionForEval.putIfAbsent('id', () => qDoc.id);
        questionForEval.putIfAbsent('questionId', () => qDoc.id);
      }
      if (questionForEval != null) {
        currentQuestionData ??= questionForEval;
        currentQuestionDocId ??=
            qDoc?.id ?? questionForEval['questionId']?.toString();
        currentQuestionType = getQuestionType(questionForEval);
        currentCorrectAnswer = getCorrectAnswer(questionForEval);
      }

      if (questionForEval != null && savedAnswer.trim().isNotEmpty) {
        final bool shouldBeCorrect = isAnswerCorrect(
          questionForEval,
          savedAnswer,
        );

        final sessionLevel = getLevelFromSessionQuestion(
          questionForEval,
          fallbackQuestionNumber: questionIndex + 1,
          docId: qDoc?.id,
        );

        if (isCurrentlyCorrect &&
            !shouldBeCorrect &&
            savedContestStatus != "approved") {
          // If an answer is incomplete (e.g. only "CPU" when "CPU (Central Processing Unit)" was required),
          // ensure it is marked WRONG with 0 points.
          isCurrentlyCorrect = false;
          final int existingPoints = (data['points'] as num?)?.toInt() ?? 0;
          try {
            responseRef
                .update({
                  'isCorrect': false,
                  'answerStatus': 'wrong',
                  'points': 0,
                  'autoCorrected': true,
                  'updatedAt': FieldValue.serverTimestamp(),
                })
                .catchError((e) {
                  debugPrint("CORRECT TO WRONG RESPONSE ERROR: $e");
                });
            if (existingPoints > 0) {
              updateScore(
                currentUser.uid,
                -existingPoints,
                questionIndex + 1,
                level: isTB ? 0 : sessionLevel,
              ).catchError((e) {
                debugPrint("DEDUCT INCOMPLETE SCORE ERROR: $e");
              });
            }
          } catch (e) {
            debugPrint("CORRECT TO WRONG EVAL ERROR: $e");
          }
        } else if (!isCurrentlyCorrect && shouldBeCorrect) {
          // If an answer is complete (e.g. "DNS(Domain Name System)"),
          // self-heal and award points.
          isCurrentlyCorrect = true;
          final scoreKey =
              '${isTB ? "tb_" : "lvl_"}${sessionLevel}_q${questionIndex + 1}';
          final altKey = isTB
              ? 'tb_idx_$questionIndex'
              : 'q_${questionIndex + 1}';
          if (!_scoredQuestionKeys.contains(scoreKey) &&
              !_scoredQuestionKeys.contains(altKey)) {
            _scoredQuestionKeys.add(scoreKey);
            _scoredQuestionKeys.add(altKey);
            try {
              final earnedPoints = isTB
                  ? 1
                  : getPointsForLevel(
                      sessionLevel,
                      question: questionForEval,
                      isTieBreaker: isTB,
                    );
              responseRef
                  .update({
                    'isCorrect': true,
                    'answerStatus': 'correct',
                    'points': earnedPoints,
                    'isTieBreaker': isTB,
                    'level': isTB ? 0 : sessionLevel,
                    'autoCorrected': true,
                    'updatedAt': FieldValue.serverTimestamp(),
                  })
                  .catchError((e) {
                    debugPrint("AUTO-CORRECT RESPONSE UPDATE ERROR: $e");
                  });
              updateScore(
                currentUser.uid,
                earnedPoints,
                questionIndex + 1,
                level: isTB ? 0 : sessionLevel,
              ).catchError((e) {
                debugPrint("AUTO-CORRECT UPDATE SCORE ERROR: $e");
              });
            } catch (e) {
              debugPrint("AUTO-CORRECT EVAL ERROR: $e");
            }
          }
        }
      }

      setState(() {
        answered = true;

        lastAnswerCorrect = isCurrentlyCorrect;

        contestStatus = savedContestStatus;

        contestRequestId = data['contestRequestId']?.toString();

        currentAnswerTimedOut = data['timedOut'] == true;

        if (_isTextInputQuestion(currentQuestionType)) {
          answerInputController.text = savedAnswer;
        } else {
          selectedAnswer = savedAnswer.isEmpty ? null : savedAnswer;
        }

        // Existing response means the answer has already
        // been processed. Reveal its result.
        resultRevealed = true;
      });

      if (contestStatus == "approved" &&
          !lastAnswerCorrect &&
          savedAnswerStatus == "contested") {
        await applyApprovedContest(questionIndex: questionIndex);
      }
    } catch (e) {
      debugPrint("LOAD EXISTING RESPONSE ERROR: $e");
    }
  }

  // ==========================================================
  // SAVE ANSWER
  //
  // IMPORTANT:
  // Submitting an answer locks it AND reveals the result right
  // away. The timer is stopped for this contestant.
  // ==========================================================

  Future<void> saveAnswer(
    int questionIndex,
    String answer, {
    bool timedOut = false,
  }) async {
    if (answered || submitting) {
      return;
    }

    // Never submit or queue an answer while offline.
    if (NetworkConnectionService.instance.isOffline) {
      return;
    }

    // If the authoritative server deadline has already passed (e.g., timer
    // finished while the contestant was disconnected), enforce No Answer.
    if (!timedOut &&
        _questionEndsAtMs != null &&
        _questionEndsAtMs! > 0 &&
        ServerClockService.instance.nowMs > _questionEndsAtMs! + 400) {
      timedOut = true;
      answer = "";
    }

    if (timedOut &&
        (wasPaused ||
            _latestQuizData['status']?.toString().toLowerCase() == 'paused' ||
            _latestQuizData['manuallyPaused'] == true)) {
      return;
    }

    setState(() {
      submitting = true;
    });

    try {
      final currentUser = FirebaseAuth.instance.currentUser;

      if (currentUser == null) {
        if (mounted) {
          setState(() {
            submitting = false;
          });
        }

        return;
      }

      final uid = currentUser.uid;

      final questionNumber = questionIndex + 1;

      final bool isTieBreakerActive =
          _latestQuizData['tieBreakerActive'] == true;
      final responseDocId = _getResponseDocId(
        questionIndex,
        isTieBreaker: isTieBreakerActive,
      );

      final answerDoc = FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .collection('answers')
          .doc(uid);

      final responseRef = answerDoc.collection('responses').doc(responseDocId);

      final existingResponse = await responseRef.get();

      if (existingResponse.exists) {
        final existingData = existingResponse.data();

        if (mounted) {
          setState(() {
            answered = true;
            submitting = false;
            showHurryUp = false;
            resultRevealed = true;

            if (existingData != null) {
              final savedAnswer =
                  existingData['selectedAnswer']?.toString() ?? '';
              final savedContestStatus =
                  existingData['contestStatus']?.toString() ?? "none";
              bool isCurrentlyCorrect =
                  existingData['isCorrect'] == true ||
                  existingData['answerStatus'] == "correct";

              final qDoc =
                  (questionIndex >= 0 &&
                      questionIndex < _sortedSessionQuestions.length)
                  ? _sortedSessionQuestions[questionIndex]
                  : null;
              final Map<String, dynamic>? questionForEval = qDoc != null
                  ? Map<String, dynamic>.from(qDoc.data() as Map)
                  : (currentQuestionData != null
                        ? Map<String, dynamic>.from(currentQuestionData!)
                        : null);
              if (questionForEval != null && qDoc != null) {
                questionForEval.putIfAbsent('id', () => qDoc.id);
                questionForEval.putIfAbsent('questionId', () => qDoc.id);
              }

              if (questionForEval != null && savedAnswer.trim().isNotEmpty) {
                final bool shouldBeCorrect = isAnswerCorrect(
                  questionForEval,
                  savedAnswer,
                );
                final sessionLevel = getLevelFromSessionQuestion(
                  questionForEval,
                  fallbackQuestionNumber: questionNumber,
                  docId: qDoc?.id,
                );

                if (isCurrentlyCorrect &&
                    !shouldBeCorrect &&
                    savedContestStatus != "approved") {
                  // Incomplete answer (e.g. "CPU"): Mark WRONG and deduct points if awarded
                  isCurrentlyCorrect = false;
                  final int existingPoints =
                      (existingData['points'] as num?)?.toInt() ?? 0;
                  responseRef
                      .update({
                        'isCorrect': false,
                        'answerStatus': 'wrong',
                        'points': 0,
                        'autoCorrected': true,
                        'updatedAt': FieldValue.serverTimestamp(),
                      })
                      .catchError((e) {
                        debugPrint("CORRECT TO WRONG RESPONSE ERROR: $e");
                      });
                  if (existingPoints > 0) {
                    updateScore(
                      uid,
                      -existingPoints,
                      questionNumber,
                      level: isTieBreakerActive ? 0 : sessionLevel,
                    ).catchError((e) {
                      debugPrint("DEDUCT INCOMPLETE SCORE ERROR: $e");
                    });
                  }
                } else if (!isCurrentlyCorrect && shouldBeCorrect) {
                  // Complete answer (e.g. "DNS(Domain Name System)"): Mark CORRECT
                  isCurrentlyCorrect = true;
                  final scoreKey = isTieBreakerActive
                      ? 'tb_q$questionNumber'
                      : 'lvl_${sessionLevel}_q$questionNumber';
                  final altKey = isTieBreakerActive
                      ? 'tb_idx_$questionIndex'
                      : 'q_$questionNumber';
                  if (!_scoredQuestionKeys.contains(scoreKey) &&
                      !_scoredQuestionKeys.contains(altKey)) {
                    _scoredQuestionKeys.add(scoreKey);
                    _scoredQuestionKeys.add(altKey);
                    final earnedPoints = isTieBreakerActive
                        ? 1
                        : getPointsForLevel(
                            sessionLevel,
                            question: questionForEval,
                            isTieBreaker: isTieBreakerActive,
                          );
                    responseRef
                        .update({
                          'isCorrect': true,
                          'answerStatus': 'correct',
                          'points': earnedPoints,
                          'isTieBreaker': isTieBreakerActive,
                          'level': isTieBreakerActive ? 0 : sessionLevel,
                          'autoCorrected': true,
                          'updatedAt': FieldValue.serverTimestamp(),
                        })
                        .catchError((e) {
                          debugPrint("AUTO-CORRECT RESPONSE UPDATE ERROR: $e");
                        });
                    updateScore(
                      uid,
                      earnedPoints,
                      questionNumber,
                      level: isTieBreakerActive ? 0 : sessionLevel,
                    ).catchError((e) {
                      debugPrint("AUTO-CORRECT UPDATE SCORE ERROR: $e");
                    });
                  }
                }
              }

              lastAnswerCorrect = isCurrentlyCorrect;

              contestStatus = savedContestStatus;

              contestRequestId = existingData['contestRequestId']?.toString();

              currentAnswerTimedOut = existingData['timedOut'] == true;
            }
          });
        }

        return;
      }

      // ======================================================
      // USE THE CURRENT ADMIN-ASSIGNED SESSION QUESTION
      // ======================================================

      QueryDocumentSnapshot? qDoc;
      if (currentQuestionDocId != null && currentQuestionDocId!.isNotEmpty) {
        for (final doc in _sortedSessionQuestions) {
          if (doc.id == currentQuestionDocId) {
            qDoc = doc;
            break;
          }
        }
      }
      qDoc ??=
          (questionIndex >= 0 && questionIndex < _sortedSessionQuestions.length)
          ? _sortedSessionQuestions[questionIndex]
          : null;
      final Map<String, dynamic>? question = qDoc != null
          ? Map<String, dynamic>.from(qDoc.data() as Map)
          : (currentQuestionData != null
                ? Map<String, dynamic>.from(currentQuestionData!)
                : null);
      if (question != null && qDoc != null) {
        final resolvedDoc = qDoc;
        question.putIfAbsent('id', () => resolvedDoc.id);
        question.putIfAbsent('questionId', () => resolvedDoc.id);
      }

      if (question == null || questionIndex < 0) {
        if (mounted) {
          setState(() {
            submitting = false;
          });
        }

        return;
      }

      final questionType = getQuestionType(question);

      final correctAnswer = getCorrectAnswer(question);

      // If the timer expires, evaluate the answer the contestant had
      // selected/typed instead of forcing every timed-out response wrong.
      // A truly empty answer remains unanswered and earns no points.
      final String effectiveAnswer = timedOut
          ? (_isTextInputQuestion(questionType)
                ? answerInputController.text.trim()
                : (selectedAnswer?.trim() ?? ''))
          : answer.trim();

      final bool hasAnswer = effectiveAnswer.trim().isNotEmpty;
      final bool correct =
          hasAnswer && isAnswerCorrect(question, effectiveAnswer);

      // Ensure we have the latest quiz session document with admin levelSettings
      Map<String, dynamic> currentSessionData = _latestQuizData;
      if (currentSessionData.isEmpty ||
          !currentSessionData.containsKey('levelSettings')) {
        try {
          final snap = await _sessionRef.get();
          if (snap.exists && snap.data() != null) {
            currentSessionData = snap.data()!;
            _latestQuizData = currentSessionData;
          }
        } catch (_) {}
      }

      final sessionLevel = getLevelFromSessionQuestion(
        question,
        fallbackQuestionNumber: questionNumber,
        docId: qDoc?.id,
      );
      final earnedPoints = correct
          ? (isTieBreakerActive
                ? 1
                : getPointsForLevel(
                    sessionLevel,
                    question: question,
                    sessionData: currentSessionData,
                  ))
          : 0;

      await answerDoc.set({
        'uid': uid,
        'submitted': true,
        'lastUpdated': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      final String tbRoundId = _activeTieBreakerRoundId;
      await responseRef.set({
        'questionIndex': questionIndex,
        'questionNumber': questionNumber,
        if (qDoc != null) 'questionId': qDoc.id,
        'level': isTieBreakerActive ? 0 : sessionLevel,
        'questionType': questionType,
        'selectedAnswer': effectiveAnswer,
        'correctAnswer': correctAnswer,
        'correctAnswers': question['correctAnswers'],
        'isCorrect': correct,
        'isTieBreaker': isTieBreakerActive,
        if (isTieBreakerActive && tbRoundId.isNotEmpty)
          'tieBreakerRoundId': tbRoundId,
        'answerStatus': !hasAnswer
            ? 'unanswered'
            : (correct ? 'correct' : 'wrong'),
        'contestStatus': 'none',
        'points': earnedPoints,
        'timedOut': timedOut,
        'answeredAt': FieldValue.serverTimestamp(),
      });

      if (correct) {
        final String tbRoundPrefix = tbRoundId.isNotEmpty
            ? 'tb_${tbRoundId}_'
            : 'tb_';
        final scoreKey = isTieBreakerActive
            ? '${tbRoundPrefix}q$questionNumber'
            : 'lvl_${sessionLevel}_q$questionNumber';
        final altKey = isTieBreakerActive
            ? '${tbRoundPrefix}idx_$questionIndex'
            : 'q_$questionNumber';
        if (!_scoredQuestionKeys.contains(scoreKey) &&
            !_scoredQuestionKeys.contains(altKey)) {
          await updateScore(
            uid,
            earnedPoints,
            questionNumber,
            level: isTieBreakerActive ? 0 : sessionLevel,
          );
          _scoredQuestionKeys.add(scoreKey);
          _scoredQuestionKeys.add(altKey);
        }
      }

      if (!mounted) return;

      // IMPORTANT: do NOT cancel the timer here. The contestant must
      // wait until the timer reaches 0 before the result is revealed.

      setState(() {
        answered = true;
        submitting = false;
        showHurryUp = false;
        previousQuestion = currentQuestion;
        nextQuestionConfirmed = false;
        nextReadyConfirmed = false;
        confirmedQuestionIndex = -1;

        lastAnswerCorrect = correct;

        currentAnswerTimedOut = timedOut;

        contestStatus = "none";
        contestRequestId = null;

        // ====================================================
        // After submitting, the result stays hidden until the
        // timer reaches 0. startTimer() calls revealResult()
        // at 0. If this save came from the timer running out
        // (timedOut), reveal right away.
        // ====================================================

        resultRevealed = timedOut || _timerExpiredWhileSubmitting;
        _timerExpiredWhileSubmitting = false;
      });

      if (timedOut || resultRevealed) {
        updateLiveRank();

        // Not confirmed yet. Only the CONFIRM button confirms.
        saveResultConfirmed(false);
      }
    } catch (e) {
      debugPrint("SAVE ANSWER ERROR: $e");

      if (mounted) {
        setState(() {
          submitting = false;
        });

        showTopSnackBar(
          context,
          SnackBar(
            content: Text("Error saving answer: $e"),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  // ==========================================================
  // TIE BREAKER SCREENS & HELPERS
  // ==========================================================

  String _getTieBreakerOpponentName(
    Map<String, dynamic> quizData,
    String myUid,
  ) {
    final rawUids = quizData['tieBreakerContestantUids'];
    final rawNames = quizData['tieBreakerContestantNames'];
    final uids = rawUids is List
        ? rawUids.map((e) => e.toString()).toList()
        : <String>[];
    final names = rawNames is List
        ? rawNames.map((e) => e.toString()).toList()
        : <String>[];

    final opponents = <String>[];
    for (int i = 0; i < uids.length; i++) {
      if (uids[i] != myUid) {
        if (i < names.length &&
            names[i].toString().trim().isNotEmpty &&
            !CanonicalRankingService.looksLikeRawUid(
              names[i].toString().trim(),
              knownUid: uids[i],
            )) {
          opponents.add(names[i].toString().trim());
        } else {
          opponents.add('Tied Contestant');
        }
      }
    }
    return opponents.isNotEmpty
        ? opponents.join(', ')
        : 'other tied contestants';
  }

  Widget _buildTieBreakerInvitationScreen(
    BuildContext context,
    Map<String, dynamic> quizData,
    String opponentName,
  ) {
    final myUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final forText =
        (quizData['tieBreakerFor']?.toString().trim().isNotEmpty ?? false)
        ? quizData['tieBreakerFor'].toString().trim()
        : ((quizData['tieBreakerRank'] != null)
              ? (quizData['tieBreakerRank'] == 1
                    ? '1st Place'
                    : quizData['tieBreakerRank'] == 2
                    ? '2nd Place'
                    : quizData['tieBreakerRank'] == 3
                    ? '3rd Place'
                    : 'Rank ${quizData['tieBreakerRank']}')
              : 'the Tied Rank');

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 580),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(
                          color: const Color(0xFFF59E0B),
                          width: 1.5,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(
                            Icons.bolt_rounded,
                            color: Color(0xFFD97706),
                            size: 20,
                          ),
                          SizedBox(width: 8),
                          Text(
                            'TIE BREAKER SHOWDOWN',
                            style: TextStyle(
                              color: Color(0xFF92400E),
                              fontWeight: FontWeight.w900,
                              fontSize: 13,
                              letterSpacing: 0.8,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),
                    Container(
                      width: 80,
                      height: 80,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFFEA580C), Color(0xFFF59E0B)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.orange.withValues(alpha: 0.35),
                            blurRadius: 16,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: const Icon(
                        Icons.balance_rounded,
                        color: Colors.white,
                        size: 42,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      "You will be going to take a tie breaker for\n$forText",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFF1E293B),
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Showdown with: $opponentName',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFFD97706),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(18),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: const Color(0xFFFDE68A),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.04),
                            blurRadius: 12,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: const [
                              Icon(
                                Icons.rule_rounded,
                                color: Color(0xFFD97706),
                                size: 20,
                              ),
                              SizedBox(width: 8),
                              Text(
                                'Tie Breaker Rules & Scoring:',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF92400E),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            '• 1 Point per tie-breaker question (tracks placement within your tied rank only).\n\n'
                            '• Tie Breaker Rule: If a contestant leads all other tied contestants '
                            '(answers correctly while other tied contestants answer incorrectly or run out of time), '
                            'that contestant wins the contested rank!\n\n'
                            '• If tied contestants remain level on the round score, '
                            'the tie breaker continues to the next unused question until a winner is determined.\n\n'
                            '• Click CONFIRM to confirm your readiness and proceed to the official instructions.',
                            style: TextStyle(
                              fontSize: 13,
                              color: Color(0xFF334155),
                              height: 1.45,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    const Text(
                      'Are you ready?',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFF1E293B),
                      ),
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primaryGreen,
                          foregroundColor: Colors.white,
                          elevation: 2,
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        icon: const Icon(Icons.check_circle_rounded, size: 22),
                        label: const Text(
                          'CONFIRM',
                          style: TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 16,
                            letterSpacing: 0.5,
                          ),
                        ),
                        onPressed: () async {
                          final sessId =
                              (quizData['tieBreakerRoundId'] ??
                                      quizData['tieBreakerSessionId'])
                                  ?.toString();
                          setState(() {
                            _tieBreakerInviteConfirmed = true;
                            _confirmedTieBreakerSessionId = sessId;
                          });
                          if (myUid.isEmpty) return;
                          try {
                            await _sessionRef
                                .collection('join_requests')
                                .doc(myUid)
                                .set({
                                  'tieBreakerReady': true,
                                  'ready': true,
                                  'updatedAt': FieldValue.serverTimestamp(),
                                }, SetOptions(merge: true));
                          } catch (e) {
                            debugPrint(
                              'Error updating join_requests TB ready: $e',
                            );
                          }
                          try {
                            await _sessionRef.update({
                              'tieBreakerReadyUids': FieldValue.arrayUnion([
                                myUid,
                              ]),
                              'updatedAt': FieldValue.serverTimestamp(),
                            });
                          } catch (e) {
                            debugPrint(
                              'Non-fatal tieBreakerReadyUids update: $e',
                            );
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTieBreakerPreparationScreen(
    BuildContext context,
    Map<String, dynamic> quizData, [
    String? opponentName,
  ]) {
    final myUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final oppName = opponentName ?? _getTieBreakerOpponentName(quizData, myUid);
    final forText =
        (quizData['tieBreakerFor']?.toString().trim().isNotEmpty ?? false)
        ? quizData['tieBreakerFor'].toString().trim()
        : ((quizData['tieBreakerRank'] != null)
              ? (quizData['tieBreakerRank'] == 1
                    ? '1st Place'
                    : quizData['tieBreakerRank'] == 2
                    ? '2nd Place'
                    : quizData['tieBreakerRank'] == 3
                    ? '3rd Place'
                    : 'Rank ${quizData['tieBreakerRank']}')
              : 'the Tied Rank');

    final tieBreakerStarted =
        quizData['tieBreakerStarted'] == true ||
        quizData['status'] == 'tie_breaker_preparation';

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(
                          color: const Color(0xFFF59E0B),
                          width: 1.5,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Icon(
                            Icons.bolt_rounded,
                            color: Color(0xFFD97706),
                            size: 18,
                          ),
                          SizedBox(width: 8),
                          Text(
                            'TIE BREAKER • GET READY',
                            style: TextStyle(
                              color: Color(0xFF92400E),
                              fontWeight: FontWeight.w900,
                              fontSize: 12.5,
                              letterSpacing: 0.8,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    Container(
                      width: 90,
                      height: 90,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFFEA580C), Color(0xFFF59E0B)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFFEA580C,
                            ).withValues(alpha: 0.35),
                            blurRadius: 20,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: const Center(
                        child: Icon(
                          Icons.bolt_rounded,
                          color: Colors.white,
                          size: 48,
                        ),
                      ),
                    ),
                    const SizedBox(height: 22),
                    const Text(
                      'Prepare for Tie Breaker Question',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFF0F172A),
                        letterSpacing: -0.4,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Competing for $forText • Showdown with $oppName',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 14.5,
                        color: Color(0xFF64748B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 28),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 28,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: const Color(0xFFE2E8F0),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.04),
                            blurRadius: 14,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 44,
                            height: 44,
                            child: CircularProgressIndicator(
                              strokeWidth: 3.5,
                              color: primaryGreen,
                            ),
                          ),
                          const SizedBox(height: 20),
                          const Text(
                            'Be ready!',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w900,
                              color: primaryGreen,
                              letterSpacing: 0.2,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            tieBreakerStarted
                                ? 'Waiting for the Quiz Master to start the question...'
                                : 'Waiting for the Quiz Master to start...',
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 14,
                              color: Color(0xFF64748B),
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTieBreakerRankSecuredScreen(
    BuildContext context,
    Map<String, dynamic> quizData,
    String myUid,
    int myWonRank,
  ) {
    final resolvedRanks = {
      ...TieBreakerEngine.parseResolvedRanks(quizData['tieBreakerResolvedRanks']),
      ...TieBreakerEngine.parseResolvedRanks(quizData['tieBreakerLiveResolvedRanks']),
    };
    final resolvedWinners = {
      ...TieBreakerEngine.parseResolvedWinners(quizData['tieBreakerResolvedWinners']),
      ...TieBreakerEngine.parseResolvedWinners(quizData['tieBreakerLiveResolvedWinners']),
    };
    final activeUids = TieBreakerEngine.parseUidList(
      quizData['tieBreakerLiveActiveUids'],
    ).isNotEmpty
        ? TieBreakerEngine.parseUidList(quizData['tieBreakerLiveActiveUids'])
        : TieBreakerEngine.parseUidList(quizData['tieBreakerActiveUids']);
    final int targetRank =
        int.tryParse(
          (quizData['tieBreakerLiveTargetRank'] ??
                  quizData['tieBreakerCurrentTargetRank'] ??
                  quizData['tieBreakerRank'] ??
                  (myWonRank + 1))
              .toString(),
        ) ??
        (myWonRank + 1);
    final bool allResolved =
        quizData['tieBreakerAllResolved'] == true ||
        quizData['tieBreakerLiveAllResolved'] == true ||
        activeUids.length <= 1;
    final int initialRank =
        int.tryParse((quizData['tieBreakerRank'] ?? '1').toString()) ?? 1;
    final bool isTopWin = resolvedWinners.containsKey(myUid)
        ? (resolvedWinners[myUid] == true)
        : (myWonRank <= initialRank && lastAnswerCorrect);
    final String placeUpper = TieBreakerEngine.rankPlaceUpper(myWonRank);
    final String placeLabel = TieBreakerEngine.rankPlaceLabel(myWonRank);

    return Scaffold(
      backgroundColor: lightGreen,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(26),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: isTopWin ? primaryGreen : const Color(0xFFF59E0B),
                    width: 2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (isTopWin ? primaryGreen : const Color(0xFFF59E0B))
                          .withValues(alpha: 0.14),
                      blurRadius: 20,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 76,
                      height: 76,
                      decoration: BoxDecoration(
                        color: isTopWin ? softGreen : const Color(0xFFFEF3C7),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.emoji_events_rounded,
                        color: isTopWin ? primaryGreen : const Color(0xFFD97706),
                        size: 42,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      isTopWin
                          ? "YOU WON $placeUpper!"
                          : "$placeUpper CONFIRMED",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: darkGreen,
                        fontSize: 23,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      allResolved
                          ? "Your tie-breaker placement at $placeLabel is finalized! Tap SEE THE RESULT to view the overall standings."
                          : "You have secured $placeLabel and completed your tie-breaker! The remaining tied contestants (${activeUids.length}) are continuing for ${TieBreakerEngine.rankPlaceLabel(targetRank)}.",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Color(0xFF334155),
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        height: 1.45,
                      ),
                    ),
                    if (!allResolved && resolvedRanks.isNotEmpty) ...[
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFFBEB),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFDE68A)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.bolt_rounded,
                              size: 16,
                              color: Color(0xFFD97706),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                "Tie-breaker ongoing for ${TieBreakerEngine.rankPlaceLabel(targetRank)}",
                                style: const TextStyle(
                                  color: Color(0xFF92400E),
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 22),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: () async {
                          setState(() {
                            _showTieBreakerOverallTally = true;
                            _quizFinishedForContestant = true;
                            _finishedCongratulationsTabIndex = 0;
                          });
                          await Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => ContestantOverallTallyScreen(
                                quizCode: widget.quizCode,
                                fromTieBreakerEnd: true,
                              ),
                            ),
                          );
                          if (mounted) {
                            await _rememberQuizScreen();
                          }
                        },
                        icon: const Icon(Icons.assessment_rounded, size: 22),
                        label: const Text(
                          "SEE THE RESULT",
                          style: TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.6,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primaryGreen,
                          foregroundColor: Colors.white,
                          elevation: 3,
                          shadowColor: primaryGreen.withValues(alpha: 0.35),
                          minimumSize: const Size.fromHeight(54),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTieBreakerSpectatorScreen(
    BuildContext context,
    Map<String, dynamic> quizData,
  ) {
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final bool publishedWinners =
        quizData['publishedWinners'] == true ||
        _latestQuizData['publishedWinners'] == true;
    final rawNames = quizData['tieBreakerContestantNames'];
    final namesList = rawNames is List
        ? rawNames
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
        : <String>[];
    final names = namesList.isNotEmpty
        ? namesList.join(' vs ')
        : 'Tied Contestants';

    final rawTieUids = quizData['tieBreakerContestantUids'];
    final List<String> tieBreakerContestantUids = rawTieUids is List
        ? rawTieUids.map((e) => e.toString()).toList()
        : <String>[];

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: _sessionRef.collection('join_requests').snapshots(),
            builder: (context, requestsSnap) {
              final requestDocs = requestsSnap.data?.docs ?? [];
              final Map<String, Map<String, dynamic>> contestantById = {
                for (final d in requestDocs) d.id: d.data(),
              };

              return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: _sessionRef.collection('scores').snapshots(),
                builder: (context, scoresSnap) {
                  final scoreDocs = scoresSnap.data?.docs ?? [];
                  final Map<String, Map<String, dynamic>> scoreByUid = {
                    for (final d in scoreDocs) d.id: d.data(),
                  };

                  // 1. Compute Tied Contestants live data
                  final List<Map<String, dynamic>> tiedContestants = [];
                  int maxTbScore = -1;
                  int minTbScore = 999999;

                  for (final uid in tieBreakerContestantUids) {
                    final cData =
                        contestantById[uid] ?? const <String, dynamic>{};
                    final sData = scoreByUid[uid] ?? const <String, dynamic>{};

                    final String displayName =
                        (cData['teamName'] ??
                                cData['name'] ??
                                sData['teamName'] ??
                                sData['name'] ??
                                uid)
                            .toString()
                            .trim();

                    final bool isTeam =
                        cData['isTeam'] == true ||
                        (cData['teamMembers'] is List &&
                            (cData['teamMembers'] as List).isNotEmpty) ||
                        sData['teamMembers'] is List;

                    final List<String> teamMembers = [];
                    final rawMembers =
                        cData['teamMembers'] ??
                        sData['teamMembers'] ??
                        cData['members'];
                    if (rawMembers is List) {
                      for (final m in rawMembers) {
                        final s = m is Map
                            ? (m['name'] ?? '').toString().trim()
                            : m.toString().trim();
                        if (s.isNotEmpty) teamMembers.add(s);
                      }
                    }

                    final int tbScore =
                        int.tryParse(
                          (sData['tieBreakerScore'] ??
                                  cData['tieBreakerScore'] ??
                                  '')
                              .toString(),
                        ) ??
                        0;

                    final int totalScore =
                        int.tryParse(
                          (sData['totalScore'] ??
                                  sData['score'] ??
                                  cData['score'] ??
                                  '')
                              .toString(),
                        ) ??
                        0;

                    if (tbScore > maxTbScore) maxTbScore = tbScore;
                    if (tbScore < minTbScore) minTbScore = tbScore;

                    tiedContestants.add({
                      'uid': uid,
                      'name': displayName.isNotEmpty
                          ? displayName
                          : 'Contestant',
                      'isTeam': isTeam,
                      'teamMembers': teamMembers,
                      'tieBreakerScore': tbScore,
                      'totalScore': totalScore,
                      'tieBreakerWon': sData['tieBreakerWon'] == true,
                    });
                  }

                  final bool isBroken =
                      tiedContestants.length > 1 &&
                      maxTbScore > minTbScore &&
                      maxTbScore > 0;
                  final String? leadingName = isBroken
                      ? (tiedContestants.firstWhere(
                              (c) => c['tieBreakerScore'] == maxTbScore,
                              orElse: () => tiedContestants.first,
                            )['name']
                            as String)
                      : null;

                  // 2. Compute Full Leaderboard for Standings tab
                  final Set<String> allUids = {
                    ...contestantById.keys,
                    ...scoreByUid.keys,
                  };
                  final List<_FinishedTallyRowData> tallyList = [];
                  final Set<int> allQuizLevels = {};

                  for (final cUid in allUids) {
                    final cData =
                        contestantById[cUid] ?? const <String, dynamic>{};
                    final sData = scoreByUid[cUid] ?? const <String, dynamic>{};

                    final String displayName =
                        (cData['teamName'] ??
                                cData['name'] ??
                                sData['teamName'] ??
                                sData['name'] ??
                                cUid)
                            .toString()
                            .trim();

                    final bool isTeam =
                        cData['isTeam'] == true ||
                        (cData['teamMembers'] is List &&
                            (cData['teamMembers'] as List).isNotEmpty) ||
                        sData['teamMembers'] is List;

                    final List<String> teamMembers = [];
                    final rawMembers =
                        cData['teamMembers'] ??
                        sData['teamMembers'] ??
                        cData['members'];
                    if (rawMembers is List) {
                      for (final m in rawMembers) {
                        final s = m is Map
                            ? (m['name'] ?? '').toString().trim()
                            : m.toString().trim();
                        if (s.isNotEmpty) teamMembers.add(s);
                      }
                    }

                    final Map<int, int> cLevelScores = {};

                    // If scoredQuestions map is available, use exact scored points per level (strictly excluding tie-breaker tb_ questions)
                    final Map<int, int> scoredByLevel = {};
                    if (sData['scoredQuestions'] is Map) {
                      (sData['scoredQuestions'] as Map).forEach((k, v) {
                        final keyStr = k.toString();
                        final m = RegExp(r'^lvl_(\d+)_').firstMatch(keyStr);
                        if (m != null) {
                          final lvl = int.tryParse(m.group(1)!);
                          final pts = int.tryParse(v.toString()) ?? 0;
                          if (lvl != null && lvl > 0 && pts > 0) {
                            scoredByLevel[lvl] =
                                (scoredByLevel[lvl] ?? 0) + pts;
                          }
                        }
                      });
                    }

                    for (int l = 1; l <= 20; l++) {
                      if (scoredByLevel.containsKey(l)) {
                        cLevelScores[l] = scoredByLevel[l]!;
                        allQuizLevels.add(l);
                        continue;
                      }
                      final dynamic val =
                          sData['level${l}Score'] ??
                          sData['level_$l'] ??
                          (sData['levelScores'] is Map
                              ? sData['levelScores']['Level $l'] ??
                                    sData['levelScores']['$l']
                              : null) ??
                          cData['level${l}Score'] ??
                          cData['level_$l'] ??
                          (cData['levelScores'] is Map
                              ? cData['levelScores']['Level $l'] ??
                                    cData['levelScores']['$l']
                              : null);
                      if (val != null) {
                        final parsed = int.tryParse(val.toString());
                        if (parsed != null && parsed >= 0) {
                          cLevelScores[l] = parsed;
                          allQuizLevels.add(l);
                        }
                      }
                    }

                    final Set<String> scoredTbKeys = {};
                    if (sData['scoredQuestions'] is Map) {
                      (sData['scoredQuestions'] as Map).forEach((k, v) {
                        final keyStr = k.toString();
                        if (keyStr.startsWith('tb_')) {
                          final val = int.tryParse(v.toString()) ?? 0;
                          if (val > 0) {
                            scoredTbKeys.add(keyStr);
                          }
                        }
                      });
                    }
                    final int dbTbPts =
                        int.tryParse(
                          (sData['tieBreakerScore'] ??
                                  cData['tieBreakerScore'] ??
                                  '')
                              .toString(),
                        ) ??
                        0;
                    final int tbPts = scoredTbKeys.isNotEmpty
                        ? scoredTbKeys.length
                        : dbTbPts;

                    if (tbPts > 0 &&
                        cLevelScores.containsKey(1) &&
                        scoredByLevel.isEmpty) {
                      final storedScore =
                          int.tryParse(
                            (sData['score'] ??
                                        sData['totalScore'] ??
                                        cData['finalScore'] ??
                                        cData['score'])
                                    ?.toString() ??
                                '',
                          ) ??
                          0;
                      int currentSum = 0;
                      for (final p in cLevelScores.values) {
                        currentSum += p;
                      }
                      if (currentSum > 0 &&
                          (currentSum + tbPts) > storedScore &&
                          (currentSum == storedScore ||
                              (currentSum - tbPts) <= storedScore)) {
                        final rawL1 = cLevelScores[1] ?? 0;
                        if (rawL1 >= tbPts) {
                          cLevelScores[1] = rawL1 - tbPts;
                        }
                      }
                    }

                    int sumOfLevelCells = 0;
                    for (final pts in cLevelScores.values) {
                      sumOfLevelCells += pts;
                    }

                    int totalPoints = sumOfLevelCells + tbPts;
                    if (totalPoints == 0 && cLevelScores.isEmpty) {
                      totalPoints =
                          int.tryParse(
                            (sData['totalScore'] ??
                                    sData['score'] ??
                                    cData['score'] ??
                                    '')
                                .toString(),
                          ) ??
                          0;
                    }

                    tallyList.add(
                      _FinishedTallyRowData(
                        uid: cUid,
                        name: displayName.isNotEmpty
                            ? displayName
                            : 'Contestant',
                        isTeam: isTeam,
                        teamMembers: teamMembers,
                        levelScores: cLevelScores,
                        tieBreakerScore: tbPts,
                        totalScore: totalPoints,
                        isMe: cUid == currentUid,
                      ),
                    );
                  }

                  // Sort tallyList: regularScore DESC first (preserves locked ranks),
                  // then tieBreakerScore DESC (breaks ties only within same regularScore)
                  tallyList.sort((a, b) {
                    if (b.regularScore != a.regularScore) {
                      return b.regularScore.compareTo(a.regularScore);
                    }
                    if (b.tieBreakerScore != a.tieBreakerScore) {
                      return b.tieBreakerScore.compareTo(a.tieBreakerScore);
                    }
                    return a.name.compareTo(b.name);
                  });

                  for (int i = 0; i < tallyList.length; i++) {
                    if (i > 0 &&
                        tallyList[i].regularScore ==
                            tallyList[i - 1].regularScore &&
                        tallyList[i].tieBreakerScore ==
                            tallyList[i - 1].tieBreakerScore) {
                      tallyList[i].rank = tallyList[i - 1].rank;
                    } else {
                      tallyList[i].rank = i + 1;
                    }
                  }

                  final sortedLevels = allQuizLevels.toList()..sort();

                  return Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 20,
                      ),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 540),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // ==========================================
                            // TOP NAVIGATION BAR (LIVE SHOWDOWN vs STANDINGS)
                            // ==========================================
                            Container(
                              margin: const EdgeInsets.only(bottom: 20),
                              padding: const EdgeInsets.all(4),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(30),
                                border: Border.all(
                                  color: const Color(0xFFE2E8F0),
                                  width: 1.2,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.08),
                                    blurRadius: 10,
                                    offset: const Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(26),
                                      onTap: () {
                                        if (_tieBreakerSpectatorTabIndex != 0) {
                                          setState(
                                            () => _tieBreakerSpectatorTabIndex =
                                                0,
                                          );
                                          _saveQuizTabIndex(
                                            _contestantTieBreakerSpectatorTabKey,
                                            0,
                                          );
                                        }
                                      },
                                      child: AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 200,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color:
                                              _tieBreakerSpectatorTabIndex == 0
                                              ? primaryGreen
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            26,
                                          ),
                                          boxShadow:
                                              _tieBreakerSpectatorTabIndex == 0
                                              ? [
                                                  BoxShadow(
                                                    color: primaryGreen
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                                    blurRadius: 8,
                                                    offset: const Offset(0, 2),
                                                  ),
                                                ]
                                              : null,
                                        ),
                                        child: Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              Icons.bolt_rounded,
                                              size: 18,
                                              color:
                                                  _tieBreakerSpectatorTabIndex ==
                                                      0
                                                  ? Colors.white
                                                  : const Color(0xFF64748B),
                                            ),
                                            const SizedBox(width: 8),
                                            Text(
                                              "LIVE SHOWDOWN",
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w800,
                                                letterSpacing: 0.5,
                                                color:
                                                    _tieBreakerSpectatorTabIndex ==
                                                        0
                                                    ? Colors.white
                                                    : const Color(0xFF64748B),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(26),
                                      onTap: () {
                                        if (_tieBreakerSpectatorTabIndex != 1) {
                                          setState(
                                            () => _tieBreakerSpectatorTabIndex =
                                                1,
                                          );
                                          _saveQuizTabIndex(
                                            _contestantTieBreakerSpectatorTabKey,
                                            1,
                                          );
                                        }
                                      },
                                      child: AnimatedContainer(
                                        duration: const Duration(
                                          milliseconds: 200,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color:
                                              _tieBreakerSpectatorTabIndex == 1
                                              ? primaryGreen
                                              : Colors.transparent,
                                          borderRadius: BorderRadius.circular(
                                            26,
                                          ),
                                          boxShadow:
                                              _tieBreakerSpectatorTabIndex == 1
                                              ? [
                                                  BoxShadow(
                                                    color: primaryGreen
                                                        .withValues(
                                                          alpha: 0.35,
                                                        ),
                                                    blurRadius: 8,
                                                    offset: const Offset(0, 2),
                                                  ),
                                                ]
                                              : null,
                                        ),
                                        child: Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            Icon(
                                              Icons.leaderboard_rounded,
                                              size: 18,
                                              color:
                                                  _tieBreakerSpectatorTabIndex ==
                                                      1
                                                  ? Colors.white
                                                  : const Color(0xFF64748B),
                                            ),
                                            const SizedBox(width: 8),
                                            Text(
                                              "STANDINGS",
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w800,
                                                letterSpacing: 0.5,
                                                color:
                                                    _tieBreakerSpectatorTabIndex ==
                                                        1
                                                    ? Colors.white
                                                    : const Color(0xFF64748B),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),

                            // ==========================================
                            // TAB 0: LIVE SHOWDOWN (KINSA ANG NAKA POINT)
                            // ==========================================
                            if (_tieBreakerSpectatorTabIndex == 0) ...[
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(20),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(22),
                                  border: Border.all(
                                    color: isBroken
                                        ? const Color(0xFF86EFAC)
                                        : const Color(0xFFFED7AA),
                                    width: 1.5,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: 0.05,
                                      ),
                                      blurRadius: 14,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  children: [
                                    Row(
                                      children: [
                                        Container(
                                          width: 46,
                                          height: 46,
                                          decoration: BoxDecoration(
                                            color: isBroken
                                                ? const Color(0xFFDCFCE7)
                                                : const Color(0xFFFEF3C7),
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(
                                            isBroken
                                                ? Icons.emoji_events_rounded
                                                : Icons.balance_rounded,
                                            color: isBroken
                                                ? primaryGreen
                                                : Colors.amber.shade900,
                                            size: 24,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Container(
                                                    width: 8,
                                                    height: 8,
                                                    decoration: BoxDecoration(
                                                      color: isBroken
                                                          ? primaryGreen
                                                          : Colors
                                                                .amber
                                                                .shade800,
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Text(
                                                      isBroken
                                                          ? 'TIE BREAKER — WINNER FOUND!'
                                                          : 'TIE BREAKER SHOWDOWN IN PROGRESS',
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        color: isBroken
                                                            ? const Color(
                                                                0xFF15803D,
                                                              )
                                                            : const Color(
                                                                0xFF9A3412,
                                                              ),
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        fontSize: 13,
                                                        letterSpacing: 0.3,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                isBroken && leadingName != null
                                                    ? '$leadingName is leading with $maxTbScore pts!'
                                                    : 'Tie Breaker Rule: Higher point wins immediately.',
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
                                    const SizedBox(height: 16),
                                    const Divider(
                                      height: 1,
                                      color: Color(0xFFF1F5F9),
                                    ),
                                    const SizedBox(height: 16),

                                    // Contestants live points list
                                    if (tiedContestants.isEmpty)
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 16,
                                        ),
                                        child: Text(
                                          'Showdown between: $names',
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF0F172A),
                                          ),
                                        ),
                                      )
                                    else
                                      ...tiedContestants.map((item) {
                                        final String name =
                                            item['name'] as String;
                                        final int score =
                                            item['tieBreakerScore'] as int;
                                        final int total =
                                            item['totalScore'] as int;
                                        final bool isTeam =
                                            item['isTeam'] == true;
                                        final List<String> members =
                                            (item['teamMembers']
                                                as List<String>?) ??
                                            [];
                                        final bool isLeading =
                                            isBroken && score == maxTbScore;

                                        return Container(
                                          margin: const EdgeInsets.only(
                                            bottom: 10,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 12,
                                          ),
                                          decoration: BoxDecoration(
                                            color: isLeading
                                                ? const Color(0xFFF0FDF4)
                                                : const Color(0xFFF8FAFC),
                                            borderRadius: BorderRadius.circular(
                                              14,
                                            ),
                                            border: Border.all(
                                              color: isLeading
                                                  ? const Color(0xFF22C55E)
                                                  : const Color(0xFFE2E8F0),
                                              width: isLeading ? 2 : 1,
                                            ),
                                            boxShadow: isLeading
                                                ? [
                                                    BoxShadow(
                                                      color: const Color(
                                                        0xFF22C55E,
                                                      ).withValues(alpha: 0.15),
                                                      blurRadius: 8,
                                                      offset: const Offset(
                                                        0,
                                                        2,
                                                      ),
                                                    ),
                                                  ]
                                                : null,
                                          ),
                                          child: Row(
                                            children: [
                                              Container(
                                                width: 36,
                                                height: 36,
                                                decoration: BoxDecoration(
                                                  color: isLeading
                                                      ? const Color(0xFFDCFCE7)
                                                      : const Color(0xFFF1F5F9),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: Icon(
                                                  isLeading
                                                      ? Icons
                                                            .emoji_events_rounded
                                                      : Icons
                                                            .sports_score_rounded,
                                                  color: isLeading
                                                      ? primaryGreen
                                                      : const Color(0xFF64748B),
                                                  size: 19,
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    Row(
                                                      children: [
                                                        Flexible(
                                                          child: Text(
                                                            name,
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: TextStyle(
                                                              fontWeight:
                                                                  isLeading
                                                                  ? FontWeight
                                                                        .w900
                                                                  : FontWeight
                                                                        .w700,
                                                              color: isLeading
                                                                  ? darkGreen
                                                                  : const Color(
                                                                      0xFF0F172A,
                                                                    ),
                                                              fontSize: 14,
                                                            ),
                                                          ),
                                                        ),
                                                        const SizedBox(
                                                          width: 6,
                                                        ),
                                                        Container(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 5,
                                                                vertical: 1.5,
                                                              ),
                                                          decoration: BoxDecoration(
                                                            color: isTeam
                                                                ? const Color(
                                                                    0xFFEFF6FF,
                                                                  )
                                                                : const Color(
                                                                    0xFFF0FDF4,
                                                                  ),
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  5,
                                                                ),
                                                            border: Border.all(
                                                              color: isTeam
                                                                  ? const Color(
                                                                      0xFF93C5FD,
                                                                    )
                                                                  : const Color(
                                                                      0xFF86EFAC,
                                                                    ),
                                                              width: 0.8,
                                                            ),
                                                          ),
                                                          child: Text(
                                                            isTeam
                                                                ? 'TEAM'
                                                                : 'SOLO',
                                                            style: TextStyle(
                                                              fontSize: 9,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w800,
                                                              color: isTeam
                                                                  ? const Color(
                                                                      0xFF1D4ED8,
                                                                    )
                                                                  : primaryGreen,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                    if (members.isNotEmpty) ...[
                                                      const SizedBox(height: 2),
                                                      Text(
                                                        'Members: ${members.join(", ")}',
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: const TextStyle(
                                                          fontSize: 10.5,
                                                          color: Colors.black54,
                                                        ),
                                                      ),
                                                    ],
                                                    if (total > 0)
                                                      Text(
                                                        'Overall: $total pts',
                                                        style: TextStyle(
                                                          fontSize: 10,
                                                          color: Colors
                                                              .grey
                                                              .shade500,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 6,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: isLeading
                                                      ? primaryGreen
                                                      : const Color(0xFF1E40AF),
                                                  borderRadius:
                                                      BorderRadius.circular(8),
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color:
                                                          (isLeading
                                                                  ? primaryGreen
                                                                  : const Color(
                                                                      0xFF1E40AF,
                                                                    ))
                                                              .withValues(
                                                                alpha: 0.3,
                                                              ),
                                                      blurRadius: 4,
                                                      offset: const Offset(
                                                        0,
                                                        2,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                child: Column(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    Text(
                                                      '$score ${score == 1 ? "PT" : "PTS"}',
                                                      style: const TextStyle(
                                                        color: Colors.white,
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        fontSize: 12.5,
                                                      ),
                                                    ),
                                                    if (isLeading)
                                                      const Text(
                                                        'LEADING',
                                                        style: TextStyle(
                                                          color: Colors.white,
                                                          fontWeight:
                                                              FontWeight.w900,
                                                          fontSize: 8,
                                                          letterSpacing: 0.5,
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                        );
                                      }),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 18),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: borderGreen,
                                    width: 1.2,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: const [
                                    SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: primaryGreen,
                                      ),
                                    ),
                                    SizedBox(width: 8),
                                    Text(
                                      "Live points update automatically as tie breaker progresses",
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: darkGreen,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ] else ...[
                              // ==========================================
                              // TAB 1: CURRENT STANDINGS (FINAL TALLY)
                              // ==========================================
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 18,
                                  vertical: 20,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(22),
                                  border: Border.all(
                                    color: const Color(0xFFE2E8F0),
                                    width: 1.2,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: 0.05,
                                      ),
                                      blurRadius: 14,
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
                                            color: const Color(0xFFDCFCE7),
                                            borderRadius: BorderRadius.circular(
                                              10,
                                            ),
                                          ),
                                          child: const Icon(
                                            Icons.leaderboard_rounded,
                                            color: primaryGreen,
                                            size: 22,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                        const Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                "CURRENT STANDINGS",
                                                style: TextStyle(
                                                  fontWeight: FontWeight.w900,
                                                  fontSize: 15,
                                                  color: Color(0xFF0F172A),
                                                ),
                                              ),
                                              Text(
                                                "Live ranking of all contestants",
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  color: Colors.black54,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 16),
                                    const Divider(
                                      height: 1,
                                      color: Color(0xFFF1F5F9),
                                    ),
                                    const SizedBox(height: 14),

                                    if (tallyList.isEmpty)
                                      const Padding(
                                        padding: EdgeInsets.symmetric(
                                          vertical: 24,
                                        ),
                                        child: Center(
                                          child: Text(
                                            "No contestant standings found.",
                                            style: TextStyle(
                                              color: Color(0xFF64748B),
                                              fontSize: 13,
                                            ),
                                          ),
                                        ),
                                      )
                                    else
                                      ListView.separated(
                                        shrinkWrap: true,
                                        physics:
                                            const NeverScrollableScrollPhysics(),
                                        itemCount: tallyList.length,
                                        separatorBuilder: (context, index) =>
                                            const SizedBox(height: 10),
                                        itemBuilder: (context, index) {
                                          final item = tallyList[index];
                                          return _buildFinishedTallyRow(
                                            item,
                                            sortedLevels,
                                            showTrophies: publishedWinners,
                                          );
                                        },
                                      ),
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildTieBreakerEndedWaitingScreen(
    BuildContext context,
    Map<String, dynamic> quizData,
    String currentUid,
    bool isTiedContestant,
  ) {
    final bool isTieBreaker =
        quizData['tieBreakerEnded'] == true ||
        quizData['tieBreakerActive'] == true ||
        (quizData['status'] ?? '').toString().toLowerCase() ==
            'tie_breaker_ended';

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                  stream: currentUid.isNotEmpty
                      ? _sessionRef
                            .collection('scores')
                            .doc(currentUid)
                            .snapshots()
                      : null,
                  builder: (context, scoreSnap) {
                    final sData =
                        scoreSnap.data?.data() ?? const <String, dynamic>{};
                    final int tbScore =
                        int.tryParse(
                          sData['tieBreakerScore']?.toString() ?? '',
                        ) ??
                        0;
                    final int totalScore =
                        int.tryParse(
                          sData['totalScore']?.toString() ??
                              sData['score']?.toString() ??
                              '',
                        ) ??
                        0;

                    return Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TechArenaBadge(
                          label: isTieBreaker
                              ? 'TIE BREAKER CONCLUDED'
                              : 'QUIZ COMPLETED • STANDBY',
                          icon: Icons.military_tech_rounded,
                        ),
                        const SizedBox(height: 24),
                        Container(
                          width: 100,
                          height: 100,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFFDCFCE7),
                            border: Border.all(
                              color: const Color(0xFF86EFAC),
                              width: 3.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: const Color(
                                  0xFF16A34A,
                                ).withValues(alpha: 0.22),
                                blurRadius: 26,
                                spreadRadius: 2,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: const Center(
                            child: Icon(
                              Icons.emoji_events_rounded,
                              color: primaryGreen,
                              size: 48,
                            ),
                          ),
                        ),
                        const SizedBox(height: 22),
                        Text(
                          isTieBreaker
                              ? "Tie Breaker Round Ended"
                              : "Quiz Completed",
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: darkGreen,
                            fontSize: 25,
                            fontWeight: FontWeight.w900,
                            letterSpacing: -0.3,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          isTieBreaker
                              ? (isTiedContestant
                                    ? "Outstanding work! Your tie breaker points have been recorded."
                                    : "The tie breaker round between the tied contestants has concluded.")
                              : "Outstanding work! All your answers and points have been recorded.",
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.grey.shade600,
                            fontSize: 14,
                            height: 1.4,
                          ),
                        ),
                        if (isTiedContestant && tbScore > 0) ...[
                          const SizedBox(height: 24),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(20),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: const Color(0xFFBBF7D0),
                                width: 1.5,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(
                                    0xFF16A34A,
                                  ).withValues(alpha: 0.08),
                                  blurRadius: 18,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: Column(
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.stars_rounded,
                                      size: 18,
                                      color: Colors.amber.shade600,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      "TIE BREAKER POINTS EARNED",
                                      style: TextStyle(
                                        color: Colors.grey.shade600,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.1,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  "+$tbScore ${tbScore == 1 ? 'PT' : 'PTS'}",
                                  style: const TextStyle(
                                    color: primaryGreen,
                                    fontSize: 36,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                if (totalScore > 0) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    "Total Score: $totalScore pts",
                                    style: TextStyle(
                                      color: Colors.grey.shade500,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ] else if (totalScore > 0) ...[
                          const SizedBox(height: 20),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 12,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: borderGreen,
                                width: 1.2,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.stars_rounded,
                                  color: primaryGreen,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  "Total Score: $totalScore ${totalScore == 1 ? 'pt' : 'pts'}",
                                  style: const TextStyle(
                                    color: darkGreen,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 24),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(30),
                            border: Border.all(color: borderGreen, width: 1.2),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: const [
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: primaryGreen,
                                ),
                              ),
                              SizedBox(width: 10),
                              Text(
                                "Waiting for Quiz Master to publish winners...",
                                style: TextStyle(
                                  fontSize: 13,
                                  color: darkGreen,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // RESULT SCREEN
  // ==========================================================

  Widget resultScreen({
    required int points,
    required bool readyCheckActive,
    required String readyCheckId,
    bool isLastQuestionInLevel = false,
    int currentLevel = 1,
  }) {
    timer?.cancel();

    final bool isThisQuestionConfirmed =
        nextReadyConfirmed && (confirmedQuestionIndex == currentQuestion);

    final bool isTieBreakerRound = _isCurrentlyInTieBreaker();
    final isTieBreakerActive =
        isTieBreakerRound && _latestQuizData['tieBreakerActive'] == true;
    final isTieBreakerEnded =
        isTieBreakerRound &&
        (_latestQuizData['tieBreakerEnded'] == true ||
            (_latestQuizData['status'] ?? '').toString().toLowerCase() ==
                'tie_breaker_ended' ||
            _latestQuizData['tieBreakerResolved'] == true);

    final rawTieUids = _latestQuizData['tieBreakerContestantUids'];
    final List<String> tieBreakerContestantUids = rawTieUids is List
        ? rawTieUids.map((e) => e.toString()).toList()
        : <String>[];
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final bool isTiedContestant = tieBreakerContestantUids.contains(currentUid);

    final bool canStayOnTieBreakerResult =
        (isTieBreakerActive || isTieBreakerEnded) &&
        answered &&
        resultRevealed &&
        !_quizFinishedForContestant &&
        !_showTieBreakerOverallTally;

    final bool publishedWinners = _latestQuizData['publishedWinners'] == true;

    if (publishedWinners) {
      return _buildFinishedCongratulationsScreen(context, currentUid);
    } else if (isTieBreakerEnded && !canStayOnTieBreakerResult) {
      if (!isTiedContestant) {
        return _buildTieBreakerSpectatorScreen(context, _latestQuizData);
      }
      return _buildTieBreakerEndedWaitingScreen(
        context,
        _latestQuizData,
        currentUid,
        isTiedContestant,
      );
    }

    final bool inTieBreakerScreen =
        isTieBreakerActive || _isCurrentlyInTieBreaker();
    if (inTieBreakerScreen &&
        !isTieBreakerEnded &&
        !_showTieBreakerOverallTally &&
        _tieBreakerNextQuestionConfirmed) {
      return _buildTieBreakerPreparationScreen(
        context,
        _latestQuizData,
        _getTieBreakerOpponentName(
          _latestQuizData,
          FirebaseAuth.instance.currentUser?.uid ?? '',
        ),
      );
    }

    if (isTieBreakerActive || isTieBreakerEnded) {
      // In tie breaker, stay on the result screen so contestants can review answers and confirm!
    } else {
      if (isLastQuestionInLevel && isThisQuestionConfirmed) {
        return levelPauseScreen(currentLevel);
      }

      if (isThisQuestionConfirmed &&
          !isLastQuestionInLevel &&
          _contestantDecision != 'proceeding' &&
          _contestantDecision != 'eliminated' &&
          !_showNextLevelInstructions) {
        return _greenWaitingForNextQuestionScreen();
      }
    }

    final yourAnswer = _isTextInputQuestion(currentQuestionType)
        ? answerInputController.text.trim()
        : (selectedAnswer?.trim() ?? '');

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // Removed the "Question Result" header only.
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 20, 18, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                resultCard(points: points, yourAnswer: yourAnswer),
                const SizedBox(height: 12),
                contestAnswerButton(yourAnswer: yourAnswer),
                if (contestStatus != "none" && contestRequestId != null)
                  contestStatusListener(questionIndex: previousQuestion),
                const SizedBox(height: 12),
                waitingForNextQuestion(
                  readyCheckActive: readyCheckActive,
                  readyCheckId: readyCheckId,
                  isLastQuestionInLevel: isLastQuestionInLevel,
                  currentLevel: currentLevel,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // RESULT CARD
  // ==========================================================

  Widget resultCard({required int points, String? yourAnswer}) {
    if (!answered || !resultRevealed) {
      return const SizedBox.shrink();
    }

    final effectiveAnswer = (yourAnswer != null && yourAnswer.trim().isNotEmpty)
        ? yourAnswer.trim()
        : questionTypeSafeAnswer().trim();

    final bool noAnswer =
        effectiveAnswer.isEmpty ||
        effectiveAnswer.toLowerCase() == 'no answer' ||
        effectiveAnswer.toLowerCase() == 'unanswered';
    final displayAnswer = noAnswer ? "No answer" : effectiveAnswer;

    final Map<String, dynamic>? questionForEval =
        currentQuestionData ??
        (previousQuestion >= 0 &&
                previousQuestion < _sortedSessionQuestions.length
            ? _sortedSessionQuestions[previousQuestion].data()
                  as Map<String, dynamic>?
            : null);

    final bool isEffectiveCorrect =
        lastAnswerCorrect ||
        (!noAnswer &&
            questionForEval != null &&
            isAnswerCorrect(questionForEval, effectiveAnswer));

    if (isEffectiveCorrect && !lastAnswerCorrect) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          lastAnswerCorrect = true;
        });
        final uid = FirebaseAuth.instance.currentUser?.uid;
        if (uid != null && uid.isNotEmpty) {
          final isTB =
              _latestQuizData['tieBreakerActive'] == true ||
              _isCurrentlyInTieBreaker();
          final targetQIdx = previousQuestion >= 0
              ? previousQuestion
              : currentQuestion;
          final targetLevel = isTB
              ? 0
              : (_currentQuestionLevel > 0 ? _currentQuestionLevel : 1);
          final scoreKey = isTB
              ? 'tb_q${targetQIdx + 1}'
              : 'lvl_${targetLevel}_q${targetQIdx + 1}';
          final altKey = isTB ? 'tb_idx_$targetQIdx' : 'q_${targetQIdx + 1}';
          if (_scoredQuestionKeys.contains(scoreKey) ||
              _scoredQuestionKeys.contains(altKey)) {
            // Already scored by saveAnswer - avoid double counting
            return;
          }
          _scoredQuestionKeys.add(scoreKey);
          _scoredQuestionKeys.add(altKey);

          final int effectivePts = isTB ? 1 : points;
          final docId = _getResponseDocId(targetQIdx, isTieBreaker: isTB);
          FirebaseFirestore.instance
              .collection('quiz_sessions')
              .doc(widget.quizCode)
              .collection('answers')
              .doc(uid)
              .collection('responses')
              .doc(docId)
              .update({
                'isCorrect': true,
                'answerStatus': 'correct',
                'points': effectivePts,
                'isTieBreaker': isTB,
                'level': isTB ? 0 : targetLevel,
                'autoCorrected': true,
                'updatedAt': FieldValue.serverTimestamp(),
              })
              .catchError((_) {});

          updateScore(
            uid,
            effectivePts,
            targetQIdx + 1,
            level: isTB ? 0 : targetLevel,
          ).catchError((_) {});
        }
      });
    }

    final Color resultAccent = noAnswer
        ? Colors.orange.shade700
        : (isEffectiveCorrect ? primaryGreen : Colors.red.shade600);
    final Color resultBackground = noAnswer
        ? Colors.orange.shade50
        : (isEffectiveCorrect ? softGreen : Colors.red.shade50);
    final Color resultBorder = noAnswer
        ? Colors.orange.shade200
        : (isEffectiveCorrect ? const Color(0xFF86C995) : Colors.red.shade200);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: resultBackground,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: resultBorder, width: 1.5),
      ),
      child: Column(
        children: [
          Container(
            width: 68,
            height: 68,
            decoration: BoxDecoration(
              color: resultAccent,
              shape: BoxShape.circle,
            ),
            child: Icon(
              noAnswer
                  ? Icons.hourglass_empty_rounded
                  : (isEffectiveCorrect
                        ? Icons.check_rounded
                        : Icons.close_rounded),
              color: Colors.white,
              size: 42,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            noAnswer
                ? "NO ANSWER"
                : (isEffectiveCorrect ? "CORRECT!" : "WRONG"),
            style: TextStyle(
              color: resultAccent,
              fontSize: 26,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 7),
          Text(
            isEffectiveCorrect
                ? "+$points POINT${points == 1 ? '' : 'S'}"
                : "0 POINTS",
            style: TextStyle(
              color: resultAccent,
              fontSize: 20,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 18),
          _resultAnswerBox(
            title: "CORRECT ANSWER",
            value: currentCorrectAnswer.isEmpty
                ? "Not available"
                : currentCorrectAnswer,
          ),
          const SizedBox(height: 10),
          _resultAnswerBox(title: "YOUR ANSWER", value: displayAnswer),
        ],
      ),
    );
  }

  // ==========================================================
  // ANSWER SUBMITTED - WAITING FOR TIMER TO FINISH
  // ==========================================================

  Widget submittedWaitingCard() {
    if (!answered || resultRevealed) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: softGreen,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderGreen, width: 1.5),
      ),
      child: const Row(
        children: [
          Icon(Icons.check_circle_rounded, color: primaryGreen, size: 30),
          SizedBox(width: 12),
          Expanded(
            child: Text(
              "Answer submitted! The result will be shown when the timer ends.",
              style: TextStyle(
                color: darkGreen,
                fontSize: 15,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultAnswerBox({required String title, required String value}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(13),
      ),
      child: Column(
        children: [
          Text(
            title,
            style: const TextStyle(
              color: Colors.grey,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              letterSpacing: 1,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            value,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: textDark,
              fontSize: 17,
              fontWeight: FontWeight.bold,
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // "YOU ARE READY?" CARD AFTER RESULT
  //
  // CONFIRM -> contestant is ready for the next question.
  // CANCEL  -> undo the ready status.
  // The app still moves on automatically when the Quiz Master
  // starts the next question.
  // ==========================================================

  ({int level, int numberInLevel, int totalInLevel})
  _getLevelPositionForGlobalIndex(int globalQuestionIndex) {
    // 1. Prefer the sorted session questions subcollection when loaded.
    if (_sortedSessionQuestions.isNotEmpty &&
        globalQuestionIndex >= 0 &&
        globalQuestionIndex < _sortedSessionQuestions.length) {
      final targetDoc = _sortedSessionQuestions[globalQuestionIndex];
      final targetData = Map<String, dynamic>.from(targetDoc.data() as Map);
      targetData.putIfAbsent('id', () => targetDoc.id);
      targetData.putIfAbsent('questionId', () => targetDoc.id);

      final targetLevel = getLevelFromSessionQuestion(
        targetData,
        fallbackQuestionNumber: globalQuestionIndex + 1,
        docId: targetDoc.id,
      );

      var numberInLevel = 0;
      var totalInLevel = 0;
      for (var i = 0; i < _sortedSessionQuestions.length; i++) {
        final itemDoc = _sortedSessionQuestions[i];
        final itemData = Map<String, dynamic>.from(itemDoc.data() as Map);
        itemData.putIfAbsent('id', () => itemDoc.id);
        itemData.putIfAbsent('questionId', () => itemDoc.id);

        final itemLevel = getLevelFromSessionQuestion(
          itemData,
          fallbackQuestionNumber: i + 1,
          docId: itemDoc.id,
        );
        if (itemLevel == targetLevel) {
          totalInLevel++;
          if (i <= globalQuestionIndex) {
            numberInLevel++;
          }
        }
      }

      if (numberInLevel > 0) {
        return (
          level: targetLevel,
          numberInLevel: numberInLevel,
          totalInLevel: totalInLevel,
        );
      }
    }

    // 2. Use quizData['levelQuestions'] from the session document so every
    // configured level (Level 1, Level 2, Level 3, Level 4, ...) always
    // restarts numbering at 1 even before _sortedSessionQuestions finishes loading.
    final rawLevelQuestions = _latestQuizData['levelQuestions'];
    if (rawLevelQuestions is Map && globalQuestionIndex >= 0) {
      final entries = <({int level, int count})>[];
      rawLevelQuestions.forEach((key, value) {
        final match = RegExp(r'(\d+)').firstMatch(key.toString());
        final levelNum = match == null ? null : int.tryParse(match.group(1)!);
        final count = value is List ? value.length : 0;
        if (levelNum != null && levelNum > 0 && count > 0) {
          entries.add((level: levelNum, count: count));
        }
      });
      entries.sort((a, b) => a.level.compareTo(b.level));

      var startIndex = 0;
      for (final entry in entries) {
        if (globalQuestionIndex >= startIndex &&
            globalQuestionIndex < startIndex + entry.count) {
          return (
            level: entry.level,
            numberInLevel: (globalQuestionIndex - startIndex) + 1,
            totalInLevel: entry.count,
          );
        }
        startIndex += entry.count;
      }
    }

    final fallbackLevel =
        int.tryParse(_latestQuizData['currentLevel']?.toString() ?? '') ??
        (_currentQuestionLevel > 0 ? _currentQuestionLevel : 1);

    if (_currentLevelQuestionNumber > 0) {
      return (
        level: fallbackLevel,
        numberInLevel: _currentLevelQuestionNumber,
        totalInLevel: _currentLevelQuestionTotal,
      );
    }

    return (
      level: fallbackLevel,
      numberInLevel: 1,
      totalInLevel: _currentLevelQuestionTotal,
    );
  }

  int _getQuestionNumberWithinLevel(int globalQuestionIndex) {
    return _getLevelPositionForGlobalIndex(
      globalQuestionIndex,
    ).numberInLevel.clamp(1, 999).toInt();
  }

  int _getNextQuestionNumberInLevel() {
    if (previousQuestion < 0) {
      return 1;
    }

    final currentPos = _getLevelPositionForGlobalIndex(previousQuestion);
    if (currentPos.totalInLevel > 0 &&
        currentPos.numberInLevel >= currentPos.totalInLevel) {
      return 1;
    }

    final nextIndex = previousQuestion + 1;
    final nextPos = _getLevelPositionForGlobalIndex(nextIndex);
    if (nextPos.level != currentPos.level) {
      return 1;
    }

    return nextPos.numberInLevel.clamp(1, 999).toInt();
  }

  Widget _greenWaitingForNextQuestionScreen() {
    // Restart question numbering at 1 for each level (Level 1, Level 2, Level 3).
    final int nextQuestionNumber = _getNextQuestionNumberInLevel();

    int activeLevel = _currentQuestionLevel;
    if (activeLevel <= 0 && previousQuestion >= 0) {
      final pos = _getLevelPositionForGlobalIndex(previousQuestion);
      activeLevel = pos.level;
    }
    if (activeLevel <= 0) {
      final parsed = int.tryParse(
        _latestQuizData['currentLevel']?.toString() ?? '',
      );
      if (parsed != null && parsed > 0) activeLevel = parsed;
    }
    if (activeLevel <= 0) activeLevel = 1;

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: softGreen,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: borderGreen, width: 1.2),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.bolt_rounded,
                            color: primaryGreen,
                            size: 16,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'LEVEL $activeLevel • PREPARATION',
                            style: const TextStyle(
                              color: darkGreen,
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 1.1,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),
                    Container(
                      width: 108,
                      height: 108,
                      decoration: const BoxDecoration(
                        color: softGreen,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.hourglass_top_rounded,
                        color: primaryGreen,
                        size: 58,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      'PREPARE FOR LEVEL $activeLevel: QUESTION $nextQuestionNumber!',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: darkGreen,
                        fontSize: 24,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 28),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 16,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: borderGreen),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.04),
                            blurRadius: 10,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                primaryGreen,
                              ),
                            ),
                          ),
                          SizedBox(width: 14),
                          Flexible(
                            child: Text(
                              'Waiting for the Quiz Master...',
                              style: TextStyle(
                                color: darkGreen,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                height: 1.4,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool _isCurrentlyInTieBreaker() {
    if (_latestQuizData['tieBreakerActive'] == true ||
        _latestQuizData['tieBreakerEnded'] == true ||
        _latestQuizData['tieBreakerResolved'] == true) {
      return true;
    }
    final status = (_latestQuizData['status'] ?? '')
        .toString()
        .toLowerCase()
        .trim();
    if (status.startsWith('tie_breaker') || status.contains('tie_breaker')) {
      return true;
    }
    final rawLvl =
        (currentQuestionData?['sessionLevel'] ??
                currentQuestionData?['level'] ??
                '')
            .toString()
            .toLowerCase()
            .trim();
    if (currentQuestionData?['isTieBreaker'] == true ||
        rawLvl == 'tie breaker') {
      return true;
    }

    if (_currentQuestionLevel > 0) {
      return false;
    }

    final currentLvl = int.tryParse(
      _latestQuizData['currentLevel']?.toString() ?? '',
    );
    if (currentLvl != null && currentLvl > 0) {
      return false;
    }

    return false;
  }

  Widget waitingForNextQuestion({
    required bool readyCheckActive,
    required String readyCheckId,
    bool isLastQuestionInLevel = false,
    int currentLevel = 1,
  }) {
    if (!answered || !resultRevealed) {
      return const SizedBox.shrink();
    }

    final bool isTieBreakerRound = _isCurrentlyInTieBreaker();
    final bool isTieBreakerActive =
        isTieBreakerRound || _latestQuizData['tieBreakerActive'] == true;
    final bool isTieBreakerEnded =
        isTieBreakerRound &&
        (_latestQuizData['tieBreakerEnded'] == true ||
            (_latestQuizData['status'] ?? '').toString().toLowerCase() ==
                'tie_breaker_ended' ||
            _latestQuizData['tieBreakerResolved'] == true);

    // Keep the exact same Tie Breaker result UI intact both before and after
    // the Quiz Master clicks END TIE BREAKER so nothing disappears on the
    // contestant's screen.
    if (isTieBreakerActive || isTieBreakerEnded) {
      final rawTieUids = _latestQuizData['tieBreakerContestantUids'];
      final List<String> tiedUids = rawTieUids is List
          ? rawTieUids
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList()
          : <String>[];
      final myUid = FirebaseAuth.instance.currentUser?.uid ?? '';

      final rawTieNames = _latestQuizData['tieBreakerContestantNames'];
      final List<String> tiedListedNames = rawTieNames is List
          ? rawTieNames.map((e) => e.toString().trim()).toList()
          : <String>[];
      final String activeRoundId = _activeTieBreakerRoundId;

      return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: _sessionRef.collection('scores').snapshots(),
        builder: (context, scoreSnap) {
          final scoreDocs = scoreSnap.data?.docs ?? [];
          final Map<String, Map<String, dynamic>> scoreByUid = {
            for (final doc in scoreDocs) doc.id: doc.data(),
          };
          final Map<String, int> tieScores = {};
          final Map<String, String> namesMap = {};

          for (int i = 0; i < tiedUids.length; i++) {
            final uid = tiedUids[i];
            final sData = scoreByUid[uid] ?? const <String, dynamic>{};
            int roundScore = 0;
            if (activeRoundId.isNotEmpty &&
                sData['tieBreakerRoundScores'] is Map) {
              roundScore =
                  int.tryParse(
                    (sData['tieBreakerRoundScores'] as Map)[activeRoundId]
                            ?.toString() ??
                        '',
                  ) ??
                  0;
            } else if (activeRoundId.isEmpty) {
              roundScore =
                  int.tryParse(
                    (sData['tieBreakerScore'] ?? sData['tie_breaker_score'])
                            ?.toString() ??
                        '',
                  ) ??
                  0;
            }
            if (activeRoundId.isNotEmpty && sData['scoredQuestions'] is Map) {
              int counted = 0;
              final prefix = 'tb_${activeRoundId}_';
              (sData['scoredQuestions'] as Map).forEach((k, v) {
                if (k.toString().startsWith(prefix) &&
                    (int.tryParse(v.toString()) ?? 0) > 0) {
                  counted++;
                }
              });
              if (counted > roundScore) roundScore = counted;
            }
            tieScores[uid] = roundScore;
            namesMap[uid] = CanonicalRankingService.resolveDisplayName(
              uid: uid,
              scoreData: sData,
              sessionListedName: i < tiedListedNames.length
                  ? tiedListedNames[i]
                  : null,
            );
          }

          int maxTb = -1;
          int minTb = 999999;
          for (final uid in tiedUids) {
            final tb = tieScores[uid] ?? 0;
            if (tb > maxTb) maxTb = tb;
            if (tb < minTb) minTb = tb;
          }
          final topUids = tiedUids
              .where((u) => (tieScores[u] ?? 0) == maxTb)
              .toList();
          String? leadUid =
              (tiedUids.length >= 2 &&
                  maxTb > minTb &&
                  maxTb > 0 &&
                  topUids.length == 1)
              ? topUids.first
              : null;
          String? leadName = leadUid != null ? namesMap[leadUid] : null;

          final String? sessionWinnerUid =
              (_latestQuizData['tieBreakerWinnerUid'] ??
                      _latestQuizData['tieBreakerLiveWinnerUid'])
                  ?.toString()
                  .trim();
          final String? sessionWinnerNameRaw =
              (_latestQuizData['tieBreakerWinnerName'] ??
                      _latestQuizData['tieBreakerLiveWinnerName'])
                  ?.toString()
                  .trim();
          if (sessionWinnerUid != null && sessionWinnerUid.isNotEmpty) {
            leadUid = sessionWinnerUid;
            final idx = tiedUids.indexOf(sessionWinnerUid);
            leadName = CanonicalRankingService.resolveDisplayName(
              uid: sessionWinnerUid,
              scoreData: scoreByUid[sessionWinnerUid],
              sessionListedName:
                  (sessionWinnerNameRaw != null &&
                      sessionWinnerNameRaw.isNotEmpty &&
                      !CanonicalRankingService.looksLikeRawUid(
                        sessionWinnerNameRaw,
                        knownUid: sessionWinnerUid,
                      ))
                  ? sessionWinnerNameRaw
                  : (idx >= 0 && idx < tiedListedNames.length
                        ? tiedListedNames[idx]
                        : namesMap[sessionWinnerUid]),
            );
          }

          // Multi-way sudden-death tie-breaker resolution state
          final Map<String, int> effectiveResolvedRanks = {
            ...TieBreakerEngine.parseResolvedRanks(
              _latestQuizData['tieBreakerResolvedRanks'],
            ),
            ...TieBreakerEngine.parseResolvedRanks(
              _latestQuizData['tieBreakerLiveResolvedRanks'],
            ),
          };
          final Map<String, bool> effectiveResolvedWinners = {
            ...TieBreakerEngine.parseResolvedWinners(
              _latestQuizData['tieBreakerResolvedWinners'],
            ),
            ...TieBreakerEngine.parseResolvedWinners(
              _latestQuizData['tieBreakerLiveResolvedWinners'],
            ),
          };
          final List<String> liveActiveUids = TieBreakerEngine.parseUidList(
            _latestQuizData['tieBreakerLiveActiveUids'],
          );
          final List<String> committedActiveUids = TieBreakerEngine.parseUidList(
            _latestQuizData['tieBreakerActiveUids'],
          );
          final List<String> effectiveActiveUids = liveActiveUids.isNotEmpty
              ? liveActiveUids
              : (committedActiveUids.isNotEmpty
                    ? committedActiveUids
                    : tiedUids
                          .where((u) => !effectiveResolvedRanks.containsKey(u))
                          .toList());
          final int targetRank =
              int.tryParse(
                (_latestQuizData['tieBreakerLiveTargetRank'] ??
                        _latestQuizData['tieBreakerCurrentTargetRank'] ??
                        _latestQuizData['tieBreakerRank'] ??
                        '1')
                    .toString(),
              ) ??
              1;
          final bool allResolved =
              _latestQuizData['tieBreakerLiveAllResolved'] == true ||
              _latestQuizData['tieBreakerAllResolved'] == true ||
              (effectiveResolvedRanks.isNotEmpty &&
                  effectiveActiveUids.length <= 1);
          final int? myWonRank = effectiveResolvedRanks[myUid];

          final bool hasClearWinner = leadUid != null && leadUid.isNotEmpty;
          // For 2-way legacy fallback (when no multi-way state exists yet):
          final bool sessionTimerStillRunning =
              _latestQuizData['status']?.toString().toLowerCase() == 'active' &&
              (int.tryParse(_latestQuizData['timer']?.toString() ?? '0') ?? 0) > 0;
          final bool legacyTwoWayBroken =
              !sessionTimerStillRunning &&
              tiedUids.length == 2 &&
              effectiveResolvedRanks.isEmpty &&
              hasClearWinner;
          final bool showResolvedExitCard =
              myWonRank != null ||
              allResolved ||
              isTieBreakerEnded ||
              _latestQuizData['tieBreakerResolved'] == true ||
              legacyTwoWayBroken;

          if (showResolvedExitCard) {
            final bool isMyWin = myWonRank != null
                ? (effectiveResolvedWinners.containsKey(myUid)
                      ? (effectiveResolvedWinners[myUid] == true)
                      : (lastAnswerCorrect || myWonRank < targetRank))
                : (hasClearWinner && leadUid == myUid);
            final String winnerDisplayName = isMyWin
                ? "You"
                : ((leadName != null &&
                          leadName.isNotEmpty &&
                          !CanonicalRankingService.looksLikeRawUid(
                            leadName,
                            knownUid: leadUid,
                          ))
                      ? leadName
                      : "Another tied contestant");

            final String cardTitle = myWonRank != null
                ? (isMyWin
                      ? "YOU WON ${TieBreakerEngine.rankPlaceUpper(myWonRank)}!"
                      : "${TieBreakerEngine.rankPlaceUpper(myWonRank)} CONFIRMED")
                : "THE TIE BREAKER ENDS";

            final String cardBody;
            if (myWonRank != null) {
              final placeLbl = TieBreakerEngine.rankPlaceLabel(myWonRank);
              if (isMyWin) {
                cardBody = (!allResolved && effectiveActiveUids.length >= 2)
                    ? "Congratulations! You got the correct answer and won $placeLbl (+1 pt added to your overall score). The remaining tied contestants will continue for ${TieBreakerEngine.rankPlaceLabel(targetRank)}."
                    : "Congratulations! You got the correct answer and won $placeLbl (+1 pt added to your overall score)!";
              } else {
                cardBody = (!allResolved && effectiveActiveUids.length >= 2)
                    ? "Your answer was incorrect, placing you at $placeLbl. The remaining tied contestants will continue for ${TieBreakerEngine.rankPlaceLabel(targetRank)}."
                    : "Your final placement at $placeLbl is confirmed!";
              }
            } else {
              cardBody = !hasClearWinner
                  ? "The Quiz Master has ended the tie breaker round."
                  : (isMyWin
                        ? "You got the correct answer and scored the winning tie breaker point!"
                        : "$winnerDisplayName got the correct answer and scored the winning tie breaker point!");
            }

            return Container(
              width: double.infinity,
              margin: const EdgeInsets.only(top: 15),
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: isMyWin ? primaryGreen : const Color(0xFFF59E0B),
                  width: 2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: (isMyWin ? primaryGreen : const Color(0xFFF59E0B))
                        .withValues(alpha: 0.12),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                children: [
                  Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      color: isMyWin ? softGreen : const Color(0xFFFEF3C7),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isMyWin
                          ? Icons.emoji_events_rounded
                          : Icons.info_outline_rounded,
                      color: isMyWin ? primaryGreen : const Color(0xFFD97706),
                      size: 32,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    cardTitle,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: darkGreen,
                      fontSize: 21,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 0.4,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    cardBody,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Color(0xFF0F172A),
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    "Tap SEE THE RESULT to exit this tie breaker and view your overall points and standings.",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Color(0xFF64748B),
                      fontSize: 13,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: () async {
                        setState(() {
                          _showTieBreakerOverallTally = true;
                          _quizFinishedForContestant = true;
                          _finishedCongratulationsTabIndex = 0;
                        });
                        await Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => ContestantOverallTallyScreen(
                              quizCode: widget.quizCode,
                              fromTieBreakerEnd: true,
                            ),
                          ),
                        );
                        if (mounted) {
                          await _rememberQuizScreen();
                        }
                      },
                      icon: const Icon(Icons.assessment_rounded, size: 22),
                      label: const Text(
                        "SEE THE RESULT",
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.6,
                        ),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryGreen,
                        foregroundColor: Colors.white,
                        elevation: 3,
                        shadowColor: primaryGreen.withValues(alpha: 0.35),
                        minimumSize: const Size.fromHeight(54),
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

          final bool isContestPending = contestStatus == "pending";
          final bool isConfirmed =
              !isContestPending &&
              nextReadyConfirmed &&
              (confirmedQuestionIndex == currentQuestion);
          final String targetPlaceUpper =
              TieBreakerEngine.rankPlaceUpper(targetRank);
          final String targetPlaceLabel =
              TieBreakerEngine.rankPlaceLabel(targetRank);

          final String claimedRankBanner = effectiveResolvedRanks.entries
              .map((e) {
                final n = namesMap[e.key] ?? 'Contestant';
                final bool wonIt = effectiveResolvedWinners[e.key] == true;
                return wonIt
                    ? "${TieBreakerEngine.rankPlaceLabel(e.value)} won by $n"
                    : "$n placed ${TieBreakerEngine.rankPlaceLabel(e.value)}";
              })
              .join(" • ");

          return Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 15),
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isContestPending ? Colors.orange.shade200 : borderGreen,
                width: 1.5,
              ),
            ),
            child: Column(
              children: [
                if (claimedRankBanner.isNotEmpty) ...[
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Text(
                      "$claimedRankBanner • Continuing for $targetPlaceLabel",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Color(0xFF92400E),
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
                Icon(
                  isContestPending
                      ? Icons.hourglass_top_rounded
                      : (isConfirmed
                            ? Icons.check_circle_rounded
                            : Icons.arrow_circle_right_outlined),
                  color: isContestPending ? Colors.orange : primaryGreen,
                  size: 44,
                ),
                const SizedBox(height: 10),
                Text(
                  isContestPending
                      ? "CONTEST UNDER REVIEW"
                      : (claimedRankBanner.isNotEmpty
                            ? "TIE BREAKER FOR $targetPlaceUpper"
                            : "NEXT QUESTION"),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: isContestPending
                        ? Colors.orange.shade800
                        : darkGreen,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  isContestPending
                      ? "Please wait for the Quiz Master to review your contest (approve or reject) before proceeding."
                      : (isConfirmed
                            ? "You are READY! Waiting for the Quiz Master to start the next tie-breaker question for $targetPlaceLabel."
                            : "You are still tied for $targetPlaceLabel. Tap CONFIRM when you are ready to proceed to the next tie-breaker question."),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: isContestPending
                        ? Colors.orange.shade900
                        : Colors.grey.shade700,
                    fontSize: 14.5,
                    fontWeight: isContestPending
                        ? FontWeight.w600
                        : FontWeight.normal,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: (isConfirmed || isContestPending)
                        ? null
                        : () {
                            setNextQuestionReady(true);
                            setState(() {
                              _tieBreakerNextQuestionConfirmed = true;
                            });
                            if (myUid.isNotEmpty) {
                              _sessionRef
                                  .collection('join_requests')
                                  .doc(myUid)
                                  .set({
                                    'tieBreakerReady': true,
                                    'resultConfirmed': true,
                                    'resultConfirmedQuestion': currentQuestion,
                                    'nextQuestionReady': true,
                                  }, SetOptions(merge: true));
                              _sessionRef.collection('scores').doc(myUid).set({
                                'tieBreakerReady': true,
                                'resultConfirmed': true,
                                'resultConfirmedQuestion': currentQuestion,
                                'nextQuestionReady': true,
                              }, SetOptions(merge: true));
                            }
                          },
                    icon: Icon(
                      isContestPending
                          ? Icons.hourglass_top_rounded
                          : (isConfirmed
                                ? Icons.check_circle_rounded
                                : Icons.check_circle_outline_rounded),
                      size: 20,
                    ),
                    label: Text(
                      isContestPending
                          ? "WAITING FOR REVIEW..."
                          : (isConfirmed ? "READY ✓" : "CONFIRM"),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 0.5,
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryGreen,
                      foregroundColor: Colors.white,
                      disabledBackgroundColor: isContestPending
                          ? const Color(0xFFFFE0B2)
                          : const Color(0xFFB7D8C0),
                      disabledForegroundColor: isContestPending
                          ? Colors.orange.shade800
                          : Colors.white,
                      minimumSize: const Size.fromHeight(54),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    }

    final nextQuestionNumber = isTieBreakerActive
        ? (currentQuestion + 1)
        : _getNextQuestionNumberInLevel();
    final bool isContestPending = contestStatus == "pending";
    final bool isConfirmed =
        !isContestPending &&
        nextReadyConfirmed &&
        (confirmedQuestionIndex == currentQuestion);

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 15),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isContestPending ? Colors.orange.shade200 : borderGreen,
          width: 1.5,
        ),
      ),
      child: Column(
        children: [
          Icon(
            isContestPending
                ? Icons.hourglass_top_rounded
                : (isConfirmed
                      ? Icons.check_circle_rounded
                      : Icons.play_circle_outline_rounded),
            color: isContestPending ? Colors.orange : primaryGreen,
            size: 44,
          ),
          const SizedBox(height: 10),
          if (!isLastQuestionInLevel || isTieBreakerActive) ...[
            Text(
              isContestPending
                  ? "CONTEST UNDER REVIEW"
                  : (isConfirmed ? "YOU ARE READY!" : "YOU ARE READY?"),
              textAlign: TextAlign.center,
              style: TextStyle(
                color: isContestPending ? Colors.orange.shade800 : darkGreen,
                fontSize: 22,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            isContestPending
                ? "Please wait for the Quiz Master to review your contest (approve or reject) before confirming."
                : (isTieBreakerActive
                      ? (isConfirmed
                            ? "Waiting for the Quiz Master to start the next tie breaker question."
                            : "Review your result above, then tap CONFIRM when you are ready for the next question.")
                      : (isLastQuestionInLevel
                            ? (isConfirmed
                                  ? "Waiting for the Quiz Master to show the Level $currentLevel results."
                                  : "Please see the Level $currentLevel results.")
                            : (isConfirmed
                                  ? "Waiting for the Quiz Master to start Question $nextQuestionNumber."
                                  : "Review the result above, then press CONFIRM when you are ready for the next question."))),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: isContestPending ? Colors.orange.shade900 : Colors.grey,
              fontSize: (isLastQuestionInLevel && !isTieBreakerActive)
                  ? 22
                  : 15,
              fontWeight:
                  ((isLastQuestionInLevel && !isTieBreakerActive) ||
                      isContestPending)
                  ? FontWeight.w600
                  : FontWeight.normal,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: (isConfirmed || isContestPending)
                  ? null
                  : () {
                      if (isLastQuestionInLevel && !isTieBreakerActive) {
                        setState(() {
                          nextReadyConfirmed = true;
                          confirmedQuestionIndex = currentQuestion;
                          _showLocalLevelResults = true;
                        });
                      } else {
                        setNextQuestionReady(true);
                        final myUid =
                            FirebaseAuth.instance.currentUser?.uid ?? '';
                        if (isTieBreakerActive && myUid.isNotEmpty) {
                          _sessionRef
                              .collection('join_requests')
                              .doc(myUid)
                              .set({
                                'tieBreakerReady': true,
                                'resultConfirmed': true,
                                'resultConfirmedQuestion': currentQuestion,
                                'nextQuestionReady': true,
                              }, SetOptions(merge: true));
                          _sessionRef.collection('scores').doc(myUid).set({
                            'tieBreakerReady': true,
                            'resultConfirmed': true,
                            'resultConfirmedQuestion': currentQuestion,
                            'nextQuestionReady': true,
                          }, SetOptions(merge: true));
                        }
                      }
                    },
              icon: Icon(
                isContestPending
                    ? Icons.hourglass_top_rounded
                    : (isConfirmed ? Icons.check_circle_rounded : Icons.check),
                size: 20,
              ),
              label: Text(
                isContestPending
                    ? "WAITING FOR REVIEW..."
                    : (isConfirmed
                          ? (isLastQuestionInLevel && !isTieBreakerActive
                                ? "NEXT"
                                : "READY")
                          : (isLastQuestionInLevel && !isTieBreakerActive
                                ? "NEXT"
                                : "CONFIRM")),
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryGreen,
                foregroundColor: Colors.white,
                disabledBackgroundColor: isContestPending
                    ? const Color(0xFFF1F5F9)
                    : const Color(0xFFB7D8C0),
                disabledForegroundColor: isContestPending
                    ? const Color(0xFF94A3B8)
                    : Colors.white,
                minimumSize: const Size.fromHeight(54),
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

  // ==========================================================
  // CONTEST ANSWER
  // ==========================================================

  Future<void> showContestDialog({String? yourAnswer}) async {
    if (!answered ||
        !resultRevealed ||
        lastAnswerCorrect ||
        contestStatus != "none" ||
        previousQuestion < 0) {
      return;
    }

    final effectiveAnswer = (yourAnswer != null && yourAnswer.trim().isNotEmpty)
        ? yourAnswer.trim()
        : questionTypeSafeAnswer().trim();

    if (effectiveAnswer.isEmpty ||
        effectiveAnswer.toLowerCase() == 'no answer' ||
        effectiveAnswer.toLowerCase() == 'unanswered') {
      return;
    }

    contestExplanationController.clear();

    final explanation = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.gavel_rounded, color: primaryGreen),
              SizedBox(width: 10),
              Expanded(child: Text("Contest Answer")),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  "Your answer was marked incorrect.",
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                const Text(
                  "If you believe your answer should "
                  "be accepted, explain why. The Quiz "
                  "Master will review your contest.",
                  style: TextStyle(color: Colors.grey, height: 1.4),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: contestExplanationController,
                  maxLines: 5,
                  maxLength: 500,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    labelText: "Reason / Explanation",
                    hintText:
                        "Explain why your answer "
                        "should be considered correct...",
                    alignLabelWithHint: true,
                    filled: true,
                    fillColor: lightGreen,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: borderGreen),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(color: borderGreen),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: const BorderSide(
                        color: primaryGreen,
                        width: 2,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(dialogContext);
              },
              child: const Text("CANCEL"),
            ),
            ElevatedButton.icon(
              onPressed: () {
                final text = contestExplanationController.text.trim();

                if (text.isEmpty) {
                  showTopSnackBar(
                    dialogContext,
                    const SnackBar(
                      content: Text(
                        "Please explain why you "
                        "want to contest the answer.",
                      ),
                    ),
                  );

                  return;
                }

                Navigator.pop(dialogContext, text);
              },
              icon: const Icon(Icons.send_rounded),
              label: const Text("SUBMIT CONTEST"),
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryGreen,
                foregroundColor: Colors.white,
              ),
            ),
          ],
        );
      },
    );

    if (explanation == null || explanation.trim().isEmpty || !mounted) {
      return;
    }

    await submitContest(explanation.trim());
  }

  // ==========================================================
  // SUBMIT CONTEST
  // ==========================================================

  Future<void> submitContest(String explanation) async {
    if (contestSubmitting ||
        contestStatus != "none" ||
        !answered ||
        !resultRevealed ||
        lastAnswerCorrect) {
      return;
    }

    final currentUser = FirebaseAuth.instance.currentUser;

    if (currentUser == null) {
      return;
    }

    final uid = currentUser.uid;
    final questionIndex = previousQuestion;
    final questionNumber = questionIndex + 1;

    setState(() {
      contestSubmitting = true;
    });

    try {
      Map<String, dynamic>? question = currentQuestionData;
      if (question == null &&
          questionIndex >= 0 &&
          questionIndex < _sortedSessionQuestions.length) {
        final fallbackDoc = _sortedSessionQuestions[questionIndex];
        question = Map<String, dynamic>.from(fallbackDoc.data() as Map);
        question.putIfAbsent('id', () => fallbackDoc.id);
        question.putIfAbsent('questionId', () => fallbackDoc.id);
        currentQuestionData = question;
        currentQuestionDocId ??= fallbackDoc.id;
      }

      if (question == null || questionIndex != previousQuestion) {
        throw Exception("Current session question is not available.");
      }

      final questionId =
          currentQuestionDocId ??
          question['questionId']?.toString() ??
          'question_$questionIndex';

      final userName = await getUserName(uid);

      String teamName = '';
      List<String> teamMembers = [];
      String personalName = userName;
      bool isTeam = false;

      try {
        final joinSnap = await FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(widget.quizCode)
            .collection('join_requests')
            .doc(uid)
            .get();
        if (joinSnap.exists) {
          final jData = joinSnap.data();
          final rawTeam = (jData?['teamName'] ?? '').toString().trim();
          final cType = (jData?['contestantType'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
          final rawMembers = jData?['teamMembers'] ?? jData?['members'];
          if (rawMembers is List) {
            for (final m in rawMembers) {
              final s = m is Map
                  ? (m['name'] ?? m['displayName'] ?? '').toString().trim()
                  : m.toString().trim();
              if (s.isNotEmpty && !teamMembers.contains(s)) teamMembers.add(s);
            }
          }
          isTeam =
              cType == 'team' ||
              jData?['isTeam'] == true ||
              rawTeam.isNotEmpty ||
              teamMembers.isNotEmpty;
          teamName = rawTeam;
          final rName = (jData?['realName'] ?? jData?['fullName'] ?? '')
              .toString()
              .trim();
          if (rName.isNotEmpty) personalName = rName;
        }

        if (teamName.isEmpty || teamMembers.isEmpty) {
          final userDoc = await FirebaseFirestore.instance
              .collection('users')
              .doc(uid)
              .get();
          if (userDoc.exists) {
            final uData = userDoc.data();
            final rawTeam = (uData?['teamName'] ?? '').toString().trim();
            final cType = (uData?['contestantType'] ?? '')
                .toString()
                .trim()
                .toLowerCase();
            final rawMembers = uData?['teamMembers'] ?? uData?['members'];
            if (rawMembers is List) {
              for (final m in rawMembers) {
                final s = m is Map
                    ? (m['name'] ?? m['displayName'] ?? '').toString().trim()
                    : m.toString().trim();
                if (s.isNotEmpty && !teamMembers.contains(s)) {
                  teamMembers.add(s);
                }
              }
            }
            if (rawTeam.isNotEmpty) {
              teamName = rawTeam;
            }
            if (cType == 'team' ||
                rawTeam.isNotEmpty ||
                teamMembers.isNotEmpty) {
              isTeam = true;
            }
            final rName = (uData?['fullName'] ?? uData?['name'] ?? '')
                .toString()
                .trim();
            if (rName.isNotEmpty) personalName = rName;
          }
        }
      } catch (e) {
        debugPrint("GET TEAM INFO FOR CONTEST ERROR: $e");
      }

      final String effectiveDisplayName = isTeam
          ? (teamName.isNotEmpty ? teamName : personalName)
          : personalName;

      final bool isTieBreakerActive =
          _latestQuizData['tieBreakerActive'] == true ||
          _isCurrentlyInTieBreaker();
      final responseDocId = _getResponseDocId(
        questionIndex,
        isTieBreaker: isTieBreakerActive,
      );
      final requestId = '${uid}_$responseDocId';

      final requestRef = FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .collection('contest_requests')
          .doc(requestId);

      final responseRef = FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode)
          .collection('answers')
          .doc(uid)
          .collection('responses')
          .doc(responseDocId);

      final existingRequest = await requestRef.get();

      if (existingRequest.exists) {
        final existingData = existingRequest.data();

        if (mounted) {
          setState(() {
            contestSubmitting = false;
            contestRequestId = requestId;
            contestStatus = existingData?['status']?.toString() ?? "pending";
          });
        }

        return;
      }

      final acceptedAnswers = getQuestionType(question) == "Identification"
          ? _rawAcceptedAnswersList(question)
          : getAcceptedAnswers(question);

      String contestantAnswer = questionTypeSafeAnswer();
      if (contestantAnswer.isEmpty) {
        try {
          final savedResp = await responseRef.get();
          if (savedResp.exists) {
            contestantAnswer =
                (savedResp.data()?['selectedAnswer'] ??
                        savedResp.data()?['answer'] ??
                        '')
                    .toString()
                    .trim();
          }
        } catch (_) {}
      }

      if (contestantAnswer.isEmpty ||
          contestantAnswer.toLowerCase() == 'no answer' ||
          contestantAnswer.toLowerCase() == 'unanswered') {
        if (mounted) {
          setState(() {
            contestSubmitting = false;
          });
        }
        return;
      }

      await requestRef.set({
        'contestantUid': uid,
        'contestantName': effectiveDisplayName,
        'displayName': effectiveDisplayName,
        'realName': personalName,
        'teamName': isTeam ? teamName : '',
        'isTeam': isTeam,
        'contestantType': isTeam ? 'team' : 'solo',
        'teamMembers': teamMembers,
        'questionId': questionId,
        'questionNumber': questionNumber,
        'responseDocId': responseDocId,
        'isTieBreaker': isTieBreakerActive,
        'questionText': question['question']?.toString() ?? '',
        'questionType': getQuestionType(question),
        'expectedAnswer': getCorrectAnswer(question),
        'acceptedAnswers': acceptedAnswers,
        'contestantAnswer': contestantAnswer,
        'explanation': explanation,
        'status': 'pending',
        'scoreApplied': false,
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });

      await responseRef.set({
        'answerStatus': 'contested',
        'contestStatus': 'pending',
        'contestRequestId': requestId,
        'contestSubmittedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      await setNextQuestionReady(false);

      if (!mounted) return;

      setState(() {
        contestSubmitting = false;
        contestRequestId = requestId;
        contestStatus = "pending";
        nextReadyConfirmed = false;
        confirmedQuestionIndex = -1;
      });

      showTopSnackBar(
        context,
        const SnackBar(
          content: Text(
            "Contest submitted. Please wait for "
            "the Quiz Master to review your answer.",
          ),
          backgroundColor: primaryGreen,
        ),
      );
    } catch (e) {
      debugPrint("SUBMIT CONTEST ERROR: $e");

      if (mounted) {
        setState(() {
          contestSubmitting = false;
        });

        showTopSnackBar(
          context,
          SnackBar(
            content: Text("Unable to submit contest: $e"),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  // ==========================================================
  // GET CURRENT CONTESTANT ANSWER
  // ==========================================================

  String questionTypeSafeAnswer() {
    if (_isTextInputQuestion(currentQuestionType)) {
      return answerInputController.text.trim();
    }

    return selectedAnswer?.trim() ?? "";
  }

  // ==========================================================
  // APPLY APPROVED CONTEST
  // ==========================================================

  Future<void> applyApprovedContest({required int questionIndex}) async {
    if (contestProcessingApproval) {
      return;
    }

    final currentUser = FirebaseAuth.instance.currentUser;

    if (currentUser == null) {
      return;
    }

    final uid = currentUser.uid;
    final questionNumber = questionIndex + 1;
    final contestLevel = getLevelFromSessionQuestion(
      currentQuestionData ?? {},
      fallbackQuestionNumber: questionNumber,
    );
    final bool isTieBreakerActive =
        _latestQuizData['tieBreakerActive'] == true ||
        _isCurrentlyInTieBreaker() ||
        contestLevel == 0;
    final points = isTieBreakerActive
        ? 1
        : getPointsForLevel(
            contestLevel,
            question: currentQuestionData,
            isTieBreaker: isTieBreakerActive,
          );

    final responseDocId = _getResponseDocId(
      questionIndex,
      isTieBreaker: isTieBreakerActive,
    );
    final requestId = contestRequestId ?? '${uid}_$responseDocId';

    final requestRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('contest_requests')
        .doc(requestId);

    final responseRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('answers')
        .doc(uid)
        .collection('responses')
        .doc(responseDocId);

    setState(() {
      contestProcessingApproval = true;
    });

    try {
      // Quiz Control already updates scores/{uid}, responses/{respDocId}, and
      // contest_requests/{requestId} server-side when approving a contest.
      // Contestants must not attempt client-side updates on contest_requests
      // (which Firestore security rules deny). Simply sync the latest score
      // and reflect the approved state cleanly.
      try {
        final respSnap = await responseRef.get();
        final reqSnap = await requestRef.get();
        final reqStatus =
            reqSnap.data()?['status']?.toString().toLowerCase() ?? '';
        final respApproved =
            respSnap.data()?['isCorrect'] == true ||
            respSnap.data()?['contestStatus']?.toString().toLowerCase() ==
                'approved';
        if (reqStatus != 'approved' && !respApproved) {
          if (mounted) {
            setState(() => contestProcessingApproval = false);
          }
          return;
        }
      } catch (_) {}

      try {
        final scoreSnap = await _sessionRef.collection('scores').doc(uid).get();
        if (scoreSnap.exists && scoreSnap.data() != null) {
          final sData = scoreSnap.data()!;
          final rawScore = sData['score'] ?? sData['totalScore'];
          final s = rawScore is num
              ? rawScore.toInt()
              : int.tryParse(rawScore?.toString() ?? '') ?? 0;
          if (s > currentScore && mounted) {
            setState(() => currentScore = s);
          }
        } else if (mounted) {
          setState(() => currentScore += points);
        }
      } catch (_) {}

      await updateLiveRank();

      if (mounted) {
        setState(() {
          contestProcessingApproval = false;
          contestStatus = "approved";
          lastAnswerCorrect = true;
        });
      }
    } catch (e) {
      debugPrint("APPLY APPROVED CONTEST ERROR: $e");

      if (mounted) {
        setState(() {
          contestProcessingApproval = false;
        });
      }
    }
  }

  // ==========================================================
  // CONTEST STATUS LISTENER
  // ==========================================================

  Widget contestStatusListener({required int questionIndex}) {
    final currentUser = FirebaseAuth.instance.currentUser;

    if (currentUser == null || contestRequestId == null) {
      return const SizedBox.shrink();
    }

    final requestRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('contest_requests')
        .doc(contestRequestId);

    return StreamBuilder<DocumentSnapshot>(
      stream: requestRef.snapshots(),
      builder: (context, snapshot) {
        if (snapshot.hasData && snapshot.data!.exists) {
          final data = snapshot.data!.data() as Map<String, dynamic>?;

          final status = data?['status']?.toString().toLowerCase() ?? "pending";
          final comment =
              (data?['comment'] ??
                      data?['quizmasterComment'] ??
                      data?['rejectionReason'] ??
                      '')
                  .toString()
                  .trim();

          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;

            if (comment != contestRejectComment) {
              setState(() {
                contestRejectComment = comment;
              });
            }

            if (status == "approved") {
              if (contestStatus != "approved") {
                setState(() {
                  contestStatus = "approved";
                });
              }

              if (!lastAnswerCorrect) {
                applyApprovedContest(questionIndex: questionIndex);
              }
            } else if (status == "rejected" ||
                status == "declined" ||
                status == "invalid") {
              if (contestStatus != status) {
                setState(() {
                  contestStatus = status;
                });
              }
            } else if (status == "pending") {
              if (contestStatus != "pending") {
                setState(() {
                  contestStatus = "pending";
                });
              }
            }
          });
        }

        return contestStatusWidget();
      },
    );
  }

  // ==========================================================
  // CONTEST STATUS WIDGET
  // ==========================================================

  Widget contestStatusWidget() {
    if (contestStatus == "none") {
      return const SizedBox.shrink();
    }

    if (contestStatus == "pending") {
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          color: Colors.orange.shade50,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(color: Colors.orange.shade200),
        ),
        child: const Row(
          children: [
            Icon(Icons.hourglass_top_rounded, color: Colors.orange),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                "Contest submitted. Waiting for "
                "Quiz Master review.",
                style: TextStyle(
                  color: Colors.orange,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (contestStatus == "approved") {
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          color: softGreen,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(color: const Color(0xFF86C995)),
        ),
        child: Row(
          children: [
            const Icon(Icons.verified_rounded, color: primaryGreen),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                contestProcessingApproval
                    ? "Contest approved. Updating score..."
                    : "Contest approved! Your answer "
                          "has been accepted.",
                style: const TextStyle(
                  color: darkGreen,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: Colors.red.shade50,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: Colors.red.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Row(
            children: [
              Icon(Icons.cancel_rounded, color: Colors.red),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  "Contest rejected. Your original answer "
                  "remains incorrect.",
                  style: TextStyle(
                    color: Colors.red,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (contestRejectComment.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.red.shade200),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.comment_rounded,
                    size: 16,
                    color: Colors.red.shade700,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Quiz Master Comment:',
                          style: TextStyle(
                            color: Colors.red.shade900,
                            fontWeight: FontWeight.bold,
                            fontSize: 11.5,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          contestRejectComment,
                          style: TextStyle(
                            color: Colors.red.shade800,
                            fontSize: 12.5,
                            height: 1.35,
                          ),
                        ),
                      ],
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

  // ==========================================================
  // CONTEST BUTTON
  // ==========================================================

  Widget contestAnswerButton({String? yourAnswer}) {
    if (!answered ||
        !resultRevealed ||
        lastAnswerCorrect ||
        contestStatus != "none") {
      return const SizedBox.shrink();
    }

    final effectiveAnswer = (yourAnswer != null && yourAnswer.trim().isNotEmpty)
        ? yourAnswer.trim()
        : questionTypeSafeAnswer().trim();

    if (effectiveAnswer.isEmpty ||
        effectiveAnswer.toLowerCase() == 'no answer' ||
        effectiveAnswer.toLowerCase() == 'unanswered') {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      child: OutlinedButton.icon(
        onPressed: contestSubmitting
            ? null
            : () => showContestDialog(yourAnswer: yourAnswer),
        icon: contestSubmitting
            ? const SizedBox(
                width: 19,
                height: 19,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.gavel_rounded),
        label: Text(
          contestSubmitting ? "SUBMITTING CONTEST..." : "CONTEST ANSWER",
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: Colors.orange.shade800,
          side: BorderSide(color: Colors.orange.shade400, width: 1.5),
          minimumSize: const Size(double.infinity, 55),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(15),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // UPDATE SCORE
  // ==========================================================

  Future<void> updateScore(
    String uid,
    int points,
    int questionNumber, {
    int? level,
  }) async {
    await _ensureMyProfileCached(uid);
    final String name = _cachedUserName.isNotEmpty
        ? _cachedUserName
        : await getUserName(uid);
    final String teamName = _cachedTeamName;
    final List<String> teamMembers = _cachedTeamMembers;

    final scoreRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode)
        .collection('scores')
        .doc(uid);

    final bool isTieBreakerActive =
        _latestQuizData['tieBreakerActive'] == true ||
        _isCurrentlyInTieBreaker() ||
        (level == 0);
    // Default tie-breaker points is strictly 1 pt per correct tie-breaker question.
    final int effectivePoints = isTieBreakerActive
        ? (points > 0 ? 1 : (points < 0 ? -1 : 0))
        : points;
    if (effectivePoints == 0) return;

    final int targetLevel = (level != null && level > 0)
        ? level
        : getLevelFromQuestionNumber(questionNumber);
    final String levelKey = 'level${targetLevel}Score';
    final String activeRoundId = _activeTieBreakerRoundId;
    final String questionScoreKey = isTieBreakerActive
        ? (activeRoundId.isNotEmpty
              ? 'tb_${activeRoundId}_q$questionNumber'
              : 'tb_q$questionNumber')
        : 'lvl_${targetLevel}_q$questionNumber';

    // Use direct atomic writes (no runTransaction / BatchGetDocuments storm).
    // Tie-breaker default is strictly 1 pt per correct answer: add +1 to
    // tieBreakerScore AND overall score/totalScore while keeping regularScore
    // and regular level scores pure for bracket-scoped ranking.
    if (isTieBreakerActive) {
      if (activeRoundId.isNotEmpty) {
        _localTieBreakerRoundPoints[activeRoundId] =
            ((_localTieBreakerRoundPoints[activeRoundId] ?? 0) +
                    effectivePoints)
                .clamp(0, 999999);
      }

      final Map<String, dynamic> tbUpdate = {
        'uid': uid,
        'name': name,
        if (teamName.isNotEmpty) 'teamName': teamName,
        if (teamMembers.isNotEmpty) ...{
          'teamMembers': teamMembers,
          'members': teamMembers,
        },
        'score': FieldValue.increment(effectivePoints),
        'totalScore': FieldValue.increment(effectivePoints),
        'tieBreakerScore': FieldValue.increment(effectivePoints),
        'tie_breaker_score': FieldValue.increment(effectivePoints),
        if (activeRoundId.isNotEmpty)
          'tieBreakerRoundScores': {
            activeRoundId: FieldValue.increment(effectivePoints),
          },
        'scoredQuestions': {
          questionScoreKey: effectivePoints > 0
              ? effectivePoints
              : FieldValue.delete(),
        },
        'lastQuestion': questionNumber,
        'lastPoints': effectivePoints,
        'updatedAt': FieldValue.serverTimestamp(),
      };

      await scoreRef.set(tbUpdate, SetOptions(merge: true));

      if (mounted) {
        setState(() {
          currentScore = (currentScore + effectivePoints).clamp(0, 999999);
        });
      }
      return;
    }

    // Regular question: update level score & regular/total score atomically
    // without touching tie-breaker fields and without triggering BatchGetDocuments.
    final int newLocalLevelPts =
        ((_localLevelPoints[targetLevel] ?? 0) + effectivePoints).clamp(
          0,
          999999,
        );
    _localLevelPoints[targetLevel] = newLocalLevelPts;

    final Map<String, dynamic> scoreUpdate = {
      'uid': uid,
      'name': name,
      if (teamName.isNotEmpty) 'teamName': teamName,
      if (teamMembers.isNotEmpty) ...{
        'teamMembers': teamMembers,
        'members': teamMembers,
      },
      'regularScore': FieldValue.increment(effectivePoints),
      'score': FieldValue.increment(effectivePoints),
      'totalScore': FieldValue.increment(effectivePoints),
      levelKey: FieldValue.increment(effectivePoints),
      'levelScores': {
        'Level $targetLevel': FieldValue.increment(effectivePoints),
      },
      'scoredQuestions': {
        questionScoreKey: effectivePoints > 0
            ? effectivePoints
            : FieldValue.delete(),
      },
      'currentLevel': targetLevel,
      'lastQuestion': questionNumber,
      'lastPoints': effectivePoints,
      'updatedAt': FieldValue.serverTimestamp(),
    };

    await scoreRef.set(scoreUpdate, SetOptions(merge: true));

    if (mounted) {
      setState(() {
        currentScore = (currentScore + effectivePoints).clamp(0, 999999);
      });
    }
  }

  // ==========================================================
  // LIVE RANK
  // ==========================================================

  Future<void> updateLiveRank() async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) return;

    try {
      final scoresRef = _sessionRef.collection('scores');
      final joinRequestsRef = _sessionRef.collection('join_requests');

      final List<QuerySnapshot<Map<String, dynamic>>> results =
          await Future.wait<QuerySnapshot<Map<String, dynamic>>>([
            scoresRef.get(),
            joinRequestsRef.get(),
          ]);

      final scoresSnapshot = results[0];
      final joinRequestsSnapshot = results[1];

      // Kon naa nay gi-sync o gi-assign nga accurate rank gikan sa quizmaster,
      // gamita kana dayon aron 100% mag-match sa quizmaster screen.
      int? directRank;
      try {
        final sessionSnap = await _sessionRef.get();
        final officialRanks = sessionSnap.data()?['officialRanks'];
        if (officialRanks is Map &&
            officialRanks.containsKey(currentUser.uid)) {
          final offRank = officialRanks[currentUser.uid];
          final parsed = offRank is num
              ? offRank.toInt()
              : int.tryParse(offRank?.toString() ?? '');
          if (parsed != null && parsed > 0) {
            directRank = parsed;
          }
        }
      } catch (_) {}

      if (directRank == null) {
        for (final doc in scoresSnapshot.docs) {
          if (doc.id == currentUser.uid) {
            final data = doc.data();
            final raw =
                data['rank'] ??
                data['levelRank'] ??
                data['currentRank'] ??
                data['rankAtProceed'];
            if (raw != null) {
              directRank = raw is num
                  ? raw.toInt()
                  : int.tryParse(raw.toString());
            }
            break;
          }
        }
      }
      if (directRank == null) {
        for (final doc in joinRequestsSnapshot.docs) {
          if (doc.id == currentUser.uid) {
            final data = doc.data();
            final raw =
                data['rank'] ??
                data['levelRank'] ??
                data['currentRank'] ??
                data['rankAtProceed'];
            if (raw != null) {
              directRank = raw is num
                  ? raw.toInt()
                  : int.tryParse(raw.toString());
            }
            break;
          }
        }
      }

      final scoreByUid = <String, int>{};
      final submissionTimeByUid = <String, int>{};

      for (final doc in scoresSnapshot.docs) {
        final data = doc.data();
        final rawScore = data['score'] ?? data['totalScore'];
        scoreByUid[doc.id] = rawScore is num
            ? rawScore.toInt()
            : int.tryParse(rawScore?.toString() ?? '') ?? 0;

        final rawTime =
            data['updatedAt'] ?? data['answeredAt'] ?? data['lastAnsweredAt'];
        if (rawTime is Timestamp) {
          submissionTimeByUid[doc.id] = rawTime.millisecondsSinceEpoch;
        } else if (rawTime is num) {
          submissionTimeByUid[doc.id] = rawTime.toInt();
        }
      }

      for (final doc in joinRequestsSnapshot.docs) {
        scoreByUid.putIfAbsent(doc.id, () => 0);
      }

      scoreByUid.putIfAbsent(currentUser.uid, () => 0);
      if (currentScore > (scoreByUid[currentUser.uid] ?? 0)) {
        scoreByUid[currentUser.uid] = currentScore;
      }

      final ranked = scoreByUid.entries.toList()
        ..sort((a, b) {
          final scoreCompare = b.value.compareTo(a.value);
          if (scoreCompare != 0) return scoreCompare;

          // Tie-breaker parehas sa Quizmaster: kinsay mas paspas ni-submit
          final timeA = submissionTimeByUid[a.key] ?? 0;
          final timeB = submissionTimeByUid[b.key] ?? 0;
          if (timeA > 0 && timeB > 0 && timeA != timeB) {
            return timeA.compareTo(timeB);
          } else if (timeA > 0 && timeB == 0) {
            return -1;
          } else if (timeB > 0 && timeA == 0) {
            return 1;
          }

          return a.key.compareTo(b.key);
        });

      final rankIndex = ranked.indexWhere(
        (entry) => entry.key == currentUser.uid,
      );
      final rank = directRank ?? (rankIndex >= 0 ? rankIndex + 1 : 1);
      final score = scoreByUid[currentUser.uid] ?? 0;

      if (!mounted) return;
      setState(() {
        currentRank = rank;
        if (_contestantDecisionRank == null || _contestantDecisionRank! <= 0) {
          if (directRank != null && directRank > 0) {
            _contestantDecisionRank = directRank;
          }
        }
        totalPlayers = ranked.length;
        currentScore = score;
      });
    } catch (e) {
      debugPrint("LIVE RANK ERROR: $e");
    }
  }

  // ==========================================================
  // ANSWER BUTTON
  // ==========================================================

  Widget answerButton(String answer) {
    final isSelected = selectedAnswer == answer;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: 56,
          minWidth: double.infinity,
        ),
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: isSelected ? primaryGreen : Colors.white,
            foregroundColor: isSelected ? Colors.white : textDark,
            elevation: isSelected ? 4 : 1,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            side: BorderSide(
              color: isSelected ? primaryGreen : const Color(0xFFDDE5DF),
              width: 1.5,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
          ),
          onPressed: answered || submitting || timeLeft <= 0
              ? null
              : () {
                  setState(() {
                    selectedAnswer = answer;
                  });
                },
          child: Row(
            children: [
              Icon(
                isSelected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: isSelected ? Colors.white : primaryGreen,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  answer,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: 22),
            ],
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // TRUE / FALSE
  // ==========================================================

  Widget trueFalseButton(String answer) {
    final isSelected = selectedAnswer == answer;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: 56,
          minWidth: double.infinity,
        ),
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: isSelected ? primaryGreen : Colors.white,
            foregroundColor: isSelected ? Colors.white : textDark,
            elevation: isSelected ? 4 : 1,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            side: BorderSide(
              color: isSelected ? primaryGreen : const Color(0xFFDDE5DF),
              width: 1.5,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
          ),
          onPressed: answered || submitting || timeLeft <= 0
              ? null
              : () {
                  setState(() {
                    selectedAnswer = answer;
                  });
                },
          child: Row(
            children: [
              Icon(
                isSelected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: isSelected ? Colors.white : primaryGreen,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  answer,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              const SizedBox(width: 22),
            ],
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // TEXT ANSWER
  // ==========================================================

  Widget textAnswerField() {
    final isEnumeration = currentQuestionType == "Enumeration";
    final isFillInTheBlank = currentQuestionType == "Fill in the Blank";

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderGreen, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: const BoxDecoration(
                  color: softGreen,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.edit_rounded, color: primaryGreen),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  isEnumeration
                      ? "Enter all your answers"
                      : isFillInTheBlank
                      ? "Fill in the blank"
                      : "Type your answer",
                  style: const TextStyle(
                    color: textDark,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          TextField(
            controller: answerInputController,
            enabled: !answered && !submitting && timeLeft > 0,
            onChanged: (_) {
              setState(() {});
            },
            minLines: isFillInTheBlank ? 1 : null,
            maxLines: isEnumeration ? 4 : (isFillInTheBlank ? 2 : 3),
            textCapitalization: isEnumeration
                ? TextCapitalization.sentences
                : TextCapitalization.none,
            decoration: InputDecoration(
              hintText: isEnumeration
                  ? "Example: CPU, RAM, SSD"
                  : isFillInTheBlank
                  ? "Type your single answer for the blank..."
                  : "Type your answer here...",
              hintStyle: const TextStyle(color: Colors.grey),
              filled: true,
              fillColor: lightGreen,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: borderGreen),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: borderGreen),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: primaryGreen, width: 2),
              ),
            ),
          ),
          if (isEnumeration) ...[
            const SizedBox(height: 10),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, size: 18, color: primaryGreen),
                SizedBox(width: 7),
                Expanded(
                  child: Text(
                    "You may enter answers in any order. "
                    "Separate each answer with a comma, "
                    "semicolon, or new line.",
                    style: TextStyle(
                      color: Colors.grey,
                      fontSize: 13,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ] else if (isFillInTheBlank) ...[
            const SizedBox(height: 10),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, size: 18, color: primaryGreen),
                SizedBox(width: 7),
                Expanded(
                  child: Text(
                    "Type one single answer to fill in the blank (no choices).",
                    style: TextStyle(
                      color: Colors.grey,
                      fontSize: 13,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ] else ...[
            const SizedBox(height: 10),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, size: 18, color: primaryGreen),
                SizedBox(width: 7),
                Expanded(
                  child: Text(
                    "Case-sensitive: your answer must match the exact "
                    "spelling and capitalization of an accepted answer.",
                    style: TextStyle(
                      color: Colors.grey,
                      fontSize: 13,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  // ==========================================================
  // SUBMIT
  // ==========================================================

  Widget submitButton() {
    final isTextQuestion = _isTextInputQuestion(currentQuestionType);

    final hasAnswer = isTextQuestion
        ? answerInputController.text.trim().isNotEmpty
        : selectedAnswer != null;

    return SizedBox(
      width: double.infinity,
      height: 60,
      child: ElevatedButton.icon(
        icon: submitting
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : const Icon(Icons.send_rounded),
        onPressed: answered || submitting || !hasAnswer || timeLeft <= 0
            ? null
            : () {
                final answer = isTextQuestion
                    ? answerInputController.text.trim()
                    : selectedAnswer!;

                saveAnswer(currentQuestion, answer);
              },
        label: Text(
          submitting ? "SUBMITTING..." : "SUBMIT ANSWER",
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        style: ElevatedButton.styleFrom(
          backgroundColor: primaryGreen,
          foregroundColor: Colors.white,
          disabledBackgroundColor: const Color(0xFFB7D8C0),
          disabledForegroundColor: Colors.white,
          elevation: 4,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(17),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // EXIT
  // ==========================================================

  Future<void> confirmExit() async {
    final exit = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Row(
            children: [
              Icon(
                Icons.exit_to_app_rounded,
                color: Colors.redAccent,
                size: 24,
              ),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  "Are you sure you want to leave?",
                  style: TextStyle(
                    color: textDark,
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            "Are you sure you want to leave the quiz?\n\n"
            "Your submitted answers and score will remain saved.",
            style: TextStyle(color: Colors.black87, fontSize: 14, height: 1.45),
          ),
          actionsPadding: const EdgeInsets.symmetric(
            horizontal: 16,
            vertical: 12,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              style: TextButton.styleFrom(
                foregroundColor: Colors.grey.shade700,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 10,
                ),
              ),
              child: const Text(
                "CANCEL",
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent,
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              child: const Text(
                "CONFIRM",
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        );
      },
    );

    if (exit == true && mounted) {
      await _leaveQuizAndRequireApproval();
    }
  }

  // ==========================================================
  // LEVEL PAUSE SCREEN
  // ==========================================================
  // LEVEL ENDED NOTICE SCREEN (Quiz Master clicked END LEVEL)
  // ==========================================================

  Widget _buildLevelEndedNoticeScreen(int endedLevel) {
    timer?.cancel();

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TechArenaBadge(
                      label: 'LEVEL $endedLevel ENDED',
                      icon: Icons.flag_rounded,
                    ),
                    const SizedBox(height: 24),
                    Container(
                      width: 116,
                      height: 116,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFFDCFCE7),
                        border: Border.all(
                          color: const Color(0xFF86EFAC),
                          width: 3.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFF16A34A,
                            ).withValues(alpha: 0.22),
                            blurRadius: 28,
                            spreadRadius: 2,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Center(
                        child: Container(
                          width: 86,
                          height: 86,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              colors: [Color(0xFF22C55E), Color(0xFF15803D)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                          ),
                          child: const Icon(
                            Icons.flag_circle_rounded,
                            color: Colors.white,
                            size: 48,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      'LEVEL $endedLevel HAS ENDED',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: darkGreen,
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 18,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(
                          color: const Color(0xFFBBF7D0),
                          width: 1.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFF16A34A,
                            ).withValues(alpha: 0.08),
                            blurRadius: 18,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Text(
                        'The Quiz Master has ended Level $endedLevel.\nTap the button below to view your points for this level.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.grey.shade700,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          height: 1.45,
                        ),
                      ),
                    ),
                    const SizedBox(height: 22),
                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: ElevatedButton.icon(
                        onPressed: () {
                          setState(() {
                            _endedLevelToView = endedLevel;
                            _showLocalLevelResults = true;
                          });
                        },
                        icon: const Icon(Icons.stars_rounded, size: 22),
                        label: Text(
                          'VIEW LEVEL $endedLevel POINTS',
                          style: const TextStyle(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.7,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primaryGreen,
                          foregroundColor: Colors.white,
                          elevation: 4,
                          shadowColor: primaryGreen.withValues(alpha: 0.35),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      'TechNoWiz • Competition Arena',
                      style: TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================

  Widget levelPauseScreen(int currentLevel) {
    timer?.cancel();

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // No "Quiz Paused" AppBar on the level-complete waiting page.
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const TechArenaBadge(
                      label: 'STAGE CLEARED • WELL DONE',
                      icon: Icons.military_tech_rounded,
                    ),
                    const SizedBox(height: 24),
                    Container(
                      width: 120,
                      height: 120,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0xFFDCFCE7),
                        border: Border.all(
                          color: const Color(0xFF86EFAC),
                          width: 3.5,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(
                              0xFF16A34A,
                            ).withValues(alpha: 0.22),
                            blurRadius: 30,
                            spreadRadius: 3,
                            offset: const Offset(0, 8),
                          ),
                        ],
                      ),
                      child: Center(
                        child: Container(
                          width: 90,
                          height: 90,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: LinearGradient(
                              colors: [Color(0xFF22C55E), Color(0xFF15803D)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                          ),
                          child: const Icon(
                            Icons.emoji_events_rounded,
                            color: Colors.white,
                            size: 52,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      "LEVEL $currentLevel COMPLETE!",
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: darkGreen,
                        fontSize: 27,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      "Outstanding work! Your level score has been recorded.",
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.grey.shade600,
                        fontSize: 14,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 24),
                    StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                      stream: _sessionRef.snapshots(),
                      builder: (context, sessionSnapshot) {
                        final sessionData =
                            sessionSnapshot.data?.data() ?? _latestQuizData;
                        final int ptsPerQ = getPointsForLevel(
                          currentLevel,
                          sessionData: sessionData,
                        );

                        int totalQuestionsInLevel = 0;
                        int levelTotalPossiblePoints = 0;

                        // 1. First check session levelQuestions mapping
                        final rawLevelQuestions =
                            sessionData['levelQuestions'] ??
                            _latestQuizData['levelQuestions'];
                        if (rawLevelQuestions is Map) {
                          final target = 'level$currentLevel';
                          for (final entry in rawLevelQuestions.entries) {
                            final norm = entry.key
                                .toString()
                                .toLowerCase()
                                .replaceAll(RegExp(r'[^a-z0-9]'), '');
                            if ((norm == target || norm == '$currentLevel') &&
                                entry.value is List) {
                              totalQuestionsInLevel =
                                  (entry.value as List).length;
                              break;
                            }
                          }
                        }

                        // 2. Count questions in this level from _sortedSessionQuestions
                        if (totalQuestionsInLevel == 0 &&
                            _sortedSessionQuestions.isNotEmpty) {
                          int count = 0;
                          for (
                            var i = 0;
                            i < _sortedSessionQuestions.length;
                            i++
                          ) {
                            final qData =
                                _sortedSessionQuestions[i].data()
                                    as Map<String, dynamic>?;
                            if (qData == null) continue;
                            final qLvl = getLevelFromSessionQuestion(
                              qData,
                              fallbackQuestionNumber: i + 1,
                            );
                            if (qLvl == currentLevel) {
                              count++;
                            }
                          }
                          if (count > 0) {
                            totalQuestionsInLevel = count;
                          }
                        }

                        if (totalQuestionsInLevel > 0) {
                          levelTotalPossiblePoints =
                              totalQuestionsInLevel * ptsPerQ;
                        }

                        final sessionStatus =
                            sessionData['status']
                                ?.toString()
                                .toLowerCase()
                                .trim() ??
                            '';
                        final bool isQuizFinished =
                            sessionStatus == 'finished' ||
                            sessionStatus == 'completed' ||
                            sessionStatus == 'ended' ||
                            sessionData['isFinished'] == true;

                        // Determine highest / last regular level configured by admin
                        final Set<int> allConfiguredLevels = {};
                        final rawLQ =
                            sessionData['levelQuestions'] ??
                            _latestQuizData['levelQuestions'];
                        if (rawLQ is Map) {
                          for (final key in rawLQ.keys) {
                            if (key.toString().toLowerCase().contains('tie')) {
                              continue;
                            }
                            final m = RegExp(
                              r'(\d+)',
                            ).firstMatch(key.toString());
                            if (m != null) {
                              final l = int.tryParse(m.group(1)!);
                              if (l != null && l > 0) {
                                allConfiguredLevels.add(l);
                              }
                            }
                          }
                        }
                        final rawLvls =
                            sessionData['levels'] ?? _latestQuizData['levels'];
                        if (rawLvls is List) {
                          for (final lvl in rawLvls) {
                            if (lvl.toString().toLowerCase().contains('tie')) {
                              continue;
                            }
                            final m = RegExp(
                              r'(\d+)',
                            ).firstMatch(lvl.toString());
                            if (m != null) {
                              final l = int.tryParse(m.group(1)!);
                              if (l != null && l > 0) {
                                allConfiguredLevels.add(l);
                              }
                            }
                          }
                        }
                        final expTotal =
                            sessionData['totalLevels'] ??
                            sessionData['maxLevel'] ??
                            sessionData['numberOfLevels'] ??
                            sessionData['total_levels'];
                        if (expTotal is num && expTotal.toInt() > 0) {
                          allConfiguredLevels.add(expTotal.toInt());
                        }
                        if (_sortedSessionQuestions.isNotEmpty) {
                          for (
                            var i = 0;
                            i < _sortedSessionQuestions.length;
                            i++
                          ) {
                            final qData =
                                _sortedSessionQuestions[i].data()
                                    as Map<String, dynamic>?;
                            if (qData == null) continue;
                            final qLvl = getLevelFromSessionQuestion(
                              qData,
                              fallbackQuestionNumber: i + 1,
                            );
                            if (qLvl > 0) allConfiguredLevels.add(qLvl);
                          }
                        }
                        if (allConfiguredLevels.isEmpty) {
                          allConfiguredLevels.addAll([1, 2, 3]);
                        }
                        final int maxQuizLevel = allConfiguredLevels.reduce(
                          (a, b) => a > b ? a : b,
                        );
                        final bool isLastLevel =
                            currentLevel >= maxQuizLevel || isQuizFinished;

                        return StreamBuilder<
                          QuerySnapshot<Map<String, dynamic>>
                        >(
                          stream: FirebaseAuth.instance.currentUser != null
                              ? _sessionRef
                                    .collection('answers')
                                    .doc(FirebaseAuth.instance.currentUser!.uid)
                                    .collection('responses')
                                    .snapshots()
                              : null,
                          builder: (context, responsesSnapshot) {
                            int correctCount = 0;
                            int answeredCount = 0;

                            if (responsesSnapshot.hasData &&
                                responsesSnapshot.data != null) {
                              for (final doc in responsesSnapshot.data!.docs) {
                                final data = doc.data();
                                final rawLvl =
                                    data['level'] ?? data['sessionLevel'];
                                int? itemLevel;
                                if (rawLvl is num) {
                                  itemLevel = rawLvl.toInt();
                                } else if (rawLvl != null) {
                                  final match = RegExp(
                                    r'(\d+)',
                                  ).firstMatch(rawLvl.toString());
                                  if (match != null) {
                                    itemLevel = int.tryParse(match.group(1)!);
                                  }
                                }
                                if (itemLevel == null || itemLevel <= 0) {
                                  final mQ = RegExp(
                                    r'question_(\d+)',
                                  ).firstMatch(doc.id);
                                  final qIdx = mQ != null
                                      ? int.tryParse(mQ.group(1)!)
                                      : null;
                                  final qNum =
                                      (data['questionNumber'] as num?)
                                          ?.toInt() ??
                                      (qIdx != null ? qIdx + 1 : null);
                                  if (qNum != null) {
                                    itemLevel = getLevelFromQuestionNumber(
                                      qNum,
                                    );
                                  }
                                }
                                if (itemLevel == currentLevel) {
                                  answeredCount++;
                                  final bool isCorrect =
                                      data['isCorrect'] == true ||
                                      data['answerStatus'] == 'correct' ||
                                      data['contestStatus'] == 'approved';
                                  if (isCorrect) {
                                    correctCount++;
                                  }
                                }
                              }
                            }

                            if (totalQuestionsInLevel == 0) {
                              totalQuestionsInLevel = answeredCount > 0
                                  ? answeredCount
                                  : (correctCount > 0 ? correctCount : 2);
                            }
                            levelTotalPossiblePoints =
                                totalQuestionsInLevel * ptsPerQ;

                            if (correctCount > totalQuestionsInLevel) {
                              correctCount = totalQuestionsInLevel;
                            }

                            return StreamBuilder<
                              DocumentSnapshot<Map<String, dynamic>>
                            >(
                              stream: FirebaseAuth.instance.currentUser != null
                                  ? _sessionRef
                                        .collection('scores')
                                        .doc(
                                          FirebaseAuth
                                              .instance
                                              .currentUser!
                                              .uid,
                                        )
                                        .snapshots()
                                  : null,
                              builder: (context, scoreSnapshot) {
                                final sData = scoreSnapshot.data?.data();
                                final String levelKey =
                                    'level${currentLevel}Score';

                                // Contestant score in this level is STRICTLY correctCount * ptsPerQ
                                int finalPoints = correctCount * ptsPerQ;
                                if (correctCount == 0 &&
                                    (responsesSnapshot.data == null ||
                                        responsesSnapshot.data!.docs.isEmpty)) {
                                  final dynamic rawLvl =
                                      sData?[levelKey] ??
                                      (sData?['levelScores'] is Map
                                          ? sData!['levelScores']['Level $currentLevel']
                                          : null);
                                  if (rawLvl != null) {
                                    final parsed = int.tryParse(
                                      rawLvl.toString(),
                                    );
                                    if (parsed != null &&
                                        parsed <= levelTotalPossiblePoints) {
                                      finalPoints = parsed;
                                    }
                                  }
                                }
                                _localLevelPoints[currentLevel] = finalPoints;

                                return Column(
                                  children: [
                                    Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 22,
                                        vertical: 22,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(22),
                                        border: Border.all(
                                          color: const Color(0xFFBBF7D0),
                                          width: 1.5,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: const Color(
                                              0xFF16A34A,
                                            ).withValues(alpha: 0.08),
                                            blurRadius: 20,
                                            offset: const Offset(0, 6),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        children: [
                                          Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            children: [
                                              Icon(
                                                Icons.stars_rounded,
                                                size: 17,
                                                color: Colors.amber.shade600,
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                "YOUR LEVEL SCORE",
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  color: Colors.grey.shade600,
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w800,
                                                  letterSpacing: 1.2,
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 12),
                                          if (finalPoints == 0)
                                            const Text(
                                              "0",
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                color: primaryGreen,
                                                fontSize: 44,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: -0.5,
                                              ),
                                            )
                                          else
                                            Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.baseline,
                                              textBaseline:
                                                  TextBaseline.alphabetic,
                                              children: [
                                                Text(
                                                  "$finalPoints",
                                                  style: const TextStyle(
                                                    color: primaryGreen,
                                                    fontSize: 38,
                                                    fontWeight: FontWeight.w900,
                                                    letterSpacing: -0.5,
                                                  ),
                                                ),
                                                if (levelTotalPossiblePoints >
                                                    0)
                                                  Text(
                                                    " / $levelTotalPossiblePoints",
                                                    style: TextStyle(
                                                      color:
                                                          Colors.grey.shade400,
                                                      fontSize: 24,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                    ),
                                                  ),
                                                const SizedBox(width: 8),
                                                Text(
                                                  finalPoints == 1
                                                      ? "POINT"
                                                      : "POINTS",
                                                  style: TextStyle(
                                                    color: primaryGreen
                                                        .withValues(
                                                          alpha: 0.85,
                                                        ),
                                                    fontSize: 16,
                                                    fontWeight: FontWeight.w800,
                                                    letterSpacing: 0.6,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          const SizedBox(height: 16),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 10,
                                            ),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFF0FDF4),
                                              borderRadius:
                                                  BorderRadius.circular(14),
                                              border: Border.all(
                                                color: const Color(0xFFDCFCE7),
                                                width: 1.2,
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.spaceEvenly,
                                              children: [
                                                Expanded(
                                                  child: Column(
                                                    children: [
                                                      Row(
                                                        mainAxisAlignment:
                                                            MainAxisAlignment
                                                                .center,
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          const Icon(
                                                            Icons
                                                                .check_circle_rounded,
                                                            size: 13,
                                                            color: primaryGreen,
                                                          ),
                                                          const SizedBox(
                                                            width: 4,
                                                          ),
                                                          Text(
                                                            "CORRECT",
                                                            style: TextStyle(
                                                              color: Colors
                                                                  .grey
                                                                  .shade600,
                                                              fontSize: 10.5,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                              letterSpacing:
                                                                  0.4,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        "$correctCount / $totalQuestionsInLevel",
                                                        style: const TextStyle(
                                                          color: Color(
                                                            0xFF14532D,
                                                          ),
                                                          fontSize: 14,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                Container(
                                                  height: 24,
                                                  width: 1,
                                                  color: const Color(
                                                    0xFFBBF7D0,
                                                  ),
                                                ),
                                                Expanded(
                                                  child: Column(
                                                    children: [
                                                      Row(
                                                        mainAxisAlignment:
                                                            MainAxisAlignment
                                                                .center,
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            Icons.bolt_rounded,
                                                            size: 14,
                                                            color: Colors
                                                                .amber
                                                                .shade700,
                                                          ),
                                                          const SizedBox(
                                                            width: 3,
                                                          ),
                                                          Text(
                                                            "PER QUESTION",
                                                            style: TextStyle(
                                                              color: Colors
                                                                  .grey
                                                                  .shade600,
                                                              fontSize: 10.5,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                              letterSpacing:
                                                                  0.4,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        ptsPerQ == 0
                                                            ? "0"
                                                            : "$ptsPerQ ${ptsPerQ == 1 ? 'pt' : 'pts'}",
                                                        style: TextStyle(
                                                          color: Colors
                                                              .amber
                                                              .shade900,
                                                          fontSize: 14,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                Container(
                                                  height: 24,
                                                  width: 1,
                                                  color: const Color(
                                                    0xFFBBF7D0,
                                                  ),
                                                ),
                                                Expanded(
                                                  child: Column(
                                                    children: [
                                                      Row(
                                                        mainAxisAlignment:
                                                            MainAxisAlignment
                                                                .center,
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          const Icon(
                                                            Icons
                                                                .military_tech_rounded,
                                                            size: 14,
                                                            color: Color(
                                                              0xFF2563EB,
                                                            ),
                                                          ),
                                                          const SizedBox(
                                                            width: 3,
                                                          ),
                                                          Text(
                                                            "TOTAL POOL",
                                                            style: TextStyle(
                                                              color: Colors
                                                                  .grey
                                                                  .shade600,
                                                              fontSize: 10.5,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700,
                                                              letterSpacing:
                                                                  0.4,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        levelTotalPossiblePoints ==
                                                                0
                                                            ? "0"
                                                            : "$levelTotalPossiblePoints ${levelTotalPossiblePoints == 1 ? 'pt' : 'pts'}",
                                                        style: const TextStyle(
                                                          color: Color(
                                                            0xFF1D4ED8,
                                                          ),
                                                          fontSize: 14,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 18),
                                    if (isQuizFinished &&
                                        sessionData['publishedWinners'] == true)
                                      Column(
                                        children: [
                                          Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 16,
                                              vertical: 12,
                                            ),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFDCFCE7),
                                              borderRadius:
                                                  BorderRadius.circular(16),
                                              border: Border.all(
                                                color: const Color(0xFF86EFAC),
                                                width: 1.5,
                                              ),
                                            ),
                                            child: const Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                Icon(
                                                  Icons.check_circle_rounded,
                                                  color: primaryGreen,
                                                  size: 20,
                                                ),
                                                SizedBox(width: 8),
                                                Flexible(
                                                  child: Text(
                                                    "Quiz finished! You can view the final ranking now.",
                                                    textAlign: TextAlign.center,
                                                    style: TextStyle(
                                                      color: Color(0xFF14532D),
                                                      fontSize: 13,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(height: 14),
                                          SizedBox(
                                            width: double.infinity,
                                            height: 56,
                                            child: ElevatedButton.icon(
                                              icon: const Icon(
                                                Icons.analytics_rounded,
                                                size: 24,
                                              ),
                                              label: const Text(
                                                "FINAL TALLY",
                                                style: TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.w900,
                                                  letterSpacing: 0.8,
                                                ),
                                              ),
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: primaryGreen,
                                                foregroundColor: Colors.white,
                                                elevation: 4,
                                                shadowColor: primaryGreen
                                                    .withValues(alpha: 0.4),
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(16),
                                                ),
                                              ),
                                              onPressed: () async {
                                                await Navigator.push(
                                                  context,
                                                  MaterialPageRoute(
                                                    builder: (_) =>
                                                        ContestantOverallTallyScreen(
                                                          quizCode:
                                                              widget.quizCode,
                                                          currentLevel:
                                                              currentLevel,
                                                        ),
                                                  ),
                                                );
                                                if (mounted) {
                                                  await _rememberQuizScreen();
                                                }
                                              },
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                          SizedBox(
                                            width: double.infinity,
                                            height: 52,
                                            child: OutlinedButton.icon(
                                              icon: const Icon(
                                                Icons.emoji_events_rounded,
                                                size: 22,
                                                color: primaryGreen,
                                              ),
                                              label: const Text(
                                                "FINAL RESULTS",
                                                style: TextStyle(
                                                  fontSize: 15,
                                                  fontWeight: FontWeight.w800,
                                                  color: primaryGreen,
                                                  letterSpacing: 0.6,
                                                ),
                                              ),
                                              style: OutlinedButton.styleFrom(
                                                side: const BorderSide(
                                                  color: primaryGreen,
                                                  width: 1.8,
                                                ),
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(16),
                                                ),
                                              ),
                                              onPressed: () async {
                                                await Navigator.push(
                                                  context,
                                                  MaterialPageRoute(
                                                    builder: (_) =>
                                                        PartialRankingScreen(
                                                          quizCode:
                                                              widget.quizCode,
                                                          isFinal: true,
                                                        ),
                                                  ),
                                                );
                                                if (mounted) {
                                                  await _rememberQuizScreen();
                                                }
                                              },
                                            ),
                                          ),
                                        ],
                                      )
                                    else if (isQuizFinished)
                                      Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 18,
                                          vertical: 14,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withValues(
                                            alpha: 0.90,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            16,
                                          ),
                                          border: Border.all(
                                            color: borderGreen,
                                            width: 1.3,
                                          ),
                                        ),
                                        child: const Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2.2,
                                                color: primaryGreen,
                                              ),
                                            ),
                                            SizedBox(width: 12),
                                            Flexible(
                                              child: Text(
                                                "Quiz finished! Waiting for Quiz Master to publish winners...",
                                                style: TextStyle(
                                                  color: darkGreen,
                                                  fontSize: 13.5,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      )
                                    else
                                      Column(
                                        children: [
                                          Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 18,
                                              vertical: 14,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.white.withValues(
                                                alpha: 0.85,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(16),
                                              border: Border.all(
                                                color: const Color(0xFFD1FAE5),
                                                width: 1.3,
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: const Color(
                                                    0xFF16A34A,
                                                  ).withValues(alpha: 0.05),
                                                  blurRadius: 10,
                                                  offset: const Offset(0, 3),
                                                ),
                                              ],
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                const SizedBox(
                                                  width: 18,
                                                  height: 18,
                                                  child:
                                                      CircularProgressIndicator(
                                                        strokeWidth: 2.2,
                                                        color: primaryGreen,
                                                      ),
                                                ),
                                                const SizedBox(width: 12),
                                                Flexible(
                                                  child: Text(
                                                    isLastLevel
                                                        ? "Waiting for Quiz Master to review final results..."
                                                        : "Waiting for Quiz Master to start next round...",
                                                    textAlign: TextAlign.center,
                                                    style: const TextStyle(
                                                      color: Color(0xFF14532D),
                                                      fontSize: 13,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          if (isLastLevel) ...[
                                            const SizedBox(height: 14),
                                            SizedBox(
                                              width: double.infinity,
                                              height: 54,
                                              child: ElevatedButton.icon(
                                                icon: const Icon(
                                                  Icons.analytics_rounded,
                                                  size: 22,
                                                ),
                                                label: const Text(
                                                  "FINAL TALLY",
                                                  style: TextStyle(
                                                    fontSize: 15.5,
                                                    fontWeight: FontWeight.w800,
                                                    letterSpacing: 0.8,
                                                  ),
                                                ),
                                                style: ElevatedButton.styleFrom(
                                                  backgroundColor: primaryGreen,
                                                  foregroundColor: Colors.white,
                                                  elevation: 3,
                                                  shadowColor: primaryGreen
                                                      .withValues(alpha: 0.35),
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          16,
                                                        ),
                                                  ),
                                                ),
                                                onPressed: () async {
                                                  await Navigator.push(
                                                    context,
                                                    MaterialPageRoute(
                                                      builder: (_) =>
                                                          ContestantOverallTallyScreen(
                                                            quizCode:
                                                                widget.quizCode,
                                                            currentLevel:
                                                                currentLevel,
                                                            showBackButton:
                                                                false,
                                                          ),
                                                    ),
                                                  );
                                                  if (mounted) {
                                                    await _rememberQuizScreen();
                                                  }
                                                },
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                  ],
                                );
                              },
                            );
                          },
                        );
                      },
                    ),
                    const SizedBox(height: 20),
                    const Text(
                      "TechNoWiz • Competition Arena",
                      style: TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // MANUAL PAUSE SCREEN
  //
  // Shown while the Quiz Master has paused the quiz (status
  // 'paused'). The question timer is stopped and will continue
  // from the remaining seconds when the Quiz Master resumes.
  // ==========================================================

  Widget pausedScreen() {
    timer?.cancel();
    final int frozenSec = _pausedRemainingSeconds > 0
        ? _pausedRemainingSeconds
        : (timeLeft > 0 ? timeLeft : 0);
    final String frozenLabel =
        '${(frozenSec ~/ 60).toString().padLeft(2, '0')}:${(frozenSec % 60).toString().padLeft(2, '0')}';

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        // Removed the top "Quiz Paused" header bar as requested.
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(25),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 116,
                    height: 116,
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: const Color(0xFF86EFAC),
                        width: 3.5,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF16A34A).withValues(alpha: 0.2),
                          blurRadius: 26,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.pause_circle_rounded,
                      color: primaryGreen,
                      size: 68,
                    ),
                  ),
                  const SizedBox(height: 25),
                  const Text(
                    "QUIZ PAUSED",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: darkGreen,
                      fontSize: 27,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (frozenSec > 0) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: const Color(0xFF86EFAC),
                          width: 1.5,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.timer_outlined,
                            color: primaryGreen,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            "Timer paused at $frozenLabel",
                            style: const TextStyle(
                              color: darkGreen,
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  const Text(
                    "Please wait for the Quiz Master to resume.",
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.grey,
                      fontSize: 16,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 28),
                  const CircularProgressIndicator(color: primaryGreen),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // FINISHED SCREEN
  // ==========================================================

  Widget finishedScreen() {
    timer?.cancel();
    final myUid = FirebaseAuth.instance.currentUser?.uid;

    return Scaffold(
      backgroundColor: lightGreen,
      body: TechCircuitBackground(
        child: SafeArea(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: _sessionRef.collection('scores').snapshots(),
            builder: (context, scoreSnap) {
              int liveScore = currentScore;
              int liveRank = currentRank;

              final docs = [...?scoreSnap.data?.docs];
              if (docs.isNotEmpty) {
                bool isElim(Map<String, dynamic> d) =>
                    d['eliminated'] == true ||
                    d['status']?.toString().toLowerCase() == 'eliminated';
                int scoreOf(Map<String, dynamic> d) =>
                    int.tryParse(d['score']?.toString() ?? '') ?? 0;

                docs.sort((a, b) {
                  final aElim = isElim(a.data());
                  final bElim = isElim(b.data());
                  if (aElim != bElim) return aElim ? 1 : -1;
                  final byScore = scoreOf(
                    b.data(),
                  ).compareTo(scoreOf(a.data()));
                  if (byScore != 0) return byScore;
                  return (a.data()['name']?.toString() ?? a.id).compareTo(
                    b.data()['name']?.toString() ?? b.id,
                  );
                });

                final ranks = <int>[];
                for (int i = 0; i < docs.length; i++) {
                  final raw =
                      docs[i].data()['rank'] ??
                      docs[i].data()['levelRank'] ??
                      docs[i].data()['currentRank'];
                  final int? saved = raw is num
                      ? raw.toInt()
                      : int.tryParse(raw?.toString() ?? '');
                  ranks.add(saved ?? (i + 1));
                }

                if (myUid != null) {
                  final myIndex = docs.indexWhere((d) => d.id == myUid);
                  if (myIndex >= 0) {
                    liveScore = scoreOf(docs[myIndex].data());
                    liveRank = ranks[myIndex];
                  }
                }
              }

              final String placementTitle = liveRank == 1
                  ? "CHAMPION • RANK #1"
                  : liveRank == 2
                  ? "1ST RUNNER-UP • RANK #2"
                  : liveRank == 3
                  ? "2ND RUNNER-UP • RANK #3"
                  : (liveRank > 0
                        ? "FINAL RANK: #$liveRank"
                        : "FINAL RANK: --");

              return Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(25),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const TechArenaBadge(
                          label: 'TECHNOWIZ • OFFICIAL QUIZ RESULT',
                          icon: Icons.verified_rounded,
                        ),
                        const SizedBox(height: 18),
                        Container(
                          width: 110,
                          height: 110,
                          decoration: BoxDecoration(
                            color: liveRank == 1
                                ? const Color(0xFFFFFBEB)
                                : softGreen,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: liveRank == 1
                                  ? Colors.amber.shade400
                                  : const Color(0xFFB7D8C0),
                              width: 2.2,
                            ),
                          ),
                          child: Icon(
                            Icons.emoji_events_rounded,
                            color: liveRank == 1
                                ? Colors.amber.shade700
                                : primaryGreen,
                            size: 62,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          liveRank <= 3 && liveRank > 0
                              ? "CONGRATULATIONS!"
                              : "QUIZ FINISHED!",
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: darkGreen,
                            fontSize: 30,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          liveRank == 1
                              ? "You finished at Rank #1 • Champion! 🏆"
                              : liveRank == 2
                              ? "You finished at Rank #2 • 1st Runner-Up! 🥈"
                              : liveRank == 3
                              ? "You finished at Rank #3 • 2nd Runner-Up! 🥉"
                              : (liveRank > 0
                                    ? "You finished at Rank #$liveRank! 🎖️"
                                    : "Thank you for completing the quiz!"),
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.grey,
                            fontSize: 15,
                          ),
                        ),
                        const SizedBox(height: 22),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(22),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(color: borderGreen),
                          ),
                          child: Column(
                            children: [
                              const Text(
                                "YOUR FINAL SCORE",
                                style: TextStyle(
                                  color: Colors.grey,
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 1.2,
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                "$liveScore",
                                style: const TextStyle(
                                  color: primaryGreen,
                                  fontSize: 52,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 10),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 18,
                                  vertical: 9,
                                ),
                                decoration: BoxDecoration(
                                  color: liveRank == 1
                                      ? const Color(0xFFFFFBEB)
                                      : softGreen,
                                  borderRadius: BorderRadius.circular(20),
                                  border: liveRank == 1
                                      ? Border.all(color: Colors.amber.shade300)
                                      : null,
                                ),
                                child: Text(
                                  placementTitle,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: liveRank == 1
                                        ? Colors.amber.shade900
                                        : darkGreen,
                                    fontSize: 18,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 26),
                        SizedBox(
                          width: double.infinity,
                          height: 58,
                          child: ElevatedButton.icon(
                            icon: const Icon(Icons.emoji_events_rounded),
                            onPressed: () async {
                              await Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => PartialRankingScreen(
                                    quizCode: widget.quizCode,
                                    isFinal: true,
                                  ),
                                ),
                              );
                              if (mounted) {
                                await _rememberQuizScreen();
                              }
                            },
                            label: const Text(
                              "FINAL RESULTS",
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: primaryGreen,
                              foregroundColor: Colors.white,
                              elevation: 4,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(17),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  // ==========================================================
  // WAITING SCREEN
  // ==========================================================

  Widget waitingScreen({Map<String, dynamic>? quizData, int? level}) {
    timer?.cancel();

    final int targetLevel = level ?? _nextLevelInstructionsLevel ?? 1;

    return QuizInstructionsScreen(
      quizData: quizData ?? <String, dynamic>{},
      level: targetLevel,
      quizCode: widget.quizCode,
    );
  }

  // ==========================================================
  // QUIZ SIDE MENU DRAWER (LIVE RANKING & LEAVE QUIZ)
  // ==========================================================

  Widget _buildQuizSideMenuDrawer() {
    final myUid = FirebaseAuth.instance.currentUser?.uid;

    return Drawer(
      backgroundColor: Colors.white,
      elevation: 16,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.horizontal(left: Radius.circular(20)),
      ),
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Header: LIVE RANKING + Close button
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 10),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(
                      Icons.leaderboard_rounded,
                      color: primaryGreen,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'LIVE RANKING',
                      style: TextStyle(
                        color: textDark,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Colors.black54,
                    ),
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, thickness: 1, color: Color(0xFFE5E7EB)),

            // Body: Live Ranking Stream (directly visible)
            Expanded(
              child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: _sessionRef.snapshots(),
                builder: (context, sessionSnap) {
                  final sessionData =
                      sessionSnap.data?.data() ?? _latestQuizData;
                  final bool isTieBreaker =
                      (sessionData['tieBreakerActive'] == true) ||
                      (_latestQuizData['tieBreakerActive'] == true) ||
                      (sessionData['status']?.toString().toLowerCase().contains(
                            'tie_breaker',
                          ) ??
                          false) ||
                      (_latestQuizData['status']
                              ?.toString()
                              .toLowerCase()
                              .contains('tie_breaker') ??
                          false);

                  final rawTieUids =
                      sessionData['tieBreakerContestantUids'] ??
                      _latestQuizData['tieBreakerContestantUids'];
                  final Set<String> tiedUids = rawTieUids is List
                      ? rawTieUids
                            .map((e) => e.toString().trim())
                            .where((e) => e.isNotEmpty)
                            .toSet()
                      : <String>{};

                  if (isTieBreaker) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24.0),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(16),
                              decoration: const BoxDecoration(
                                color: Color(0xFFFEF3C7),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.hourglass_top_rounded,
                                size: 36,
                                color: Color(0xFFB45309),
                              ),
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              'Tie Breaker in Progress',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                                color: textDark,
                              ),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'Live ranking is unavailable during the tie breaker round.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 13,
                                color: Colors.black54,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }

                  return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: _sessionRef.collection('scores').snapshots(),
                    builder: (context, scoreSnap) {
                      return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                        stream: _sessionRef
                            .collection('join_requests')
                            .snapshots(),
                        builder: (context, contestantSnap) {
                          if (scoreSnap.connectionState ==
                                  ConnectionState.waiting &&
                              !scoreSnap.hasData) {
                            return const Center(
                              child: CircularProgressIndicator(
                                color: primaryGreen,
                              ),
                            );
                          }

                          final scoreDocs = scoreSnap.data?.docs ?? [];
                          final contestants = contestantSnap.data?.docs ?? [];

                          final Map<String, Map<String, dynamic>> scoreById = {
                            for (final s in scoreDocs) s.id: s.data(),
                          };
                          final Map<String, Map<String, dynamic>>
                          contestantById = {
                            for (final c in contestants) c.id: c.data(),
                          };

                          final Set<String> allUids = {
                            ...contestantById.keys,
                            ...scoreById.keys,
                          };

                          // Fallback: if tieBreakerContestantUids wasn't populated, detect tied contestants
                          final Set<String> fallbackTiedUids = <String>{};
                          if (isTieBreaker && tiedUids.isEmpty) {
                            for (final uid in allUids) {
                              final cData =
                                  contestantById[uid] ??
                                  const <String, dynamic>{};
                              final sData =
                                  scoreById[uid] ?? const <String, dynamic>{};
                              if (cData['tieBreakerReady'] != null ||
                                  sData['tieBreakerScore'] != null ||
                                  sData['tieBreakerWon'] != null) {
                                fallbackTiedUids.add(uid);
                              }
                            }
                          }
                          final effectiveTiedUids = tiedUids.isNotEmpty
                              ? tiedUids
                              : fallbackTiedUids;

                          final rows = <Map<String, dynamic>>[];

                          for (final uid in allUids) {
                            // If tie breaker is active, only show the tied contestants participating in the tie breaker!
                            if (isTieBreaker &&
                                effectiveTiedUids.isNotEmpty &&
                                !effectiveTiedUids.contains(uid)) {
                              continue;
                            }

                            final cData =
                                contestantById[uid] ??
                                const <String, dynamic>{};
                            final sData =
                                scoreById[uid] ?? const <String, dynamic>{};
                            final uData =
                                _userProfileCache[uid] ??
                                const <String, dynamic>{};

                            final status =
                                (cData['status'] ?? sData['status'] ?? '')
                                    .toString()
                                    .trim()
                                    .toLowerCase();
                            final decision =
                                (cData['contestantDecision'] ??
                                        sData['contestantDecision'] ??
                                        '')
                                    .toString()
                                    .trim()
                                    .toLowerCase();

                            // Skip users who left, were rejected, or are still pending
                            if (status == 'left' ||
                                status == 'rejected' ||
                                status == 'declined' ||
                                cData['leftQuiz'] == true ||
                                sData['leftQuiz'] == true ||
                                status == 'pending') {
                              continue;
                            }

                            final isElim =
                                cData['eliminated'] == true ||
                                cData['isEliminated'] == true ||
                                sData['eliminated'] == true ||
                                status == 'eliminated' ||
                                decision == 'eliminated';
                            if (isElim) continue;

                            final rawTeam =
                                (cData['teamName'] ??
                                        sData['teamName'] ??
                                        uData['teamName'] ??
                                        '')
                                    .toString()
                                    .trim();
                            final contestantType =
                                (cData['contestantType'] ??
                                        sData['contestantType'] ??
                                        uData['contestantType'] ??
                                        '')
                                    .toString()
                                    .trim()
                                    .toLowerCase();

                            final rawMembers =
                                cData['teamMembers'] ??
                                cData['members'] ??
                                sData['teamMembers'] ??
                                sData['members'] ??
                                uData['teamMembers'] ??
                                uData['members'];

                            final List<String> teamMembers = [];
                            if (rawMembers is List) {
                              for (final m in rawMembers) {
                                final s = m is Map
                                    ? (m['name'] ??
                                              m['displayName'] ??
                                              m['fullName'] ??
                                              '')
                                          .toString()
                                          .trim()
                                    : m.toString().trim();
                                if (s.isNotEmpty && !teamMembers.contains(s)) {
                                  teamMembers.add(s);
                                }
                              }
                            }

                            final bool isTeam =
                                contestantType == 'team' ||
                                cData['isTeam'] == true ||
                                sData['isTeam'] == true ||
                                uData['isTeam'] == true ||
                                rawTeam.isNotEmpty ||
                                teamMembers.isNotEmpty;

                            // If it's a team and we don't have members or team info yet, prefetch user profile
                            if (isTeam &&
                                teamMembers.isEmpty &&
                                !uData.containsKey('teamMembers')) {
                              _prefetchUserProfile(uid);
                            }

                            final personalName =
                                (cData['realName'] ??
                                        cData['fullName'] ??
                                        uData['fullName'] ??
                                        uData['name'] ??
                                        sData['fullName'] ??
                                        cData['displayName'] ??
                                        cData['name'] ??
                                        sData['name'] ??
                                        cData['email'] ??
                                        uid)
                                    .toString()
                                    .trim();

                            final teamName = rawTeam.isNotEmpty
                                ? rawTeam
                                : (isTeam && teamMembers.isNotEmpty
                                      ? (rawTeam.isNotEmpty
                                            ? rawTeam
                                            : personalName)
                                      : '');

                            final displayName = isTeam
                                ? (teamName.isNotEmpty
                                      ? teamName
                                      : personalName)
                                : personalName;

                            final int storedScore =
                                int.tryParse(
                                  (sData['totalScore'] ?? sData['score'])
                                          ?.toString() ??
                                      '',
                                ) ??
                                0;
                            int lvlSum = 0;
                            for (int l = 1; l <= 20; l++) {
                              final v =
                                  sData['level${l}Score'] ??
                                  sData['level_$l'] ??
                                  (sData['levelScores'] is Map
                                      ? (sData['levelScores']['Level $l'] ??
                                            sData['levelScores']['$l'])
                                      : null);
                              if (v != null) {
                                lvlSum += int.tryParse(v.toString()) ?? 0;
                              }
                            }
                            if (sData['levelScores'] is Map) {
                              int mSum = 0;
                              for (final v
                                  in (sData['levelScores'] as Map).values) {
                                if (v != null) {
                                  mSum += int.tryParse(v.toString()) ?? 0;
                                }
                              }
                              if (mSum > lvlSum) {
                                lvlSum = mSum;
                              }
                            }
                            if (sData['scoredQuestions'] is Map) {
                              int sqSum = 0;
                              (sData['scoredQuestions'] as Map).forEach((k, v) {
                                if (k.toString().startsWith('lvl_') &&
                                    v is num) {
                                  sqSum += v.toInt();
                                }
                              });
                              if (sqSum > lvlSum) {
                                lvlSum = sqSum;
                              }
                            }

                            final tiePts =
                                int.tryParse(
                                  (sData['tieBreakerScore'] ??
                                              cData['tieBreakerScore'])
                                          ?.toString() ??
                                      '',
                                ) ??
                                0;

                            // Base level score is the overall points from the regular level quiz
                            int baseLevelScore = lvlSum;
                            if (baseLevelScore == 0 && storedScore > 0) {
                              baseLevelScore =
                                  (storedScore >= tiePts && tiePts > 0)
                                  ? (storedScore - tiePts)
                                  : storedScore;
                            }

                            // Total score displayed: regular level quiz points + tie breaker points (+1 if scored)
                            int scoreVal = baseLevelScore + tiePts;
                            if (storedScore > scoreVal) {
                              scoreVal = storedScore;
                            }

                            if (uid == myUid && currentScore > scoreVal) {
                              scoreVal = currentScore;
                            }

                            rows.add({
                              'uid': uid,
                              'name': displayName,
                              'team': isTeam ? teamName : '',
                              'isTeam': isTeam,
                              'teamMembers': teamMembers,
                              'score': scoreVal,
                              'tiePts': tiePts,
                            });
                          }

                          rows.sort((a, b) {
                            final regA =
                                ((a['score'] as int) - (a['tiePts'] as int))
                                    .clamp(0, a['score'] as int);
                            final regB =
                                ((b['score'] as int) - (b['tiePts'] as int))
                                    .clamp(0, b['score'] as int);
                            final byReg = regB.compareTo(regA);
                            if (byReg != 0) return byReg;
                            final byTb = (b['tiePts'] as int).compareTo(
                              a['tiePts'] as int,
                            );
                            if (byTb != 0) return byTb;
                            return (a['name'] as String).compareTo(
                              b['name'] as String,
                            );
                          });

                          // Competition ranking: equal (regularScore, tiePts) share the same rank
                          final ranks = <int>[];
                          for (int i = 0; i < rows.length; i++) {
                            final curReg =
                                ((rows[i]['score'] as int) -
                                        (rows[i]['tiePts'] as int))
                                    .clamp(0, rows[i]['score'] as int);
                            final prevReg = i > 0
                                ? ((rows[i - 1]['score'] as int) -
                                          (rows[i - 1]['tiePts'] as int))
                                      .clamp(0, rows[i - 1]['score'] as int)
                                : -1;
                            if (i > 0 &&
                                curReg == prevReg &&
                                rows[i]['tiePts'] == rows[i - 1]['tiePts']) {
                              ranks.add(ranks[i - 1]);
                            } else {
                              ranks.add(i + 1);
                            }
                          }

                          // Check if Question 2 has submissions/answers or has concluded:
                          // Rank numbers only appear after answering/submitting for Question 2
                          bool hasQuestion2Submission = false;
                          for (final s in scoreDocs) {
                            final data = s.data();
                            final lq =
                                int.tryParse(
                                  data['lastQuestion']?.toString() ?? '',
                                ) ??
                                0;
                            if (lq >= 2) {
                              hasQuestion2Submission = true;
                              break;
                            }
                          }

                          final currentQ =
                              int.tryParse(
                                sessionData['currentQuestion']?.toString() ??
                                    _latestQuizData['currentQuestion']
                                        ?.toString() ??
                                    '',
                              ) ??
                              currentQuestion;
                          final currentLvl =
                              int.tryParse(
                                sessionData['currentLevel']?.toString() ??
                                    _latestQuizData['currentLevel']
                                        ?.toString() ??
                                    '',
                              ) ??
                              1;
                          final qStatus =
                              (sessionData['status'] ??
                                      _latestQuizData['status'] ??
                                      '')
                                  .toString()
                                  .toLowerCase()
                                  .trim();
                          final qEventStatus =
                              (sessionData['eventStatus'] ??
                                      _latestQuizData['eventStatus'] ??
                                      '')
                                  .toString()
                                  .toLowerCase()
                                  .trim();

                          final hasAnyScore = rows.any(
                            (r) => (r['score'] as int) > 0,
                          );
                          bool showRankNumbers = false;

                          if (isTieBreaker) {
                            // In tie breaker, always show ranking numbers for the competing tied contestants
                            showRankNumbers = true;
                          } else if (hasAnyScore) {
                            if (currentLvl > 1 || currentQ >= 2) {
                              showRankNumbers = true;
                            } else if (hasQuestion2Submission) {
                              showRankNumbers = true;
                            } else if (currentQ == 1 &&
                                (qStatus == 'contest_review' ||
                                    qStatus == 'level_pause' ||
                                    qStatus == 'review' ||
                                    qEventStatus == 'contest_review')) {
                              showRankNumbers = true;
                            } else if (qStatus == 'finished' ||
                                qStatus == 'completed') {
                              showRankNumbers = true;
                            }
                          }

                          if (rows.isEmpty) {
                            return Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  isTieBreaker
                                      ? 'Loading tied contestants...'
                                      : 'No active contestants yet.',
                                  style: const TextStyle(
                                    color: Colors.black54,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            );
                          }

                          return Column(
                            children: [
                              if (!showRankNumbers)
                                Container(
                                  margin: const EdgeInsets.fromLTRB(
                                    14,
                                    10,
                                    14,
                                    4,
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 7,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF3C7),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: const Color(0xFFFDE68A),
                                    ),
                                  ),
                                  child: const Row(
                                    children: [
                                      Icon(
                                        Icons.info_outline_rounded,
                                        size: 15,
                                        color: Color(0xFFD97706),
                                      ),
                                      SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          'Rank numbers will appear after Question 2.',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF92400E),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              Expanded(
                                child: ListView.separated(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 12,
                                  ),
                                  itemCount: rows.length,
                                  separatorBuilder: (_, _) =>
                                      const SizedBox(height: 8),
                                  itemBuilder: (context, i) {
                                    final item = rows[i];
                                    final rank = ranks[i];
                                    final isMe = item['uid'] == myUid;
                                    final isTeam = item['isTeam'] == true;
                                    final List<String> members =
                                        (item['teamMembers']
                                            as List<String>?) ??
                                        [];

                                    Color rankBadgeColor;
                                    Color rankTextColor;
                                    if (rank == 1) {
                                      rankBadgeColor = const Color(0xFFFEF3C7);
                                      rankTextColor = const Color(0xFFB45309);
                                    } else if (rank == 2) {
                                      rankBadgeColor = const Color(0xFFF3F4F6);
                                      rankTextColor = const Color(0xFF4B5563);
                                    } else if (rank == 3) {
                                      rankBadgeColor = const Color(0xFFFFEDD5);
                                      rankTextColor = const Color(0xFFC2410C);
                                    } else {
                                      rankBadgeColor = const Color(0xFFE5F4FF);
                                      rankTextColor = const Color(0xFF1565D8);
                                    }

                                    return Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isMe
                                            ? const Color(0xFFF0FDF4)
                                            : Colors.white,
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: isMe
                                              ? primaryGreen
                                              : const Color(0xFFE5E7EB),
                                          width: isMe ? 1.5 : 1.0,
                                        ),
                                      ),
                                      child: Row(
                                        children: [
                                          Container(
                                            width: 28,
                                            height: 28,
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: showRankNumbers
                                                  ? rankBadgeColor
                                                  : const Color(0xFFF3F4F6),
                                              shape: BoxShape.circle,
                                            ),
                                            child: Text(
                                              showRankNumbers ? '$rank' : '-',
                                              style: TextStyle(
                                                color: showRankNumbers
                                                    ? rankTextColor
                                                    : const Color(0xFF9CA3AF),
                                                fontSize: showRankNumbers
                                                    ? 12
                                                    : 14,
                                                fontWeight: FontWeight.w800,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Row(
                                                  children: [
                                                    Flexible(
                                                      child: Text(
                                                        item['name'],
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: TextStyle(
                                                          color: textDark,
                                                          fontWeight: isMe
                                                              ? FontWeight.w800
                                                              : FontWeight.w600,
                                                          fontSize: 13,
                                                        ),
                                                      ),
                                                    ),
                                                    if (isMe) ...[
                                                      const SizedBox(width: 6),
                                                      Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 6,
                                                              vertical: 2,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color: primaryGreen,
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                10,
                                                              ),
                                                        ),
                                                        child: const Text(
                                                          'YOU',
                                                          style: TextStyle(
                                                            color: Colors.white,
                                                            fontSize: 9,
                                                            fontWeight:
                                                                FontWeight.bold,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                                if (isTeam &&
                                                    members.isNotEmpty)
                                                  Padding(
                                                    padding:
                                                        const EdgeInsets.only(
                                                          top: 2,
                                                        ),
                                                    child: Text(
                                                      'Members: ${members.join(', ')}',
                                                      maxLines: 2,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        color: Color(
                                                          0xFF5B7A9C,
                                                        ),
                                                        fontSize: 10,
                                                        fontWeight:
                                                            FontWeight.w500,
                                                        height: 1.25,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Builder(
                                            builder: (_) {
                                              final int scoreVal =
                                                  (item['score'] as num?)
                                                      ?.toInt() ??
                                                  0;
                                              final int tiePts =
                                                  (item['tiePts'] as num?)
                                                      ?.toInt() ??
                                                  0;
                                              return Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.end,
                                                children: [
                                                  Text(
                                                    scoreVal == 0
                                                        ? '0'
                                                        : '$scoreVal ${scoreVal == 1 ? 'pt' : 'pts'}',
                                                    style: const TextStyle(
                                                      color: primaryGreen,
                                                      fontWeight:
                                                          FontWeight.w800,
                                                      fontSize: 13,
                                                    ),
                                                  ),
                                                  if (isTieBreaker &&
                                                      tiePts > 0)
                                                    Padding(
                                                      padding:
                                                          const EdgeInsets.only(
                                                            top: 1.5,
                                                          ),
                                                      child: Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 5,
                                                              vertical: 1.5,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color: const Color(
                                                            0xFFFEF3C7,
                                                          ),
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                4,
                                                              ),
                                                          border: Border.all(
                                                            color: const Color(
                                                              0xFFFDE68A,
                                                            ),
                                                            width: 0.8,
                                                          ),
                                                        ),
                                                        child: Text(
                                                          '+$tiePts TB',
                                                          style:
                                                              const TextStyle(
                                                                fontSize: 9.5,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w700,
                                                                color: Color(
                                                                  0xFFB45309,
                                                                ),
                                                              ),
                                                        ),
                                                      ),
                                                    ),
                                                ],
                                              );
                                            },
                                          ),
                                        ],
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
              ),
            ),

            const Divider(height: 1, thickness: 1, color: Color(0xFFE5E7EB)),

            // Footer: LEAVE QUIZ BUTTON
            Padding(
              padding: const EdgeInsets.all(14),
              child: SizedBox(
                width: double.infinity,
                height: 48,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.exit_to_app_rounded, size: 20),
                  label: const Text(
                    'LEAVE QUIZ',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.3,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.red.shade700,
                    side: BorderSide(color: Colors.red.shade300, width: 1.2),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: () {
                    Navigator.of(context).pop(); // Close drawer
                    confirmExit();
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================================
  // BUILD
  // ==========================================================

  @override
  Widget build(BuildContext context) {
    // Lock system/back navigation while the contestant is inside the quiz.
    // This blocks Android/iOS back gestures and the app's route-pop action.
    // Browser refresh is controlled by the browser itself; quiz progress must
    // therefore be restored from the existing Firestore session after reload.
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop || !mounted) return;
        showTopSnackBar(
          context,
          const SnackBar(
            content: Text(
              'Back navigation is disabled while the quiz is in progress.',
            ),
            backgroundColor: Colors.red,
            duration: Duration(seconds: 2),
          ),
        );
      },
      child: StreamBuilder<DocumentSnapshot>(
        stream: FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(widget.quizCode)
            .snapshots(),
        builder: (context, quizSnapshot) {
          if (!quizSnapshot.hasData) {
            return const Scaffold(
              backgroundColor: lightGreen,
              body: Center(
                child: CircularProgressIndicator(color: primaryGreen),
              ),
            );
          }

          if (!quizSnapshot.data!.exists || quizSnapshot.data!.data() == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _handleQuizDeletedByAdmin();
            });
            return const Scaffold(
              backgroundColor: lightGreen,
              body: Center(
                child: CircularProgressIndicator(color: primaryGreen),
              ),
            );
          }

          final quizData =
              quizSnapshot.data!.data() as Map<String, dynamic>? ?? {};
          _latestQuizData = quizData;

          final rawQuestionIds = quizData['questionIds'];
          final expectedQuestionCount = rawQuestionIds is List
              ? rawQuestionIds.length
              : 0;
          final questionIdsKey = rawQuestionIds is List
              ? rawQuestionIds
                  .map((e) => e.toString().trim())
                  .where((s) => s.isNotEmpty)
                  .join(',')
              : '';
          final needsReload = !_hasLoadedSessionQuestions ||
              (_rawSessionQuestionCount == 0 && expectedQuestionCount > 0) ||
              (expectedQuestionCount > 0 &&
                  _rawSessionQuestionCount != expectedQuestionCount &&
                  _loadedQuestionIdsKey != questionIdsKey) ||
              (questionIdsKey.isNotEmpty &&
                  _loadedQuestionIdsKey.isNotEmpty &&
                  _loadedQuestionIdsKey != questionIdsKey);
          if (!_loadingSessionQuestions && needsReload) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _loadSessionQuestions();
            });
          }

          final rawStatus = (quizData['status'] ?? '')
              .toString()
              .trim()
              .toLowerCase();
          final bool isTieBreakerEnded =
              (quizData['tieBreakerEnded'] == true ||
                  rawStatus == 'tie_breaker_ended') &&
              (rawStatus.startsWith('tie_breaker') ||
                  quizData['tieBreakerActive'] == true);
          final bool publishedWinners = quizData['publishedWinners'] == true;

          final isTieBreakerActive = quizData['tieBreakerActive'] == true;
          final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
          final rawTieUids = quizData['tieBreakerContestantUids'];
          final List<String> tieBreakerContestantUids = rawTieUids is List
              ? rawTieUids.map((e) => e.toString()).toList()
              : <String>[];
          final bool isTiedContestant = tieBreakerContestantUids.contains(
            currentUid,
          );

          // Reset finished state if Quiz Master started or resumed a Tie Breaker for this tied contestant!
          if (isTieBreakerActive &&
              !isTieBreakerEnded &&
              isTiedContestant &&
              !_showTieBreakerOverallTally) {
            _quizFinishedForContestant = false;
            RefreshBlocker.block(onBlockedAttempt: _onBlockedQuizNavigation);
          }

          if (isTieBreakerEnded) {
            _tieBreakerNextQuestionConfirmed = false;
            if (isTiedContestant && currentQuestionData != null) {
              answered = true;
              resultRevealed = true;
            }
          }

          // When Quiz Master publishes winners, immediately show the Congratulations & Trophy screen!
          if (publishedWinners) {
            RefreshBlocker.unblock();
            timer?.cancel();
            return _buildFinishedCongratulationsScreen(context, currentUid);
          }

          if (isTieBreakerEnded && !publishedWinners) {
            if (!isTiedContestant) {
              return _buildTieBreakerSpectatorScreen(context, quizData);
            }
            if (!(answered &&
                resultRevealed &&
                !_quizFinishedForContestant &&
                !_showTieBreakerOverallTally)) {
              return _buildTieBreakerEndedWaitingScreen(
                context,
                quizData,
                currentUid,
                isTiedContestant,
              );
            }
          }

          final status = quizData['status']?.toString() ?? 'waiting';

          final currentQuestion =
              int.tryParse(quizData['currentQuestion']?.toString() ?? '0') ?? 0;

          final readyCheckActive = quizData['readyCheckActive'] == true;

          final readyCheckId =
              quizData['readyCheckId']?.toString().trim() ?? '';

          final countdownActive = quizData['countdownActive'] == true;

          if (isTieBreakerActive) {
            if (_quizFinishedForContestant && !isTiedContestant) {
              timer?.cancel();
              return _buildFinishedCongratulationsScreen(context, currentUid);
            }
            if (!_refreshedQuestionsForTieBreaker) {
              _refreshedQuestionsForTieBreaker = true;
              _hasLoadedSessionQuestions = false;
              _loadSessionQuestions();
            }

            if (!isTiedContestant) {
              return _buildTieBreakerSpectatorScreen(context, quizData);
            }

            // If this contestant already secured/locked their rank on an earlier
            // tie-breaker question, keep them out of subsequent questions/countdowns
            // and show their rank-secured screen with the SEE THE RESULT button.
            final committedResolvedRanks = TieBreakerEngine.parseResolvedRanks(
              quizData['tieBreakerResolvedRanks'],
            );
            final int? myCommittedWonRank = committedResolvedRanks[currentUid];
            if (myCommittedWonRank != null) {
              timer?.cancel();
              return _buildTieBreakerRankSecuredScreen(
                context,
                quizData,
                currentUid,
                myCommittedWonRank,
              );
            }

            final currentSessionId =
                (quizData['tieBreakerRoundId'] ??
                        quizData['tieBreakerSessionId'])
                    ?.toString()
                    .trim() ??
                '';
            final readyUids = List<String>.from(
              quizData['tieBreakerReadyUids'] ?? const [],
            );
            final isMyUidReadyInFirestore = readyUids.contains(currentUid);

            if (currentSessionId.isNotEmpty &&
                _lastActiveTieBreakerRoundId != currentSessionId) {
              _lastActiveTieBreakerRoundId = currentSessionId;
              _scoredQuestionKeys.removeWhere((k) => k.startsWith('tb_'));
              _tieBreakerInviteConfirmed = false;
              _confirmedTieBreakerSessionId = null;
              _tieBreakerNextQuestionConfirmed = false;
              _showTieBreakerOverallTally = false;
              answered = false;
              resultRevealed = false;
              submitting = false;
              selectedAnswer = null;
              answerInputController.clear();
              _showLocalLevelResults = false;
              _endedLevelToView = null;
              previousQuestion = -1;
              timerStartedForQuestion = -1;
              _lastHandledCountdownStartMs = 0;
            }

            final isInviteConfirmed =
                (_confirmedTieBreakerSessionId == currentSessionId &&
                    _tieBreakerInviteConfirmed) ||
                isMyUidReadyInFirestore;

            final oppName = _getTieBreakerOpponentName(quizData, currentUid);

            if (!countdownActive &&
                status != 'countdown' &&
                status != 'active' &&
                status != 'paused' &&
                quizData['manuallyPaused'] != true) {
              if (!isInviteConfirmed) {
                return _buildTieBreakerInvitationScreen(
                  context,
                  quizData,
                  oppName,
                );
              } else {
                return _buildTieBreakerPreparationScreen(
                  context,
                  quizData,
                  oppName,
                );
              }
            }
          } else {
            _refreshedQuestionsForTieBreaker = false;
          }

          final countdown =
              int.tryParse(quizData['countdown']?.toString() ?? '0') ?? 0;

          // Remember that the synchronized countdown has started. Do not
          // clear this marker as soon as countdownActive becomes false:
          // Firestore may publish the countdown, ready-check, quiz status,
          // and question timer in separate snapshots. Clearing it too early
          // can briefly render the waiting room before the question appears.
          if (countdownActive) {
            _countdownWasActive = true;
            _tieBreakerNextQuestionConfirmed = false;
            if (currentQuestion == 0) {
              _firstQuestionCountdownHandoff = true;
            }
          }

          final currentLevel =
              int.tryParse(quizData['currentLevel']?.toString() ?? '1') ?? 1;
          final int? preparedLevel = int.tryParse(
            quizData['preparedLevel']?.toString() ?? '',
          );
          final int? sessionLevel = int.tryParse(
            quizData['level']?.toString() ?? '',
          );

          final int sessionEffectiveLevel = [
            currentLevel,
            preparedLevel ?? 1,
            sessionLevel ?? 1,
          ].reduce((a, b) => a > b ? a : b);

          // Quiz Master writes the configured level duration to the session
          // when the synchronized countdown finishes. A zero timer means
          // the question has not started yet.
          final bool isManuallyPaused =
              status == 'paused' || quizData['manuallyPaused'] == true;
          final rawSessionTimer =
              int.tryParse(quizData['timer']?.toString() ?? '0') ?? 0;
          final rawPausedRemaining =
              int.tryParse(
                quizData['pausedRemainingSeconds']?.toString() ?? '0',
              ) ??
              0;
          final int resumeCount =
              int.tryParse(quizData['resumeCount']?.toString() ?? '0') ?? 0;
          _lastHandledResumeCount ??= resumeCount;
          final rawStartedAt = quizData['startedAt'];

          final bool justResumed =
              status == 'active' &&
              !isManuallyPaused &&
              (wasPaused || resumeCount > _lastHandledResumeCount!);

          final int? rawQuestionEndsAtMs =
              ServerClockService.resolveAuthoritativeEndsAtMs(quizData);
          final int rawDurationFromSession =
              int.tryParse(
                (quizData['questionDurationSeconds'] ??
                        quizData['configuredTimerSeconds'])
                    ?.toString() ??
                    '',
              ) ??
              0;
          final int configuredMaxSeconds = rawDurationFromSession > 0
              ? rawDurationFromSession
              : (rawSessionTimer > 0
                    ? rawSessionTimer
                    : ServerClockService.resolveConfiguredTimerSeconds(
                        quizData: quizData,
                        level: currentLevel,
                        isTieBreaker: isTieBreakerActive,
                      ));

          // Calculate the live remaining time from the shared Firestore server-clock
          // deadline timestamp (`timerAnchorAt + timerAnchorDurationMs`), clamped
          // strictly to Admin's configured duration so Quiz Master and Contestant
          // display the exact same second throughout the quiz and after pause/resume.
          final int sessionTimer;
          if (isManuallyPaused) {
            timer?.cancel();
            _questionEndsAtMs = null;
            wasPaused = true;
            final int savedRem = rawPausedRemaining > 0
                ? rawPausedRemaining
                : (rawSessionTimer > 0 ? rawSessionTimer : timeLeft);
            if (savedRem > 0) {
              _pausedRemainingSeconds = savedRem;
              timeLeft = savedRem;
            }
            sessionTimer = _pausedRemainingSeconds > 0
                ? _pausedRemainingSeconds
                : rawSessionTimer;
          } else if (status == 'active' &&
              rawQuestionEndsAtMs != null &&
              rawQuestionEndsAtMs > 0) {
            wasPaused = false;
            _lastHandledResumeCount = resumeCount;
            final bool endsAtChanged = _questionEndsAtMs != rawQuestionEndsAtMs;
            _questionEndsAtMs = rawQuestionEndsAtMs;
            _activeQuestionDurationSeconds = configuredMaxSeconds;
            sessionTimer = ServerClockService.instance.computeRemainingSeconds(
              endsAtServerMs: rawQuestionEndsAtMs,
              maxSeconds: configuredMaxSeconds,
            );
            if (justResumed || (endsAtChanged && !resultRevealed)) {
              timeLeft = sessionTimer;
              showHurryUp = timeLeft <= 5 && timeLeft > 0 && !answered;
            }
            if (justResumed &&
                sessionTimer > 0 &&
                currentAnswerTimedOut &&
                (selectedAnswer == null || selectedAnswer!.trim().isEmpty)) {
              answered = false;
              resultRevealed = false;
              currentAnswerTimedOut = false;
              final uidToClean = FirebaseAuth.instance.currentUser?.uid;
              if (uidToClean != null && uidToClean.isNotEmpty) {
                final respId = _getResponseDocId(
                  currentQuestion,
                  isTieBreaker: isTieBreakerActive,
                );
                final respRef = FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .doc(widget.quizCode)
                    .collection('answers')
                    .doc(uidToClean)
                    .collection('responses')
                    .doc(respId);
                respRef
                    .get()
                    .then((doc) {
                      final d = doc.data();
                      if (doc.exists &&
                          d != null &&
                          d['timedOut'] == true &&
                          (d['selectedAnswer']?.toString().trim().isEmpty ??
                              true)) {
                        respRef.delete().catchError((_) {});
                      }
                    })
                    .catchError((_) {});
              }
            }
            final bool needsResyncTimer =
                !resultRevealed &&
                sessionTimer > 0 &&
                (justResumed ||
                    endsAtChanged ||
                    (timerStartedForQuestion == currentQuestion &&
                        (timer == null || !timer!.isActive)));
            if (needsResyncTimer) {
              final int restartFrom = sessionTimer;
              final int targetEnds = rawQuestionEndsAtMs;
              final int targetMax = configuredMaxSeconds;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                if (!resultRevealed && !wasPaused && restartFrom > 0) {
                  startTimer(
                    startFrom: restartFrom,
                    endsAtMs: targetEnds,
                    maxDurationSeconds: targetMax,
                  );
                  timerStartedForQuestion = currentQuestion;
                }
              });
            }
          } else if (justResumed) {
            wasPaused = false;
            _lastHandledResumeCount = resumeCount;
            final int resumeSeconds = rawSessionTimer > 0
                ? rawSessionTimer
                : (_pausedRemainingSeconds > 0
                      ? _pausedRemainingSeconds
                      : timeLeft);
            _localResumeStartedAt = DateTime.now();
            _localResumeQuestionIndex = currentQuestion;
            _localResumeInitialSeconds = resumeSeconds;
            sessionTimer = resumeSeconds;
            if (resumeSeconds > 0) {
              timeLeft = resumeSeconds;
            }
            // If an auto-timeout raced with pause before the contestant ever
            // submitted an answer, restore the question screen on resume.
            if (resumeSeconds > 0 &&
                currentAnswerTimedOut &&
                (selectedAnswer == null || selectedAnswer!.trim().isEmpty)) {
              answered = false;
              resultRevealed = false;
              currentAnswerTimedOut = false;
              final uidToClean = FirebaseAuth.instance.currentUser?.uid;
              if (uidToClean != null && uidToClean.isNotEmpty) {
                final respId = _getResponseDocId(
                  currentQuestion,
                  isTieBreaker: isTieBreakerActive,
                );
                final respRef = FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .doc(widget.quizCode)
                    .collection('answers')
                    .doc(uidToClean)
                    .collection('responses')
                    .doc(respId);
                respRef
                    .get()
                    .then((doc) {
                      final d = doc.data();
                      if (doc.exists &&
                          d != null &&
                          d['timedOut'] == true &&
                          (d['selectedAnswer']?.toString().trim().isEmpty ??
                              true)) {
                        respRef.delete().catchError((_) {});
                      }
                    })
                    .catchError((_) {});
              }
            }
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              // Always restart the countdown timer on resume until the result is revealed,
              // even if the contestant has already submitted their answer and is waiting
              // for the timer to reach 0.
              if (!resultRevealed && resumeSeconds > 0) {
                startTimer(startFrom: resumeSeconds);
                timerStartedForQuestion = currentQuestion;
              }
            });
          } else if (status == 'active' &&
              _localResumeStartedAt != null &&
              _localResumeQuestionIndex == currentQuestion &&
              rawSessionTimer > 0) {
            final elapsedSeconds = DateTime.now()
                .difference(_localResumeStartedAt!)
                .inSeconds
                .clamp(0, _localResumeInitialSeconds)
                .toInt();
            sessionTimer = (_localResumeInitialSeconds - elapsedSeconds)
                .clamp(0, _localResumeInitialSeconds)
                .toInt();
            if (!resultRevealed &&
                sessionTimer > 0 &&
                (timer == null || !timer!.isActive)) {
              final int restartFrom = sessionTimer;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                if (!resultRevealed &&
                    !wasPaused &&
                    (timer == null || !timer!.isActive) &&
                    restartFrom > 0) {
                  startTimer(startFrom: restartFrom);
                  timerStartedForQuestion = currentQuestion;
                }
              });
            }
          } else if (status == 'active' &&
              rawStartedAt is Timestamp &&
              rawSessionTimer > 0) {
            final elapsedSeconds = DateTime.now()
                .difference(rawStartedAt.toDate())
                .inSeconds
                .clamp(0, rawSessionTimer)
                .toInt();
            sessionTimer = (rawSessionTimer - elapsedSeconds)
                .clamp(0, rawSessionTimer)
                .toInt();
          } else {
            sessionTimer = rawSessionTimer;
          }

          final int? targetNextLevel =
              _nextLevelInstructionsLevel ??
              (_lastProceededDecisionLevel != null
                  ? _lastProceededDecisionLevel! + 1
                  : null);

          // If the contestant clicked PROCEED, they belong to the next level instructions.
          // An active question from a LOWER level (e.g. Question 2 of Level 2 whose timer ran out)
          // must NEVER override the contestant's progression to Level 3!
          final int effectiveContestantLevel;
          if (_showNextLevelInstructions && targetNextLevel != null) {
            effectiveContestantLevel = targetNextLevel;
          } else if (_lastProceededDecisionLevel != null &&
              _lastProceededDecisionLevel! >= currentLevel) {
            effectiveContestantLevel = _lastProceededDecisionLevel! + 1;
          } else if (_nextLevelInstructionsLevel != null &&
              _nextLevelInstructionsLevel! > currentLevel) {
            effectiveContestantLevel = _nextLevelInstructionsLevel!;
          } else if (status == 'active' ||
              countdownActive ||
              status == 'countdown') {
            effectiveContestantLevel = currentLevel;
          } else {
            effectiveContestantLevel = sessionEffectiveLevel;
          }

          // PRIORITY: show this contestant's Proceed/Eliminated decision before
          // preparation, instructions, result, waiting-room, or countdown UI.
          // The decision screen remains visible until the contestant taps NEXT LEVEL / PROCEED.
          final myContestantUid = FirebaseAuth.instance.currentUser?.uid ?? '';
          final officialRanksRaw = quizData['officialRanks'];
          int? sessionOfficialRank;
          if (officialRanksRaw is Map &&
              officialRanksRaw.containsKey(myContestantUid)) {
            final raw = officialRanksRaw[myContestantUid];
            sessionOfficialRank = raw is num
                ? raw.toInt()
                : int.tryParse(raw?.toString() ?? '');
          }

          if (_contestantDecision == 'eliminated') {
            RefreshBlocker.unblock();
            return _contestantDecisionScreen(
              eliminated: true,
              nextLevel: (_contestantDecisionLevel ?? currentLevel) + 1,
              officialRank: sessionOfficialRank,
            );
          }

          final bool alreadyProceededForLevel =
              _contestantDecisionLevel != null &&
              _lastProceededDecisionLevel != null &&
              _lastProceededDecisionLevel! >= _contestantDecisionLevel! &&
              _showNextLevelInstructions;

          if (_contestantDecision == 'proceeding' &&
              _contestantDecisionLevel != null &&
              !_showNextLevelInstructions &&
              !alreadyProceededForLevel) {
            return _contestantDecisionScreen(
              eliminated: false,
              nextLevel: _contestantDecisionLevel! + 1,
              officialRank: sessionOfficialRank,
            );
          }

          synchronizedCountdown = countdown;

          // ==================================================
          // LEVEL PREPARATION COMMAND (QUIZ MASTER STARTED LEVEL)
          // ==================================================
          // When the Quiz Master clicks START LEVEL 2 (or any level) from Contestant Readiness,
          // Firestore sets:
          //   eventStatus: 'preparing_to_begin'
          //   readyCheckType: 'level'
          //   preparedLevel: targetLevel
          //   status: 'waiting'
          // ALL contestants MUST immediately see the QuizPreparationScreen ("LEVEL X IS ABOUT TO START!"),
          // replacing any instructions screen or decision screen!
          final eventStatus = quizData['eventStatus']
              ?.toString()
              .trim()
              .toLowerCase();
          final readyCheckType = quizData['readyCheckType']
              ?.toString()
              .trim()
              .toLowerCase();
          final int effectivePreparedLevel =
              preparedLevel ??
              int.tryParse(quizData['currentLevel']?.toString() ?? '') ??
              currentLevel;
          final int targetInstructionsLevel =
              targetNextLevel ?? effectiveContestantLevel;
          final bool isLevelPreparationCommand =
              eventStatus == 'preparing_to_begin' &&
              (readyCheckType == 'level' ||
                  quizData['readyCheckType'] == null) &&
              status == 'waiting' &&
              !countdownActive &&
              effectivePreparedLevel >= targetInstructionsLevel;

          if (isLevelPreparationCommand &&
              status != 'active' &&
              status != 'ended' &&
              status != 'finished') {
            _showNextLevelInstructions = false;
            _nextLevelInstructionsLevel = null;
            _showLocalLevelResults = false;
            _endedLevelToView = null;
            answered = false;
            submitting = false;
            resultRevealed = false;
            nextReadyConfirmed = false;
            nextQuestionConfirmed = false;
            confirmedQuestionIndex = -1;
            final int preparationLevel = effectivePreparedLevel;

            return QuizPreparationScreen(
              currentQuestion: currentQuestion,
              currentLevel: preparationLevel,
            );
          }

          // ==================================================
          // NEXT LEVEL INSTRUCTIONS DIRECT FLOW
          // ==================================================
          // When the contestant clicks PROCEED to advance to the next level:
          // They MUST see the next level instructions screen directly, while waiting
          // for the Quiz Master to start the next level preparation from contestant readiness.
          final bool nextLevelHasActuallyStarted =
              targetNextLevel != null &&
              currentLevel >= targetNextLevel &&
              (status == 'active' || status == 'countdown' || countdownActive);

          if (_showNextLevelInstructions &&
              targetNextLevel != null &&
              !nextLevelHasActuallyStarted &&
              !isLevelPreparationCommand &&
              status != 'finished') {
            return QuizInstructionsScreen(
              quizData: quizData,
              level: targetNextLevel,
              quizCode: widget.quizCode,
            );
          }

          // Once the level begins (Level 2, 3, etc.), mark the transition as complete.
          // The contestant is now actively playing this level and must never be shown
          // the level instructions screen again during gameplay or results.
          final bool levelHasBegun =
              currentLevel >= effectiveContestantLevel &&
              (status == 'active' || status == 'countdown' || countdownActive);

          if (levelHasBegun) {
            _showNextLevelInstructions = false;
            _nextLevelInstructionsLevel = null;
            instructionsShownThisSession = true;
          }

          // If sessionTimer reaches 0 during an active question that this
          // contestant has actually started, reveal the result immediately.
          // Never auto-timeout on a transition frame before the question's
          // synchronized timer has even started.
          final bool serverDeadlineAlreadyExpired =
              status == 'active' &&
              !isManuallyPaused &&
              !justResumed &&
              !readyCheckActive &&
              !countdownActive &&
              rawQuestionEndsAtMs != null &&
              rawQuestionEndsAtMs > 0 &&
              sessionTimer <= 0;

          if (status == 'active' &&
              !isManuallyPaused &&
              !justResumed &&
              sessionTimer <= 0 &&
              !readyCheckActive &&
              !countdownActive &&
              (serverDeadlineAlreadyExpired ||
                  (previousQuestion == currentQuestion &&
                      timerStartedForQuestion == currentQuestion))) {
            if (answered && !resultRevealed) {
              resultRevealed = true;
            } else if (!answered &&
                !submitting &&
                !NetworkConnectionService.instance.isOffline) {
              final int expiredQuestionIdx = currentQuestion;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted &&
                    !answered &&
                    !submitting &&
                    !wasPaused &&
                    !NetworkConnectionService.instance.isOffline &&
                    _latestQuizData['status']?.toString().toLowerCase() ==
                        'active' &&
                    _latestQuizData['manuallyPaused'] != true) {
                  previousQuestion = expiredQuestionIdx;
                  timerStartedForQuestion = expiredQuestionIdx;
                  timeLeft = 0;
                  saveAnswer(expiredQuestionIdx, "", timedOut: true);
                }
              });
            }
          }

          // ==================================================
          // QUIZ MASTER MOVED ON
          // ==================================================
          // The result screen stays visible (with the CONFIRM / CANCEL
          // card) until the Quiz Master moves on. Then the contestant
          // joins the 3-2-1-GO countdown together with everyone else.
          final int countdownStartMs =
              ServerClockService.resolveAuthoritativeCountdownStartMs(
                quizData,
              ) ??
              0;
          final bool isFreshCountdown =
              (countdownActive || status == "countdown") &&
              countdownStartMs > 0 &&
              countdownStartMs != _lastHandledCountdownStartMs;
          if (isFreshCountdown) {
            _lastHandledCountdownStartMs = countdownStartMs;
          }

          if (isFreshCountdown ||
              (previousQuestion >= 0 &&
                  previousQuestion != currentQuestion &&
                  (countdownActive ||
                      status == "countdown" ||
                      status == "active" ||
                      status == "finished"))) {
            previousQuestion = currentQuestion;
            _tieBreakerNextQuestionConfirmed = false;
            nextQuestionConfirmed = false;
            nextQuestionReadySavedForId = null;
            nextReadyConfirmed = false;
            confirmedQuestionIndex = -1;
            _showLocalLevelResults = false;
            _endedLevelToView = null;

            SharedPreferences.getInstance().then((prefs) async {
              if (prefs.getString(_contestantQuizCodeKey) == widget.quizCode) {
                await prefs.setBool(_contestantQuizNextReadyKey, false);
                await prefs.remove('contestant_quiz_confirmed_question');
              }
            });

            answered = false;
            submitting = false;
            selectedAnswer = null;
            showHurryUp = false;
            resultRevealed = false;
            _timerExpiredWhileSubmitting = false;
            currentAnswerTimedOut = false;
            resetContestState(); // also resets nextReadyConfirmed

            answerInputController.clear();
            contestExplanationController.clear();

            timer?.cancel();
            _questionEndsAtMs = null;
            timerStartedForQuestion = -1;
            wasPaused = false;
            _pausedRemainingSeconds = 0;
            _localResumeStartedAt = null;
            _localResumeQuestionIndex = -1;
            _localResumeInitialSeconds = 0;
          }

          // ==================================================
          // LEVEL START WAITING PAGE HAS PRIORITY
          // ==================================================
          // When the Quiz Master presses START LEVEL 1 (or starts a later
          // level), show this page immediately, even if the contestant still
          // has stale first-question instructions/result state in memory.
          // This is intentionally limited to level-start ready checks.
          final isLevelStartReadyCheck =
              readyCheckActive &&
              quizData['readyCheckType']?.toString().trim().toLowerCase() ==
                  'level';

          if (isLevelStartReadyCheck && !countdownActive) {
            currentReadyCheckId = readyCheckId;

            // Do not flash the level waiting room after GO. Keep the GO
            // screen until Firestore finishes closing the ready check.
            if (_countdownWasActive) {
              return synchronizedCountdownScreen(
                0,
                questionNumber: _getQuestionNumberWithinLevel(currentQuestion),
              );
            }

            return readyWaitingScreen(
              currentQuestion: currentQuestion,
              levelStart: true,
              currentLevel: currentLevel,
              quizData: quizData,
            );
          }

          final int activeQuestionIndexForMetrics =
              (answered && resultRevealed && previousQuestion >= 0)
              ? previousQuestion
              : currentQuestion;
          final activeLevelMetrics = _getLevelPositionForGlobalIndex(
            activeQuestionIndexForMetrics,
          );
          if (activeLevelMetrics.totalInLevel > 0) {
            _currentLevelQuestionNumber = activeLevelMetrics.numberInLevel;
            _currentLevelQuestionTotal = activeLevelMetrics.totalInLevel;
            _currentQuestionLevel = activeLevelMetrics.level;
          }

          // ==================================================
          // LAST QUESTION / ENDED LEVEL: SHOW LEVEL SCORE
          // ==================================================
          if (_showLocalLevelResults) {
            return levelPauseScreen(_endedLevelToView ?? _currentQuestionLevel);
          }

          // ==================================================
          // RESULT SCREEN HAS PRIORITY
          // ==================================================
          // Once the contestant submits (or time runs out), show the
          // result immediately. Do not let Ready Check or Countdown
          // hide it.
          if (publishedWinners) {
            timer?.cancel();
            return _buildFinishedCongratulationsScreen(context, currentUid);
          }

          if (isTieBreakerEnded && !publishedWinners) {
            if (!isTiedContestant) {
              timer?.cancel();
              return _buildTieBreakerSpectatorScreen(context, quizData);
            }
            if (!(answered &&
                resultRevealed &&
                !_quizFinishedForContestant &&
                !_showTieBreakerOverallTally)) {
              timer?.cancel();
              return _buildTieBreakerEndedWaitingScreen(
                context,
                quizData,
                currentUid,
                isTiedContestant,
              );
            }
          }

          // ==================================================
          // QUIZ MASTER CLICKED END LEVEL EARLY
          // ==================================================
          // Show the "Level Has Ended" notice ONLY when the Quiz Master ended
          // the level early before all questions in the level were completed.
          final bool levelEndedEarly = quizData['levelEndedEarly'] == true;
          final int? endedLevelValue = int.tryParse(
            quizData['endedLevel']?.toString() ?? '',
          );
          final int activeLevelForEndedCheck = _currentQuestionLevel > 0
              ? _currentQuestionLevel
              : currentLevel;
          final bool isCurrentLevelEnded =
              levelEndedEarly &&
              endedLevelValue != null &&
              endedLevelValue > 0 &&
              (endedLevelValue == currentLevel ||
                  endedLevelValue == activeLevelForEndedCheck) &&
              !countdownActive &&
              status != 'countdown' &&
              eventStatus != 'preparing_to_begin' &&
              !isTieBreakerActive &&
              !isTieBreakerEnded &&
              !publishedWinners &&
              status != 'finished';

          if (isCurrentLevelEnded) {
            return _buildLevelEndedNoticeScreen(endedLevelValue);
          }

          if (answered && resultRevealed) {
            final bool isTieBreakerRound = _isCurrentlyInTieBreaker();
            final isTieBreakerActive =
                isTieBreakerRound &&
                _latestQuizData['tieBreakerActive'] == true;
            final isTieBreakerEnded =
                isTieBreakerRound &&
                (_latestQuizData['tieBreakerEnded'] == true ||
                    (_latestQuizData['status'] ?? '')
                            .toString()
                            .toLowerCase() ==
                        'tie_breaker_ended' ||
                    _latestQuizData['tieBreakerResolved'] == true);

            // Keep continuing tie-breaker contestants right on the Result
            // Screen showing "READY ✓" after tapping CONFIRM (same flow as
            // regular quiz) until the Quiz Master triggers the synchronized
            // 3-2-1-GO countdown for the next question.
            final resultLevel = activeLevelMetrics.level > 0
                ? activeLevelMetrics.level
                : (currentQuestionData != null &&
                          currentQuestionData!.isNotEmpty
                      ? getLevelFromSessionQuestion(
                          currentQuestionData!,
                          fallbackQuestionNumber:
                              (previousQuestion >= 0
                                  ? previousQuestion
                                  : currentQuestion) +
                              1,
                        )
                      : getLevelFromQuestionNumber(
                          (previousQuestion >= 0
                                  ? previousQuestion
                                  : currentQuestion) +
                              1,
                        ));

            final resultQuestionData =
                currentQuestionData ??
                (previousQuestion >= 0 &&
                        previousQuestion < _sortedSessionQuestions.length
                    ? _sortedSessionQuestions[previousQuestion].data()
                          as Map<String, dynamic>?
                    : null);
            final resultPoints =
                (isTieBreakerRound || isTieBreakerActive || isTieBreakerEnded)
                ? 1
                : getPointsForLevel(resultLevel, question: resultQuestionData);

            return resultScreen(
              points: resultPoints,
              readyCheckActive: readyCheckActive,
              readyCheckId: readyCheckId,
              isLastQuestionInLevel:
                  _currentLevelQuestionTotal > 0 &&
                  _currentLevelQuestionNumber == _currentLevelQuestionTotal,
              currentLevel: _currentQuestionLevel,
            );
          }

          // ==================================================
          // READY CHECK
          //
          // First question: CONFIRM -> Instructions -> WAIT.
          // Later questions: Result (CONFIRM / CANCEL) -> countdown.
          // Quiz Master still controls the synchronized countdown.
          // ==================================================
          if (readyCheckActive && readyCheckId.isNotEmpty) {
            currentReadyCheckId = readyCheckId;

            if (instructionsShownThisSession &&
                nextQuestionConfirmed &&
                readyStatusSavedForId != readyCheckId) {
              WidgetsBinding.instance.addPostFrameCallback((_) async {
                if (!mounted) return;

                await saveReadyStatus(ready: true, readyCheckId: readyCheckId);

                if (mounted) {
                  setState(() {
                    readyStatusSavedForId = readyCheckId;
                    lastReadyCheckId = readyCheckId;
                  });
                }
              });
            }
          }

          // ==================================================
          // FINISHED
          // ==================================================

          if (status == "finished") {
            RefreshBlocker.unblock();
            return finishedScreen();
          }

          // ==================================================
          // LEVEL PAUSE
          // ==================================================

          if (status == "level_pause") {
            final level =
                int.tryParse(quizData['currentLevel']?.toString() ?? '') ??
                getLevelFromQuestionNumber(currentQuestion + 1);

            // Once the contestant has clicked PROCEED to next level,
            // keep them on the next level instructions screen rather than
            // showing an old completion card or waiting screen.
            if (effectiveContestantLevel > level) {
              return QuizInstructionsScreen(
                quizData: quizData,
                level: effectiveContestantLevel,
                quizCode: widget.quizCode,
              );
            }

            return levelPauseScreen(level);
          }

          // ==================================================
          // MANUAL PAUSE (Quiz Master pressed PAUSE QUIZ)
          //
          // The timer is stopped while paused. When the Quiz Master
          // resumes, the timer continues from the remaining seconds.
          // ==================================================

          if (isManuallyPaused) {
            timer?.cancel();
            wasPaused = true;

            return pausedScreen();
          }

          // ==================================================
          // SYNCHRONIZED COUNTDOWN
          //
          // This takes priority over the question UI. The
          // contestant must not see or answer the question
          // while the Quiz Master countdown is active.
          // ==================================================

          if (countdownActive || status == 'countdown') {
            return synchronizedCountdownScreen(
              countdown,
              questionNumber: isTieBreakerActive
                  ? ((currentQuestion >= 0) ? (currentQuestion + 1) : 1)
                  : _getQuestionNumberWithinLevel(currentQuestion),
            );
          }

          // Zero-lag pre-committed handoff: Quiz Master writes status=active
          // 500ms before GO! finishes with the exact shared future timestamp
          // `questionStartsAtServerMs`. Hold GO! until that exact millisecond
          // so Quiz Master and every Contestant reveal the question together.
          final int? scheduledQuestionStartMs =
              ServerClockService.resolveAuthoritativeQuestionStartMs(quizData);
          if (status == 'active' &&
              !isManuallyPaused &&
              !answered &&
              !resultRevealed &&
              scheduledQuestionStartMs != null &&
              scheduledQuestionStartMs > ServerClockService.instance.nowMs &&
              (scheduledQuestionStartMs - ServerClockService.instance.nowMs) <=
                  2500) {
            _scheduleQuestionStartReveal(scheduledQuestionStartMs);
            return synchronizedCountdownScreen(
              0,
              questionNumber: isTieBreakerActive
                  ? ((currentQuestion >= 0) ? (currentQuestion + 1) : 1)
                  : _getQuestionNumberWithinLevel(currentQuestion),
            );
          }

          // FIRST QUESTION ONLY: keep the countdown/GO hand-off latched while
          // the initial ready check is being closed. Once the ready check is
          // off, continue directly to the question UI instead of returning to
          // Waiting Room just because status/timer snapshots are not in sync.
          if (serverDeadlineAlreadyExpired) {
            _firstQuestionCountdownHandoff = false;
            _countdownWasActive = false;
          }

          if (_firstQuestionCountdownHandoff &&
              currentQuestion == 0 &&
              (readyCheckActive || status != "active" || sessionTimer <= 0)) {
            return synchronizedCountdownScreen(
              0,
              questionNumber: isTieBreakerActive
                  ? ((currentQuestion >= 0) ? (currentQuestion + 1) : 1)
                  : _getQuestionNumberWithinLevel(currentQuestion),
            );
          }

          // For later questions, keep GO visible until Firestore has finished
          // handing off to the active question. The first question is handled
          // by the dedicated latch above so it can render without a Waiting
          // Room flash even if the status/timer update arrives a little later.
          if (_countdownWasActive &&
              !_firstQuestionCountdownHandoff &&
              (readyCheckActive || status != "active" || sessionTimer <= 0)) {
            return synchronizedCountdownScreen(
              0,
              questionNumber: isTieBreakerActive
                  ? ((currentQuestion >= 0) ? (currentQuestion + 1) : 1)
                  : _getQuestionNumberWithinLevel(currentQuestion),
            );
          }

          // Release the first-question latch only after its active status and
          // timer are both available; otherwise keep the direct question flow.
          if (_firstQuestionCountdownHandoff &&
              currentQuestion == 0 &&
              status == "active" &&
              sessionTimer > 0 &&
              !readyCheckActive) {
            _firstQuestionCountdownHandoff = false;
          }

          if (_countdownWasActive && status == "active" && sessionTimer > 0) {
            _countdownWasActive = false;
          }

          // ==================================================
          // READY WAITING
          //
          // After pressing CONFIRM, the contestant stays here until
          // the Quiz Master starts the synchronized countdown.
          // ==================================================

          if (readyCheckActive) {
            return readyWaitingScreen(
              currentQuestion: currentQuestion,
              levelStart: quizData['readyCheckType']?.toString() == 'level',
              currentLevel: currentLevel,
              quizData: quizData,
            );
          }

          // ==================================================
          // WAITING
          // ==================================================

          if (status != "active" &&
              !(_firstQuestionCountdownHandoff && currentQuestion == 0)) {
            final int targetWaitingLevel = effectiveContestantLevel;
            final isFirstQuestionInLevel =
                _getQuestionNumberWithinLevel(currentQuestion) <= 1;
            if (isFirstQuestionInLevel &&
                !instructionsShownThisSession &&
                currentQuestion == 0 &&
                currentLevel == 1 &&
                quizData['startedAt'] == null) {
              return QuizInstructionsScreen(
                quizData: quizData,
                level: targetWaitingLevel,
                quizCode: widget.quizCode,
              );
            }
            return _greenWaitingForNextQuestionScreen();
          }

          // ==================================================
          // NEW QUESTION
          //
          // This happens ONLY when Quizmaster changes
          // currentQuestion.
          // ==================================================

          if (previousQuestion != currentQuestion &&
              !readyCheckActive &&
              !countdownActive) {
            previousQuestion = currentQuestion;
            nextQuestionConfirmed = false;
            nextReadyConfirmed = false;
            confirmedQuestionIndex = -1;
            nextQuestionReadySavedForId = null;
            _showLocalLevelResults = false;
            _endedLevelToView = null;

            answered = false;
            submitting = false;
            selectedAnswer = null;

            showHurryUp = false;

            resultRevealed = false;
            _timerExpiredWhileSubmitting = false;
            currentAnswerTimedOut = false;

            resetContestState(); // also resets nextReadyConfirmed

            answerInputController.clear();

            contestExplanationController.clear();

            timer?.cancel();
            timerStartedForQuestion = -1;
            if (status == 'active' && sessionTimer > 0) {
              timeLeft = sessionTimer;
            }
            if (!justResumed) {
              wasPaused = false;
              _pausedRemainingSeconds = 0;
              _localResumeStartedAt = null;
              _localResumeQuestionIndex = -1;
              _localResumeInitialSeconds = 0;
            }

            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;

              // The question may already have been selected by the
              // Quiz Master while contestants were still in Ready
              // Check. Do not start the 30-second timer until the
              // synchronized countdown has finished.
              if (!readyCheckActive &&
                  !countdownActive &&
                  status == 'active' &&
                  sessionTimer > 0) {
                startTimer(
                  startFrom: sessionTimer,
                  endsAtMs: rawQuestionEndsAtMs,
                  maxDurationSeconds: configuredMaxSeconds,
                );
                timerStartedForQuestion = currentQuestion;
              }

              updateLiveRank();

              loadExistingResponse(currentQuestion);
            });
          } else if (!readyCheckActive &&
              !countdownActive &&
              timerStartedForQuestion != currentQuestion) {
            // The currentQuestion can stay the same while the
            // Quiz Master runs the ready check/countdown. Once the
            // countdown ends, start the synchronized timer exactly once.
            if (status == 'active' && sessionTimer > 0 && timeLeft <= 0) {
              timeLeft = sessionTimer;
            }
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;

              if (!readyCheckActive &&
                  !countdownActive &&
                  status == 'active' &&
                  sessionTimer > 0 &&
                  timerStartedForQuestion != currentQuestion) {
                startTimer(
                  startFrom: sessionTimer,
                  endsAtMs: rawQuestionEndsAtMs,
                  maxDurationSeconds: configuredMaxSeconds,
                );
                timerStartedForQuestion = currentQuestion;
              }
            });
          }

          // ==================================================
          // LOAD QUESTIONS
          // ==================================================

          return FutureBuilder<QuerySnapshot>(
            future: _questionsFuture,
            builder: (context, questionSnapshot) {
              if (!questionSnapshot.hasData) {
                return const Scaffold(
                  backgroundColor: lightGreen,
                  body: Center(
                    child: CircularProgressIndicator(color: primaryGreen),
                  ),
                );
              }

              _hasLoadedSessionQuestions = true;
              _rawSessionQuestionCount = questionSnapshot.data!.docs.length;
              final questions = sortSessionQuestions(
                questionSnapshot.data!.docs,
              );
              _sortedSessionQuestions = questions;

              if (questions.isEmpty) {
                return const Scaffold(
                  backgroundColor: lightGreen,
                  body: Center(
                    child: Text(
                      "No Questions Available",
                      style: TextStyle(
                        color: textDark,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                );
              }

              if (currentQuestion < 0 || currentQuestion >= questions.length) {
                return const Scaffold(
                  backgroundColor: lightGreen,
                  body: Center(
                    child: Text(
                      "Waiting for Quiz Master...",
                      style: TextStyle(
                        color: darkGreen,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                );
              }

              final targetQuestionId =
                  quizData['currentQuestionId']?.toString() ??
                  quizData['currentQuestionDocId']?.toString();
              int targetIndex = -1;
              if (targetQuestionId != null && targetQuestionId.isNotEmpty) {
                targetIndex = questions.indexWhere(
                  (q) => q.id == targetQuestionId,
                );
              }
              final displayQuestionIndex = (targetIndex >= 0)
                  ? targetIndex
                  : currentQuestion.clamp(0, questions.length - 1);

              final question = questions[displayQuestionIndex];

              final questionData = question.data() as Map<String, dynamic>;

              currentQuestionType = getQuestionType(questionData);

              currentCorrectAnswer = getCorrectAnswer(questionData);

              // The session list uses a global index, but the displayed
              // question number should restart at 1 for each level.
              final questionNumber = displayQuestionIndex + 1;

              final currentLevel = getLevelFromSessionQuestion(
                questionData,
                fallbackQuestionNumber: questionNumber,
              );

              var levelQuestionNumber = 0;
              var levelQuestionTotal = 0;
              for (var i = 0; i < questions.length; i++) {
                final itemData = questions[i].data() as Map<String, dynamic>;
                final itemLevel = getLevelFromSessionQuestion(
                  itemData,
                  fallbackQuestionNumber: i + 1,
                );
                if (itemLevel == currentLevel) {
                  levelQuestionTotal++;
                  if (i <= displayQuestionIndex) {
                    levelQuestionNumber++;
                  }
                }
              }

              final rawQuestionText =
                  questionData['question']?.toString() ?? '';
              final displayQuestionText = rawQuestionText.replaceFirst(
                RegExp(r'^\s*QUESTION\s+\d+', caseSensitive: false),
                'QUESTION $levelQuestionNumber',
              );

              final points = getPointsForLevel(
                currentLevel,
                question: questionData,
              );

              // Cache the level-specific question position for resultScreen,
              // which is checked earlier in the build method.
              _currentLevelQuestionNumber = levelQuestionNumber;
              _currentLevelQuestionTotal = levelQuestionTotal;
              _currentQuestionLevel = currentLevel;

              currentQuestionData = questionData;
              currentQuestionDocId = question.id;

              final isTextQuestion = _isTextInputQuestion(currentQuestionType);

              final isTrueFalse = currentQuestionType == "True or False";

              // ==================================================
              // MAIN QUIZ SCREEN
              // ==================================================

              final bool inTieBreaker =
                  isTieBreakerActive || _isCurrentlyInTieBreaker();
              final bool isUrgentFiveSeconds =
                  !answered &&
                  !resultRevealed &&
                  !wasPaused &&
                  timeLeft > 0 &&
                  timeLeft <= 5;

              return UrgentTimerEdgeFlash(
                active: isUrgentFiveSeconds,
                child: Scaffold(
                backgroundColor: lightGreen,
                endDrawer: inTieBreaker ? null : _buildQuizSideMenuDrawer(),
                appBar: AppBar(
                  backgroundColor: Colors.white,
                  elevation: 0,
                  surfaceTintColor: Colors.transparent,
                  centerTitle: true,
                  automaticallyImplyLeading: false,
                  toolbarHeight: 52,
                  title: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          isTieBreakerActive
                              ? "Tie Breaker Question $questionNumber"
                              : "Question $levelQuestionNumber / $levelQuestionTotal",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: textDark,
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                        ),
                      ),
                      const SizedBox(width: 9),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: isTieBreakerActive
                              ? const Color(0xFFFEF3C7)
                              : (currentLevel == 1
                                    ? const Color(0xFFE8F7EC)
                                    : currentLevel == 2
                                    ? const Color(0xFFEDE7FF)
                                    : const Color(0xFFFFF3D6)),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: isTieBreakerActive
                                ? const Color(0xFFF59E0B)
                                : (currentLevel == 1
                                      ? const Color(0xFFB7E4C7)
                                      : currentLevel == 2
                                      ? const Color(0xFFD5C7FF)
                                      : const Color(0xFFFFD98A)),
                          ),
                        ),
                        child: Text(
                          isTieBreakerActive
                              ? "TIE BREAKER"
                              : "LEVEL $currentLevel",
                          maxLines: 1,
                          style: TextStyle(
                            color: isTieBreakerActive
                                ? const Color(0xFF92400E)
                                : (currentLevel == 1
                                      ? const Color(0xFF168447)
                                      : currentLevel == 2
                                      ? const Color(0xFF7038C9)
                                      : const Color(0xFF9A6700)),
                            fontWeight: FontWeight.w800,
                            fontSize: 11,
                            letterSpacing: 0.3,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: const Color(0xFFFDE68A)),
                        ),
                        child: Text(
                          isTieBreakerActive
                              ? "1 PT"
                              : "$points ${points == 1 ? 'PT' : 'PTS'}",
                          maxLines: 1,
                          style: const TextStyle(
                            color: Color(0xFFB45309),
                            fontWeight: FontWeight.w800,
                            fontSize: 11,
                            letterSpacing: 0.3,
                          ),
                        ),
                      ),
                    ],
                  ),
                  iconTheme: const IconThemeData(color: primaryGreen),
                  actions: [
                    if (!inTieBreaker)
                      Builder(
                        builder: (scaffoldContext) => IconButton(
                          tooltip: 'Live Ranking & Menu',
                          icon: const Icon(Icons.menu_rounded),
                          onPressed: () {
                            Scaffold.of(scaffoldContext).openEndDrawer();
                          },
                        ),
                      ),
                  ],
                ),
                body: Stack(
                  children: [
                    const Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(painter: TechCircuitPainter()),
                      ),
                    ),
                    Positioned.fill(
                      child: SingleChildScrollView(
                        padding: EdgeInsets.fromLTRB(
                          MediaQuery.sizeOf(context).width >= 700 ? 28 : 14,
                          MediaQuery.sizeOf(context).height < 600 ? 6 : 10,
                          MediaQuery.sizeOf(context).width >= 700 ? 28 : 14,
                          MediaQuery.sizeOf(context).height < 600 ? 76 : 90,
                        ),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 720),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // ==================================================
                                // TIMER
                                // ==================================================
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: timeLeft <= 5
                                          ? Colors.red
                                          : borderGreen,
                                      width: 1.5,
                                    ),
                                  ),
                                  child: Column(
                                    children: [
                                      Icon(
                                        timeLeft <= 5
                                            ? Icons.timer_off_rounded
                                            : Icons.timer_rounded,
                                        color: timeLeft <= 5
                                            ? Colors.red
                                            : primaryGreen,
                                        size: 28,
                                      ),
                                      const SizedBox(height: 3),
                                      const Text(
                                        "TIME LEFT",
                                        style: TextStyle(
                                          color: Colors.grey,
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          letterSpacing: 1.2,
                                        ),
                                      ),
                                      const SizedBox(height: 1),
                                      Text(
                                        resultRevealed ? "0" : "$timeLeft",
                                        style: TextStyle(
                                          fontSize: 32,
                                          fontWeight: FontWeight.bold,
                                          color: timeLeft <= 5
                                              ? Colors.red
                                              : primaryGreen,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),

                                const SizedBox(height: 14),

                                // ==================================================
                                // QUESTION
                                // ==================================================
                                Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.all(20),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(color: borderGreen),
                                  ),
                                  // Give Text the full card width so centered
                                  // alignment is calculated against the card,
                                  // not just the text's intrinsic width.
                                  child: SizedBox(
                                    width: double.infinity,
                                    child: Text(
                                      displayQuestionText,
                                      style: const TextStyle(
                                        color: textDark,
                                        fontSize: 20,
                                        fontWeight: FontWeight.bold,
                                        height: 1.35,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                ),

                                const SizedBox(height: 14),

                                // ==================================================
                                // ANSWERS
                                // ==================================================
                                if (isTextQuestion)
                                  textAnswerField()
                                else if (isTrueFalse) ...[
                                  trueFalseButton("True"),
                                  trueFalseButton("False"),
                                ] else ...[
                                  ...getQuestionOptions(
                                    questionData,
                                  ).map((option) => answerButton(option)),
                                ],

                                // ==================================================
                                // RESULT
                                // ==================================================
                                submittedWaitingCard(),

                                Builder(
                                  builder: (context) {
                                    final yourCurrentAnswer =
                                        _isTextInputQuestion(
                                          currentQuestionType,
                                        )
                                        ? answerInputController.text.trim()
                                        : (selectedAnswer?.trim() ?? '');
                                    return Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        resultCard(
                                          points: points,
                                          yourAnswer: yourCurrentAnswer,
                                        ),
                                        contestAnswerButton(
                                          yourAnswer: yourCurrentAnswer,
                                        ),
                                      ],
                                    );
                                  },
                                ),

                                // ==================================================
                                // CONTEST REALTIME STATUS
                                // ==================================================
                                if (contestStatus != "none" &&
                                    contestRequestId != null)
                                  contestStatusListener(
                                    questionIndex: displayQuestionIndex,
                                  ),

                                // ==================================================
                                // YOU ARE READY? (CONFIRM / CANCEL)
                                // ==================================================
                                waitingForNextQuestion(
                                  readyCheckActive: readyCheckActive,
                                  readyCheckId: readyCheckId,
                                  isLastQuestionInLevel:
                                      levelQuestionNumber == levelQuestionTotal,
                                  currentLevel: currentLevel,
                                ),

                                // ==================================================
                                // CORRECT AFTER CONTEST
                                // ==================================================
                                if (answered &&
                                    resultRevealed &&
                                    contestStatus == "approved" &&
                                    lastAnswerCorrect)
                                  Container(
                                    width: double.infinity,
                                    margin: const EdgeInsets.only(top: 12),
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      color: softGreen,
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: const Color(0xFF86C995),
                                      ),
                                    ),
                                    child: const Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Icon(
                                          Icons.verified_rounded,
                                          color: primaryGreen,
                                        ),
                                        SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            "Contest approved! "
                                            "Your answer is now correct "
                                            "and points have been awarded.",
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              color: darkGreen,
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
                        ),
                      ),
                    ),

                    // ==================================================
                    // FIXED DOWN SUBMIT BUTTON
                    // ==================================================
                    if (!answered)
                      Positioned(
                        right: 14,
                        bottom: 18,
                        child: Builder(
                          builder: (context) {
                            final isTextQuestion = _isTextInputQuestion(
                              currentQuestionType,
                            );

                            final hasAnswer = isTextQuestion
                                ? answerInputController.text.trim().isNotEmpty
                                : selectedAnswer != null;

                            final disabled =
                                submitting ||
                                !hasAnswer ||
                                answered ||
                                timeLeft <= 0;

                            return Material(
                              color: Colors.transparent,
                              elevation: 7,
                              shape: const CircleBorder(),
                              child: InkWell(
                                onTap: disabled
                                    ? null
                                    : () {
                                        final answer = isTextQuestion
                                            ? answerInputController.text.trim()
                                            : selectedAnswer!;

                                        saveAnswer(displayQuestionIndex, answer);
                                      },
                                customBorder: const CircleBorder(),
                                child: Container(
                                  width: 58,
                                  height: 58,
                                  decoration: BoxDecoration(
                                    color: disabled
                                        ? const Color(0xFFB7D8C0)
                                        : primaryGreen,
                                    shape: BoxShape.circle,
                                  ),
                                  child: submitting
                                      ? const Padding(
                                          padding: EdgeInsets.all(17),
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.5,
                                            color: Colors.white,
                                          ),
                                        )
                                      : const Icon(
                                          Icons.arrow_forward_rounded,
                                          color: Colors.white,
                                          size: 30,
                                        ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  // ==========================================================
  // CONGRATULATIONS RANKING SCREEN (When Quizmaster finishes quiz)
  // ==========================================================
  Widget _buildFinishedCongratulationsScreen(BuildContext context, String uid) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _sessionRef.snapshots(),
      builder: (context, sessionSnap) {
        final sessionData = sessionSnap.data?.data() ?? _latestQuizData;
        final bool publishedWinners = sessionData['publishedWinners'] == true;

        if (!publishedWinners) {
          final rawTieUids = sessionData['tieBreakerContestantUids'];
          final List<String> tieBreakerContestantUids = rawTieUids is List
              ? rawTieUids.map((e) => e.toString()).toList()
              : <String>[];
          final bool isTiedContestant = tieBreakerContestantUids.contains(uid);
          return _buildTieBreakerEndedWaitingScreen(
            context,
            sessionData,
            uid,
            isTiedContestant,
          );
        }

        return Scaffold(
          backgroundColor: const Color(0xFF0F172A),
          body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: _joinRequestRef(uid).snapshots(),
            builder: (context, joinSnap) {
              final jData = joinSnap.data?.data() ?? const <String, dynamic>{};

              return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .doc(widget.quizCode)
                    .collection('join_requests')
                    .snapshots(),
                builder: (context, requestsSnap) {
                  final requestDocs = requestsSnap.data?.docs ?? [];

                  return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: FirebaseFirestore.instance
                        .collection('quiz_sessions')
                        .doc(widget.quizCode)
                        .collection('scores')
                        .snapshots(),
                    builder: (context, scoresSnap) {
                      final scoreDocs = scoresSnap.data?.docs ?? [];

                      return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                        stream: FirebaseFirestore.instance
                            .collection('quiz_sessions')
                            .doc(widget.quizCode)
                            .collection('answers')
                            .doc(uid)
                            .collection('responses')
                            .snapshots(),
                        builder: (context, responsesSnap) {
                          final responseDocs = responsesSnap.data?.docs ?? [];
                          final Map<int, int> myLevelScores = {};
                          int responsesTotal = 0;
                          for (final r in responseDocs) {
                            final rData = r.data();
                            final bool isTb =
                                rData['isTieBreaker'] == true ||
                                r.id.startsWith('tb_') ||
                                (rData['level']
                                        ?.toString()
                                        .toLowerCase()
                                        .contains('tie') ??
                                    false) ||
                                (rData['sessionLevel']
                                        ?.toString()
                                        .toLowerCase()
                                        .contains('tie') ??
                                    false) ||
                                (rData['questionType']
                                        ?.toString()
                                        .toLowerCase()
                                        .contains('tie') ??
                                    false);
                            if (isTb) continue;
                            final lvl = (rData['level'] as num?)?.toInt();
                            if (lvl == null || lvl <= 0) continue;
                            final pts = (rData['points'] as num?)?.toInt() ?? 0;
                            myLevelScores[lvl] =
                                (myLevelScores[lvl] ?? 0) + pts;
                            responsesTotal += pts;
                          }

                          // Compute accurate overall score across all levels for current user
                          final rawTeam = (jData['teamName'] ?? '')
                              .toString()
                              .trim();
                          int finalScore = 0;
                          for (final d in scoreDocs) {
                            if (d.id == uid || d.data()['uid'] == uid) {
                              final s =
                                  int.tryParse(
                                    d.data()['score']?.toString() ?? '',
                                  ) ??
                                  0;
                              if (s > finalScore) finalScore = s;
                            }
                          }
                          if (rawTeam.isNotEmpty) {
                            for (final d in scoreDocs) {
                              final tName = (d.data()['teamName'] ?? '')
                                  .toString()
                                  .trim();
                              if (tName.isNotEmpty &&
                                  tName.toLowerCase() ==
                                      rawTeam.toLowerCase()) {
                                final s =
                                    int.tryParse(
                                      d.data()['score']?.toString() ?? '',
                                    ) ??
                                    0;
                                if (s > finalScore) finalScore = s;
                              }
                            }
                          }
                          if (responsesTotal > finalScore) {
                            finalScore = responsesTotal;
                          }
                          final jFinal =
                              int.tryParse(
                                (jData['finalScore'] ?? '').toString(),
                              ) ??
                              0;
                          final jScore =
                              int.tryParse((jData['score'] ?? '').toString()) ??
                              0;
                          if (jFinal > finalScore) finalScore = jFinal;
                          if (jScore > finalScore) finalScore = jScore;
                          if (currentScore > finalScore) {
                            finalScore = currentScore;
                          }

                          // Build the complete Overall Tally of all contestants
                          final Map<String, Map<String, dynamic>>
                          contestantById = {
                            for (final c in requestDocs) c.id: c.data(),
                          };
                          final Map<String, Map<String, dynamic>> scoreById = {
                            for (final s in scoreDocs) s.id: s.data(),
                          };
                          final Set<String> allUids = {
                            ...contestantById.keys,
                            ...scoreById.keys,
                          };

                          final List<_FinishedTallyRowData> tallyList = [];
                          final Set<int> allQuizLevels = {};

                          for (final cUid in allUids) {
                            final cData =
                                contestantById[cUid] ??
                                const <String, dynamic>{};
                            final sData =
                                scoreById[cUid] ?? const <String, dynamic>{};
                            final uData =
                                _userProfileCache[cUid] ??
                                const <String, dynamic>{};

                            final status =
                                (cData['status'] ?? sData['status'] ?? '')
                                    .toString()
                                    .trim()
                                    .toLowerCase();
                            if (status == 'left' ||
                                status == 'rejected' ||
                                status == 'declined' ||
                                cData['leftQuiz'] == true ||
                                sData['leftQuiz'] == true ||
                                status == 'pending') {
                              continue;
                            }

                            final cRawTeam =
                                (cData['teamName'] ??
                                        sData['teamName'] ??
                                        uData['teamName'] ??
                                        '')
                                    .toString()
                                    .trim();
                            final contestantType =
                                (cData['contestantType'] ??
                                        sData['contestantType'] ??
                                        uData['contestantType'] ??
                                        '')
                                    .toString()
                                    .trim()
                                    .toLowerCase();

                            final rawMembers =
                                cData['teamMembers'] ??
                                cData['members'] ??
                                sData['teamMembers'] ??
                                sData['members'] ??
                                uData['teamMembers'] ??
                                uData['members'];

                            final List<String> teamMembers = [];
                            if (rawMembers is List) {
                              for (final m in rawMembers) {
                                final s = m is Map
                                    ? (m['name'] ??
                                              m['displayName'] ??
                                              m['fullName'] ??
                                              '')
                                          .toString()
                                          .trim()
                                    : m.toString().trim();
                                if (s.isNotEmpty && !teamMembers.contains(s)) {
                                  teamMembers.add(s);
                                }
                              }
                            }

                            final bool isTeam =
                                contestantType == 'team' ||
                                cData['isTeam'] == true ||
                                sData['isTeam'] == true ||
                                uData['isTeam'] == true ||
                                cRawTeam.isNotEmpty ||
                                teamMembers.isNotEmpty;

                            final personalName =
                                (cData['realName'] ??
                                        cData['fullName'] ??
                                        uData['fullName'] ??
                                        uData['name'] ??
                                        sData['fullName'] ??
                                        cData['displayName'] ??
                                        cData['name'] ??
                                        sData['name'] ??
                                        cData['email'] ??
                                        cUid)
                                    .toString()
                                    .trim();

                            final teamName = cRawTeam.isNotEmpty
                                ? cRawTeam
                                : (isTeam && teamMembers.isNotEmpty
                                      ? personalName
                                      : '');

                            final displayName = isTeam
                                ? (teamName.isNotEmpty
                                      ? teamName
                                      : personalName)
                                : personalName;

                            final bool isMe =
                                cUid == uid ||
                                (cRawTeam.isNotEmpty &&
                                    rawTeam.isNotEmpty &&
                                    cRawTeam.toLowerCase() ==
                                        rawTeam.toLowerCase());

                            final Map<int, int> cLevelScores = {};

                            // If scoredQuestions map is available, use exact scored points per level (strictly excluding tie-breaker tb_ questions)
                            final Map<int, int> scoredByLevel = {};
                            if (sData['scoredQuestions'] is Map) {
                              (sData['scoredQuestions'] as Map).forEach((k, v) {
                                final keyStr = k.toString();
                                final m = RegExp(
                                  r'^lvl_(\d+)_',
                                ).firstMatch(keyStr);
                                if (m != null) {
                                  final lvl = int.tryParse(m.group(1)!);
                                  final pts = int.tryParse(v.toString()) ?? 0;
                                  if (lvl != null && lvl > 0 && pts > 0) {
                                    scoredByLevel[lvl] =
                                        (scoredByLevel[lvl] ?? 0) + pts;
                                  }
                                }
                              });
                            }

                            for (int l = 1; l <= 20; l++) {
                              if (scoredByLevel.containsKey(l)) {
                                cLevelScores[l] = scoredByLevel[l]!;
                                allQuizLevels.add(l);
                                continue;
                              }
                              final v =
                                  sData['level${l}Score'] ??
                                  sData['level_$l'] ??
                                  cData['level${l}Score'] ??
                                  cData['level_$l'];
                              if (v != null) {
                                final pts = int.tryParse(v.toString()) ?? 0;
                                if (pts > 0) {
                                  cLevelScores[l] = pts;
                                  allQuizLevels.add(l);
                                }
                              }
                            }

                            if (scoredByLevel.isEmpty &&
                                sData['levelScores'] is Map) {
                              for (final entry
                                  in (sData['levelScores'] as Map).entries) {
                                final key = entry.key.toString();
                                final numStr = key.replaceAll(
                                  RegExp(r'[^0-9]'),
                                  '',
                                );
                                final lvl = int.tryParse(numStr);
                                final val =
                                    int.tryParse(
                                      entry.value?.toString() ?? '',
                                    ) ??
                                    0;
                                if (lvl != null && val > 0) {
                                  if ((cLevelScores[lvl] ?? 0) < val) {
                                    cLevelScores[lvl] = val;
                                  }
                                  allQuizLevels.add(lvl);
                                }
                              }
                            }

                            if (scoredByLevel.isEmpty &&
                                cData['levelScores'] is Map) {
                              for (final entry
                                  in (cData['levelScores'] as Map).entries) {
                                final key = entry.key.toString();
                                final numStr = key.replaceAll(
                                  RegExp(r'[^0-9]'),
                                  '',
                                );
                                final lvl = int.tryParse(numStr);
                                final val =
                                    int.tryParse(
                                      entry.value?.toString() ?? '',
                                    ) ??
                                    0;
                                if (lvl != null && val > 0) {
                                  if ((cLevelScores[lvl] ?? 0) < val) {
                                    cLevelScores[lvl] = val;
                                  }
                                  allQuizLevels.add(lvl);
                                }
                              }
                            }

                            final Set<String> scoredTbKeys = {};
                            if (sData['scoredQuestions'] is Map) {
                              (sData['scoredQuestions'] as Map).forEach((k, v) {
                                final keyStr = k.toString();
                                if (keyStr.startsWith('tb_')) {
                                  final val = int.tryParse(v.toString()) ?? 0;
                                  if (val > 0) {
                                    scoredTbKeys.add(keyStr);
                                  }
                                }
                              });
                            }
                            final int dbTiePts =
                                int.tryParse(
                                  (sData['tieBreakerScore'] ??
                                              cData['tieBreakerScore'])
                                          ?.toString() ??
                                      '',
                                ) ??
                                0;
                            final int tiePts = scoredTbKeys.isNotEmpty
                                ? scoredTbKeys.length
                                : dbTiePts;

                            if (isMe && myLevelScores.isNotEmpty) {
                              for (final entry in myLevelScores.entries) {
                                cLevelScores[entry.key] = entry.value;
                                allQuizLevels.add(entry.key);
                              }
                            } else if (tiePts > 0 &&
                                cLevelScores.containsKey(1) &&
                                scoredByLevel.isEmpty) {
                              // If Level 1 was accidentally polluted with tie-breaker points
                              final storedScore =
                                  int.tryParse(
                                    (sData['score'] ??
                                                sData['totalScore'] ??
                                                cData['finalScore'] ??
                                                cData['score'])
                                            ?.toString() ??
                                        '',
                                  ) ??
                                  0;
                              int currentSum = 0;
                              for (final p in cLevelScores.values) {
                                currentSum += p;
                              }
                              if (currentSum > 0 &&
                                  (currentSum + tiePts) > storedScore &&
                                  (currentSum == storedScore ||
                                      (currentSum - tiePts) <= storedScore)) {
                                final rawL1 = cLevelScores[1] ?? 0;
                                if (rawL1 >= tiePts) {
                                  cLevelScores[1] = rawL1 - tiePts;
                                }
                              }
                            }

                            int calculatedSum = 0;
                            for (final pts in cLevelScores.values) {
                              calculatedSum += pts;
                            }

                            final storedScore =
                                int.tryParse(
                                  (sData['score'] ??
                                              sData['totalScore'] ??
                                              cData['finalScore'] ??
                                              cData['score'])
                                          ?.toString() ??
                                      '',
                                ) ??
                                0;

                            final int storedReg =
                                int.tryParse(
                                  (sData['regularScore'] ??
                                              cData['regularScore'])
                                          ?.toString() ??
                                      '',
                                ) ??
                                -1;
                            int regularScoreVal = calculatedSum > 0
                                ? calculatedSum
                                : (storedReg >= 0
                                      ? storedReg
                                      : (storedScore - tiePts).clamp(
                                          0,
                                          storedScore,
                                        ));

                            if (isMe && myLevelScores.isNotEmpty) {
                              final mySum = myLevelScores.values.fold<int>(
                                0,
                                (a, b) => a + b,
                              );
                              if (mySum > regularScoreVal) {
                                regularScoreVal = mySum;
                              }
                            }

                            final officialRanksMap =
                                CanonicalRankingService.parseOfficialRanks(
                                  sessionData['officialFinalRanks'] ??
                                      sessionData['officialRanks'],
                                );
                            final rawRankVal =
                                officialRanksMap[cUid] ??
                                cData['finalRank'] ??
                                cData['rank'] ??
                                sData['finalRank'] ??
                                sData['rank'];
                            final int? explicitRank =
                                (rawRankVal is num && rawRankVal > 0)
                                ? rawRankVal.toInt()
                                : null;

                            final sessionHistories =
                                CanonicalRankingService.parseSessionHistories(
                                  sessionData['tieBreakerHistories'],
                                );
                            final cHistory =
                                sessionHistories[cUid] ??
                                CanonicalRankingService.parseHistory(
                                  sData['tieBreakerHistory'],
                                  fallbackTieBreakerScore: tiePts,
                                  fallbackWonTieBreaker:
                                      sData['tieBreakerWon'] == true,
                                );

                            tallyList.add(
                              _FinishedTallyRowData(
                                uid: cUid,
                                name: displayName,
                                isTeam: isTeam,
                                teamMembers: teamMembers,
                                levelScores: cLevelScores,
                                tieBreakerScore: tiePts,
                                tieBreakerHistory: cHistory,
                                totalScore: regularScoreVal + tiePts,
                                explicitRank: explicitRank,
                                isMe: isMe,
                              ),
                            );
                          }

                          final officialRanksMapAll =
                              CanonicalRankingService.parseOfficialRanks(
                                sessionData['officialFinalRanks'] ??
                                    sessionData['officialRanks'],
                              );
                          final sharedBracketsAll =
                              CanonicalRankingService.parseSharedBrackets(
                                sessionData['sharedTieBrackets'],
                              );
                          final canonicalRanked =
                              CanonicalRankingService.computeRankings(
                                tallyList
                                    .map(
                                      (t) => CanonicalRankInput(
                                        uid: t.uid,
                                        name: t.name,
                                        regularScore: t.regularScore,
                                        isEliminated: false,
                                        tieBreakerScore: t.tieBreakerScore,
                                        tieBreakerHistory: t.tieBreakerHistory,
                                      ),
                                    )
                                    .toList(),
                                officialFinalRanks: officialRanksMapAll,
                                sharedTieBrackets: sharedBracketsAll,
                              );
                          final canonicalByUid = {
                            for (final r in canonicalRanked) r.uid: r,
                          };
                          for (final t in tallyList) {
                            t.rank =
                                canonicalByUid[t.uid]?.rank ??
                                t.explicitRank ??
                                1;
                          }
                          tallyList.sort((a, b) {
                            final rc = a.rank.compareTo(b.rank);
                            if (rc != 0) return rc;
                            final sc = b.regularScore.compareTo(a.regularScore);
                            if (sc != 0) return sc;
                            final hc = CanonicalRankingService.compareHistories(
                              b.tieBreakerHistory,
                              a.tieBreakerHistory,
                            );
                            if (hc != 0) return hc;
                            return a.name.compareTo(b.name);
                          });

                          // Ensure default sorted levels are at least 1, 2, 3 if empty
                          final List<int> sortedLevels =
                              allQuizLevels.isNotEmpty
                              ? (allQuizLevels.toList()..sort())
                              : [1, 2, 3];

                          // Calculate current contestant's final rank & total score
                          int computedRank = 1;
                          final myTallyIdx = tallyList.indexWhere(
                            (t) => t.isMe,
                          );
                          if (myTallyIdx >= 0) {
                            computedRank = tallyList[myTallyIdx].rank;
                            finalScore = tallyList[myTallyIdx].totalScore;
                          }
                          final rawOfficialRanks =
                              sessionData['officialFinalRanks'];
                          final dynamic officialRankRaw =
                              rawOfficialRanks is Map
                              ? rawOfficialRanks[uid]
                              : null;
                          if (officialRankRaw == null &&
                              !scoresSnap.hasData &&
                              !requestsSnap.hasData) {
                            return const TechCircuitBackground(
                              child: Center(
                                child: CircularProgressIndicator(
                                  color: primaryGreen,
                                ),
                              ),
                            );
                          }
                          final rawRank =
                              officialRankRaw ??
                              jData['finalRank'] ??
                              jData['rank'];
                          final int? parsedRawRank = rawRank is num
                              ? rawRank.toInt()
                              : int.tryParse(rawRank?.toString() ?? '');
                          final int finalRank =
                              (parsedRawRank != null && parsedRawRank > 0)
                              ? parsedRawRank
                              : computedRank;

                          final int publishedToken =
                              int.tryParse(
                                sessionData['publishedWinnersToken']
                                        ?.toString() ??
                                    '',
                              ) ??
                              (sessionData['publishedWinnersAt'] is Timestamp
                                  ? (sessionData['publishedWinnersAt']
                                            as Timestamp)
                                        .millisecondsSinceEpoch
                                  : 1);
                          if (publishedToken > 0 &&
                              _lastPublishedCelebrationToken !=
                                  publishedToken) {
                            _lastPublishedCelebrationToken = publishedToken;
                            _finishedCongratulationsTabIndex = 0;
                            _hasCelebrationPopperPlayed = false;
                          }
                          PublishedWinnersTracker.markSeen(
                            widget.quizCode,
                            publishedToken,
                          );

                          final rawMembers =
                              jData['teamMembers'] ?? jData['members'];
                          final List<String> myMembers = [];
                          if (rawMembers is List) {
                            for (final m in rawMembers) {
                              final s = m is Map
                                  ? (m['name'] ?? m['displayName'] ?? '')
                                        .toString()
                                        .trim()
                                  : m.toString().trim();
                              if (s.isNotEmpty) myMembers.add(s);
                            }
                          }
                          final bool isTeam =
                              jData['isTeam'] == true ||
                              jData['contestantType'] == 'team' ||
                              rawTeam.isNotEmpty ||
                              myMembers.isNotEmpty;
                          final String myDisplayName = isTeam
                              ? (rawTeam.isNotEmpty
                                    ? rawTeam
                                    : (jData['name'] ?? 'Team'))
                              : (jData['realName'] ??
                                    jData['fullName'] ??
                                    jData['name'] ??
                                    'Contestant');
                          final String quizTitleText =
                              (sessionData['title'] ?? 'TechNoWiz Quiz')
                                  .toString()
                                  .trim();

                          // Rank 6 and above: show a clean Rank Standing Dialog
                          // telling the contestant what rank they placed.
                          if (finalRank >= 6) {
                            return TechCircuitBackground(
                              child: SafeArea(
                                child: Center(
                                  child: SingleChildScrollView(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 20,
                                      vertical: 24,
                                    ),
                                    child: buildContestantRankDialogCard(
                                      rank: finalRank,
                                      score: finalScore,
                                      quizTitle: quizTitleText,
                                      contestantName: myDisplayName,
                                      buttonLabel: 'BACK TO DASHBOARD',
                                      onAction: () async {
                                        await _clearQuizScreenPersistence();
                                        if (!context.mounted) return;
                                        Navigator.of(
                                          context,
                                        ).pushAndRemoveUntil(
                                          MaterialPageRoute(
                                            builder: (_) =>
                                                const CompetitorDashboard(),
                                          ),
                                          (route) => false,
                                        );
                                      },
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }

                          final isTop3 = finalRank >= 1 && finalRank <= 3;

                          String trophyAsset;
                          Color rankColor;
                          String rankSubtitle;
                          if (finalRank == 1) {
                            trophyAsset = 'assets/trophies/gold_trophy_3d.jpg';
                            rankColor = const Color(0xFFF59E0B);
                            rankSubtitle = "CHAMPION • 1ST PLACE";
                          } else if (finalRank == 2) {
                            trophyAsset =
                                'assets/trophies/silver_trophy_3d.jpg';
                            rankColor = const Color(0xFF94A3B8);
                            rankSubtitle = "1ST RUNNER-UP • 2ND PLACE";
                          } else if (finalRank == 3) {
                            trophyAsset =
                                'assets/trophies/bronze_trophy_3d.jpg';
                            rankColor = const Color(0xFFD97706);
                            rankSubtitle = "2ND RUNNER-UP • 3RD PLACE";
                          } else if (finalRank == 4) {
                            trophyAsset = 'assets/trophies/top10_badge_3d.jpg';
                            rankColor = const Color(0xFF16A34A);
                            rankSubtitle = "TOP 5 WINNER • 4TH PLACE";
                          } else if (finalRank == 5) {
                            trophyAsset = 'assets/trophies/top10_badge_3d.jpg';
                            rankColor = const Color(0xFF16A34A);
                            rankSubtitle = "TOP 5 WINNER • 5TH PLACE";
                          } else {
                            trophyAsset = 'assets/trophies/top10_badge_3d.jpg';
                            rankColor = const Color(0xFF3B82F6);
                            rankSubtitle = "COMPETITOR • RANK #$finalRank";
                          }

                          return Stack(
                            children: [
                              TechCircuitBackground(
                                child: SafeArea(
                                  child: Center(
                                    child: SingleChildScrollView(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 20,
                                      ),
                                      child: ConstrainedBox(
                                        constraints: BoxConstraints(
                                          maxWidth:
                                              _finishedCongratulationsTabIndex ==
                                                  1
                                              ? 620
                                              : 440,
                                        ),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            // ==========================================
                                            // TOP NAVIGATION BAR (My Result vs Overall Tally)
                                            // ==========================================
                                            Container(
                                              margin: const EdgeInsets.only(
                                                bottom: 16,
                                              ),
                                              padding: const EdgeInsets.all(4),
                                              decoration: BoxDecoration(
                                                color: Colors.white,
                                                borderRadius:
                                                    BorderRadius.circular(30),
                                                border: Border.all(
                                                  color: const Color(
                                                    0xFFE2E8F0,
                                                  ),
                                                  width: 1.2,
                                                ),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: Colors.black
                                                        .withValues(
                                                          alpha: 0.08,
                                                        ),
                                                    blurRadius: 10,
                                                    offset: const Offset(0, 3),
                                                  ),
                                                ],
                                              ),
                                              child: Row(
                                                children: [
                                                  Expanded(
                                                    child: InkWell(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            26,
                                                          ),
                                                      onTap: () {
                                                        if (_finishedCongratulationsTabIndex !=
                                                            0) {
                                                          setState(
                                                            () =>
                                                                _finishedCongratulationsTabIndex =
                                                                    0,
                                                          );
                                                          _saveQuizTabIndex(
                                                            _contestantCongratsTabKey,
                                                            0,
                                                          );
                                                        }
                                                      },
                                                      child: AnimatedContainer(
                                                        duration:
                                                            const Duration(
                                                              milliseconds: 200,
                                                            ),
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              vertical: 10,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color:
                                                              _finishedCongratulationsTabIndex ==
                                                                  0
                                                              ? primaryGreen
                                                              : Colors
                                                                    .transparent,
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                26,
                                                              ),
                                                          boxShadow:
                                                              _finishedCongratulationsTabIndex ==
                                                                  0
                                                              ? [
                                                                  BoxShadow(
                                                                    color: primaryGreen
                                                                        .withValues(
                                                                          alpha:
                                                                              0.35,
                                                                        ),
                                                                    blurRadius:
                                                                        8,
                                                                    offset:
                                                                        const Offset(
                                                                          0,
                                                                          2,
                                                                        ),
                                                                  ),
                                                                ]
                                                              : null,
                                                        ),
                                                        child: Row(
                                                          mainAxisAlignment:
                                                              MainAxisAlignment
                                                                  .center,
                                                          children: [
                                                            Icon(
                                                              Icons
                                                                  .emoji_events_rounded,
                                                              size: 18,
                                                              color:
                                                                  _finishedCongratulationsTabIndex ==
                                                                      0
                                                                  ? Colors.white
                                                                  : const Color(
                                                                      0xFF64748B,
                                                                    ),
                                                            ),
                                                            const SizedBox(
                                                              width: 8,
                                                            ),
                                                            Text(
                                                              "MY RESULT",
                                                              style: TextStyle(
                                                                fontSize: 13,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w800,
                                                                letterSpacing:
                                                                    0.5,
                                                                color:
                                                                    _finishedCongratulationsTabIndex ==
                                                                        0
                                                                    ? Colors
                                                                          .white
                                                                    : const Color(
                                                                        0xFF64748B,
                                                                      ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  Expanded(
                                                    child: InkWell(
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            26,
                                                          ),
                                                      onTap: () {
                                                        if (_finishedCongratulationsTabIndex !=
                                                            1) {
                                                          setState(
                                                            () =>
                                                                _finishedCongratulationsTabIndex =
                                                                    1,
                                                          );
                                                          _saveQuizTabIndex(
                                                            _contestantCongratsTabKey,
                                                            1,
                                                          );
                                                        }
                                                      },
                                                      child: AnimatedContainer(
                                                        duration:
                                                            const Duration(
                                                              milliseconds: 200,
                                                            ),
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              vertical: 10,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color:
                                                              _finishedCongratulationsTabIndex ==
                                                                  1
                                                              ? primaryGreen
                                                              : Colors
                                                                    .transparent,
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                26,
                                                              ),
                                                          boxShadow:
                                                              _finishedCongratulationsTabIndex ==
                                                                  1
                                                              ? [
                                                                  BoxShadow(
                                                                    color: primaryGreen
                                                                        .withValues(
                                                                          alpha:
                                                                              0.35,
                                                                        ),
                                                                    blurRadius:
                                                                        8,
                                                                    offset:
                                                                        const Offset(
                                                                          0,
                                                                          2,
                                                                        ),
                                                                  ),
                                                                ]
                                                              : null,
                                                        ),
                                                        child: Row(
                                                          mainAxisAlignment:
                                                              MainAxisAlignment
                                                                  .center,
                                                          children: [
                                                            Icon(
                                                              Icons
                                                                  .leaderboard_rounded,
                                                              size: 18,
                                                              color:
                                                                  _finishedCongratulationsTabIndex ==
                                                                      1
                                                                  ? Colors.white
                                                                  : const Color(
                                                                      0xFF64748B,
                                                                    ),
                                                            ),
                                                            const SizedBox(
                                                              width: 8,
                                                            ),
                                                            Text(
                                                              "FINAL TALLY",
                                                              style: TextStyle(
                                                                fontSize: 13,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w800,
                                                                letterSpacing:
                                                                    0.5,
                                                                color:
                                                                    _finishedCongratulationsTabIndex ==
                                                                        1
                                                                    ? Colors
                                                                          .white
                                                                    : const Color(
                                                                        0xFF64748B,
                                                                      ),
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),

                                            // ==========================================
                                            // TAB 0: MY RESULT CARD
                                            // ==========================================
                                            if (_finishedCongratulationsTabIndex ==
                                                0)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 24,
                                                      vertical: 28,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: Colors.white,
                                                  borderRadius:
                                                      BorderRadius.circular(28),
                                                  boxShadow: [
                                                    BoxShadow(
                                                      color: rankColor
                                                          .withValues(
                                                            alpha: 0.25,
                                                          ),
                                                      blurRadius: 28,
                                                      offset: const Offset(
                                                        0,
                                                        10,
                                                      ),
                                                    ),
                                                    BoxShadow(
                                                      color: Colors.black
                                                          .withValues(
                                                            alpha: 0.08,
                                                          ),
                                                      blurRadius: 10,
                                                      offset: const Offset(
                                                        0,
                                                        4,
                                                      ),
                                                    ),
                                                  ],
                                                  border: Border.all(
                                                    color: rankColor.withValues(
                                                      alpha: 0.4,
                                                    ),
                                                    width: 1.8,
                                                  ),
                                                ),
                                                child: Column(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    // Top Tag: QUIZ COMPLETED
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 14,
                                                            vertical: 5,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color: const Color(
                                                          0xFFF1F5F9,
                                                        ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              16,
                                                            ),
                                                        border: Border.all(
                                                          color: const Color(
                                                            0xFFCBD5E1,
                                                          ),
                                                        ),
                                                      ),
                                                      child: const Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Icon(
                                                            Icons.flag_rounded,
                                                            color: Color(
                                                              0xFF0F172A,
                                                            ),
                                                            size: 14,
                                                          ),
                                                          SizedBox(width: 6),
                                                          Text(
                                                            "QUIZ COMPLETED",
                                                            style: TextStyle(
                                                              fontSize: 11,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w800,
                                                              letterSpacing:
                                                                  1.0,
                                                              color: Color(
                                                                0xFF0F172A,
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),

                                                    const SizedBox(height: 18),

                                                    // Trophy / Badge Image with glow
                                                    Container(
                                                      width: 130,
                                                      height: 130,
                                                      decoration: BoxDecoration(
                                                        shape: BoxShape.circle,
                                                        boxShadow: [
                                                          BoxShadow(
                                                            color: rankColor
                                                                .withValues(
                                                                  alpha: 0.35,
                                                                ),
                                                            blurRadius: 24,
                                                            spreadRadius: 2,
                                                          ),
                                                        ],
                                                      ),
                                                      child: ClipOval(
                                                        child: Image.asset(
                                                          trophyAsset,
                                                          fit: BoxFit.cover,
                                                          errorBuilder:
                                                              (
                                                                _,
                                                                _,
                                                                _,
                                                              ) => Container(
                                                                color: rankColor
                                                                    .withValues(
                                                                      alpha:
                                                                          0.15,
                                                                    ),
                                                                child: Icon(
                                                                  isTop3
                                                                      ? Icons
                                                                            .emoji_events_rounded
                                                                      : Icons
                                                                            .military_tech_rounded,
                                                                  size: 72,
                                                                  color:
                                                                      rankColor,
                                                                ),
                                                              ),
                                                        ),
                                                      ),
                                                    ),

                                                    const SizedBox(height: 16),

                                                    // Header: CONGRATULATIONS!
                                                    Text(
                                                      isTop3
                                                          ? "CONGRATULATIONS!"
                                                          : "WELL DONE!",
                                                      textAlign:
                                                          TextAlign.center,
                                                      style: TextStyle(
                                                        fontSize: 24,
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        letterSpacing: 0.8,
                                                        color: isTop3
                                                            ? const Color(
                                                                0xFFD97706,
                                                              )
                                                            : const Color(
                                                                0xFF1E3A8A,
                                                              ),
                                                      ),
                                                    ),

                                                    const SizedBox(height: 6),

                                                    // Big Rank Banner: "YOU'RE RANK 1!"
                                                    Container(
                                                      margin:
                                                          const EdgeInsets.symmetric(
                                                            vertical: 6,
                                                          ),
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 20,
                                                            vertical: 8,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        gradient: LinearGradient(
                                                          colors: isTop3
                                                              ? [
                                                                  rankColor,
                                                                  rankColor
                                                                      .withValues(
                                                                        alpha:
                                                                            0.8,
                                                                      ),
                                                                ]
                                                              : [
                                                                  const Color(
                                                                    0xFF2563EB,
                                                                  ),
                                                                  const Color(
                                                                    0xFF1D4ED8,
                                                                  ),
                                                                ],
                                                          begin:
                                                              Alignment.topLeft,
                                                          end: Alignment
                                                              .bottomRight,
                                                        ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              20,
                                                            ),
                                                        boxShadow: [
                                                          BoxShadow(
                                                            color: rankColor
                                                                .withValues(
                                                                  alpha: 0.4,
                                                                ),
                                                            blurRadius: 12,
                                                            offset:
                                                                const Offset(
                                                                  0,
                                                                  4,
                                                                ),
                                                          ),
                                                        ],
                                                      ),
                                                      child: Text(
                                                        "YOU'RE RANK $finalRank!",
                                                        textAlign:
                                                            TextAlign.center,
                                                        style: const TextStyle(
                                                          fontSize: 22,
                                                          fontWeight:
                                                              FontWeight.w900,
                                                          color: Colors.white,
                                                          letterSpacing: 0.6,
                                                        ),
                                                      ),
                                                    ),

                                                    Text(
                                                      rankSubtitle,
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color: rankColor,
                                                        letterSpacing: 0.5,
                                                      ),
                                                    ),

                                                    const SizedBox(height: 18),
                                                    const Divider(
                                                      height: 1,
                                                      color: Color(0xFFE2E8F0),
                                                    ),
                                                    const SizedBox(height: 16),

                                                    // Name / Team
                                                    Row(
                                                      mainAxisAlignment:
                                                          MainAxisAlignment
                                                              .center,
                                                      children: [
                                                        Icon(
                                                          isTeam
                                                              ? Icons
                                                                    .groups_rounded
                                                              : Icons
                                                                    .person_rounded,
                                                          size: 20,
                                                          color: primaryGreen,
                                                        ),
                                                        const SizedBox(
                                                          width: 8,
                                                        ),
                                                        Flexible(
                                                          child: Text(
                                                            myDisplayName,
                                                            textAlign: TextAlign
                                                                .center,
                                                            style:
                                                                const TextStyle(
                                                                  fontSize: 18,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w800,
                                                                  color: Color(
                                                                    0xFF0F172A,
                                                                  ),
                                                                ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),

                                                    if (isTeam &&
                                                        myMembers
                                                            .isNotEmpty) ...[
                                                      const SizedBox(height: 4),
                                                      Text(
                                                        "Members: ${myMembers.join(', ')}",
                                                        textAlign:
                                                            TextAlign.center,
                                                        style: const TextStyle(
                                                          fontSize: 12,
                                                          color: Color(
                                                            0xFF64748B,
                                                          ),
                                                          fontWeight:
                                                              FontWeight.w500,
                                                        ),
                                                      ),
                                                    ],

                                                    const SizedBox(height: 16),

                                                    // Score Box: OVERALL SCORE across all levels
                                                    Container(
                                                      width: double.infinity,
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            vertical: 14,
                                                            horizontal: 16,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color: const Color(
                                                          0xFFF8FAFC,
                                                        ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              16,
                                                            ),
                                                        border: Border.all(
                                                          color: const Color(
                                                            0xFFE2E8F0,
                                                          ),
                                                        ),
                                                      ),
                                                      child: Column(
                                                        children: [
                                                          const Text(
                                                            "OVERALL SCORE",
                                                            style: TextStyle(
                                                              fontSize: 11,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w800,
                                                              letterSpacing:
                                                                  1.0,
                                                              color: Color(
                                                                0xFF64748B,
                                                              ),
                                                            ),
                                                          ),
                                                          const SizedBox(
                                                            height: 4,
                                                          ),
                                                          Text(
                                                            "$finalScore ${finalScore == 1 ? 'PT' : 'PTS'}",
                                                            style: const TextStyle(
                                                              fontSize: 28,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w900,
                                                              color:
                                                                  primaryGreen,
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),

                                                    const SizedBox(height: 22),

                                                    // Action: Return to Dashboard button
                                                    SizedBox(
                                                      width: double.infinity,
                                                      height: 50,
                                                      child: ElevatedButton.icon(
                                                        onPressed: () async {
                                                          await _clearQuizScreenPersistence();
                                                          if (!context
                                                              .mounted) {
                                                            return;
                                                          }
                                                          Navigator.of(
                                                            context,
                                                          ).pushAndRemoveUntil(
                                                            MaterialPageRoute(
                                                              builder: (_) =>
                                                                  const CompetitorDashboard(),
                                                            ),
                                                            (route) => false,
                                                          );
                                                        },
                                                        icon: const Icon(
                                                          Icons
                                                              .dashboard_rounded,
                                                          color: Colors.white,
                                                          size: 20,
                                                        ),
                                                        label: const Text(
                                                          "RETURN TO DASHBOARD",
                                                          style: TextStyle(
                                                            color: Colors.white,
                                                            fontWeight:
                                                                FontWeight.w800,
                                                            fontSize: 14.5,
                                                            letterSpacing: 0.5,
                                                          ),
                                                        ),
                                                        style: ElevatedButton.styleFrom(
                                                          backgroundColor:
                                                              primaryGreen,
                                                          foregroundColor:
                                                              Colors.white,
                                                          shape: RoundedRectangleBorder(
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  25,
                                                                ),
                                                          ),
                                                          elevation: 4,
                                                          shadowColor:
                                                              primaryGreen
                                                                  .withValues(
                                                                    alpha: 0.4,
                                                                  ),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              )
                                            // ==========================================
                                            // TAB 1: FINAL TALLY CARD
                                            // ==========================================
                                            else
                                              _buildFinishedOverallTallyCard(
                                                context: context,
                                                tallyList: tallyList,
                                                sortedLevels: sortedLevels,
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              if (!_hasCelebrationPopperPlayed &&
                                  _finishedCongratulationsTabIndex == 0 &&
                                  (ModalRoute.of(context)?.isCurrent ?? true))
                                Positioned.fill(
                                  child: CelebrationPartyPoppers(
                                    key: ValueKey(
                                      'celebration_poppers_$_lastPublishedCelebrationToken',
                                    ),
                                    loop: false,
                                    onFinished: () {
                                      if (mounted) {
                                        setState(() {
                                          _hasCelebrationPopperPlayed = true;
                                        });
                                      }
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
            },
          ),
        );
      },
    );
  }

  // ==========================================================
  // FINISHED FINAL TALLY CARD (All Contestants Standings & Levels)
  // ==========================================================
  Widget _buildFinishedOverallTallyCard({
    required BuildContext context,
    required List<_FinishedTallyRowData> tallyList,
    required List<int> sortedLevels,
  }) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(28),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.5),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (tallyList.isNotEmpty) ...[
            Builder(
              builder: (context) {
                final winner = tallyList.first;
                return Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: const Color(0xFFFDE68A),
                      width: 1.2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(
                            Icons.stars_rounded,
                            size: 14,
                            color: Color(0xFFD97706),
                          ),
                          SizedBox(width: 5),
                          Text(
                            "TOURNAMENT CHAMPION",
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.8,
                              color: Color(0xFFB45309),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        winner.name,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w900,
                          color: Color(0xFF0F172A),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        "${winner.totalScore} ${winner.totalScore == 1 ? 'PT' : 'PTS'} • 1ST PLACE",
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFD97706),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ],

          if (tallyList.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 36),
              child: Center(
                child: Text(
                  "No contestant standings found.",
                  style: TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            )
          else
            _buildFinishedTallyTable(
              tallyList: tallyList,
              sortedLevels: sortedLevels,
            ),
        ],
      ),
    );
  }

  // Table for Overall Tally (Breakdown of Each Level and Tie Breaker Points)
  Widget _buildFinishedTallyTable({
    required List<_FinishedTallyRowData> tallyList,
    required List<int> sortedLevels,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 10,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(18),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: DataTable(
            horizontalMargin: 14,
            columnSpacing: 16,
            headingRowHeight: 44,
            dataRowMinHeight: 52,
            dataRowMaxHeight: 62,
            headingRowColor: WidgetStateProperty.all(const Color(0xFFF8FAFC)),
            border: const TableBorder(
              horizontalInside: BorderSide(color: Color(0xFFE2E8F0), width: 1),
            ),
            columns: [
              const DataColumn(
                label: Text(
                  'RANK',
                  style: TextStyle(
                    color: Color(0xFF475569),
                    fontWeight: FontWeight.w900,
                    fontSize: 11,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              const DataColumn(
                label: Text(
                  'CONTESTANT',
                  style: TextStyle(
                    color: Color(0xFF475569),
                    fontWeight: FontWeight.w900,
                    fontSize: 11,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              for (final lvl in sortedLevels)
                DataColumn(
                  label: Center(
                    child: Text(
                      'LEVEL $lvl',
                      style: const TextStyle(
                        color: Color(0xFF475569),
                        fontWeight: FontWeight.w900,
                        fontSize: 11,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                ),
              const DataColumn(
                label: Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.balance_rounded,
                        size: 13,
                        color: Color(0xFFD97706),
                      ),
                      SizedBox(width: 4),
                      Text(
                        'TIE BREAKER',
                        style: TextStyle(
                          color: Color(0xFFB45309),
                          fontWeight: FontWeight.w900,
                          fontSize: 11,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const DataColumn(
                label: Center(
                  child: Text(
                    'TOTAL',
                    style: TextStyle(
                      color: Color(0xFF0F172A),
                      fontWeight: FontWeight.w900,
                      fontSize: 11.5,
                      letterSpacing: 0.5,
                    ),
                  ),
                ),
              ),
            ],
            rows: List<DataRow>.generate(tallyList.length, (index) {
              final item = tallyList[index];

              // Rank Badge
              Color rankBg;
              Color rankBorder;
              Color rankText;
              if (item.rank == 1) {
                rankBg = const Color(0xFFFEF3C7);
                rankBorder = const Color(0xFFF59E0B);
                rankText = const Color(0xFFB45309);
              } else if (item.rank == 2) {
                rankBg = const Color(0xFFF1F5F9);
                rankBorder = const Color(0xFF94A3B8);
                rankText = const Color(0xFF475569);
              } else if (item.rank == 3) {
                rankBg = const Color(0xFFFFEDD5);
                rankBorder = const Color(0xFFD97706);
                rankText = const Color(0xFF9A3412);
              } else {
                rankBg = const Color(0xFFF8FAFC);
                rankBorder = const Color(0xFFCBD5E1);
                rankText = const Color(0xFF64748B);
              }

              final Widget rankWidget = Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: rankBg,
                  shape: BoxShape.circle,
                  border: Border.all(color: rankBorder, width: 1.4),
                ),
                alignment: Alignment.center,
                child: Text(
                  '${item.rank}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w900,
                    color: rankText,
                  ),
                ),
              );

              return DataRow(
                color: WidgetStateProperty.resolveWith<Color?>((states) {
                  if (item.isMe) {
                    return const Color(0xFFF0FDF4);
                  }
                  if (index % 2 == 1) {
                    return const Color(0xFFF8FAFC);
                  }
                  return Colors.white;
                }),
                cells: [
                  // 1. Rank
                  DataCell(rankWidget),

                  // 2. Contestant Name & Details
                  DataCell(
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 180),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                item.isTeam
                                    ? Icons.groups_rounded
                                    : Icons.person_rounded,
                                size: 14,
                                color: item.isMe
                                    ? primaryGreen
                                    : const Color(0xFF64748B),
                              ),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  item.name,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w800,
                                    color: item.isMe
                                        ? primaryGreen
                                        : const Color(0xFF0F172A),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (item.isMe) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFDCFCE7),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: const Text(
                                    "YOU",
                                    style: TextStyle(
                                      fontSize: 8,
                                      fontWeight: FontWeight.w900,
                                      color: Color(0xFF16A34A),
                                    ),
                                  ),
                                ),
                              ],
                              if (item.isTeam) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEDE9FE),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: const Text(
                                    "TEAM",
                                    style: TextStyle(
                                      fontSize: 7.5,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF6D28D9),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          if (item.isTeam && item.teamMembers.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                "Members: ${item.teamMembers.join(', ')}",
                                style: const TextStyle(
                                  fontSize: 9.5,
                                  color: Color(0xFF64748B),
                                  fontWeight: FontWeight.w500,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),

                  // 3. Level columns
                  for (final lvl in sortedLevels)
                    DataCell(
                      Center(
                        child: Builder(
                          builder: (context) {
                            final score = item.levelScores[lvl] ?? 0;
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: score > 0
                                    ? (item.isMe
                                          ? const Color(0xFFE8F5E9)
                                          : const Color(0xFFF1F5F9))
                                    : const Color(0xFFF8FAFC),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: score > 0
                                      ? (item.isMe
                                            ? const Color(0xFFA5D6A7)
                                            : const Color(0xFFCBD5E1))
                                      : const Color(0xFFE2E8F0),
                                  width: 0.8,
                                ),
                              ),
                              child: Text(
                                "$score ${score == 1 ? 'pt' : 'pts'}",
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: score > 0
                                      ? (item.isMe
                                            ? const Color(0xFF1B5E20)
                                            : const Color(0xFF334155))
                                      : const Color(0xFF94A3B8),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),

                  // 4. Tie Breaker column
                  DataCell(
                    Center(
                      child: item.tieBreakerScore > 0
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFEF3C7),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: const Color(0xFFFDE68A),
                                  width: 0.8,
                                ),
                              ),
                              child: Text(
                                "+${item.tieBreakerScore} ${item.tieBreakerScore == 1 ? 'pt' : 'pts'}",
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: Color(0xFFB45309),
                                ),
                              ),
                            )
                          : const Text(
                              "-",
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF94A3B8),
                              ),
                            ),
                    ),
                  ),

                  // 5. Total Score column
                  DataCell(
                    Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: item.isMe
                              ? primaryGreen
                              : const Color(0xFF0F172A),
                          borderRadius: BorderRadius.circular(8),
                          boxShadow: item.isMe
                              ? [
                                  BoxShadow(
                                    color: primaryGreen.withValues(alpha: 0.3),
                                    blurRadius: 4,
                                    offset: const Offset(0, 1),
                                  ),
                                ]
                              : null,
                        ),
                        child: Text(
                          "${item.totalScore} ${item.totalScore == 1 ? 'PT' : 'PTS'}",
                          style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w900,
                            fontSize: 11.5,
                            letterSpacing: 0.3,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            }),
          ),
        ),
      ),
    );
  }

  // Row for Each Contestant in Finished Overall Tally
  Widget _buildFinishedTallyRow(
    _FinishedTallyRowData item,
    List<int> sortedLevels, {
    bool showTrophies = false,
  }) {
    Widget rankBadge;

    if (showTrophies && item.rank <= 3) {
      final String trophyAsset = item.rank == 1
          ? 'assets/trophies/gold_trophy_3d.jpg'
          : (item.rank == 2
                ? 'assets/trophies/silver_trophy_3d.jpg'
                : 'assets/trophies/bronze_trophy_3d.jpg');

      final Color rankColor = item.rank == 1
          ? const Color(0xFFF59E0B)
          : (item.rank == 2
                ? const Color(0xFF94A3B8)
                : const Color(0xFFD97706));

      rankBadge = Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: rankColor, width: 2),
              boxShadow: [
                BoxShadow(
                  color: rankColor.withValues(alpha: 0.35),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: ClipOval(
              child: Image.asset(
                trophyAsset,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Icon(
                  item.rank == 1
                      ? Icons.emoji_events_rounded
                      : Icons.military_tech_rounded,
                  size: 20,
                  color: rankColor,
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -2,
            right: -3,
            child: Container(
              width: 17,
              height: 17,
              decoration: BoxDecoration(
                color: rankColor,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.5),
              ),
              alignment: Alignment.center,
              child: Text(
                '${item.rank}',
                style: const TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1.0,
                ),
              ),
            ),
          ),
        ],
      );
    } else if (showTrophies && item.rank <= 10) {
      rankBadge = Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFF3B82F6), width: 1.8),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFF3B82F6).withValues(alpha: 0.25),
                  blurRadius: 5,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: ClipOval(
              child: Image.asset(
                'assets/trophies/top10_badge_3d.jpg',
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const Icon(
                  Icons.military_tech_rounded,
                  size: 20,
                  color: Color(0xFF3B82F6),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -2,
            right: -3,
            child: Container(
              width: 17,
              height: 17,
              decoration: BoxDecoration(
                color: const Color(0xFF3B82F6),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.5),
              ),
              alignment: Alignment.center,
              child: Text(
                '${item.rank}',
                style: const TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1.0,
                ),
              ),
            ),
          ),
        ],
      );
    } else {
      Color bg;
      Color border;
      Color textColor;

      if (item.rank == 1) {
        bg = const Color(0xFFFEF3C7);
        border = const Color(0xFFF59E0B);
        textColor = const Color(0xFFB45309);
      } else if (item.rank == 2) {
        bg = const Color(0xFFF1F5F9);
        border = const Color(0xFF94A3B8);
        textColor = const Color(0xFF475569);
      } else if (item.rank == 3) {
        bg = const Color(0xFFFFEDD5);
        border = const Color(0xFFD97706);
        textColor = const Color(0xFF9A3412);
      } else {
        bg = const Color(0xFFF8FAFC);
        border = const Color(0xFFCBD5E1);
        textColor = const Color(0xFF64748B);
      }

      rankBadge = Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
          border: Border.all(color: border, width: 1.8),
          boxShadow: item.rank <= 3
              ? [
                  BoxShadow(
                    color: border.withValues(alpha: 0.25),
                    blurRadius: 5,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        alignment: Alignment.center,
        child: Text(
          '${item.rank}',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w900,
            color: textColor,
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: item.isMe ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: item.isMe ? primaryGreen : const Color(0xFFE2E8F0),
          width: item.isMe ? 1.8 : 1.0,
        ),
        boxShadow: item.isMe
            ? [
                BoxShadow(
                  color: primaryGreen.withValues(alpha: 0.15),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Rank Badge with 3D Trophy
          rankBadge,
          const SizedBox(width: 12),

          // Name, Team, and Level Chips
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Name row with badges
                Row(
                  children: [
                    Icon(
                      item.isTeam ? Icons.groups_rounded : Icons.person_rounded,
                      size: 15,
                      color: item.isMe ? primaryGreen : const Color(0xFF64748B),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        item.name,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w800,
                          color: item.isMe
                              ? primaryGreen
                              : const Color(0xFF0F172A),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (item.isMe) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDCFCE7),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          "YOU",
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w900,
                            color: Color(0xFF16A34A),
                          ),
                        ),
                      ),
                    ],
                    if (item.isTeam) ...[
                      const SizedBox(width: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEDE9FE),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: const Text(
                          "TEAM",
                          style: TextStyle(
                            fontSize: 8.5,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF6D28D9),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),

                if (item.isTeam && item.teamMembers.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    "Members: ${item.teamMembers.join(', ')}",
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFF64748B),
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],

                const SizedBox(height: 6),

                // Level points breakdown chips
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  children: [
                    for (final lvl in sortedLevels) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: item.isMe
                              ? const Color(0xFFE8F5E9)
                              : const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: item.isMe
                                ? const Color(0xFFA5D6A7)
                                : const Color(0xFFE2E8F0),
                            width: 0.8,
                          ),
                        ),
                        child: Text(
                          (item.levelScores[lvl] ?? 0) == 0
                              ? "L$lvl: 0"
                              : "L$lvl: ${item.levelScores[lvl] ?? 0} ${(item.levelScores[lvl] ?? 0) == 1 ? 'pt' : 'pts'}",
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: item.isMe
                                ? const Color(0xFF1B5E20)
                                : const Color(0xFF334155),
                          ),
                        ),
                      ),
                    ],
                    if (item.tieBreakerScore > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF3C7),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: const Color(0xFFFDE68A),
                            width: 0.8,
                          ),
                        ),
                        child: Text(
                          "TB: +${item.tieBreakerScore} ${item.tieBreakerScore == 1 ? 'pt' : 'pts'}",
                          style: const TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFB45309),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),

          const SizedBox(width: 8),

          // Total Score Badge
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: item.isMe ? primaryGreen : const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(10),
              boxShadow: item.isMe
                  ? [
                      BoxShadow(
                        color: primaryGreen.withValues(alpha: 0.3),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : null,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  "${item.totalScore}",
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w900,
                    color: item.isMe ? Colors.white : const Color(0xFF0F172A),
                    height: 1.0,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  item.totalScore == 1 ? "PT" : "PTS",
                  style: TextStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.5,
                    color: item.isMe ? Colors.white70 : const Color(0xFF64748B),
                    height: 1.0,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // DISPOSE
  // ==========================================================

  @override
  void dispose() {
    PublishedWinnersTracker.unregisterActiveQuizScreen(widget.quizCode);
    WidgetsBinding.instance.removeObserver(this);
    ServerClockService.instance.removeSyncListener(_syncTimerFromEndsAt);
    RefreshBlocker.unblock();
    NetworkConnectionService.instance.removeReconnectListener(
      _handleNetworkReconnected,
    );
    _scheduledRevealTimer?.cancel();
    timer?.cancel();
    _contestantDecisionSubscription?.cancel();
    _sessionDeletionSubscription?.cancel();

    answerInputController.dispose();

    contestExplanationController.dispose();

    super.dispose();
  }
}

// ============================================================
// PARTIAL RANKING (CONTESTANT, VIEW ONLY)
//
// Shows rank, name and points only. There are no ELIMINATE or
// ANNOUNCE controls here. Those stay on the Quiz Master side.
// ============================================================

class PartialRankingScreen extends StatefulWidget {
  final String quizCode;
  final bool isFinal;

  const PartialRankingScreen({
    super.key,
    required this.quizCode,
    this.isFinal = false,
  });

  @override
  State<PartialRankingScreen> createState() => _PartialRankingScreenState();
}

class _PartialRankingScreenState extends State<PartialRankingScreen> {
  static const Color primaryGreen = Color(0xFF16A34A);
  bool _hasAutoNavigated = false;
  static const Color darkGreen = Color(0xFF166534);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color softGreen = Color(0xFFE8F7EC);
  static const Color borderGreen = Color(0xFFDCEFE1);
  static const Color textDark = Color(0xFF172033);

  @override
  void initState() {
    super.initState();
    PublishedWinnersTracker.registerActiveQuizScreen(widget.quizCode);
    CompetitorNavPersistence.savePage(
      widget.isFinal ? 'final_ranking' : 'partial_ranking',
      quizCode: widget.quizCode,
    );
  }

  @override
  void dispose() {
    PublishedWinnersTracker.unregisterActiveQuizScreen(widget.quizCode);
    super.dispose();
  }

  Future<void> _handleBack(BuildContext context) async {
    if (widget.isFinal) {
      await CompetitorNavPersistence.savePage('dashboard', clearQuiz: true);
    } else {
      await CompetitorNavPersistence.savePage(
        'quiz_screen',
        quizCode: widget.quizCode,
      );
    }
    if (!context.mounted) return;
    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    } else if (widget.isFinal) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => const CompetitorDashboard(initialPage: 'dashboard'),
        ),
        (route) => false,
      );
    } else {
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => QuizScreen(quizCode: widget.quizCode),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final quizCode = widget.quizCode;
    final isFinal = widget.isFinal;
    final myUid = FirebaseAuth.instance.currentUser?.uid;

    final session = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(quizCode);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _handleBack(context);
        }
      },
      child: TechCircuitBackground(
        baseColor: lightGreen,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back_rounded, color: primaryGreen),
              tooltip: 'Back',
              onPressed: () => _handleBack(context),
            ),
            leadingWidth: 44,
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            centerTitle: false,
            titleSpacing: 0,
            iconTheme: const IconThemeData(color: primaryGreen),
            title: Text(
              isFinal ? "Final Results" : "Partial Ranking",
              style: const TextStyle(
                color: textDark,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: session.snapshots(),
            builder: (context, sessSnap) {
              if (sessSnap.hasData && !sessSnap.data!.exists) {
                WidgetsBinding.instance.addPostFrameCallback((_) async {
                  await CompetitorNavPersistence.savePage(
                    'dashboard',
                    clearQuiz: true,
                  );
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('This quiz was deleted by the Admin.'),
                      backgroundColor: Colors.red,
                      duration: Duration(seconds: 4),
                    ),
                  );
                  Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(
                      builder: (_) =>
                          const CompetitorDashboard(initialPage: 'dashboard'),
                    ),
                    (route) => false,
                  );
                });
                return const Center(
                  child: CircularProgressIndicator(color: primaryGreen),
                );
              }

              final sessionData = sessSnap.data?.data();
              if (sessionData != null &&
                  sessionData['tieBreakerActive'] == true &&
                  sessionData['tieBreakerEnded'] != true &&
                  !_hasAutoNavigated) {
                final rawActiveUids =
                    sessionData['tieBreakerLiveActiveUids'] ??
                    sessionData['tieBreakerActiveUids'] ??
                    sessionData['tieBreakerContestantUids'];
                final Set<String> resolvedTieUids = <String>{
                  if (sessionData['tieBreakerResolvedRanks'] is Map)
                    ...(sessionData['tieBreakerResolvedRanks'] as Map)
                        .keys
                        .map((e) => e.toString().trim()),
                  if (sessionData['tieBreakerLiveResolvedRanks'] is Map)
                    ...(sessionData['tieBreakerLiveResolvedRanks'] as Map)
                        .keys
                        .map((e) => e.toString().trim()),
                };
                final isTiedContestant =
                    myUid != null &&
                    !resolvedTieUids.contains(myUid) &&
                    rawActiveUids is List &&
                    rawActiveUids.map((e) => e.toString().trim()).contains(myUid);
                if (isTiedContestant) {
                  _hasAutoNavigated = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && Navigator.canPop(context)) {
                      Navigator.pop(context);
                    }
                  });
                }
              }

              final sessionStatus =
                  sessionData?['status']?.toString().toLowerCase().trim() ?? '';
              final bool isActuallyFinal =
                  isFinal ||
                  sessionStatus == 'finished' ||
                  sessionStatus == 'completed';
              final bool isPublishedWinners =
                  sessionData?['publishedWinners'] == true;
              if (isPublishedWinners && !_hasAutoNavigated) {
                _hasAutoNavigated = true;
                CompetitorNavPersistence.savePage(
                  'quiz_screen',
                  quizCode: quizCode,
                );
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
                    MaterialPageRoute(
                      builder: (_) => QuizScreen(quizCode: quizCode),
                    ),
                    (route) => route.isFirst,
                  );
                });
              }
              final officialRanks = isPublishedWinners
                  ? (sessionData?['officialFinalRanks'] ??
                        sessionData?['officialRanks'])
                  : sessionData?['officialRanks'];

              return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: session.collection('scores').snapshots(),
                builder: (context, scoreSnap) {
                  if (!scoreSnap.hasData && !scoreSnap.hasError) {
                    return const Center(
                      child: CircularProgressIndicator(color: primaryGreen),
                    );
                  }

                  // Approved contestants are used only to also list people who
                  // have 0 points (no score document yet). If it cannot be read,
                  // the ranking still works using the scores only.
                  return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: session.collection('join_requests').snapshots(),
                    builder: (context, contestantSnap) {
                      final scoreDocs = scoreSnap.data?.docs ?? [];
                      final contestants = contestantSnap.hasError
                          ? <QueryDocumentSnapshot<Map<String, dynamic>>>[]
                          : (contestantSnap.data?.docs ?? []);

                      final scoreById = <String, Map<String, dynamic>>{
                        for (final s in scoreDocs) s.id: s.data(),
                      };
                      final contestantById = <String, Map<String, dynamic>>{
                        for (final c in contestants) c.id: c.data(),
                      };
                      final allUids = <String>{
                        ...scoreById.keys,
                        ...contestantById.keys,
                      };

                      final rows = <Map<String, dynamic>>[];

                      for (final uid in allUids) {
                        final sData =
                            scoreById[uid] ?? const <String, dynamic>{};
                        final cData =
                            contestantById[uid] ?? const <String, dynamic>{};

                        final status =
                            (cData['status'] ?? sData['status'] ?? '')
                                .toString()
                                .trim()
                                .toLowerCase();
                        if (status == 'left' ||
                            status == 'rejected' ||
                            status == 'declined' ||
                            status == 'pending') {
                          continue;
                        }

                        final rawR =
                            sData['rank'] ??
                            sData['levelRank'] ??
                            sData['currentRank'] ??
                            sData['rankAtProceed'] ??
                            cData['rank'] ??
                            cData['levelRank'] ??
                            cData['currentRank'] ??
                            cData['rankAtProceed'];
                        int? assignedR = rawR is num
                            ? rawR.toInt()
                            : int.tryParse(rawR?.toString() ?? '');
                        if (officialRanks is Map &&
                            officialRanks.containsKey(uid)) {
                          final offR = officialRanks[uid];
                          final parsed = offR is num
                              ? offR.toInt()
                              : int.tryParse(offR?.toString() ?? '');
                          if (parsed != null && parsed > 0) assignedR = parsed;
                        }

                        final rawTime =
                            sData['updatedAt'] ??
                            sData['answeredAt'] ??
                            sData['lastAnsweredAt'];
                        final int timeVal = rawTime is Timestamp
                            ? rawTime.millisecondsSinceEpoch
                            : (rawTime is num ? rawTime.toInt() : 0);

                        final rawMembers =
                            cData['teamMembers'] ??
                            cData['members'] ??
                            sData['teamMembers'] ??
                            sData['members'];
                        final List<String> membersList = [];
                        if (rawMembers is List) {
                          for (final m in rawMembers) {
                            final s = m is Map
                                ? (m['name'] ??
                                          m['displayName'] ??
                                          m['fullName'] ??
                                          '')
                                      .toString()
                                      .trim()
                                : m.toString().trim();
                            if (s.isNotEmpty && !membersList.contains(s)) {
                              membersList.add(s);
                            }
                          }
                        }

                        final rawTeam =
                            (cData['teamName'] ?? sData['teamName'] ?? '')
                                .toString()
                                .trim();
                        final cType =
                            (cData['contestantType'] ??
                                    sData['contestantType'] ??
                                    '')
                                .toString()
                                .trim()
                                .toLowerCase();
                        final bool isTeam =
                            cType == 'team' ||
                            cData['isTeam'] == true ||
                            sData['isTeam'] == true ||
                            rawTeam.isNotEmpty ||
                            membersList.isNotEmpty;

                        final personalName =
                            (cData['realName'] ??
                                    cData['fullName'] ??
                                    sData['fullName'] ??
                                    cData['displayName'] ??
                                    cData['name'] ??
                                    sData['name'] ??
                                    cData['email'] ??
                                    uid)
                                .toString()
                                .trim();

                        final teamName = rawTeam.isNotEmpty
                            ? rawTeam
                            : (isTeam && membersList.isNotEmpty
                                  ? (rawTeam.isNotEmpty
                                        ? rawTeam
                                        : personalName)
                                  : '');

                        final displayName = isTeam
                            ? (teamName.isNotEmpty ? teamName : personalName)
                            : personalName;

                        final isElim =
                            sData['eliminated'] == true ||
                            sData['isEliminated'] == true ||
                            sData['status']?.toString().toLowerCase() ==
                                'eliminated' ||
                            cData['eliminated'] == true ||
                            cData['isEliminated'] == true ||
                            cData['contestantDecision']
                                    ?.toString()
                                    .toLowerCase() ==
                                'eliminated' ||
                            cData['status']?.toString().toLowerCase() ==
                                'eliminated';

                        final int tbScore =
                            int.tryParse(
                              (sData['tieBreakerScore'] ??
                                          sData['tie_breaker_score'] ??
                                          cData['tieBreakerScore'] ??
                                          cData['tie_breaker_score'])
                                      ?.toString() ??
                                  '',
                            ) ??
                            0;
                        int lvlSum = 0;
                        if (sData['scoredQuestions'] is Map) {
                          (sData['scoredQuestions'] as Map).forEach((k, v) {
                            if (k.toString().startsWith('lvl_')) {
                              lvlSum += int.tryParse(v.toString()) ?? 0;
                            }
                          });
                        }
                        final int? regScore = int.tryParse(
                          (sData['regularScore'] ?? cData['regularScore'])
                                  ?.toString() ??
                              '',
                        );
                        final int rawScore =
                            int.tryParse(
                              (sData['score'] ??
                                          sData['totalScore'] ??
                                          cData['score'] ??
                                          cData['finalScore'])
                                      ?.toString() ??
                                  '',
                            ) ??
                            0;
                        final int resolvedRegular = lvlSum > 0
                            ? lvlSum
                            : (regScore ?? (rawScore - tbScore).clamp(0, rawScore));
                        final int effectiveScore = resolvedRegular + tbScore;
                        final List<int> history =
                            CanonicalRankingService.parseHistory(
                              sData['tieBreakerHistory'],
                              fallbackTieBreakerScore: tbScore,
                              fallbackWonTieBreaker:
                                  sData['tieBreakerWon'] == true,
                            );
                        rows.add({
                          'uid': uid,
                          'name': displayName,
                          'personalName': personalName,
                          'team': isTeam ? teamName : '',
                          'isTeam': isTeam,
                          'members': membersList,
                          'regularScore': resolvedRegular,
                          'score': effectiveScore,
                          'tieBreakerScore': tbScore,
                          'tieBreakerHistory': history,
                          'tieBreakerManualAward':
                              sData['tieBreakerManualAward'] == true,
                          'rank': assignedR,
                          'time': timeVal,
                          'eliminated': isElim,
                        });
                      }

                      final sessionHistories =
                          CanonicalRankingService.parseSessionHistories(
                        sessionData?['tieBreakerHistories'],
                      );
                      final parsedOfficialRanks =
                          CanonicalRankingService.parseOfficialRanks(
                        officialRanks,
                      );
                      final sharedBrackets =
                          CanonicalRankingService.parseSharedBrackets(
                        sessionData?['sharedTieBrackets'],
                      );
                      final canonicalResults =
                          CanonicalRankingService.computeRankings(
                        rows.map((r) {
                          final u = r['uid'] as String;
                          return CanonicalRankInput(
                            uid: u,
                            name: r['name'] as String,
                            regularScore: r['regularScore'] as int,
                            tieBreakerScore: r['tieBreakerScore'] as int,
                            tieBreakerHistory: sessionHistories[u] ??
                                (r['tieBreakerHistory'] as List<int>),
                            tieBreakerManualAward:
                                r['tieBreakerManualAward'] == true,
                            isEliminated: r['eliminated'] == true,
                          );
                        }).toList(),
                        officialFinalRanks: parsedOfficialRanks,
                        sharedTieBrackets: sharedBrackets,
                      );
                      final rankByUid = <String, int>{
                        for (final cr in canonicalResults) cr.uid: cr.rank,
                      };
                      final indexByUid = <String, int>{
                        for (int idx = 0; idx < canonicalResults.length; idx++)
                          canonicalResults[idx].uid: idx,
                      };

                      rows.sort((a, b) {
                        final ia = indexByUid[a['uid']] ?? 999999;
                        final ib = indexByUid[b['uid']] ?? 999999;
                        if (ia != ib) return ia.compareTo(ib);
                        return (a['name'] as String).compareTo(
                          b['name'] as String,
                        );
                      });

                      final ranks = <int>[
                        for (int i = 0; i < rows.length; i++)
                          rankByUid[rows[i]['uid']] ?? (i + 1),
                      ];

                      final myIndex = rows.indexWhere((r) => r['uid'] == myUid);
                      final myRow = myIndex >= 0 ? rows[myIndex] : null;
                      final myRank = myIndex >= 0 ? ranks[myIndex] : null;
                      final isMyEliminated =
                          myIndex >= 0 && rows[myIndex]['eliminated'] == true;

                      return SafeArea(
                        child: Column(
                          children: [
                            Expanded(
                              child: ListView(
                                padding: const EdgeInsets.all(18),
                                children: [
                                  if (isActuallyFinal && myRank != null) ...[
                                    Container(
                                      width: double.infinity,
                                      margin: const EdgeInsets.only(bottom: 16),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 20,
                                        vertical: 20,
                                      ),
                                      decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                          colors: isMyEliminated
                                              ? [
                                                  const Color(0xFFF1F5F9),
                                                  const Color(0xFFE2E8F0),
                                                ]
                                              : (myRank == 1
                                                    ? [
                                                        const Color(0xFFFEF3C7),
                                                        const Color(0xFFFDE68A),
                                                      ]
                                                    : (myRank == 2
                                                          ? [
                                                              const Color(
                                                                0xFFF1F5F9,
                                                              ),
                                                              const Color(
                                                                0xFFE2E8F0,
                                                              ),
                                                            ]
                                                          : (myRank == 3
                                                                ? [
                                                                    const Color(
                                                                      0xFFFFEDD5,
                                                                    ),
                                                                    const Color(
                                                                      0xFFFED7AA,
                                                                    ),
                                                                  ]
                                                                : [
                                                                    const Color(
                                                                      0xFFDCFCE7,
                                                                    ),
                                                                    const Color(
                                                                      0xFFBBF7D0,
                                                                    ),
                                                                  ]))),
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                        ),
                                        borderRadius: BorderRadius.circular(22),
                                        border: Border.all(
                                          color: isMyEliminated
                                              ? Colors.grey.shade400
                                              : (myRank == 1
                                                    ? const Color(0xFFF59E0B)
                                                    : (myRank == 2
                                                          ? const Color(
                                                              0xFF94A3B8,
                                                            )
                                                          : (myRank == 3
                                                                ? const Color(
                                                                    0xFFF97316,
                                                                  )
                                                                : const Color(
                                                                    0xFF86EFAC,
                                                                  )))),
                                          width: 2.0,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color:
                                                (myRank == 1
                                                        ? const Color(
                                                            0xFFF59E0B,
                                                          )
                                                        : primaryGreen)
                                                    .withValues(alpha: 0.16),
                                            blurRadius: 16,
                                            offset: const Offset(0, 6),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        children: [
                                          Container(
                                            width: 70,
                                            height: 70,
                                            decoration: BoxDecoration(
                                              color: Colors.white,
                                              shape: BoxShape.circle,
                                              border: Border.all(
                                                color: isMyEliminated
                                                    ? Colors.grey.shade400
                                                    : (myRank == 1
                                                          ? const Color(
                                                              0xFFF59E0B,
                                                            )
                                                          : (myRank == 2
                                                                ? const Color(
                                                                    0xFF94A3B8,
                                                                  )
                                                                : (myRank == 3
                                                                      ? const Color(
                                                                          0xFFF97316,
                                                                        )
                                                                      : primaryGreen))),
                                                width: 2.5,
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black
                                                      .withValues(alpha: 0.08),
                                                  blurRadius: 10,
                                                  offset: const Offset(0, 3),
                                                ),
                                              ],
                                            ),
                                            child: Center(
                                              child: Icon(
                                                isMyEliminated
                                                    ? Icons
                                                          .sentiment_neutral_rounded
                                                    : (myRank == 1
                                                          ? Icons
                                                                .emoji_events_rounded
                                                          : (myRank == 2 ||
                                                                    myRank == 3
                                                                ? Icons
                                                                      .military_tech_rounded
                                                                : Icons
                                                                      .stars_rounded)),
                                                size: 40,
                                                color: isMyEliminated
                                                    ? Colors.grey.shade600
                                                    : (myRank == 1
                                                          ? const Color(
                                                              0xFFD97706,
                                                            )
                                                          : (myRank == 2
                                                                ? const Color(
                                                                    0xFF475569,
                                                                  )
                                                                : (myRank == 3
                                                                      ? const Color(
                                                                          0xFFC2410C,
                                                                        )
                                                                      : primaryGreen))),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(height: 12),
                                          Text(
                                            isMyEliminated
                                                ? "QUIZ COMPLETED"
                                                : (myRank <= 3
                                                      ? "CONGRATULATIONS!"
                                                      : "GREAT EFFORT!"),
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              color: isMyEliminated
                                                  ? Colors.grey.shade800
                                                  : (myRank == 1
                                                        ? const Color(
                                                            0xFF78350F,
                                                          )
                                                        : (myRank == 2
                                                              ? const Color(
                                                                  0xFF1E293B,
                                                                )
                                                              : (myRank == 3
                                                                    ? const Color(
                                                                        0xFF7C2D12,
                                                                      )
                                                                    : darkGreen))),
                                              fontSize: 24,
                                              fontWeight: FontWeight.w900,
                                              letterSpacing: 0.5,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 16,
                                              vertical: 6,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.white,
                                              borderRadius:
                                                  BorderRadius.circular(20),
                                              border: Border.all(
                                                color: isMyEliminated
                                                    ? Colors.grey.shade400
                                                    : (myRank == 1
                                                          ? const Color(
                                                              0xFFF59E0B,
                                                            )
                                                          : (myRank == 2
                                                                ? const Color(
                                                                    0xFF94A3B8,
                                                                  )
                                                                : (myRank == 3
                                                                      ? const Color(
                                                                          0xFFF97316,
                                                                        )
                                                                      : primaryGreen))),
                                                width: 1.5,
                                              ),
                                            ),
                                            child: Text(
                                              isMyEliminated
                                                  ? "CONTESTANT"
                                                  : (myRank == 1
                                                        ? "YOU ARE RANK 1 • CHAMPION 🏆"
                                                        : (myRank == 2
                                                              ? "YOU ARE RANK 2 • 1ST RUNNER-UP 🥈"
                                                              : (myRank == 3
                                                                    ? "YOU ARE RANK 3 • 2ND RUNNER-UP 🥉"
                                                                    : "YOU ARE RANK $myRank 🎖️"))),
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                color: isMyEliminated
                                                    ? Colors.grey.shade700
                                                    : (myRank == 1
                                                          ? const Color(
                                                              0xFF92400E,
                                                            )
                                                          : (myRank == 2
                                                                ? const Color(
                                                                    0xFF1E293B,
                                                                  )
                                                                : (myRank == 3
                                                                      ? const Color(
                                                                          0xFF9A3412,
                                                                        )
                                                                      : darkGreen))),
                                                fontSize: 14,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: 0.5,
                                              ),
                                            ),
                                          ),
                                          if (myRow != null) ...[
                                            const SizedBox(height: 8),
                                            Text(
                                              "Final Score: ${(myRow['score'] as num?)?.toInt() == 0 ? '0' : "${myRow['score']} ${(myRow['score'] as num?)?.toInt() == 1 ? 'pt' : 'pts'}"}",
                                              style: TextStyle(
                                                color: Colors.black.withValues(
                                                  alpha: 0.7,
                                                ),
                                                fontSize: 13,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            if (((myRow['tieBreakerScore'] as num?)
                                                        ?.toInt() ??
                                                    0) >
                                                0) ...[
                                              const SizedBox(height: 4),
                                              Text(
                                                "⚡ Includes +${myRow['tieBreakerScore']} Tie Breaker ${((myRow['tieBreakerScore'] as num?)?.toInt() ?? 0) == 1 ? 'pt' : 'pts'}",
                                                style: const TextStyle(
                                                  color: Color(0xFFB45309),
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.w800,
                                                ),
                                              ),
                                            ],
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                  if (isActuallyFinal) ...[
                                    Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.all(18),
                                      decoration: BoxDecoration(
                                        gradient: const LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: [
                                            Color(0xFF064E25),
                                            Color(0xFF07883D),
                                          ],
                                        ),
                                        borderRadius: BorderRadius.circular(22),
                                        boxShadow: [
                                          BoxShadow(
                                            color: primaryGreen.withValues(
                                              alpha: 0.22,
                                            ),
                                            blurRadius: 16,
                                            offset: const Offset(0, 6),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Container(
                                                width: 42,
                                                height: 42,
                                                decoration: BoxDecoration(
                                                  color: Colors.amber
                                                      .withValues(alpha: 0.18),
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                    color:
                                                        Colors.amber.shade300,
                                                  ),
                                                ),
                                                child: const Icon(
                                                  Icons.emoji_events_rounded,
                                                  color: Colors.amber,
                                                  size: 26,
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              const Expanded(
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      "OFFICIAL WINNERS PODIUM",
                                                      style: TextStyle(
                                                        color: Colors.white,
                                                        fontSize: 16,
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        letterSpacing: 0.6,
                                                      ),
                                                    ),
                                                    SizedBox(height: 2),
                                                    Text(
                                                      "Congratulations to our top performers!",
                                                      style: TextStyle(
                                                        color: Colors.white70,
                                                        fontSize: 12,
                                                        fontWeight:
                                                            FontWeight.w500,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 16),
                                          if (rows.isEmpty)
                                            const Padding(
                                              padding: EdgeInsets.symmetric(
                                                vertical: 20,
                                              ),
                                              child: Center(
                                                child: Text(
                                                  "No scores yet.",
                                                  style: TextStyle(
                                                    color: Colors.white70,
                                                  ),
                                                ),
                                              ),
                                            )
                                          else
                                            ...List.generate(rows.length, (i) {
                                              final row = rows[i];
                                              final rank = ranks[i];
                                              final isMe = row['uid'] == myUid;
                                              final eliminated =
                                                  row['eliminated'] == true;

                                              final String titleLabel =
                                                  eliminated
                                                  ? 'ELIMINATED'
                                                  : rank == 1
                                                  ? 'CHAMPION • RANK 1'
                                                  : rank == 2
                                                  ? '1ST RUNNER-UP • RANK 2'
                                                  : rank == 3
                                                  ? '2ND RUNNER-UP • RANK 3'
                                                  : 'FINALIST • RANK $rank';

                                              final Color badgeColor =
                                                  eliminated
                                                  ? Colors.grey.shade600
                                                  : rank == 1
                                                  ? Colors.amber.shade600
                                                  : rank == 2
                                                  ? Colors.blueGrey.shade300
                                                  : rank == 3
                                                  ? Colors.orange.shade400
                                                  : Colors.white24;

                                              return Container(
                                                width: double.infinity,
                                                margin: const EdgeInsets.only(
                                                  bottom: 10,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 14,
                                                      vertical: 13,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: Colors.white
                                                      .withValues(
                                                        alpha: rank == 1
                                                            ? 0.20
                                                            : 0.12,
                                                      ),
                                                  borderRadius:
                                                      BorderRadius.circular(16),
                                                  border: Border.all(
                                                    color: rank == 1
                                                        ? Colors.amber.shade300
                                                        : isMe
                                                        ? Colors
                                                              .greenAccent
                                                              .shade200
                                                        : Colors.white24,
                                                    width: (rank == 1 || isMe)
                                                        ? 1.6
                                                        : 1.0,
                                                  ),
                                                ),
                                                child: Row(
                                                  children: [
                                                    if (eliminated)
                                                      Container(
                                                        width: 42,
                                                        height: 42,
                                                        decoration:
                                                            BoxDecoration(
                                                              color: Colors
                                                                  .grey
                                                                  .shade600,
                                                              shape: BoxShape
                                                                  .circle,
                                                            ),
                                                        child: const Center(
                                                          child: Icon(
                                                            Icons.close_rounded,
                                                            color: Colors.white,
                                                            size: 20,
                                                          ),
                                                        ),
                                                      )
                                                    else if (rank <= 10)
                                                      TechRankLeaderboardIcon(
                                                        rank: rank,
                                                        size: 34,
                                                      )
                                                    else
                                                      Container(
                                                        width: 42,
                                                        height: 42,
                                                        decoration:
                                                            BoxDecoration(
                                                              color: badgeColor,
                                                              shape: BoxShape
                                                                  .circle,
                                                            ),
                                                        child: Center(
                                                          child: Text(
                                                            '#$rank',
                                                            style:
                                                                const TextStyle(
                                                                  color: Colors
                                                                      .white,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w900,
                                                                  fontSize: 15,
                                                                ),
                                                          ),
                                                        ),
                                                      ),
                                                    const SizedBox(width: 12),
                                                    Expanded(
                                                      child: Column(
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .start,
                                                        children: [
                                                          Row(
                                                            children: [
                                                              if (!eliminated &&
                                                                  rank <=
                                                                      3) ...[
                                                                Icon(
                                                                  Icons
                                                                      .workspace_premium_rounded,
                                                                  size: 14,
                                                                  color:
                                                                      rank == 1
                                                                      ? Colors
                                                                            .amber
                                                                            .shade300
                                                                      : Colors
                                                                            .white70,
                                                                ),
                                                                const SizedBox(
                                                                  width: 4,
                                                                ),
                                                              ],
                                                              Flexible(
                                                                child: Text(
                                                                  titleLabel,
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style: TextStyle(
                                                                    color:
                                                                        rank ==
                                                                            1
                                                                        ? Colors
                                                                              .amber
                                                                              .shade300
                                                                        : Colors
                                                                              .white70,
                                                                    fontSize:
                                                                        10,
                                                                    fontWeight:
                                                                        FontWeight
                                                                            .w800,
                                                                    letterSpacing:
                                                                        0.5,
                                                                  ),
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                          const SizedBox(
                                                            height: 3,
                                                          ),
                                                          Text(
                                                            isMe
                                                                ? '${row['name']} (You)'
                                                                : row['name']
                                                                      as String,
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style:
                                                                const TextStyle(
                                                                  color: Colors
                                                                      .white,
                                                                  fontSize: 16,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .bold,
                                                                ),
                                                          ),
                                                          if (row['isTeam'] ==
                                                                  true &&
                                                              (row['members']
                                                                          as List<
                                                                            String
                                                                          >?)
                                                                      ?.isNotEmpty ==
                                                                  true) ...[
                                                            Padding(
                                                              padding:
                                                                  const EdgeInsets.only(
                                                                    top: 2,
                                                                  ),
                                                              child: Text(
                                                                'Members: ${(row['members'] as List<String>).join(', ')}',
                                                                maxLines: 2,
                                                                overflow:
                                                                    TextOverflow
                                                                        .ellipsis,
                                                                style: const TextStyle(
                                                                  color: Colors
                                                                      .white70,
                                                                  fontSize: 11,
                                                                ),
                                                              ),
                                                            ),
                                                          ],
                                                        ],
                                                      ),
                                                    ),
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 11,
                                                            vertical: 6,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color: rank == 1
                                                            ? Colors
                                                                  .amber
                                                                  .shade400
                                                            : Colors.white
                                                                  .withValues(
                                                                    alpha: 0.16,
                                                                  ),
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              20,
                                                            ),
                                                      ),
                                                      child: Column(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        crossAxisAlignment:
                                                            CrossAxisAlignment
                                                                .end,
                                                        children: [
                                                          Text(
                                                            (row['score']
                                                                            as num?)
                                                                        ?.toInt() ==
                                                                    0
                                                                ? '0'
                                                                : '${row['score']} ${(row['score'] as num?)?.toInt() == 1 ? 'pt' : 'pts'}',
                                                            style: TextStyle(
                                                              color: rank == 1
                                                                  ? const Color(
                                                                      0xFF173426,
                                                                    )
                                                                  : Colors
                                                                        .white,
                                                              fontSize: 14,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w900,
                                                            ),
                                                          ),
                                                          if (((row['tieBreakerScore']
                                                                          as num?)
                                                                      ?.toInt() ??
                                                                  0) >
                                                              0)
                                                            Text(
                                                              '⚡ +${row['tieBreakerScore']} TB',
                                                              style: TextStyle(
                                                                color: rank == 1
                                                                    ? const Color(
                                                                        0xFF78350F,
                                                                      )
                                                                    : Colors
                                                                          .amber
                                                                          .shade200,
                                                                fontSize: 9.5,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w800,
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              );
                                            }),
                                        ],
                                      ),
                                    ),
                                  ] else ...[
                                    if (rows.isEmpty)
                                      const Padding(
                                        padding: EdgeInsets.symmetric(
                                          vertical: 30,
                                        ),
                                        child: Center(
                                          child: Text(
                                            "No scores yet.",
                                            style: TextStyle(
                                              color: Colors.grey,
                                            ),
                                          ),
                                        ),
                                      )
                                    else
                                      ...List.generate(rows.length, (i) {
                                        final row = rows[i];
                                        final rank = ranks[i];
                                        final isMe = row['uid'] == myUid;
                                        final eliminated =
                                            row['eliminated'] == true;

                                        Color rankBadgeColor;
                                        Color rankBorderColor;
                                        Color rankTextColor;

                                        if (eliminated) {
                                          rankBadgeColor = const Color(
                                            0xFFFEE2E2,
                                          );
                                          rankBorderColor = const Color(
                                            0xFFEF4444,
                                          );
                                          rankTextColor = const Color(
                                            0xFFB91C1C,
                                          );
                                        } else if (rank == 1) {
                                          rankBadgeColor = const Color(
                                            0xFFFEF3C7,
                                          );
                                          rankBorderColor = const Color(
                                            0xFFF59E0B,
                                          );
                                          rankTextColor = const Color(
                                            0xFFB45309,
                                          );
                                        } else if (rank == 2) {
                                          rankBadgeColor = const Color(
                                            0xFFF1F5F9,
                                          );
                                          rankBorderColor = const Color(
                                            0xFF94A3B8,
                                          );
                                          rankTextColor = const Color(
                                            0xFF334155,
                                          );
                                        } else if (rank == 3) {
                                          rankBadgeColor = const Color(
                                            0xFFFFEDD5,
                                          );
                                          rankBorderColor = const Color(
                                            0xFFF97316,
                                          );
                                          rankTextColor = const Color(
                                            0xFFC2410C,
                                          );
                                        } else {
                                          rankBadgeColor = const Color(
                                            0xFFDCFCE7,
                                          );
                                          rankBorderColor = primaryGreen;
                                          rankTextColor = darkGreen;
                                        }

                                        return Container(
                                          margin: const EdgeInsets.only(
                                            bottom: 10,
                                          ),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 12,
                                          ),
                                          decoration: BoxDecoration(
                                            color: eliminated
                                                ? const Color(0xFFFDF2F2)
                                                : (isMe
                                                      ? softGreen
                                                      : Colors.white),
                                            borderRadius: BorderRadius.circular(
                                              16,
                                            ),
                                            border: Border.all(
                                              color: eliminated
                                                  ? Colors.red.shade300
                                                  : (isMe
                                                        ? primaryGreen
                                                        : borderGreen),
                                              width: isMe ? 1.8 : 1.2,
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              if (eliminated)
                                                Container(
                                                  width: 34,
                                                  height: 34,
                                                  decoration: BoxDecoration(
                                                    color: Colors.red.shade50,
                                                    shape: BoxShape.circle,
                                                    border: Border.all(
                                                      color:
                                                          Colors.red.shade300,
                                                      width: 1.5,
                                                    ),
                                                  ),
                                                  child: Center(
                                                    child: Icon(
                                                      Icons.close_rounded,
                                                      color:
                                                          Colors.red.shade700,
                                                      size: 19,
                                                    ),
                                                  ),
                                                )
                                              else if (rank <= 10)
                                                TechRankLeaderboardIcon(
                                                  rank: rank,
                                                  size: 32,
                                                )
                                              else
                                                Container(
                                                  width: 40,
                                                  height: 40,
                                                  alignment: Alignment.center,
                                                  decoration: BoxDecoration(
                                                    color: primaryGreen,
                                                    shape: BoxShape.circle,
                                                    border: Border.all(
                                                      color: const Color(
                                                        0xFF86EFAC,
                                                      ),
                                                      width: 1.5,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    '$rank',
                                                    style: const TextStyle(
                                                      color: Colors.white,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      fontSize: 15,
                                                    ),
                                                  ),
                                                ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Row(
                                                      children: [
                                                        Container(
                                                          margin:
                                                              const EdgeInsets.only(
                                                                bottom: 3,
                                                              ),
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                                vertical: 1.5,
                                                              ),
                                                          decoration: BoxDecoration(
                                                            color:
                                                                rankBadgeColor,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  4,
                                                                ),
                                                            border: Border.all(
                                                              color:
                                                                  rankBorderColor
                                                                      .withValues(
                                                                        alpha:
                                                                            0.5,
                                                                      ),
                                                              width: 0.8,
                                                            ),
                                                          ),
                                                          child: Row(
                                                            mainAxisSize:
                                                                MainAxisSize
                                                                    .min,
                                                            children: [
                                                              if (eliminated) ...[
                                                                Icon(
                                                                  Icons
                                                                      .cancel_rounded,
                                                                  size: 11,
                                                                  color:
                                                                      rankTextColor,
                                                                ),
                                                                const SizedBox(
                                                                  width: 3,
                                                                ),
                                                              ],
                                                              Text(
                                                                eliminated
                                                                    ? 'ELIMINATED'
                                                                    : (rank == 1
                                                                          ? '🏆 RANK 1 • 1ST'
                                                                          : (rank == 2
                                                                                ? '🥈 RANK 2 • 2ND'
                                                                                : (rank == 3
                                                                                      ? '🥉 RANK 3 • 3RD'
                                                                                      : 'RANK $rank'))),
                                                                style: TextStyle(
                                                                  color:
                                                                      rankTextColor,
                                                                  fontSize: 9.5,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .w800,
                                                                  letterSpacing:
                                                                      0.3,
                                                                ),
                                                              ),
                                                            ],
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                    Text(
                                                      isMe
                                                          ? '${row['name']} (You)'
                                                          : row['name']
                                                                as String,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        color: eliminated
                                                            ? Colors
                                                                  .red
                                                                  .shade900
                                                            : textDark,
                                                        fontWeight:
                                                            FontWeight.bold,
                                                        fontSize: 15,
                                                      ),
                                                    ),
                                                    if (row['isTeam'] == true &&
                                                        (row['members']
                                                                    as List<
                                                                      String
                                                                    >?)
                                                                ?.isNotEmpty ==
                                                            true) ...[
                                                      Padding(
                                                        padding:
                                                            const EdgeInsets.only(
                                                              top: 2,
                                                            ),
                                                        child: Text(
                                                          'Members: ${(row['members'] as List<String>).join(', ')}',
                                                          maxLines: 2,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            color: eliminated
                                                                ? Colors
                                                                      .grey
                                                                      .shade600
                                                                : const Color(
                                                                    0xFF5B7A9C,
                                                                  ),
                                                            fontSize: 11,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                              Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.end,
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Text(
                                                    (row['score'] as num?)
                                                                ?.toInt() ==
                                                            0
                                                        ? '0'
                                                        : '${row['score']} ${(row['score'] as num?)?.toInt() == 1 ? 'pt' : 'pts'}',
                                                    style: TextStyle(
                                                      color: eliminated
                                                          ? Colors.red.shade700
                                                          : darkGreen,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      fontSize: 16,
                                                    ),
                                                  ),
                                                  if (((row['tieBreakerScore']
                                                                  as num?)
                                                              ?.toInt() ??
                                                          0) >
                                                      0)
                                                    Text(
                                                      '⚡ +${row['tieBreakerScore']} TB',
                                                      style: const TextStyle(
                                                        color: Color(
                                                          0xFFD97706,
                                                        ),
                                                        fontSize: 10,
                                                        fontWeight:
                                                            FontWeight.w800,
                                                      ),
                                                    ),
                                                  if (eliminated) ...[
                                                    const SizedBox(height: 2),
                                                    Container(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 5,
                                                            vertical: 1.5,
                                                          ),
                                                      decoration: BoxDecoration(
                                                        color:
                                                            Colors.red.shade100,
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              4,
                                                            ),
                                                        border: Border.all(
                                                          color: Colors
                                                              .red
                                                              .shade200,
                                                          width: 0.8,
                                                        ),
                                                      ),
                                                      child: Text(
                                                        'Eliminated',
                                                        style: TextStyle(
                                                          color: Colors
                                                              .red
                                                              .shade800,
                                                          fontSize: 9,
                                                          fontWeight:
                                                              FontWeight.w800,
                                                        ),
                                                      ),
                                                    ),
                                                  ],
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
                          ],
                        ),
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
}

class _FinishedTallyRowData {
  final String uid;
  final String name;
  final bool isTeam;
  final List<String> teamMembers;
  final Map<int, int> levelScores;
  final int tieBreakerScore;
  final List<int> tieBreakerHistory;
  final int totalScore;
  final int? explicitRank;
  final bool isMe;
  int rank = 1;

  int get regularScore {
    if (levelScores.isNotEmpty) {
      return levelScores.values.fold<int>(0, (acc, v) => acc + v);
    }
    return (totalScore - tieBreakerScore).clamp(0, totalScore);
  }

  _FinishedTallyRowData({
    required this.uid,
    required this.name,
    required this.isTeam,
    required this.teamMembers,
    required this.levelScores,
    required this.tieBreakerScore,
    this.tieBreakerHistory = const [],
    required this.totalScore,
    this.explicitRank,
    this.isMe = false,
  });
}
