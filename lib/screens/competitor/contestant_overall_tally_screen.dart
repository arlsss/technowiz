import 'dart:async';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'technowiz_theme.dart';
import 'quiz_screen.dart';
import 'competitor_dashboard.dart';
import 'published_winners_dialog.dart';
import '../../navigation_persistence.dart';
import '../../services/canonical_ranking_service.dart';

class ContestantOverallTallyScreen extends StatefulWidget {
  final String quizCode;
  final int? currentLevel;
  final bool fromTieBreakerEnd;
  final bool fromDashboard;
  final bool showBackButton;

  const ContestantOverallTallyScreen({
    super.key,
    required this.quizCode,
    this.currentLevel,
    this.fromTieBreakerEnd = false,
    this.fromDashboard = false,
    this.showBackButton = false,
  });

  @override
  State<ContestantOverallTallyScreen> createState() =>
      _ContestantOverallTallyScreenState();
}

class _ContestantOverallTallyScreenState
    extends State<ContestantOverallTallyScreen> {
  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color darkGreen = Color(0xFF14532D);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color textDark = Color(0xFF172033);

  String get _currentUid => FirebaseAuth.instance.currentUser?.uid ?? '';
  bool _isCurrentTieParticipant = false;
  bool _hasAutoNavigated = false;
  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _sessionStream;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _publishedWinnersSub;

  @override
  void initState() {
    super.initState();
    PublishedWinnersTracker.registerActiveQuizScreen(widget.quizCode);
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);
    _sessionStream = sessionRef.snapshots();
    _publishedWinnersSub = sessionRef.snapshots().listen((snap) {
      final data = snap.data();
      if (data != null && data['publishedWinners'] == true) {
        _openPublishedWinnersCelebration();
      }
    });
    _saveOverallTallyState();
  }

  @override
  void dispose() {
    _publishedWinnersSub?.cancel();
    PublishedWinnersTracker.unregisterActiveQuizScreen(widget.quizCode);
    super.dispose();
  }

  void _openPublishedWinnersCelebration() {
    if (_hasAutoNavigated || !mounted) return;
    _hasAutoNavigated = true;
    CompetitorNavPersistence.savePage(
      'quiz_screen',
      quizCode: widget.quizCode,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => QuizScreen(quizCode: widget.quizCode),
        ),
        (route) => route.isFirst,
      );
    });
  }

  Future<void> _saveOverallTallyState() async {
    await CompetitorNavPersistence.saveOverallTally(
      quizCode: widget.quizCode,
      currentLevel: widget.currentLevel,
      fromTieBreakerEnd: widget.fromTieBreakerEnd,
      fromDashboard: widget.fromDashboard,
      showBackButton: widget.showBackButton,
    );
  }

  Future<void> _handleBackNavigation(BuildContext context) async {
    if (widget.fromDashboard) {
      await CompetitorNavPersistence.savePage('dashboard', clearQuiz: true);
    } else {
      await CompetitorNavPersistence.savePage(
        'quiz_screen',
        quizCode: widget.quizCode,
      );
    }
    if (!context.mounted) return;
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else if (widget.fromDashboard) {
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

  void _navigateToDashboard(
    BuildContext context,
    bool isCurrentTieParticipant,
  ) {
    if (isCurrentTieParticipant) {
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          title: const Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: Color(0xFFD97706)),
              SizedBox(width: 8),
              Text(
                'Leave Quiz?',
                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17),
              ),
            ],
          ),
          content: const Text(
            'A tie-breaker is active and you are selected as a participant. Returning to the dashboard may forfeit your tie-breaker standing. Do you want to leave?',
            style: TextStyle(fontSize: 13, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Stay'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: () async {
                Navigator.of(ctx).pop();
                await CompetitorNavPersistence.savePage(
                  'dashboard',
                  clearQuiz: true,
                );
                if (!context.mounted) return;
                Navigator.of(context).pushAndRemoveUntil(
                  MaterialPageRoute(
                    builder: (_) =>
                        const CompetitorDashboard(initialPage: 'dashboard'),
                  ),
                  (route) => false,
                );
              },
              child: const Text('Leave to Dashboard'),
            ),
          ],
        ),
      );
      return;
    }

    CompetitorNavPersistence.savePage('dashboard', clearQuiz: true).then((_) {
      if (!context.mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => const CompetitorDashboard(initialPage: 'dashboard'),
        ),
        (route) => false,
      );
    });
  }

  int _extractNumber(dynamic val) {
    if (val is num) return val.toInt();
    if (val != null) {
      final p = int.tryParse(val.toString().trim());
      if (p != null) return p;
    }
    return 0;
  }

  @override
  Widget build(BuildContext context) {
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return TechCircuitBackground(
      baseColor: lightGreen,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && widget.showBackButton) {
            _handleBackNavigation(context);
          }
        },
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            centerTitle: true,
            automaticallyImplyLeading: false,
            leading: widget.showBackButton
                ? IconButton(
                    icon: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      color: primaryGreen,
                    ),
                    tooltip: 'Back',
                    onPressed: () => _handleBackNavigation(context),
                  )
                : null,
            title: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.analytics_rounded, color: primaryGreen, size: 22),
                SizedBox(width: 8),
                Text(
                  'FINAL TALLY',
                  style: TextStyle(
                    color: textDark,
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.5,
                  ),
                ),
              ],
            ),
            actions: [
              TextButton.icon(
                icon: const Icon(
                  Icons.dashboard_rounded,
                  size: 18,
                  color: primaryGreen,
                ),
                label: const Text(
                  'Dashboard',
                  style: TextStyle(
                    color: primaryGreen,
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                  ),
                ),
                onPressed: () =>
                    _navigateToDashboard(context, _isCurrentTieParticipant),
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: SafeArea(
            child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: _sessionStream,
              builder: (context, sessionSnap) {
                final sessionData = sessionSnap.data?.data() ?? {};
                final bool publishedWinners =
                    sessionData['publishedWinners'] == true;

                // If Quiz Master starts a Tie Breaker for this contestant, immediately return to Quiz Screen
                final bool isTieBreakerEnded =
                    sessionData['tieBreakerEnded'] == true ||
                    sessionData['tieBreakerResolved'] == true ||
                    (sessionData['status']?.toString().toLowerCase() ==
                        'tie_breaker_ended');
                final bool isTieBreakerActive =
                    !isTieBreakerEnded &&
                    (sessionData['tieBreakerActive'] == true ||
                        sessionData['isTieBreakerActive'] == true ||
                        (sessionData['status']
                                ?.toString()
                                .toLowerCase()
                                .contains('tie') ??
                            false));
                final rawTieUids = sessionData['tieBreakerContestantUids'];
                final List<String> tieBreakerContestantUids = rawTieUids is List
                    ? rawTieUids.map((e) => e.toString().trim()).toList()
                    : <String>[];
                final rawActiveTieUids =
                    sessionData['tieBreakerLiveActiveUids'] ??
                    sessionData['tieBreakerActiveUids'];
                final List<String>? activeTieUids = rawActiveTieUids is List
                    ? rawActiveTieUids.map((e) => e.toString().trim()).toList()
                    : null;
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
                final bool isTiedContestant =
                    _currentUid.isNotEmpty &&
                    !resolvedTieUids.contains(_currentUid) &&
                    (activeTieUids != null
                        ? activeTieUids.contains(_currentUid)
                        : tieBreakerContestantUids.contains(_currentUid));
                _isCurrentTieParticipant =
                    isTiedContestant && isTieBreakerActive && !isTieBreakerEnded;

                final bool isTieBreakerInProgress =
                    isTieBreakerActive &&
                    !isTieBreakerEnded &&
                    !isTiedContestant;

                final dynamic rawRank = sessionData['tieBreakerRank'];
                final String tieBreakerRankText = rawRank != null
                    ? (rawRank == 1
                          ? '1st Place'
                          : rawRank == 2
                          ? '2nd Place'
                          : rawRank == 3
                          ? '3rd Place'
                          : 'Rank #$rawRank')
                    : '';

                final rawNames = sessionData['tieBreakerContestantNames'];
                final List<String> tieBreakerNames = rawNames is List
                    ? rawNames.map((e) => e.toString()).toList()
                    : <String>[];

                // If Quiz Master publishes winners, immediately open QuizScreen
                // celebration (with party poppers for Rank 1-5) without any
                // Navigator.pop() race condition.
                if (publishedWinners && !_hasAutoNavigated) {
                  _openPublishedWinnersCelebration();
                }

                if (!publishedWinners &&
                    !_hasAutoNavigated &&
                    !widget.fromTieBreakerEnd &&
                    !widget.fromDashboard &&
                    isTieBreakerActive &&
                    !isTieBreakerEnded &&
                    isTiedContestant) {
                  _hasAutoNavigated = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) async {
                    await CompetitorNavPersistence.savePage(
                      'quiz_screen',
                      quizCode: widget.quizCode,
                    );
                    if (context.mounted) {
                      if (Navigator.of(context).canPop()) {
                        Navigator.of(context).pop();
                      } else {
                        Navigator.of(context).pushReplacement(
                          MaterialPageRoute(
                            builder: (_) =>
                                QuizScreen(quizCode: widget.quizCode),
                          ),
                        );
                      }
                    }
                  });
                }

                // Determine active levels configured in session
                final Set<int> allLevels = {};
                final rawLevelQuestions = sessionData['levelQuestions'];
                if (rawLevelQuestions is Map) {
                  for (final key in rawLevelQuestions.keys) {
                    final keyStr = key.toString().toLowerCase();
                    if (keyStr.contains('tie')) continue;
                    final m = RegExp(r'(\d+)').firstMatch(keyStr);
                    if (m != null) {
                      final l = int.tryParse(m.group(1)!);
                      if (l != null && l > 0) allLevels.add(l);
                    }
                  }
                }
                final rawLevels = sessionData['levels'];
                if (rawLevels is List) {
                  for (final lvl in rawLevels) {
                    final lvlStr = lvl.toString().toLowerCase();
                    if (lvlStr.contains('tie')) continue;
                    final m = RegExp(r'(\d+)').firstMatch(lvlStr);
                    if (m != null) {
                      final l = int.tryParse(m.group(1)!);
                      if (l != null && l > 0) allLevels.add(l);
                    }
                  }
                }
                if (allLevels.isEmpty) {
                  allLevels.addAll([1, 2, 3]);
                }
                final sortedLevels = allLevels.toList()..sort();

                return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                  stream: sessionRef.collection('join_requests').snapshots(),
                  builder: (context, joinSnap) {
                    final joinDocs = joinSnap.data?.docs ?? [];
                    final Map<String, Map<String, dynamic>> joinById = {
                      for (final doc in joinDocs) doc.id: doc.data(),
                    };

                    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                      stream: sessionRef.collection('scores').snapshots(),
                      builder: (context, scoresSnap) {
                        final scoreDocs = scoresSnap.data?.docs ?? [];
                        final Map<String, Map<String, dynamic>> scoreById = {
                          for (final doc in scoreDocs) doc.id: doc.data(),
                        };

                        final Set<String> allUids = {
                          ...joinById.keys,
                          ...scoreById.keys,
                        };

                        final List<_TallyParticipant> participants = [];

                        for (final uid in allUids) {
                          final jData = joinById[uid] ?? const {};
                          final sData = scoreById[uid] ?? const {};

                          final status =
                              (jData['status'] ?? sData['status'] ?? '')
                                  .toString()
                                  .trim()
                                  .toLowerCase();
                          if (status == 'pending' ||
                              status == 'rejected' ||
                              status == 'declined' ||
                              status == 'left' ||
                              jData['leftQuiz'] == true ||
                              sData['leftQuiz'] == true) {
                            continue;
                          }

                          final rawTeam =
                              (jData['teamName'] ?? sData['teamName'] ?? '')
                                  .toString()
                                  .trim();
                          final rawMembers =
                              jData['teamMembers'] ??
                              sData['teamMembers'] ??
                              jData['members'];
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

                          final bool isTeam =
                              jData['isTeam'] == true ||
                              sData['isTeam'] == true ||
                              jData['contestantType'] == 'team' ||
                              rawTeam.isNotEmpty ||
                              teamMembers.isNotEmpty;

                          final personalName =
                              (jData['realName'] ??
                                      jData['fullName'] ??
                                      jData['displayName'] ??
                                      jData['name'] ??
                                      sData['name'] ??
                                      uid)
                                  .toString()
                                  .trim();

                          final displayName = isTeam
                              ? (rawTeam.isNotEmpty ? rawTeam : personalName)
                              : personalName;

                          // Extract score breakdown for each level
                          final Map<int, int> levelPoints = {};
                          final Map<int, int> scoredByLvl = {};
                          if (sData['scoredQuestions'] is Map) {
                            (sData['scoredQuestions'] as Map).forEach((k, v) {
                              final m = RegExp(
                                r'^lvl_(\d+)_',
                              ).firstMatch(k.toString());
                              if (m != null) {
                                final lvl = int.tryParse(m.group(1)!);
                                final val = _extractNumber(v);
                                if (lvl != null && lvl > 0 && val > 0) {
                                  scoredByLvl[lvl] =
                                      (scoredByLvl[lvl] ?? 0) + val;
                                }
                              }
                            });
                          }

                          int levelSum = 0;
                          for (int l = 1; l <= 20; l++) {
                            if (scoredByLvl.containsKey(l)) {
                              levelPoints[l] = scoredByLvl[l]!;
                              levelSum += scoredByLvl[l]!;
                              continue;
                            }
                            final dynamic v =
                                sData['level${l}Score'] ??
                                sData['level_$l'] ??
                                (sData['levelScores'] is Map
                                    ? (sData['levelScores']['Level $l'] ??
                                          sData['levelScores']['$l'])
                                    : null);
                            final pts = _extractNumber(v);
                            levelPoints[l] = pts;
                            levelSum += pts;
                          }

                          final Set<String> scoredTbKeys = {};
                          if (sData['scoredQuestions'] is Map) {
                            (sData['scoredQuestions'] as Map).forEach((k, v) {
                              final keyStr = k.toString();
                              if (keyStr.startsWith('tb_')) {
                                final val = _extractNumber(v);
                                if (val > 0) {
                                  scoredTbKeys.add(keyStr);
                                }
                              }
                            });
                          }

                          final int dbTiePts = _extractNumber(
                            sData['tieBreakerScore'] ??
                                sData['tie_breaker_score'] ??
                                sData['tbScore'] ??
                                sData['tieScore'] ??
                                jData['tieBreakerScore'] ??
                                jData['tie_breaker_score'],
                          );
                          int tiePts = scoredTbKeys.isNotEmpty
                              ? scoredTbKeys.length
                              : dbTiePts;
                          final storedScore = _extractNumber(
                            sData['score'] ??
                                sData['totalScore'] ??
                                jData['score'] ??
                                jData['finalScore'],
                          );

                          if (scoredByLvl.isEmpty &&
                              tiePts > 0 &&
                              (levelPoints[1] ?? 0) >= tiePts) {
                            if (levelSum > 0 &&
                                (levelSum + tiePts) > storedScore &&
                                (levelSum == storedScore ||
                                    (levelSum - tiePts) <= storedScore)) {
                              levelPoints[1] = (levelPoints[1] ?? 0) - tiePts;
                              levelSum -= tiePts;
                            }
                          }

                          final storedReg = _extractNumber(
                            sData['regularScore'] ?? jData['regularScore'],
                          );
                          final hasExplicitReg =
                              sData['regularScore'] != null ||
                              jData['regularScore'] != null;
                          int regularTotal = levelSum > 0
                              ? levelSum
                              : (hasExplicitReg
                                    ? storedReg
                                    : (storedScore - tiePts).clamp(
                                        0,
                                        storedScore,
                                      ));

                          final sessionHistories =
                              CanonicalRankingService.parseSessionHistories(
                                sessionData['tieBreakerHistories'],
                              );
                          final history =
                              sessionHistories[uid] ??
                              CanonicalRankingService.parseHistory(
                                sData['tieBreakerHistory'],
                                fallbackTieBreakerScore: tiePts,
                                fallbackWonTieBreaker:
                                    sData['tieBreakerWon'] == true,
                              );
                          final bool isManualTb =
                              sData['tieBreakerManualAward'] == true ||
                              sData['manualTieBreak'] == true;
                          final int effectiveTbDisplay =
                              (tiePts == 0 && history.isNotEmpty)
                              ? history.fold<int>(0, (a, b) => a + b)
                              : tiePts;

                          final bool isElim =
                              jData['eliminated'] == true ||
                              jData['isEliminated'] == true ||
                              sData['eliminated'] == true ||
                              sData['isEliminated'] == true ||
                              status == 'eliminated';

                          participants.add(
                            _TallyParticipant(
                              uid: uid,
                              name: displayName,
                              isTeam: isTeam,
                              teamName: rawTeam,
                              teamMembers: teamMembers,
                              levelPoints: levelPoints,
                              tieBreakerPoints: effectiveTbDisplay,
                              tieBreakerHistory: history,
                              isManualTieBreak: isManualTb,
                              isEliminated: isElim,
                              totalScore: regularTotal + effectiveTbDisplay,
                              isMe: uid == _currentUid,
                            ),
                          );
                        }

                        // Compute canonical standings using shared service so
                        // Contestant Final Tally matches Quiz Master & Admin 100%.
                        // CRITICAL: Only use officialFinalRanks AFTER winners are
                        // officially published — NEVER fall back to intermediate
                        // Level 1/2 `officialRanks`, which would otherwise carry
                        // stale earlier-level ties into the Final Round.
                        final officialRanksMap = publishedWinners
                            ? CanonicalRankingService.parseOfficialRanks(
                                sessionData['officialFinalRanks'],
                              )
                            : null;
                        final sharedBrackets =
                            CanonicalRankingService.parseSharedBrackets(
                              sessionData['sharedTieBrackets'],
                            );
                        final canonicalRanked =
                            CanonicalRankingService.computeRankings(
                              participants
                                  .map(
                                    (p) => CanonicalRankInput(
                                      uid: p.uid,
                                      name: p.name,
                                      regularScore: p.regularScore,
                                      isEliminated: p.isEliminated,
                                      tieBreakerScore: p.tieBreakerPoints,
                                      tieBreakerHistory: p.tieBreakerHistory,
                                    ),
                                  )
                                  .toList(),
                              officialFinalRanks: officialRanksMap,
                              sharedTieBrackets: sharedBrackets,
                            );
                        final canonicalByUid = {
                          for (final r in canonicalRanked) r.uid: r,
                        };
                        for (final p in participants) {
                          p.rank = canonicalByUid[p.uid]?.rank ?? 1;
                        }
                        participants.sort((a, b) {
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

                        // Locate current user
                        _TallyParticipant? myParticipant;
                        for (final p in participants) {
                          if (p.isMe) {
                            myParticipant = p;
                            break;
                          }
                        }

                        // Only detect/announce a tie-breaker AFTER the final
                        // quiz level has actually finished (never mid-quiz or
                        // from stale earlier-level ranks) and only before winners
                        // are published.
                        final int lastConfiguredLevel = sortedLevels.isNotEmpty
                            ? sortedLevels.last
                            : 1;
                        final int endedLevel = _extractNumber(
                          sessionData['endedLevel'],
                        );
                        final String sessionStatus =
                            (sessionData['status'] ?? '')
                                .toString()
                                .trim()
                                .toLowerCase();
                        final bool isFinalLevelCompleted =
                            isTieBreakerActive ||
                            isTieBreakerEnded ||
                            publishedWinners ||
                            sessionData['isFinished'] == true ||
                            sessionData['finished'] == true ||
                            sessionData['completed'] == true ||
                            sessionStatus == 'finished' ||
                            sessionStatus == 'completed' ||
                            sessionStatus == 'level_ended' ||
                            endedLevel >= lastConfiguredLevel;

                        final bool allowTieAnnouncement =
                            !publishedWinners && isFinalLevelCompleted;

                        bool isActivelyTied(_TallyParticipant p) {
                          if (p.isEliminated) return false;
                          final c = canonicalByUid[p.uid];
                          if (c == null) return false;
                          return c.isTied && !c.isSharedBracket;
                        }

                        // Find active contestants truly tied with current user
                        final List<_TallyParticipant> tiedWithMe =
                            (allowTieAnnouncement &&
                                myParticipant != null &&
                                isActivelyTied(myParticipant))
                            ? participants
                                  .where(
                                    (p) =>
                                        !p.isMe &&
                                        isActivelyTied(p) &&
                                        p.rank == myParticipant!.rank,
                                  )
                                  .toList()
                            : <_TallyParticipant>[];
                        final bool isTiedWithMe =
                            allowTieAnnouncement &&
                            (tiedWithMe.isNotEmpty ||
                                (isTiedContestant && isTieBreakerActive));

                        // Resolve the Tie Breaker Winner so all contestants immediately see
                        // who won the tie breaker upon opening Final Tally.
                        String? tbWinnerUid = sessionData['tieBreakerWinnerUid']
                            ?.toString()
                            .trim();
                        if (tbWinnerUid != null && tbWinnerUid.isEmpty) {
                          tbWinnerUid = null;
                        }
                        String tbWinnerName =
                            (sessionData['tieBreakerWinnerName'] ?? '')
                                .toString()
                                .trim();
                        int? tbWinnerRank;
                        int tbWinnerPoints = 0;

                        if (tbWinnerUid == null &&
                            tieBreakerContestantUids.isNotEmpty) {
                          // Fallback 1: explicit tieBreakerWon flag on score doc
                          for (final uid in tieBreakerContestantUids) {
                            if (scoreById[uid]?['tieBreakerWon'] == true) {
                              tbWinnerUid = uid;
                              break;
                            }
                          }
                          // Fallback 2: unique highest tie-breaker score among tied contestants
                          if (tbWinnerUid == null) {
                            final tiedList = participants
                                .where(
                                  (p) =>
                                      tieBreakerContestantUids.contains(p.uid),
                                )
                                .toList();
                            if (tiedList.length >= 2) {
                              tiedList.sort((a, b) {
                                final regCmp = b.regularScore.compareTo(
                                  a.regularScore,
                                );
                                if (regCmp != 0) return regCmp;
                                return b.tieBreakerPoints.compareTo(
                                  a.tieBreakerPoints,
                                );
                              });
                              final top = tiedList.first;
                              final second = tiedList[1];
                              if (top.tieBreakerPoints > 0 &&
                                  (top.regularScore > second.regularScore ||
                                      top.tieBreakerPoints >
                                          second.tieBreakerPoints)) {
                                tbWinnerUid = top.uid;
                              }
                            }
                          }
                        }

                        if (tbWinnerUid != null) {
                          for (final p in participants) {
                            if (p.uid == tbWinnerUid) {
                              final resolvedName =
                                  p.isTeam && p.teamName.trim().isNotEmpty
                                  ? p.teamName.trim()
                                  : p.name.trim();
                              if (tbWinnerName.isEmpty &&
                                  resolvedName.isNotEmpty) {
                                tbWinnerName = resolvedName;
                              }
                              tbWinnerRank = p.rank;
                              tbWinnerPoints = p.tieBreakerPoints;
                              break;
                            }
                          }
                        }

                        final bool didIWinTieBreaker =
                            tbWinnerUid != null &&
                            tbWinnerUid == _currentUid &&
                            (isTieBreakerEnded ||
                                widget.fromTieBreakerEnd ||
                                tbWinnerPoints > 0 ||
                                scoreById[_currentUid]?['tieBreakerWon'] ==
                                    true);
                        final bool hasTieBreakerWinner =
                            tbWinnerUid != null &&
                            tbWinnerName.isNotEmpty &&
                            (isTieBreakerEnded ||
                                widget.fromTieBreakerEnd ||
                                didIWinTieBreaker ||
                                tbWinnerPoints > 0);

                        // Find other true unresolved ties in the final round
                        final Map<int, List<_TallyParticipant>> rankGroups = {};
                        if (allowTieAnnouncement) {
                          for (final p in participants) {
                            if (!isActivelyTied(p)) continue;
                            rankGroups.putIfAbsent(p.rank, () => []).add(p);
                          }
                        }
                        final otherTiedGroups = rankGroups.entries
                            .where(
                              (entry) =>
                                  entry.value.length > 1 &&
                                  !entry.value.any((p) => p.isMe),
                            )
                            .toList();

                        return SingleChildScrollView(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 18,
                          ),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 540),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (isTieBreakerActive &&
                                      !isTieBreakerEnded) ...[
                                    Container(
                                      padding: const EdgeInsets.all(16),
                                      decoration: BoxDecoration(
                                        gradient: const LinearGradient(
                                          colors: [
                                            Color(0xFFFFFBEB),
                                            Color(0xFFFEF3C7),
                                          ],
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                        ),
                                        borderRadius: BorderRadius.circular(18),
                                        border: Border.all(
                                          color: const Color(0xFFF59E0B),
                                          width: 1.5,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: const Color(
                                              0xFFF59E0B,
                                            ).withValues(alpha: 0.14),
                                            blurRadius: 12,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          Row(
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.all(
                                                  8,
                                                ),
                                                decoration: const BoxDecoration(
                                                  color: Color(0xFFFDE68A),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: const Icon(
                                                  Icons.balance_rounded,
                                                  color: Color(0xFFB45309),
                                                  size: 20,
                                                ),
                                              ),
                                              const SizedBox(width: 10),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      tieBreakerRankText
                                                              .isNotEmpty
                                                          ? 'ONGOING TIE BREAKER • $tieBreakerRankText'
                                                          : 'ONGOING TIE BREAKER',
                                                      style: const TextStyle(
                                                        color: Color(
                                                          0xFF92400E,
                                                        ),
                                                        fontSize: 12,
                                                        fontWeight:
                                                            FontWeight.w900,
                                                        letterSpacing: 0.6,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 2),
                                                    Text(
                                                      tieBreakerNames.isNotEmpty
                                                          ? 'Tie breaker is currently ongoing between: ${tieBreakerNames.join(' vs ')}.'
                                                          : 'A tie breaker round is currently ongoing.',
                                                      style: const TextStyle(
                                                        color: Color(
                                                          0xFF78350F,
                                                        ),
                                                        fontSize: 12.5,
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        height: 1.3,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ],
                                          ),
                                          if (isTiedContestant) ...[
                                            const SizedBox(height: 12),
                                            SizedBox(
                                              width: double.infinity,
                                              height: 46,
                                              child: ElevatedButton.icon(
                                                onPressed: () async {
                                                  await CompetitorNavPersistence.savePage(
                                                    'quiz_screen',
                                                    quizCode: widget.quizCode,
                                                  );
                                                  if (!context.mounted) return;
                                                  await Navigator.of(
                                                    context,
                                                  ).push(
                                                    MaterialPageRoute(
                                                      builder: (_) =>
                                                          QuizScreen(
                                                            quizCode:
                                                                widget.quizCode,
                                                          ),
                                                    ),
                                                  );
                                                  if (mounted) {
                                                    await _saveOverallTallyState();
                                                  }
                                                },
                                                icon: const Icon(
                                                  Icons.bolt_rounded,
                                                  size: 20,
                                                ),
                                                label: const Text(
                                                  'ENTER TIE BREAKER',
                                                  style: TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w900,
                                                    letterSpacing: 0.6,
                                                  ),
                                                ),
                                                style: ElevatedButton.styleFrom(
                                                  backgroundColor: primaryGreen,
                                                  foregroundColor: Colors.white,
                                                  elevation: 2,
                                                  shape: RoundedRectangleBorder(
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          12,
                                                        ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    const SizedBox(height: 14),
                                  ],
                                  // ==========================================
                                  // CURRENT CONTESTANT HIGHLIGHT CARD
                                  // ==========================================
                                  if (myParticipant != null)
                                    StreamBuilder<
                                      QuerySnapshot<Map<String, dynamic>>
                                    >(
                                      stream: _currentUid.isNotEmpty
                                          ? sessionRef
                                                .collection('answers')
                                                .doc(_currentUid)
                                                .collection('responses')
                                                .snapshots()
                                          : null,
                                      builder: (context, responsesSnap) {
                                        final responseDocs =
                                            responsesSnap.data?.docs ?? [];
                                        final Map<int, int> correctByLevel = {};
                                        final Map<int, int> wrongByLevel = {};
                                        final Map<int, int> contestByLevel = {};
                                        int tbCorrect = 0;
                                        int tbWrong = 0;
                                        int tbContest = 0;
                                        int tbPointsFromResponses = 0;
                                        final Set<String> seenTbResponseKeys =
                                            {};

                                        for (final doc in responseDocs) {
                                          final data = doc.data();
                                          final int? rawLvlNum =
                                              data['level'] is num
                                              ? (data['level'] as num).toInt()
                                              : int.tryParse(
                                                  data['level']?.toString() ??
                                                      '',
                                                );
                                          final bool isTb =
                                              data['isTieBreaker'] == true ||
                                              doc.id.startsWith('tb_') ||
                                              rawLvlNum == 0 ||
                                              (data['tieBreakerRoundId']
                                                      ?.toString()
                                                      .trim()
                                                      .isNotEmpty ??
                                                  false) ||
                                              (data['level']
                                                      ?.toString()
                                                      .toLowerCase()
                                                      .contains('tie') ??
                                                  false) ||
                                              (data['sessionLevel']
                                                      ?.toString()
                                                      .toLowerCase()
                                                      .contains('tie') ??
                                                  false) ||
                                              (data['questionType']
                                                      ?.toString()
                                                      .toLowerCase()
                                                      .contains('tie') ??
                                                  false);

                                          final String ansStatus =
                                              (data['answerStatus'] ?? '')
                                                  .toString()
                                                  .trim()
                                                  .toLowerCase();
                                          final bool isCorrect =
                                              data['isCorrect'] == true ||
                                              ansStatus == 'correct' ||
                                              data['contestStatus'] ==
                                                  'approved';

                                          final bool isWrong = !isCorrect;

                                          final bool isContest =
                                              (data['contestStatus'] != null &&
                                                  data['contestStatus'] !=
                                                      'none') ||
                                              data['isContested'] == true ||
                                              data['contested'] == true;

                                          if (isTb) {
                                            final roundId =
                                                (data['tieBreakerRoundId'] ??
                                                        '')
                                                    .toString()
                                                    .trim();
                                            final qKey =
                                                '${roundId}_${data['questionId'] ?? data['questionIndex'] ?? data['questionNumber'] ?? doc.id}';
                                            if (!seenTbResponseKeys.add(qKey)) {
                                              continue;
                                            }
                                            if (isCorrect) {
                                              tbCorrect++;
                                              tbPointsFromResponses += 1;
                                            } else {
                                              tbWrong++;
                                            }
                                            if (isContest) tbContest++;
                                            continue;
                                          }

                                          int level = 0;
                                          final rawLvl =
                                              data['level'] ??
                                              data['sessionLevel'];
                                          if (rawLvl is num) {
                                            level = rawLvl.toInt();
                                          } else if (rawLvl != null) {
                                            final m = RegExp(
                                              r'(\d+)',
                                            ).firstMatch(rawLvl.toString());
                                            if (m != null) {
                                              final p = int.tryParse(
                                                m.group(1)!,
                                              );
                                              if (p != null) level = p;
                                            }
                                          }
                                          // Never allow level 0 / tie-breaker docs
                                          // into Level 1, Level 2, etc.
                                          if (level <= 0) continue;

                                          if (isCorrect) {
                                            correctByLevel[level] =
                                                (correctByLevel[level] ?? 0) +
                                                1;
                                          }
                                          if (isWrong) {
                                            wrongByLevel[level] =
                                                (wrongByLevel[level] ?? 0) + 1;
                                          }
                                          if (isContest) {
                                            contestByLevel[level] =
                                                (contestByLevel[level] ?? 0) +
                                                1;
                                          }
                                        }

                                        final bool wasInTieBreaker =
                                            tieBreakerContestantUids.contains(
                                              _currentUid,
                                            ) ||
                                            resolvedTieUids.contains(
                                              _currentUid,
                                            );

                                        final int actualTbFromResponses =
                                            tbPointsFromResponses > 0
                                            ? tbPointsFromResponses
                                            : (tbCorrect > 0 ? tbCorrect : 0);
                                        final int effectiveTbPoints =
                                            actualTbFromResponses >
                                                myParticipant!.tieBreakerPoints
                                            ? actualTbFromResponses
                                            : (myParticipant.tieBreakerPoints >
                                                      0
                                                  ? myParticipant
                                                        .tieBreakerPoints
                                                  : actualTbFromResponses);

                                        return _buildMyTallyCard(
                                          me: myParticipant,
                                          totalParticipants:
                                              participants.length,
                                          tiedWithMe: tiedWithMe,
                                          isTiedWithMe: isTiedWithMe,
                                          isTiedContestant: isTiedContestant,
                                          otherTiedGroups: otherTiedGroups,
                                          sortedLevels: sortedLevels,
                                          correctByLevel: correctByLevel,
                                          wrongByLevel: wrongByLevel,
                                          contestByLevel: contestByLevel,
                                          tbCorrect: tbCorrect,
                                          tbWrong: tbWrong,
                                          tbContest: tbContest,
                                          wasInTieBreaker: wasInTieBreaker,
                                          effectiveTbPoints: effectiveTbPoints,
                                          publishedWinners: publishedWinners,
                                          isTieBreakerInProgress:
                                              isTieBreakerInProgress,
                                          tieBreakerRankText:
                                              tieBreakerRankText,
                                          tieBreakerNames: tieBreakerNames,
                                          hasTieBreakerWinner:
                                              hasTieBreakerWinner,
                                          didIWinTieBreaker: didIWinTieBreaker,
                                          tieBreakerWinnerName: tbWinnerName,
                                          tieBreakerWinnerRank: tbWinnerRank,
                                          tieBreakerWinnerPoints:
                                              didIWinTieBreaker &&
                                                  effectiveTbPoints >
                                                      tbWinnerPoints
                                              ? effectiveTbPoints
                                              : tbWinnerPoints,
                                        );
                                      },
                                    )
                                  else
                                    Container(
                                      padding: const EdgeInsets.all(24),
                                      decoration: BoxDecoration(
                                        color: Colors.white,
                                        borderRadius: BorderRadius.circular(16),
                                        border: Border.all(
                                          color: const Color(0xFFE2E8F0),
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            isTieBreakerInProgress
                                                ? Icons.balance_rounded
                                                : (publishedWinners
                                                      ? Icons
                                                            .emoji_events_rounded
                                                      : Icons
                                                            .hourglass_top_rounded),
                                            size: 32,
                                            color: isTieBreakerInProgress
                                                ? const Color(0xFFD97706)
                                                : (publishedWinners
                                                      ? primaryGreen
                                                      : const Color(
                                                          0xFF64748B,
                                                        )),
                                          ),
                                          const SizedBox(height: 12),
                                          Text(
                                            isTieBreakerInProgress
                                                ? "Please wait, there's a tie breaker currently in progress."
                                                : (publishedWinners
                                                      ? "The Quiz Master has officially announced the winners!"
                                                      : "Please wait for the quizmaster to announce the winners."),
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                              color: Color(0xFF334155),
                                              fontSize: 14,
                                              fontWeight: FontWeight.w700,
                                              height: 1.35,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),

                                  const SizedBox(height: 20),
                                ],
                              ),
                            ),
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
      ),
    );
  }

  // ==========================================================
  // MY OVERALL TALLY CARD (Hero Card)
  // ==========================================================
  Widget _buildMyTallyCard({
    required _TallyParticipant me,
    required int totalParticipants,
    required List<_TallyParticipant> tiedWithMe,
    required bool isTiedWithMe,
    required bool isTiedContestant,
    required List<MapEntry<int, List<_TallyParticipant>>> otherTiedGroups,
    required List<int> sortedLevels,
    required Map<int, int> correctByLevel,
    required Map<int, int> wrongByLevel,
    required Map<int, int> contestByLevel,
    required int tbCorrect,
    required int tbWrong,
    required int tbContest,
    bool wasInTieBreaker = false,
    int effectiveTbPoints = 0,
    bool publishedWinners = false,
    bool isTieBreakerInProgress = false,
    String tieBreakerRankText = '',
    List<String> tieBreakerNames = const [],
    bool hasTieBreakerWinner = false,
    bool didIWinTieBreaker = false,
    String tieBreakerWinnerName = '',
    int? tieBreakerWinnerRank,
    int tieBreakerWinnerPoints = 0,
  }) {
    int levelPointsSum = 0;
    for (final pts in me.levelPoints.values) {
      levelPointsSum += pts;
    }
    final int safeTbPoints = effectiveTbPoints > 0
        ? effectiveTbPoints
        : (tbCorrect > 0 ? tbCorrect : 0);
    final int displayedTotal = (me.totalScore < levelPointsSum + safeTbPoints)
        ? (levelPointsSum + safeTbPoints)
        : me.totalScore;
    final displayName = me.isTeam
        ? (me.teamName.isNotEmpty ? me.teamName : me.name)
        : me.name;

    final bool showSeparateTieBreakerCard =
        wasInTieBreaker ||
        effectiveTbPoints > 0 ||
        me.isManualTieBreak ||
        tbCorrect > 0 ||
        tbWrong > 0 ||
        tbContest > 0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: const Color(0xFFBBF7D0), width: 1.8),
            boxShadow: [
              BoxShadow(
                color: primaryGreen.withValues(alpha: 0.12),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
          // Top Row: Avatar + Name (with Members if Team)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFFDCFCE7), Color(0xFFBBF7D0)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFF86EFAC), width: 2),
                  boxShadow: [
                    BoxShadow(
                      color: primaryGreen.withValues(alpha: 0.15),
                      blurRadius: 8,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: Center(
                  child: Icon(
                    me.isTeam ? Icons.groups_rounded : Icons.person_rounded,
                    color: primaryGreen,
                    size: 28,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        Text(
                          displayName,
                          style: const TextStyle(
                            color: textDark,
                            fontSize: 17,
                            fontWeight: FontWeight.w900,
                            letterSpacing: -0.2,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: const Color(0xFF86EFAC),
                              width: 0.8,
                            ),
                          ),
                          child: const Text(
                            "YOU",
                            style: TextStyle(
                              color: primaryGreen,
                              fontSize: 10,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ),
                        if (me.isTeam)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFEDE9FE),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: const Color(0xFFDDD6FE),
                                width: 0.8,
                              ),
                            ),
                            child: const Text(
                              "TEAM",
                              style: TextStyle(
                                color: Color(0xFF6D28D9),
                                fontSize: 9.5,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ),
                        if (didIWinTieBreaker)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFDCFCE7),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: primaryGreen,
                                width: 0.9,
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.emoji_events_rounded,
                                  size: 11,
                                  color: darkGreen,
                                ),
                                SizedBox(width: 3),
                                Text(
                                  "TIE BREAKER WINNER",
                                  style: TextStyle(
                                    color: darkGreen,
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 0.4,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (isTiedWithMe)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFEF3C7),
                              borderRadius: BorderRadius.circular(6),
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
                                  size: 11,
                                  color: Color(0xFFB45309),
                                ),
                                SizedBox(width: 3),
                                Text(
                                  "TIED",
                                  style: TextStyle(
                                    color: Color(0xFFB45309),
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: me.rank == 1
                                ? const Color(0xFFFEF3C7)
                                : (me.rank <= 3
                                      ? const Color(0xFFF1F5F9)
                                      : (me.rank <= 10
                                            ? const Color(0xFFDCFCE7)
                                            : const Color(0xFFF1F5F9))),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: me.rank == 1
                                  ? const Color(0xFFF59E0B)
                                  : (me.rank <= 3
                                        ? const Color(0xFF94A3B8)
                                        : (me.rank <= 10
                                              ? const Color(0xFF86EFAC)
                                              : const Color(0xFFCBD5E1))),
                              width: 0.8,
                            ),
                          ),
                          child: Text(
                            "RANK #${me.rank}",
                            style: TextStyle(
                              color: me.rank == 1
                                  ? const Color(0xFFB45309)
                                  : (me.rank <= 3
                                        ? const Color(0xFF334155)
                                        : (me.rank <= 10
                                              ? const Color(0xFF15803D)
                                              : const Color(0xFF475569))),
                              fontSize: 9.5,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (me.isTeam && me.teamMembers.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        "Members: ${me.teamMembers.join(', ')}",
                        style: TextStyle(
                          color: Colors.grey.shade700,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 18),
          const Divider(height: 1, thickness: 1, color: Color(0xFFE5E7EB)),
          const SizedBox(height: 18),

          // Total Score Banner
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFFF0FDF4), Color(0xFFDCFCE7)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF86EFAC), width: 1.2),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Row(
                  children: [
                    Icon(Icons.stars_rounded, color: primaryGreen, size: 24),
                    SizedBox(width: 8),
                    Text(
                      "TOTAL TALLY SCORE",
                      style: TextStyle(
                        color: darkGreen,
                        fontSize: 13,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ],
                ),
                Text(
                  "$displayedTotal ${displayedTotal == 1 ? 'PT' : 'PTS'}",
                  style: const TextStyle(
                    color: primaryGreen,
                    fontSize: 22,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 14),

          // ==========================================
          // STATUS & TIE ANNOUNCEMENT BANNERS
          // ==========================================
          if (hasTieBreakerWinner &&
              !isTiedWithMe &&
              !isTieBreakerInProgress) ...[
            Builder(
              builder: (_) {
                final int? resolvedRank = tieBreakerWinnerRank;
                final String rankLabel = resolvedRank != null
                    ? (resolvedRank == 1
                          ? '1st Place (Rank #1)'
                          : resolvedRank == 2
                          ? '2nd Place (Rank #2)'
                          : resolvedRank == 3
                          ? '3rd Place (Rank #3)'
                          : 'Rank #$resolvedRank')
                    : (tieBreakerRankText.isNotEmpty
                          ? tieBreakerRankText
                          : 'the tie-breaker spot');
                final String ptSuffix = tieBreakerWinnerPoints > 0
                    ? ' (+$tieBreakerWinnerPoints tie-breaker ${tieBreakerWinnerPoints == 1 ? 'pt' : 'pts'})'
                    : '';

                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: didIWinTieBreaker
                          ? const [Color(0xFFECFDF5), Color(0xFFD1FAE5)]
                          : const [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: didIWinTieBreaker
                          ? primaryGreen
                          : const Color(0xFFF59E0B),
                      width: 1.5,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color:
                            (didIWinTieBreaker
                                    ? primaryGreen
                                    : const Color(0xFFF59E0B))
                                .withValues(alpha: 0.14),
                        blurRadius: 12,
                        offset: const Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(9),
                        decoration: BoxDecoration(
                          color: didIWinTieBreaker
                              ? const Color(0xFFBBF7D0)
                              : const Color(0xFFFDE68A),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.emoji_events_rounded,
                          color: didIWinTieBreaker
                              ? darkGreen
                              : const Color(0xFFB45309),
                          size: 24,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              didIWinTieBreaker
                                  ? 'TIE BREAKER WINNER'
                                  : 'TIE BREAKER RESULT',
                              style: TextStyle(
                                color: didIWinTieBreaker
                                    ? darkGreen
                                    : const Color(0xFF92400E),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 0.6,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              didIWinTieBreaker
                                  ? 'Congratulations! You won the Tie Breaker!'
                                  : '$tieBreakerWinnerName won the Tie Breaker!',
                              style: TextStyle(
                                color: didIWinTieBreaker
                                    ? const Color(0xFF14532D)
                                    : const Color(0xFF78350F),
                                fontSize: 14,
                                fontWeight: FontWeight.w900,
                                height: 1.25,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              didIWinTieBreaker
                                  ? 'You secured $rankLabel$ptSuffix.'
                                  : (isTiedContestant
                                        ? '$tieBreakerWinnerName secured $rankLabel$ptSuffix. You finished at Rank #${me.rank}.'
                                        : '$tieBreakerWinnerName secured $rankLabel$ptSuffix.'),
                              style: TextStyle(
                                color: didIWinTieBreaker
                                    ? const Color(0xFF166534)
                                    : const Color(0xFF92400E),
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                height: 1.35,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
          ],
          if (isTiedWithMe)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFF59E0B), width: 1.4),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: const BoxDecoration(
                      color: Color(0xFFFDE68A),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.balance_rounded,
                      color: Color(0xFFB45309),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Row(
                          children: [
                            Text(
                              "TIE DETECTED • TIE-BREAKER READY",
                              style: TextStyle(
                                color: Color(0xFF92400E),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 0.5,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          tiedWithMe.isNotEmpty
                              ? "You are tied with ${tiedWithMe.map((e) => e.name).join(', ')} with $displayedTotal pts!"
                              : "You are tied with other contestant(s) with $displayedTotal pts!",
                          style: const TextStyle(
                            color: Color(0xFF78350F),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w800,
                            height: 1.3,
                          ),
                        ),
                        const SizedBox(height: 3),
                        const Text(
                          "Please stay on this screen! A tie-breaker round will decide the final winner for this rank.",
                          style: TextStyle(
                            color: Color(0xFF92400E),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            )
          else if (isTieBreakerInProgress || otherTiedGroups.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFFFF7ED), Color(0xFFFFEDD5)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFFDBA74), width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFFEA580C).withValues(alpha: 0.12),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF97316).withValues(alpha: 0.22),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.balance_rounded,
                      color: Color(0xFFC2410C),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isTieBreakerInProgress
                              ? (tieBreakerRankText.isNotEmpty
                                    ? "TIE-BREAKER IN PROGRESS • $tieBreakerRankText"
                                    : "TIE-BREAKER IN PROGRESS")
                              : "TIE-BREAKER NOTICE",
                          style: const TextStyle(
                            color: Color(0xFF9A3412),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.5,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          isTieBreakerInProgress
                              ? (tieBreakerNames.isNotEmpty
                                    ? "A tie-breaker is currently in progress between: ${tieBreakerNames.join(' vs ')}."
                                    : "A tie-breaker is currently in progress between tied contestants.")
                              : "A tie-breaker will be conducted for Rank #${otherTiedGroups.first.key} between tied contestants (${otherTiedGroups.first.value.map((e) => e.name).join(', ')}).",
                          style: const TextStyle(
                            color: Color(0xFF7C2D12),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                          ),
                        ),
                        const SizedBox(height: 3),
                        const Text(
                          "You are not part of this tie-breaker. Please stand by while the tied contestants compete.",
                          style: TextStyle(
                            color: Color(0xFF9A3412),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            )
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: publishedWinners
                      ? [const Color(0xFFF0FDF4), const Color(0xFFDCFCE7)]
                      : [const Color(0xFFFFFBEB), const Color(0xFFFEF3C7)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: publishedWinners
                      ? const Color(0xFF86EFAC)
                      : const Color(0xFFFDE68A),
                  width: 1.2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: publishedWinners
                        ? primaryGreen.withValues(alpha: 0.08)
                        : const Color(0xFFF59E0B).withValues(alpha: 0.12),
                    blurRadius: 10,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: publishedWinners
                          ? const Color(0xFF86EFAC).withValues(alpha: 0.35)
                          : const Color(0xFFF59E0B).withValues(alpha: 0.22),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      publishedWinners
                          ? Icons.emoji_events_rounded
                          : Icons.campaign_rounded,
                      color: publishedWinners
                          ? darkGreen
                          : const Color(0xFFB45309),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          publishedWinners
                              ? "WINNERS ANNOUNCED"
                              : "QUIZ CONCLUDED",
                          style: TextStyle(
                            color: publishedWinners
                                ? darkGreen
                                : const Color(0xFF92400E),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 0.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          publishedWinners
                              ? "The Quiz Master has officially announced the winners!"
                              : "Please wait for the quizmaster to announce the winners.",
                          style: TextStyle(
                            color: publishedWinners
                                ? const Color(0xFF14532D)
                                : const Color(0xFF78350F),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

          const SizedBox(height: 18),

          // Points Breakdown by Level
          Row(
            children: [
              const Icon(
                Icons.analytics_outlined,
                size: 16,
                color: Color(0xFF047857),
              ),
              const SizedBox(width: 6),
              Text(
                "EACH LEVEL POINTS BREAKDOWN",
                style: TextStyle(
                  color: Colors.grey.shade700,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.4,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          for (final lvl in sortedLevels) ...[
            _buildLevelBreakdownCard(
              title: "Level $lvl",
              points: me.levelPoints[lvl] ?? 0,
              correct: correctByLevel[lvl] ?? 0,
              wrong: wrongByLevel[lvl] ?? 0,
              contest: contestByLevel[lvl] ?? 0,
            ),
            const SizedBox(height: 10),
          ],

          if (!showSeparateTieBreakerCard) ...[
            const SizedBox(height: 6),
            // Bottom reminder badge
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: isTieBreakerInProgress
                    ? const Color(0xFFFFF7ED)
                    : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isTieBreakerInProgress
                      ? const Color(0xFFFED7AA)
                      : const Color(0xFFE2E8F0),
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    isTieBreakerInProgress
                        ? Icons.balance_rounded
                        : (publishedWinners
                              ? Icons.emoji_events_rounded
                              : Icons.hourglass_top_rounded),
                    size: 16,
                    color: isTieBreakerInProgress
                        ? const Color(0xFFEA580C)
                        : (publishedWinners
                              ? primaryGreen
                              : const Color(0xFF64748B)),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      isTieBreakerInProgress
                          ? "Please wait, there's a tie breaker currently in progress."
                          : (publishedWinners
                                ? "Winners officially announced by the Quiz Master."
                                : "Please wait for the quizmaster to announce the winners."),
                      style: TextStyle(
                        color: isTieBreakerInProgress
                            ? const Color(0xFF9A3412)
                            : (publishedWinners
                                  ? const Color(0xFF14532D)
                                  : const Color(0xFF475569)),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    ),

    // ==========================================================
    // SEPARATE TIE BREAKER CARD (Strictly separated from Level 1, Level 2, etc.)
    // ==========================================================
    if (showSeparateTieBreakerCard) ...[
      const SizedBox(height: 14),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: const Color(0xFFFDE68A), width: 1.8),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.bolt_rounded,
                  size: 18,
                  color: Color(0xFFD97706),
                ),
                const SizedBox(width: 6),
                Text(
                  "TIE BREAKER POINTS BREAKDOWN",
                  style: TextStyle(
                    color: Colors.amber.shade900,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.4,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildLevelBreakdownCard(
              title: me.isManualTieBreak && tbCorrect == 0
                  ? "Tie Breaker (Manual Adjustment)"
                  : "Tie Breaker",
              points: (effectiveTbPoints > 0)
                  ? effectiveTbPoints
                  : (tbCorrect > 0 ? tbCorrect : 0),
              correct: tbCorrect,
              wrong: tbWrong,
              contest: tbContest,
              isTieBreaker: true,
              isManualTieBreak: me.isManualTieBreak,
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: isTieBreakerInProgress
                    ? const Color(0xFFFFF7ED)
                    : const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isTieBreakerInProgress
                      ? const Color(0xFFFED7AA)
                      : const Color(0xFFE2E8F0),
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    isTieBreakerInProgress
                        ? Icons.balance_rounded
                        : (publishedWinners
                              ? Icons.emoji_events_rounded
                              : Icons.hourglass_top_rounded),
                    size: 16,
                    color: isTieBreakerInProgress
                        ? const Color(0xFFEA580C)
                        : (publishedWinners
                              ? primaryGreen
                              : const Color(0xFF64748B)),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      isTieBreakerInProgress
                          ? "Please wait, there's a tie breaker currently in progress."
                          : (publishedWinners
                                ? "Winners officially announced by the Quiz Master."
                                : "Please wait for the quizmaster to announce the winners."),
                      style: TextStyle(
                        color: isTieBreakerInProgress
                            ? const Color(0xFF9A3412)
                            : (publishedWinners
                                  ? const Color(0xFF14532D)
                                  : const Color(0xFF475569)),
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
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
);
  }

  // ==========================================================
  // LEVEL BREAKDOWN CARD (Level, Points, Correct, Wrong, Contest)
  // ==========================================================
  Widget _buildLevelBreakdownCard({
    required String title,
    required int points,
    required int correct,
    required int wrong,
    required int contest,
    bool isTieBreaker = false,
    bool isManualTieBreak = false,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isTieBreaker ? const Color(0xFFFFFBEB) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isTieBreaker
              ? const Color(0xFFFDE68A)
              : const Color(0xFFE2E8F0),
          width: 1.2,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: isTieBreaker
                      ? const Color(0xFFFEF3C7)
                      : const Color(0xFFDCFCE7),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: isTieBreaker
                        ? const Color(0xFFF59E0B)
                        : const Color(0xFF86EFAC),
                    width: 1,
                  ),
                ),
                child: Text(
                  title.toUpperCase(),
                  style: TextStyle(
                    color: isTieBreaker
                        ? const Color(0xFF92400E)
                        : const Color(0xFF14532D),
                    fontWeight: FontWeight.w900,
                    fontSize: 12,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
              Text(
                "$points ${points == 1 ? 'pt' : 'pts'}",
                style: TextStyle(
                  color: isTieBreaker ? const Color(0xFFD97706) : primaryGreen,
                  fontWeight: FontWeight.w900,
                  fontSize: 16,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (isTieBreaker &&
              isManualTieBreak &&
              correct == 0 &&
              wrong == 0 &&
              contest == 0)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFFDE68A), width: 1),
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.gavel_rounded, size: 15, color: Color(0xFFB45309)),
                  SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      "Bracket tie-break priority awarded by Quiz Master",
                      style: TextStyle(
                        color: Color(0xFF92400E),
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else
            Row(
              children: [
                // CORRECT
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 7,
                      horizontal: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFF86EFAC),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.check_circle_rounded,
                          size: 14,
                          color: Color(0xFF16A34A),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            "$correct Correct",
                            style: const TextStyle(
                              color: Color(0xFF15803D),
                              fontWeight: FontWeight.w800,
                              fontSize: 11.5,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // WRONG
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 7,
                      horizontal: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFFFCA5A5),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.cancel_rounded,
                          size: 14,
                          color: Color(0xFFDC2626),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            "$wrong Wrong",
                            style: const TextStyle(
                              color: Color(0xFFB91C1C),
                              fontWeight: FontWeight.w800,
                              fontSize: 11.5,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // CONTEST
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 7,
                      horizontal: 8,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFFFDE68A),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.balance_rounded,
                          size: 14,
                          color: Color(0xFFD97706),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            "$contest Contest",
                            style: const TextStyle(
                              color: Color(0xFFB45309),
                              fontWeight: FontWeight.w800,
                              fontSize: 11.5,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _TallyParticipant {
  final String uid;
  final String name;
  final bool isTeam;
  final String teamName;
  final List<String> teamMembers;
  final Map<int, int> levelPoints;
  int tieBreakerPoints;
  final List<int> tieBreakerHistory;
  final bool isManualTieBreak;
  final bool isEliminated;
  int totalScore;
  final bool isMe;
  int rank = 1;

  int get regularScore {
    final lvlSum = levelPoints.values.fold<int>(0, (acc, v) => acc + v);
    if (lvlSum > 0) return lvlSum;
    return (totalScore - tieBreakerPoints).clamp(0, totalScore);
  }

  _TallyParticipant({
    required this.uid,
    required this.name,
    required this.isTeam,
    required this.teamName,
    required this.teamMembers,
    required this.levelPoints,
    required this.tieBreakerPoints,
    this.tieBreakerHistory = const [],
    this.isManualTieBreak = false,
    this.isEliminated = false,
    required this.totalScore,
    required this.isMe,
  });
}
