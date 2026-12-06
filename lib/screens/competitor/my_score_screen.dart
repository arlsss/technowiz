import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'competitor_dashboard.dart';
import 'technowiz_theme.dart';
import 'quiz_history_score_screen.dart';
import 'quiz_screen.dart';
import 'published_winners_dialog.dart';
import '../../navigation_persistence.dart';
import '../../services/canonical_ranking_service.dart';

class MyScoreScreen extends StatefulWidget {
  final String quizCode;

  const MyScoreScreen({super.key, required this.quizCode});

  @override
  State<MyScoreScreen> createState() => _MyScoreScreenState();
}

class _MyScoreScreenState extends State<MyScoreScreen> {
  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color darkGreen = Color(0xFF14532D);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color borderGreen = Color(0xFFDCEFE1);
  static const Color textDark = Color(0xFF172033);

  late final Stream<DocumentSnapshot<Map<String, dynamic>>> _sessionStream;
  late final Stream<QuerySnapshot<Map<String, dynamic>>> _scoresStream;
  bool _navigatedToPublishedWinners = false;

  @override
  void initState() {
    super.initState();
    PublishedWinnersTracker.registerActiveQuizScreen(widget.quizCode);
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);
    _sessionStream = sessionRef.snapshots();
    _scoresStream = sessionRef.collection('scores').snapshots();
    _saveCurrentState();
  }

  @override
  void dispose() {
    PublishedWinnersTracker.unregisterActiveQuizScreen(widget.quizCode);
    super.dispose();
  }

  Future<void> _saveCurrentState() async {
    await CompetitorNavPersistence.savePage(
      'my_score',
      quizCode: widget.quizCode,
    );
  }

  Future<void> _onExitScreen() async {
    final current = await CompetitorNavPersistence.getPage();
    if (current == 'my_score') {
      await CompetitorNavPersistence.savePage('history', clearQuiz: true);
    }
  }

  int _extractEffectiveScore(Map<String, dynamic> data) {
    int total = int.tryParse(data['score']?.toString() ?? '') ??
        int.tryParse(data['totalScore']?.toString() ?? '') ?? 0;
    int lvlSum = 0;
    if (data['scoredQuestions'] is Map) {
      (data['scoredQuestions'] as Map).forEach((k, v) {
        if (k.toString().startsWith('lvl_')) {
          lvlSum += int.tryParse(v.toString()) ?? 0;
        }
      });
    }
    if (lvlSum == 0) {
      for (int l = 1; l <= 20; l++) {
        final v = data['level${l}Score'] ?? data['level_$l'];
        if (v != null) lvlSum += int.tryParse(v.toString()) ?? 0;
      }
      if (data['levelScores'] is Map) {
        int mSum = 0;
        for (final v in (data['levelScores'] as Map).values) {
          if (v != null) mSum += int.tryParse(v.toString()) ?? 0;
        }
        if (mSum > lvlSum) lvlSum = mSum;
      }
    }
    final explicitReg = int.tryParse(data['regularScore']?.toString() ?? '');
    final tiePts = int.tryParse(data['tieBreakerScore']?.toString() ?? '') ?? 0;
    if (lvlSum > 0) {
      total = lvlSum + tiePts;
    } else if (explicitReg != null) {
      total = explicitReg + tiePts;
    }
    return total;
  }

  @override
  Widget build(BuildContext context) {
    final String? uid = FirebaseAuth.instance.currentUser?.uid;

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
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new_rounded, color: primaryGreen),
            onPressed: () async {
              await _onExitScreen();
              if (!context.mounted) return;
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              } else {
                Navigator.pushReplacement(
                  context,
                  MaterialPageRoute(builder: (_) => const CompetitorDashboard(initialPage: 'history')),
                );
              }
            },
          ),
          iconTheme: const IconThemeData(color: primaryGreen),
          title: const Text(
            "My Score",
            style: TextStyle(color: textDark, fontWeight: FontWeight.bold),
          ),
        ),
        body: PopScope(
          canPop: true,
          onPopInvokedWithResult: (didPop, _) async {
            if (didPop) {
              await _onExitScreen();
            }
          },
          child: SafeArea(
            child: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
              stream: _sessionStream,
              builder: (context, sessionSnap) {
                final sessionData = sessionSnap.data?.data() ?? {};
                final bool publishedWinners =
                    sessionData['publishedWinners'] == true;
                if (publishedWinners && !_navigatedToPublishedWinners) {
                  final rawAt =
                      sessionData['publishedWinnersAt'] ??
                      sessionData['finishedAt'];
                  final int token =
                      int.tryParse(
                        sessionData['publishedWinnersToken']?.toString() ?? '',
                      ) ??
                      (rawAt is Timestamp ? rawAt.millisecondsSinceEpoch : 1);
                  PublishedWinnersTracker.hasSeen(widget.quizCode, token).then((
                    seen,
                  ) {
                    if (!seen &&
                        mounted &&
                        context.mounted &&
                        !_navigatedToPublishedWinners) {
                      _navigatedToPublishedWinners = true;
                      CompetitorNavPersistence.savePage(
                        'quiz_screen',
                        quizCode: widget.quizCode,
                      );
                      Navigator.of(context, rootNavigator: true)
                          .pushAndRemoveUntil(
                            MaterialPageRoute(
                              builder: (_) =>
                                  QuizScreen(quizCode: widget.quizCode),
                            ),
                            (route) => route.isFirst,
                          );
                    }
                  });
                }
                final status =
                    sessionData['status']?.toString().trim().toLowerCase() ?? '';
                final isFinished =
                    status == 'finished' ||
                    status == 'completed' ||
                    status == 'ended';
                final quizTitle =
                    sessionData['title']?.toString().trim().isNotEmpty == true
                    ? sessionData['title'].toString().trim()
                    : '';

                return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                  stream: _scoresStream,
                  builder: (context, scoreSnap) {
                    if (!scoreSnap.hasData) {
                      return const Center(
                        child: CircularProgressIndicator(color: primaryGreen),
                      );
                    }

                    int liveScore = 0;
                    int liveTbScore = 0;
                    int? liveRank;
                    final scores = scoreSnap.data!.docs;

                    final userScoreDoc = scores
                        .where((d) => d.id == uid)
                        .firstOrNull;

                    if (userScoreDoc != null) {
                      final data = userScoreDoc.data();
                      liveScore = _extractEffectiveScore(data);
                      liveTbScore =
                          int.tryParse(
                            (data['tieBreakerScore'] ??
                                        data['tie_breaker_score'])
                                    ?.toString() ??
                                '',
                          ) ??
                          0;
                      final rawRank =
                          data['finalRank'] ?? data['rank'] ?? data['currentRank'];
                      liveRank = rawRank is num
                          ? rawRank.toInt()
                          : int.tryParse(rawRank?.toString() ?? '');
                    }

                    final officialRanks = CanonicalRankingService.parseOfficialRanks(
                      sessionData['officialFinalRanks'] ??
                          sessionData['officialRanks'],
                    );
                    if (uid != null && officialRanks.containsKey(uid)) {
                      liveRank = officialRanks[uid];
                    } else if (liveRank == null && uid != null) {
                      final sessionHistories =
                          CanonicalRankingService.parseSessionHistories(
                        sessionData['tieBreakerHistories'],
                      );
                      final sharedBrackets =
                          CanonicalRankingService.parseSharedBrackets(
                        sessionData['sharedTieBrackets'],
                      );
                      final inputs = scores.map((d) {
                        final sd = d.data();
                        final tbPts = int.tryParse(
                              (sd['tieBreakerScore'] ??
                                          sd['tie_breaker_score'])
                                      ?.toString() ??
                                  '',
                            ) ??
                            0;
                        final totalPts = _extractEffectiveScore(sd);
                        final explicitReg =
                            int.tryParse(sd['regularScore']?.toString() ?? '');
                        final regPts = explicitReg ??
                            (totalPts - tbPts).clamp(0, totalPts);
                        return CanonicalRankInput(
                          uid: d.id,
                          name: CanonicalRankingService.resolveDisplayName(
                            uid: d.id,
                            scoreData: sd,
                          ),
                          regularScore: regPts,
                          tieBreakerScore: tbPts,
                          tieBreakerHistory: sessionHistories[d.id] ??
                              CanonicalRankingService.parseHistory(
                                sd['tieBreakerHistory'],
                                fallbackTieBreakerScore: tbPts,
                                fallbackWonTieBreaker:
                                    sd['tieBreakerWon'] == true,
                              ),
                          tieBreakerManualAward:
                              sd['tieBreakerManualAward'] == true,
                          isEliminated:
                              sd['eliminated'] == true ||
                              sd['isEliminated'] == true ||
                              sd['status']?.toString().toLowerCase() ==
                                  'eliminated',
                        );
                      }).toList();
                      final ranked = CanonicalRankingService.computeRankings(
                        inputs,
                        sharedTieBrackets: sharedBrackets,
                      );
                      liveRank = ranked
                          .where((r) => r.uid == uid)
                          .map((r) => r.rank)
                          .firstOrNull;
                    }

                    final rankStyle = TechRankStyle.forRank(liveRank);
                    final placementTitle = rankStyle.label;
                    final rankTitle = liveRank == 1
                        ? "CONGRATULATIONS!"
                        : liveRank == 2
                        ? "EXCELLENT EFFORT!"
                        : liveRank == 3
                        ? "GREAT ACHIEVEMENT!"
                        : (liveRank != null && liveRank <= 10)
                        ? "TOP 10 FINISHER!"
                        : (isFinished ? "QUIZ FINISHED!" : "MY SCORE");

                    final rankSubtitle = liveRank == 1
                        ? "You finished at Rank #1 (Champion - Gold Trophy)!"
                        : liveRank == 2
                        ? "You finished at Rank #2 (Silver Trophy)!"
                        : liveRank == 3
                        ? "You finished at Rank #3 (Bronze Trophy)!"
                        : (liveRank != null && liveRank <= 10)
                        ? "You earned the Top 10 Badge at Rank #$liveRank!"
                        : (quizTitle.isNotEmpty
                              ? "$quizTitle - Code: ${widget.quizCode}"
                              : "Score updates automatically");

                    return SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 24,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 480),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              const TechArenaBadge(
                                label: 'TECHNOWIZ OFFICIAL SCORE RECORD',
                                icon: Icons.verified_rounded,
                              ),
                              const SizedBox(height: 18),
                              Tech3DTrophyWidget(
                                rank: liveRank ?? 1,
                                size: 130,
                              ),
                              const SizedBox(height: 18),
                              Text(
                                rankTitle,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: darkGreen,
                                  fontSize: 30,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: -0.3,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                rankSubtitle,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: Colors.black54,
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(height: 22),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(24),
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(24),
                                  border: Border.all(
                                    color: borderGreen,
                                    width: 1.5,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: primaryGreen.withValues(alpha: 0.08),
                                      blurRadius: 18,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  children: [
                                    const Text(
                                      "YOUR FINAL SCORE",
                                      style: TextStyle(
                                        color: Colors.grey,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.4,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      "$liveScore",
                                      style: const TextStyle(
                                        color: primaryGreen,
                                        fontSize: 56,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                    if (liveTbScore > 0) ...[
                                      const SizedBox(height: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFFFFBEB),
                                          borderRadius: BorderRadius.circular(14),
                                          border: Border.all(
                                            color: const Color(0xFFFCD34D),
                                          ),
                                        ),
                                        child: Text(
                                          "⚡ Includes +$liveTbScore Tie Breaker ${liveTbScore == 1 ? 'pt' : 'pts'}",
                                          style: const TextStyle(
                                            color: Color(0xFFB45309),
                                            fontSize: 12,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ),
                                    ],
                                    const SizedBox(height: 10),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 18,
                                        vertical: 9,
                                      ),
                                      decoration: BoxDecoration(
                                        color: rankStyle.bgColor,
                                        borderRadius: BorderRadius.circular(20),
                                        border: Border.all(
                                          color: rankStyle.borderColor,
                                          width: 1.5,
                                        ),
                                      ),
                                      child: Text(
                                        placementTitle,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: rankStyle.primaryColor,
                                          fontSize: 15,
                                          fontWeight: FontWeight.w900,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    const Text(
                                      "Score updates automatically",
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: Colors.black45,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 26),
                              if (isFinished) ...[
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
                                      await _saveCurrentState();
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
                                const SizedBox(height: 14),
                              ],
                              SizedBox(
                                width: double.infinity,
                                height: 58,
                                child: ElevatedButton.icon(
                                  icon: const Icon(Icons.assignment_turned_in_rounded),
                                  onPressed: () async {
                                    await CompetitorNavPersistence.savePage(
                                      'quiz_history_score',
                                      quizCode: widget.quizCode,
                                      quizTitle: quizTitle,
                                    );
                                    if (!context.mounted) return;
                                    await Navigator.push(
                                      context,
                                      MaterialPageRoute(
                                        builder: (_) => QuizHistoryScoreScreen(
                                          quizCode: widget.quizCode,
                                          quizTitle: quizTitle,
                                        ),
                                      ),
                                    );
                                    await _saveCurrentState();
                                  },
                                  label: const Text(
                                    "VIEW HISTORY SCORE",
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
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
