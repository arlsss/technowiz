import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import '../../navigation_persistence.dart';

/// Model representing a single competitor badge
class BadgeItem {
  final String id;
  final String title;
  final String subtitle;
  final String description;
  final String requirement;
  final String category; // 'Rankings', 'Mastery', 'Milestones'
  final Color color;
  final IconData icon;
  final String? trophyAsset;
  final bool isUnlocked;
  final int currentProgress;
  final int maxProgress;
  final DateTime? unlockedAt;
  final String? earnedDetails;

  const BadgeItem({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.description,
    required this.requirement,
    required this.category,
    required this.color,
    required this.icon,
    this.trophyAsset,
    required this.isUnlocked,
    required this.currentProgress,
    required this.maxProgress,
    this.unlockedAt,
    this.earnedDetails,
  });

  double get progressRatio => maxProgress > 0
      ? (currentProgress / maxProgress).clamp(0.0, 1.0)
      : (isUnlocked ? 1.0 : 0.0);
}

/// Standalone Badges View embedded inside CompetitorDashboard
class ContestantBadgesView extends StatefulWidget {
  final bool mobile;
  final Widget? mobileHeader;

  const ContestantBadgesView({
    super.key,
    required this.mobile,
    this.mobileHeader,
  });

  @override
  State<ContestantBadgesView> createState() => _ContestantBadgesViewState();
}

class _ContestantBadgesViewState extends State<ContestantBadgesView> {
  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color softBorder = Color(0xFFDCEFE1);
  static const Color textDark = Color(0xFF172033);

  bool _loading = true;
  String? _error;
  String _selectedCategory = 'All'; // 'All', 'Rankings', 'Mastery', 'Milestones', 'Prestige', 'Unlocked'

  List<BadgeItem> _badges = [];
  int _totalCompletedQuizzes = 0;
  int _totalPoints = 0;
  int _goldCount = 0;
  int _silverCount = 0;
  int _bronzeCount = 0;
  int _top10Count = 0;
  bool _isGrandmaster = false;
  String _contestantDisplayName = 'Contestant';
  String _teamName = '';
  String _schoolName = '';
  StreamSubscription<User?>? _authSub;

  @override
  void initState() {
    super.initState();
    _restoreSavedCategory();
    _loadUserBadges();
    _authSub = FirebaseAuth.instance.authStateChanges().listen((u) {
      if (u != null && mounted) {
        _loadUserBadges();
      }
    });
  }

  @override
  void dispose() {
    _authSub?.cancel();
    super.dispose();
  }

  Future<void> _restoreSavedCategory() async {
    final saved = await CompetitorNavPersistence.getString(
      CompetitorNavPersistence.badgesCategoryKey,
    );
    const valid = {
      'All',
      'Rankings',
      'Mastery',
      'Milestones',
      'Prestige',
      'Unlocked',
    };
    if (saved != null && valid.contains(saved) && mounted) {
      setState(() {
        _selectedCategory = saved;
      });
    }
  }

  Future<void> _loadUserBadges() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      if (mounted && _badges.isEmpty) {
        setState(() {
          _loading = true;
        });
      }
      return;
    }

    if (mounted && _badges.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    int intFrom(dynamic v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      return int.tryParse(v?.toString() ?? '') ?? 0;
    }

    try {
      final uid = user.uid;

      // 1. Fetch user's stored badges, Grandmaster flags, and high-water stats
      Map<String, dynamic> userData = {};
      try {
        final userDoc =
            await FirebaseFirestore.instance.collection('users').doc(uid).get();
        userData = userDoc.data() ?? {};
      } catch (_) {}

      _contestantDisplayName = (userData['displayName'] ??
              userData['name'] ??
              user.displayName ??
              'Contestant')
          .toString()
          .trim();
      _teamName = (userData['teamName'] ?? '').toString().trim();
      _schoolName = (userData['schoolName'] ?? userData['address'] ?? '')
          .toString()
          .trim();

      final storedStats = userData['badgeStats'] is Map
          ? Map<String, dynamic>.from(userData['badgeStats'] as Map)
          : const <String, dynamic>{};

      // 2. Fetch past quiz sessions safely (with fallback if createdAt index/order fails)
      List<QueryDocumentSnapshot<Map<String, dynamic>>> sessionDocs = [];
      try {
        final quizSessionsSnap = await FirebaseFirestore.instance
            .collection('quiz_sessions')
            .orderBy('createdAt', descending: true)
            .limit(50)
            .get();
        sessionDocs = quizSessionsSnap.docs;
      } catch (_) {
        try {
          final fallbackSnap = await FirebaseFirestore.instance
              .collection('quiz_sessions')
              .limit(50)
              .get();
          sessionDocs = fallbackSnap.docs;
        } catch (_) {}
      }

      int completedQuizzes = 0;
      int totalCumulativeScore = 0;
      int goldTrophies = 0;
      int silverTrophies = 0;
      int bronzeTrophies = 0;
      int top10Finishes = 0;

      int perfectQuizCount = 0;
      int level1MasteryCount = 0;
      int level2MasteryCount = 0;
      int level3MasteryCount = 0;
      int clincherCorrectCount = 0;
      int maxStreak = 0;

      final activeSessions = sessionDocs.where((sessionDoc) {
        final sessionData = sessionDoc.data();
        return sessionData['deleted'] != true &&
            sessionData['isDeleted'] != true &&
            sessionData['status']?.toString().toLowerCase() != 'deleted';
      }).toList();

      // Fetch per-session score & response docs in parallel with isolated error handling
      // so a single restricted/deleted session never resets all badges to 0.
      final sessionResults = await Future.wait(
        activeSessions.map((sessionDoc) async {
          try {
            final scoreDoc = await sessionDoc.reference
                .collection('scores')
                .doc(uid)
                .get();
            if (!scoreDoc.exists) return null;
            List<QueryDocumentSnapshot<Map<String, dynamic>>> responses = [];
            try {
              final responsesSnap = await sessionDoc.reference
                  .collection('answers')
                  .doc(uid)
                  .collection('responses')
                  .get();
              responses = responsesSnap.docs;
            } catch (_) {}
            return (
              sessionData: sessionDoc.data(),
              scoreData: scoreDoc.data() ?? <String, dynamic>{},
              responses: responses,
            );
          } catch (_) {
            return null;
          }
        }),
      );

      for (final result in sessionResults) {
        if (result == null) continue;
        final sessionData = result.sessionData;
        final scoreData = result.scoreData;

        completedQuizzes++;
        final score = int.tryParse(scoreData['score']?.toString() ?? '') ?? 0;
        totalCumulativeScore += score;

        final officialFinalRanks = sessionData['officialFinalRanks'];
        final rawOfficialRank =
            officialFinalRanks is Map ? officialFinalRanks[uid] : null;
        final rankRaw =
            rawOfficialRank ?? scoreData['finalRank'] ?? scoreData['rank'];
        final rank = rankRaw is num
            ? rankRaw.toInt()
            : int.tryParse(rankRaw?.toString() ?? '');

        if (rank == 1) {
          goldTrophies++;
        } else if (rank == 2) {
          silverTrophies++;
        } else if (rank == 3) {
          bronzeTrophies++;
        } else if (rank != null && rank >= 4 && rank <= 10) {
          top10Finishes++;
        }

        if (result.responses.isNotEmpty) {
          int qTotal = result.responses.length;
          int qCorrect = 0;
          int currentStreak = 0;

          final lvl1Total = <bool>[];
          final lvl2Total = <bool>[];
          final lvl3Total = <bool>[];

          for (final rDoc in result.responses) {
            final rData = rDoc.data();
            final isCorrect = rData['isCorrect'] == true ||
                rData['answerStatus'] == 'correct' ||
                rData['contestStatus'] == 'approved';

            if (isCorrect) {
              qCorrect++;
              currentStreak++;
              if (currentStreak > maxStreak) {
                maxStreak = currentStreak;
              }
            } else {
              currentStreak = 0;
            }

            final bool isTb = rData['isTieBreaker'] == true ||
                rDoc.id.startsWith('tb_') ||
                rData['level'] == 0;
            final levelVal = rData['level']?.toString().toLowerCase() ?? '';
            if (isTb ||
                levelVal.contains('4') ||
                levelVal.contains('clincher') ||
                levelVal.contains('tie')) {
              if (isCorrect) clincherCorrectCount++;
            } else if (levelVal.contains('1') || levelVal.contains('easy')) {
              lvl1Total.add(isCorrect);
            } else if (levelVal.contains('2') || levelVal.contains('moderate')) {
              lvl2Total.add(isCorrect);
            } else if (levelVal.contains('3') || levelVal.contains('difficult')) {
              lvl3Total.add(isCorrect);
            }
          }

          if (qTotal >= 10 && qCorrect == qTotal) {
            perfectQuizCount++;
          }
          if (lvl1Total.length >= 3 && lvl1Total.every((c) => c)) {
            level1MasteryCount++;
          }
          if (lvl2Total.length >= 3 && lvl2Total.every((c) => c)) {
            level2MasteryCount++;
          }
          if (lvl3Total.length >= 3 && lvl3Total.every((c) => c)) {
            level3MasteryCount++;
          }
        }
      }

      // Preserve career high-water marks even if older quiz_sessions are archived/deleted
      final storedQuizzes = intFrom(storedStats['completedQuizzes']);
      final storedPoints = intFrom(storedStats['totalPoints']);
      final storedGold = intFrom(storedStats['goldTrophies']);
      final storedSilver = intFrom(storedStats['silverTrophies']);
      final storedBronze = intFrom(storedStats['bronzeTrophies']);
      final storedTop10 = intFrom(storedStats['top10Finishes']);
      final storedPerfect = intFrom(storedStats['perfectQuizCount']);
      final storedLvl1 = intFrom(storedStats['level1MasteryCount']);
      final storedLvl2 = intFrom(storedStats['level2MasteryCount']);
      final storedLvl3 = intFrom(storedStats['level3MasteryCount']);
      final storedClincher = intFrom(storedStats['clincherCorrectCount']);
      final storedStreak = intFrom(storedStats['maxStreak']);

      if (storedQuizzes > completedQuizzes) completedQuizzes = storedQuizzes;
      if (storedPoints > totalCumulativeScore) {
        totalCumulativeScore = storedPoints;
      }
      if (storedGold > goldTrophies) goldTrophies = storedGold;
      if (storedSilver > silverTrophies) silverTrophies = storedSilver;
      if (storedBronze > bronzeTrophies) bronzeTrophies = storedBronze;
      if (storedTop10 > top10Finishes) top10Finishes = storedTop10;
      if (storedPerfect > perfectQuizCount) perfectQuizCount = storedPerfect;
      if (storedLvl1 > level1MasteryCount) level1MasteryCount = storedLvl1;
      if (storedLvl2 > level2MasteryCount) level2MasteryCount = storedLvl2;
      if (storedLvl3 > level3MasteryCount) level3MasteryCount = storedLvl3;
      if (storedClincher > clincherCorrectCount) {
        clincherCorrectCount = storedClincher;
      }
      if (storedStreak > maxStreak) maxStreak = storedStreak;

      final podiumTotal = goldTrophies + silverTrophies + bronzeTrophies;
      final totalTop10 = podiumTotal + top10Finishes;

      // 3. Assemble all 18 prerequisite badges (harder missions) + Grandmaster #19
      // Grandmaster / Hall of Fame Certificate strictly requires 100% (all 18/18 unlocked).
      final prerequisiteBadges = <BadgeItem>[
        // --- RANKINGS & TROPHIES (5) ---
        BadgeItem(
          id: 'champion_gold',
          title: 'Champion',
          subtitle: '2x Gold Trophy Winner',
          category: 'Rankings',
          description:
              'Finished Rank #1 as the official Champion in 2 TechNoWiz competitions.',
          requirement: 'Win 1st place (Gold) in at least 2 official quiz tournaments.',
          color: const Color(0xFFEAB308),
          icon: Icons.emoji_events_rounded,
          trophyAsset: 'assets/trophies/gold_trophy_3d.jpg',
          isUnlocked: goldTrophies >= 2,
          currentProgress: goldTrophies.clamp(0, 2),
          maxProgress: 2,
          earnedDetails: goldTrophies >= 2 ? '$goldTrophies Gold Won' : null,
        ),
        BadgeItem(
          id: 'runner_up_silver',
          title: '1st Runner-Up',
          subtitle: '2x Silver Trophy Winner',
          category: 'Rankings',
          description:
              'Finished Rank #2 as the 1st Runner-Up across 2 official quiz sessions.',
          requirement: 'Win 2nd place (Silver) in at least 2 official quiz tournaments.',
          color: const Color(0xFF94A3B8),
          icon: Icons.emoji_events_rounded,
          trophyAsset: 'assets/trophies/silver_trophy_3d.jpg',
          isUnlocked: silverTrophies >= 2,
          currentProgress: silverTrophies.clamp(0, 2),
          maxProgress: 2,
          earnedDetails: silverTrophies >= 2 ? '$silverTrophies Silver Won' : null,
        ),
        BadgeItem(
          id: 'bronze_finisher',
          title: '2nd Runner-Up',
          subtitle: '2x Bronze Trophy Winner',
          category: 'Rankings',
          description:
              'Finished Rank #3 as the 2nd Runner-Up on the podium in 2 competitions.',
          requirement: 'Win 3rd place (Bronze) in at least 2 official quiz tournaments.',
          color: const Color(0xFFD97706),
          icon: Icons.emoji_events_rounded,
          trophyAsset: 'assets/trophies/bronze_trophy_3d.jpg',
          isUnlocked: bronzeTrophies >= 2,
          currentProgress: bronzeTrophies.clamp(0, 2),
          maxProgress: 2,
          earnedDetails: bronzeTrophies >= 2 ? '$bronzeTrophies Bronze Won' : null,
        ),
        BadgeItem(
          id: 'top10_elite',
          title: 'Top 10 Finisher',
          subtitle: '5x Official Top 10 Medal',
          category: 'Rankings',
          description:
              'Secured a spot among the elite Top 10 finalists in 5 separate quiz tournaments.',
          requirement: 'Finish within the Top 10 in at least 5 official quiz competitions.',
          color: const Color(0xFF16A34A),
          icon: Icons.workspace_premium_rounded,
          trophyAsset: 'assets/trophies/top10_badge_3d.jpg',
          isUnlocked: totalTop10 >= 5,
          currentProgress: totalTop10.clamp(0, 5),
          maxProgress: 5,
          earnedDetails: totalTop10 >= 5 ? '$totalTop10 Top 10 Finishes' : null,
        ),
        BadgeItem(
          id: 'podium_regular',
          title: 'Podium Regular',
          subtitle: '5x Podium Finish',
          category: 'Rankings',
          description:
              'Proven elite consistency by reaching the Top 3 podium across 5 different quizzes.',
          requirement: 'Reach Rank 1, 2, or 3 in at least 5 official quizzes.',
          color: const Color(0xFF7C3AED),
          icon: Icons.military_tech_rounded,
          isUnlocked: podiumTotal >= 5,
          currentProgress: podiumTotal.clamp(0, 5),
          maxProgress: 5,
          earnedDetails: podiumTotal >= 5 ? '$podiumTotal Podiums' : null,
        ),

        // --- ACCURACY & MASTERY (5) ---
        BadgeItem(
          id: 'flawless_victory',
          title: 'Flawless Score',
          subtitle: '100% Accuracy (10+ Qs)',
          category: 'Mastery',
          description:
              'Completed a full tournament of 10 or more questions with zero mistakes.',
          requirement: 'Score 100% correct in a full quiz with at least 10 questions.',
          color: const Color(0xFF0284C7),
          icon: Icons.verified_rounded,
          isUnlocked: perfectQuizCount >= 1,
          currentProgress: perfectQuizCount.clamp(0, 1),
          maxProgress: 1,
          earnedDetails: perfectQuizCount >= 1 ? 'Perfect Accuracy' : null,
        ),
        BadgeItem(
          id: 'easy_breezy',
          title: 'Easy Breezy',
          subtitle: '3x Level 1 Specialist',
          category: 'Mastery',
          description:
              'Mastered all Level 1 questions without a single mistake across 3 quizzes.',
          requirement: 'Score 100% on Level 1 (min. 3 questions) in 3 separate quizzes.',
          color: const Color(0xFF16A34A),
          icon: Icons.bolt_rounded,
          isUnlocked: level1MasteryCount >= 3,
          currentProgress: level1MasteryCount.clamp(0, 3),
          maxProgress: 3,
          earnedDetails:
              level1MasteryCount >= 3 ? '$level1MasteryCount Perfect Lvl 1' : null,
        ),
        BadgeItem(
          id: 'moderate_master',
          title: 'Moderate Master',
          subtitle: '3x Level 2 Specialist',
          category: 'Mastery',
          description:
              'Conquered all Level 2 questions with flawless precision across 3 quizzes.',
          requirement: 'Score 100% on Level 2 (min. 3 questions) in 3 separate quizzes.',
          color: const Color(0xFFD97706),
          icon: Icons.psychology_rounded,
          isUnlocked: level2MasteryCount >= 3,
          currentProgress: level2MasteryCount.clamp(0, 3),
          maxProgress: 3,
          earnedDetails:
              level2MasteryCount >= 3 ? '$level2MasteryCount Perfect Lvl 2' : null,
        ),
        BadgeItem(
          id: 'difficult_conqueror',
          title: 'Difficult Conqueror',
          subtitle: '3x Level 3 Specialist',
          category: 'Mastery',
          description:
              'Triumphed over the hardest Level 3 questions flawlessly across 3 quizzes.',
          requirement: 'Score 100% on Level 3 (min. 3 questions) in 3 separate quizzes.',
          color: const Color(0xFFDC2626),
          icon: Icons.stars_rounded,
          isUnlocked: level3MasteryCount >= 3,
          currentProgress: level3MasteryCount.clamp(0, 3),
          maxProgress: 3,
          earnedDetails:
              level3MasteryCount >= 3 ? '$level3MasteryCount Perfect Lvl 3' : null,
        ),
        BadgeItem(
          id: 'clincher_survivor',
          title: 'Clincher Clutch',
          subtitle: '3x Tie-Breaker Wins',
          category: 'Mastery',
          description:
              'Held nerve under extreme pressure and answered 3 Tie-Breaker questions correctly.',
          requirement: 'Correctly answer at least 3 Clincher / Tie-Breaker questions.',
          color: const Color(0xFF9333EA),
          icon: Icons.flash_on_rounded,
          isUnlocked: clincherCorrectCount >= 3,
          currentProgress: clincherCorrectCount.clamp(0, 3),
          maxProgress: 3,
          earnedDetails:
              clincherCorrectCount >= 3 ? '$clincherCorrectCount Clutch Wins' : null,
        ),

        // --- MILESTONES & PARTICIPATION (4) ---
        BadgeItem(
          id: 'tech_novice',
          title: 'Arena Challenger',
          subtitle: '3 Competitions Completed',
          category: 'Milestones',
          description:
              'Proved dedication by completing your first 3 official TechNoWiz competitions.',
          requirement: 'Participate and complete at least 3 official quizzes.',
          color: const Color(0xFF059669),
          icon: Icons.flag_rounded,
          isUnlocked: completedQuizzes >= 3,
          currentProgress: completedQuizzes.clamp(0, 3),
          maxProgress: 3,
          earnedDetails:
              completedQuizzes >= 3 ? '$completedQuizzes Quizzes Done' : null,
        ),
        BadgeItem(
          id: 'streak_master',
          title: 'On Fire',
          subtitle: '10-Answer Win Streak',
          category: 'Milestones',
          description:
              'Answered 10 questions in a row correctly without making a single mistake.',
          requirement: 'Achieve a continuous streak of 10 correct answers.',
          color: const Color(0xFFEA580C),
          icon: Icons.local_fire_department_rounded,
          isUnlocked: maxStreak >= 10,
          currentProgress: maxStreak.clamp(0, 10),
          maxProgress: 10,
          earnedDetails: maxStreak >= 10 ? '$maxStreak Streak' : null,
        ),
        BadgeItem(
          id: 'quiz_veteran',
          title: 'Quiz Veteran',
          subtitle: '10 Competitions Completed',
          category: 'Milestones',
          description:
              'Demonstrated serious commitment by participating in 10 full quiz sessions.',
          requirement: 'Complete at least 10 official quiz competitions.',
          color: const Color(0xFF2563EB),
          icon: Icons.shield_rounded,
          isUnlocked: completedQuizzes >= 10,
          currentProgress: completedQuizzes.clamp(0, 10),
          maxProgress: 10,
          earnedDetails:
              completedQuizzes >= 10 ? '$completedQuizzes Quizzes' : null,
        ),
        BadgeItem(
          id: 'point_collector',
          title: 'Point Collector',
          subtitle: '100+ Career Points',
          category: 'Milestones',
          description:
              'Accumulated an impressive total of 100 or more points in your career.',
          requirement: 'Earn 100 total cumulative points across all quizzes.',
          color: const Color(0xFFCA8A04),
          icon: Icons.monetization_on_rounded,
          isUnlocked: totalCumulativeScore >= 100,
          currentProgress: totalCumulativeScore.clamp(0, 100),
          maxProgress: 100,
          earnedDetails:
              totalCumulativeScore >= 100 ? '$totalCumulativeScore pts' : null,
        ),

        // --- PRESTIGE & LEGEND TIER BADGES (4 prerequisites) ---
        BadgeItem(
          id: 'half_century_scorer',
          title: 'Century Legend',
          subtitle: '250+ Career Points',
          category: 'Prestige',
          description:
              'Accumulated an extraordinary total of 250 or more points across your TechNoWiz career.',
          requirement:
              'Earn 250 cumulative career points across all quiz competitions.',
          color: const Color(0xFF6366F1),
          icon: Icons.diamond_rounded,
          isUnlocked: totalCumulativeScore >= 250,
          currentProgress: totalCumulativeScore.clamp(0, 250),
          maxProgress: 250,
          earnedDetails:
              totalCumulativeScore >= 250 ? '$totalCumulativeScore pts' : null,
        ),
        BadgeItem(
          id: 'quiz_legend_veteran',
          title: 'Quiz Legend',
          subtitle: '20 Tournaments Completed',
          category: 'Prestige',
          description:
              'Demonstrated enduring mastery and passion by completing 20 full official tournaments.',
          requirement: 'Complete at least 20 official quiz competitions.',
          color: const Color(0xFF8B5CF6),
          icon: Icons.workspace_premium_rounded,
          isUnlocked: completedQuizzes >= 20,
          currentProgress: completedQuizzes.clamp(0, 20),
          maxProgress: 20,
          earnedDetails:
              completedQuizzes >= 20 ? '$completedQuizzes Quizzes' : null,
        ),
        BadgeItem(
          id: 'triple_crown',
          title: 'Five-Time Crown',
          subtitle: '5x Gold Champion',
          category: 'Prestige',
          description:
              'Conquered 5 separate official tournaments with 1st place Championship victories.',
          requirement: 'Win Rank #1 (Gold Trophy) in at least 5 tournaments.',
          color: const Color(0xFFD97706),
          icon: Icons.emoji_events_rounded,
          trophyAsset: 'assets/trophies/gold_trophy_3d.jpg',
          isUnlocked: goldTrophies >= 5,
          currentProgress: goldTrophies.clamp(0, 5),
          maxProgress: 5,
          earnedDetails: goldTrophies >= 5 ? '$goldTrophies Titles' : null,
        ),
        BadgeItem(
          id: 'speed_demon',
          title: 'Unstoppable Streak',
          subtitle: '15-Answer Streak Master',
          category: 'Prestige',
          description:
              'Demonstrated lightning reflexes and supreme accuracy with a 15-question winning streak.',
          requirement:
              'Achieve a continuous winning streak of at least 15 correct answers.',
          color: const Color(0xFF06B6D4),
          icon: Icons.electric_bolt_rounded,
          isUnlocked: maxStreak >= 15,
          currentProgress: maxStreak.clamp(0, 15),
          maxProgress: 15,
          earnedDetails: maxStreak >= 15 ? '$maxStreak Streak' : null,
        ),
      ];

      // Strictly require 100% completion (ALL 18 prerequisite badges) before
      // unlocking Grandmaster Elite (#19) & the Hall of Fame Certificate.
      final prereqUnlockedCount =
          prerequisiteBadges.where((b) => b.isUnlocked).length;
      final int totalPrereqs = prerequisiteBadges.length; // 18
      final bool isGrandmasterAchieved = prereqUnlockedCount >= totalPrereqs;

      final computedBadges = <BadgeItem>[
        ...prerequisiteBadges,
        BadgeItem(
          id: 'grandmaster_elite',
          title: 'Grandmaster Elite',
          subtitle: '100% All Badges Master',
          category: 'Prestige',
          description:
              'Unlocked 100% of all 18 Ranking, Mastery, Milestone, and Prestige badges to enter the official Hall of Fame.',
          requirement:
              'Unlock all 18 other Championship & Prestige badges (100% completion).',
          color: const Color(0xFFEAB308),
          icon: Icons.stars_rounded,
          isUnlocked: isGrandmasterAchieved,
          currentProgress: prereqUnlockedCount.clamp(0, totalPrereqs),
          maxProgress: totalPrereqs,
          earnedDetails: isGrandmasterAchieved ? '100% Grandmaster' : null,
        ),
      ];

      final unlockedIds = computedBadges
          .where((b) => b.isUnlocked)
          .map((b) => b.id)
          .toList();

      // Persist synced badges, 100% Grandmaster status, and career high-water stats
      final bool statsImproved = completedQuizzes > storedQuizzes ||
          totalCumulativeScore > storedPoints ||
          goldTrophies > storedGold ||
          silverTrophies > storedSilver ||
          bronzeTrophies > storedBronze ||
          top10Finishes > storedTop10 ||
          perfectQuizCount > storedPerfect ||
          level1MasteryCount > storedLvl1 ||
          level2MasteryCount > storedLvl2 ||
          level3MasteryCount > storedLvl3 ||
          clincherCorrectCount > storedClincher ||
          maxStreak > storedStreak;

      final bool grandmasterFlagChanged =
          (userData['isGrandmaster'] == true) != isGrandmasterAchieved ||
          (userData['hallOfFame'] == true) != isGrandmasterAchieved;

      if (statsImproved || grandmasterFlagChanged) {
        try {
          final Map<String, dynamic> updatePayload = {
            'unlockedBadges': unlockedIds,
            'isGrandmaster': isGrandmasterAchieved,
            'hallOfFame': isGrandmasterAchieved,
            if (isGrandmasterAchieved) 'grandmasterTitle': 'Grandmaster',
          };
          if (statsImproved) {
            updatePayload['badgeStats'] = {
              'completedQuizzes': completedQuizzes,
              'totalPoints': totalCumulativeScore,
              'goldTrophies': goldTrophies,
              'silverTrophies': silverTrophies,
              'bronzeTrophies': bronzeTrophies,
              'top10Finishes': top10Finishes,
              'perfectQuizCount': perfectQuizCount,
              'level1MasteryCount': level1MasteryCount,
              'level2MasteryCount': level2MasteryCount,
              'level3MasteryCount': level3MasteryCount,
              'clincherCorrectCount': clincherCorrectCount,
              'maxStreak': maxStreak,
            };
          }
          await FirebaseFirestore.instance.collection('users').doc(uid).set(
                updatePayload,
                SetOptions(merge: true),
              );
        } catch (_) {}
      }

      if (mounted) {
        setState(() {
          _badges = computedBadges;
          _totalCompletedQuizzes = completedQuizzes;
          _totalPoints = totalCumulativeScore;
          _goldCount = goldTrophies;
          _silverCount = silverTrophies;
          _bronzeCount = bronzeTrophies;
          _top10Count = top10Finishes;
          _isGrandmaster = isGrandmasterAchieved;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Error loading badges: $e';
          _badges = _buildDefaultBadges();
          _loading = false;
        });
      }
    }
  }

  List<BadgeItem> _buildDefaultBadges() {
    return [
      const BadgeItem(
        id: 'champion_gold',
        title: 'Champion',
        subtitle: 'Gold Trophy Winner',
        category: 'Rankings',
        description: 'Finish Rank #1 as the Champion in a competition.',
        requirement: 'Win 1st place in any official quiz.',
        color: Color(0xFFEAB308),
        icon: Icons.emoji_events_rounded,
        trophyAsset: 'assets/trophies/gold_trophy_3d.jpg',
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'runner_up_silver',
        title: '1st Runner-Up',
        subtitle: 'Silver Trophy Winner',
        category: 'Rankings',
        description: 'Finish Rank #2 in an official quiz session.',
        requirement: 'Win 2nd place in any official quiz.',
        color: Color(0xFF94A3B8),
        icon: Icons.emoji_events_rounded,
        trophyAsset: 'assets/trophies/silver_trophy_3d.jpg',
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'bronze_finisher',
        title: '2nd Runner-Up',
        subtitle: 'Bronze Trophy Winner',
        category: 'Rankings',
        description: 'Finish Rank #3 on the official podium.',
        requirement: 'Win 3rd place in any official quiz.',
        color: Color(0xFFD97706),
        icon: Icons.emoji_events_rounded,
        trophyAsset: 'assets/trophies/bronze_trophy_3d.jpg',
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'top10_elite',
        title: 'Top 10 Finisher',
        subtitle: 'Official Top 10 Medal',
        category: 'Rankings',
        description: 'Finish within Rank 4 to 10 in any competition.',
        requirement: 'Finish in the Top 10 of any quiz.',
        color: Color(0xFF16A34A),
        icon: Icons.workspace_premium_rounded,
        trophyAsset: 'assets/trophies/top10_badge_3d.jpg',
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'tech_novice',
        title: 'First Blood',
        subtitle: 'Debut Competitor',
        category: 'Milestones',
        description: 'Complete your first official TechNoWiz quiz.',
        requirement: 'Complete 1 official quiz.',
        color: Color(0xFF059669),
        icon: Icons.flag_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'flawless_victory',
        title: 'Flawless Score',
        subtitle: '100% Accuracy',
        category: 'Mastery',
        description: 'Complete a quiz with 100% accuracy.',
        requirement: 'Get zero wrong answers in a full quiz.',
        color: Color(0xFF0284C7),
        icon: Icons.verified_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 1,
      ),
      const BadgeItem(
        id: 'half_century_scorer',
        title: 'Century Contender',
        subtitle: '50+ Career Points',
        category: 'Prestige',
        description: 'Earn 50 cumulative career points across all quiz competitions.',
        requirement: 'Reach 50 total career points.',
        color: Color(0xFF6366F1),
        icon: Icons.diamond_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 50,
      ),
      const BadgeItem(
        id: 'quiz_legend_veteran',
        title: 'Quiz Legend',
        subtitle: '10 Tournaments Completed',
        category: 'Prestige',
        description: 'Complete at least 10 quiz competitions.',
        requirement: 'Participate in and finish 10 tournaments.',
        color: Color(0xFF8B5CF6),
        icon: Icons.workspace_premium_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 10,
      ),
      const BadgeItem(
        id: 'triple_crown',
        title: 'Triple Crown',
        subtitle: '3x Gold Champion',
        category: 'Prestige',
        description: 'Win Rank #1 (Gold Trophy) in at least 3 tournaments.',
        requirement: 'Achieve 3 Championship wins.',
        color: Color(0xFFD97706),
        icon: Icons.emoji_events_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 3,
      ),
      const BadgeItem(
        id: 'speed_demon',
        title: 'Speed Demon',
        subtitle: '7-Answer Streak Master',
        category: 'Prestige',
        description: 'Achieve a continuous streak of 7 correct answers.',
        requirement: 'Win 7 questions in a row.',
        color: Color(0xFF06B6D4),
        icon: Icons.electric_bolt_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 7,
      ),
      const BadgeItem(
        id: 'grandmaster_elite',
        title: 'Grandmaster Elite',
        subtitle: '100% Core Master',
        category: 'Prestige',
        description: 'Unlock all 14 core championship badges.',
        requirement: 'Inducted into the TechNoWiz Hall of Fame.',
        color: Color(0xFFEAB308),
        icon: Icons.stars_rounded,
        isUnlocked: false,
        currentProgress: 0,
        maxProgress: 14,
      ),
    ];
  }

  void _showBadgeDetailsModal(BadgeItem badge) {
    showDialog(
      context: context,
      builder: (dialogCtx) {
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.all(26),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(28),
              boxShadow: [
                BoxShadow(
                  color: badge.color.withValues(alpha: 0.22),
                  blurRadius: 28,
                  offset: const Offset(0, 10),
                ),
              ],
              border: Border.all(
                color: badge.isUnlocked
                    ? badge.color.withValues(alpha: 0.35)
                    : softBorder,
                width: 1.5,
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Trophy or Big Badge Icon Showcase
                Container(
                  width: 110,
                  height: 110,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      colors: badge.isUnlocked
                          ? [
                              badge.color.withValues(alpha: 0.18),
                              badge.color.withValues(alpha: 0.05),
                            ]
                          : [const Color(0xFFF1F5F9), const Color(0xFFE2E8F0)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    border: Border.all(
                      color: badge.isUnlocked
                          ? badge.color.withValues(alpha: 0.5)
                          : const Color(0xFFCBD5E1),
                      width: 2.5,
                    ),
                  ),
                  child: Center(
                    child: badge.trophyAsset != null
                        ? ClipOval(
                            child: Image.asset(
                              badge.trophyAsset!,
                              width: 95,
                              height: 95,
                              fit: BoxFit.cover,
                              color: badge.isUnlocked
                                  ? null
                                  : const Color(0x9971717A),
                              colorBlendMode: badge.isUnlocked
                                  ? null
                                  : BlendMode.saturation,
                            ),
                          )
                        : Icon(
                            badge.icon,
                            size: 52,
                            color: badge.isUnlocked
                                ? badge.color
                                : const Color(0xFF94A3B8),
                          ),
                  ),
                ),
                const SizedBox(height: 18),

                // Status pill
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                  decoration: BoxDecoration(
                    color: badge.isUnlocked
                        ? const Color(0xFFDCFCE7)
                        : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: badge.isUnlocked
                          ? const Color(0xFF86EFAC)
                          : const Color(0xFFCBD5E1),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        badge.isUnlocked
                            ? Icons.check_circle_rounded
                            : Icons.lock_outline_rounded,
                        size: 15,
                        color: badge.isUnlocked
                            ? primaryGreen
                            : const Color(0xFF64748B),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        badge.isUnlocked ? 'UNLOCKED' : 'LOCKED',
                        style: TextStyle(
                          color: badge.isUnlocked
                              ? const Color(0xFF15803D)
                              : const Color(0xFF64748B),
                          fontSize: 11.5,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 0.8,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),

                // Title & Subtitle
                Text(
                  badge.title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: textDark,
                    fontSize: 21,
                    fontWeight: FontWeight.w900,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  badge.subtitle,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: badge.color,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 16),

                // Description Box
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'ABOUT THIS BADGE',
                        style: TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.0,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        badge.description,
                        style: const TextStyle(
                          color: textDark,
                          fontSize: 13,
                          height: 1.45,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'HOW TO UNLOCK',
                        style: TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.0,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        badge.requirement,
                        style: TextStyle(
                          color: badge.isUnlocked
                              ? const Color(0xFF15803D)
                              : textDark,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                // Progress Bar
                if (!badge.isUnlocked && badge.maxProgress > 1) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Progress',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.black54,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${badge.currentProgress} / ${badge.maxProgress}',
                        style: TextStyle(
                          fontSize: 12,
                          color: badge.color,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: badge.progressRatio,
                      backgroundColor: const Color(0xFFE2E8F0),
                      valueColor: AlwaysStoppedAnimation<Color>(badge.color),
                      minHeight: 7,
                    ),
                  ),
                  const SizedBox(height: 16),
                ],

                // Close Button
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(dialogCtx).pop(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryGreen,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      elevation: 0,
                    ),
                    child: const Text(
                      'Awesome',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14.5,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final unlockedCount = _badges.where((b) => b.isUnlocked).length;
    final totalCount = _badges.length;
    final rankingsCount = _badges.where((b) => b.category == 'Rankings').length;
    final masteryCount = _badges.where((b) => b.category == 'Mastery').length;
    final milestonesCount = _badges.where((b) => b.category == 'Milestones').length;
    final prestigeCount = _badges.where((b) => b.category == 'Prestige').length;
    final bool isGrandmaster =
        _isGrandmaster && totalCount > 0 && unlockedCount >= totalCount;
    final unlockedRatio =
        totalCount > 0 ? (unlockedCount / totalCount).clamp(0.0, 1.0) : 0.0;

    final filteredBadges = _badges.where((b) {
      if (_selectedCategory == 'All') return true;
      if (_selectedCategory == 'Unlocked') return b.isUnlocked;
      return b.category == _selectedCategory;
    }).toList();

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        widget.mobile ? 18 : 30,
        widget.mobile ? 20 : 28,
        widget.mobile ? 18 : 30,
        35,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.mobile && widget.mobileHeader != null) ...[
                widget.mobileHeader!,
                const SizedBox(height: 20),
              ],

              // Badges Hero Header Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFF14532D), Color(0xFF16A34A)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(24),
                  boxShadow: [
                    BoxShadow(
                      color: primaryGreen.withValues(alpha: 0.28),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: const Icon(
                            Icons.workspace_premium_rounded,
                            color: Colors.white,
                            size: 26,
                          ),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'Competitor Badges',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                              SizedBox(height: 2),
                              Text(
                                'Unlock trophies and achievements',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),

                    // Progress Overview
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            isGrandmaster
                                ? '$unlockedCount of $totalCount Badges Unlocked (100% Mastered 👑)'
                                : '$unlockedCount of $totalCount Badges Unlocked',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          isGrandmaster
                              ? '100%'
                              : '${(unlockedRatio * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(
                            color: Color(0xFFFDE047), // Gold
                            fontSize: 14,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: LinearProgressIndicator(
                        value: unlockedRatio,
                        backgroundColor: Colors.white.withValues(alpha: 0.22),
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          Color(0xFFFDE047),
                        ),
                        minHeight: 9,
                      ),
                    ),
                    const SizedBox(height: 18),

                    // Mini Stats Strip
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          _buildMiniStat(
                            '🏆 Trophies',
                            _top10Count > 0
                                ? '$_goldCount G • $_silverCount S • $_bronzeCount B • $_top10Count Top 10'
                                : '$_goldCount G • $_silverCount S • $_bronzeCount B',
                          ),
                          Container(width: 1, height: 24, color: Colors.white24),
                          _buildMiniStat('🎯 Quizzes', '$_totalCompletedQuizzes Done'),
                          Container(width: 1, height: 24, color: Colors.white24),
                          _buildMiniStat('⭐ Career', '$_totalPoints pts'),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),

              // 👑 Grandmaster Reward & Hall of Fame Banner (When 14/14 Unlocked)
              if (isGrandmaster) ...[
                _buildGrandmasterRewardBanner(),
                const SizedBox(height: 20),
              ],

              // Category Filter Tabs (Straight single line, smoothly swipeable)
              ScrollConfiguration(
                behavior: const _SwipeableScrollBehavior(),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.only(right: 20, top: 2, bottom: 4),
                  child: Row(
                    children: [
                      _buildCategoryFilterChip('All', Icons.grid_view_rounded, totalCount),
                      const SizedBox(width: 8),
                      _buildCategoryFilterChip('Rankings', Icons.emoji_events_rounded, rankingsCount),
                      const SizedBox(width: 8),
                      _buildCategoryFilterChip('Mastery', Icons.psychology_rounded, masteryCount),
                      const SizedBox(width: 8),
                      _buildCategoryFilterChip('Milestones', Icons.military_tech_rounded, milestonesCount),
                      const SizedBox(width: 8),
                      _buildCategoryFilterChip('Prestige', Icons.auto_awesome_rounded, prestigeCount),
                      const SizedBox(width: 8),
                      _buildCategoryFilterChip('Unlocked', Icons.check_circle_outline_rounded, unlockedCount),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),

              // Loading or Error State
              if (_loading) ...[
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(
                    child: CircularProgressIndicator(color: primaryGreen),
                  ),
                ),
              ] else if (_error != null && _badges.isEmpty) ...[
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(_error!, style: const TextStyle(color: Colors.red)),
                  ),
                ),
              ] else ...[
                // Badges Grid
                LayoutBuilder(
                  builder: (context, constraints) {
                    final width = constraints.maxWidth;
                    final crossAxisCount = width > 900
                        ? 4
                        : (width > 600 ? 3 : 2);
                    final childAspectRatio = width < 360
                        ? 0.68
                        : (width < 600 ? 0.73 : 0.85);

                    return GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: crossAxisCount,
                        crossAxisSpacing: 14,
                        mainAxisSpacing: 14,
                        childAspectRatio: childAspectRatio,
                      ),
                      itemCount: filteredBadges.length,
                      itemBuilder: (context, index) {
                        final badge = filteredBadges[index];
                        return _buildBadgeCard(badge);
                      },
                    );
                  },
                ),
              ],

              const SizedBox(height: 30),
              const Center(
                child: Text(
                  'TechNoWiz • Badges & Achievements',
                  style: TextStyle(color: Colors.black26, fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMiniStat(String label, String value) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryFilterChip(String category, IconData icon, [int? count]) {
    final active = _selectedCategory == category;
    final compact = widget.mobile;

    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () {
        setState(() {
          _selectedCategory = category;
        });
        CompetitorNavPersistence.saveBadgesCategory(category);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 10 : 13,
          vertical: compact ? 6 : 7.5,
        ),
        decoration: BoxDecoration(
          color: active ? primaryGreen : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: active ? primaryGreen : softBorder,
            width: 1.5,
          ),
          boxShadow: active
              ? [
                  BoxShadow(
                    color: primaryGreen.withValues(alpha: 0.22),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: compact ? 13 : 14.5,
              color: active ? Colors.white : const Color(0xFF64748B),
            ),
            const SizedBox(width: 4.5),
            Text(
              count != null ? '$category ($count)' : category,
              style: TextStyle(
                color: active ? Colors.white : textDark,
                fontSize: compact ? 11.5 : 12.5,
                fontWeight: active ? FontWeight.bold : FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGrandmasterRewardBanner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [
            Color(0xFF78350F), // Deep warm bronze
            Color(0xFFB45309), // Amber gold
            Color(0xFFD97706), // Rich gold
            Color(0xFFF59E0B), // Vibrant gold
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: const Color(0xFFFDE047),
          width: 2,
        ),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.15),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: const Text('👑', style: TextStyle(fontSize: 26)),
              ),
              const SizedBox(width: 14),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'TECHNOWIZ GRANDMASTER',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.6,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'HALL OF FAME INDUCTEE • 100% COMPLETE',
                      style: TextStyle(
                        color: Color(0xFFFEF3C7),
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Text(
            'Incredible achievement! You have reached 100% completion across all 19 Championship & Prestige Badges and officially conquered the arena. '
            'Your personalized Official Certificate of Mastery & Hall of Fame is ready to download.',
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              height: 1.45,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: () => _claimGrandmasterCertificate(
                contestantName: _contestantDisplayName,
              ),
              icon: const Icon(
                Icons.workspace_premium_rounded,
                size: 20,
                color: Color(0xFF78350F),
              ),
              label: const Text(
                'Claim Certificate of Mastery (PDF)',
                style: TextStyle(
                  color: Color(0xFF78350F),
                  fontSize: 13.5,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0.3,
                ),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: const Color(0xFF78350F),
                elevation: 4,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _claimGrandmasterCertificate({
    required String contestantName,
  }) async {
    final pdf = pw.Document();

    final safeName = contestantName.trim().isNotEmpty
        ? contestantName.trim()
        : 'Contestant';

    final effectiveTeam = _teamName.trim();
    final effectiveSchool = _schoolName.trim();

    pw.MemoryImage? certLogoImage;
    try {
      final bytes = await rootBundle.load('assets/images/certificate_logo.jpg');
      certLogoImage = pw.MemoryImage(bytes.buffer.asUint8List());
    } catch (e) {
      debugPrint('Error loading certificate logo asset: $e');
    }

    final now = DateTime.now();
    const months = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December'
    ];
    final dateString = '${months[now.month - 1]} ${now.day}, ${now.year}';

    pdf.addPage(
      pw.Page(
        pageFormat: PdfPageFormat.a4.landscape,
        margin: const pw.EdgeInsets.all(16),
        build: (pw.Context context) {
          return pw.Container(
            width: double.infinity,
            height: double.infinity,
            decoration: pw.BoxDecoration(
              color: const PdfColor.fromInt(0xFFFFFDF8),
              borderRadius: pw.BorderRadius.circular(16),
              border: pw.Border.all(
                color: const PdfColor.fromInt(0xFF0F172A),
                width: 3.5,
              ),
            ),
            child: pw.Container(
              margin: const pw.EdgeInsets.all(6),
              decoration: pw.BoxDecoration(
                borderRadius: pw.BorderRadius.circular(12),
                border: pw.Border.all(
                  color: const PdfColor.fromInt(0xFFD97706),
                  width: 1.5,
                ),
              ),
              padding: const pw.EdgeInsets.fromLTRB(28, 20, 28, 20),
              child: pw.Column(
                mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                children: [
                  // Header
                  pw.Column(
                    children: [
                      if (certLogoImage != null)
                        pw.Image(certLogoImage, height: 80)
                      else
                        pw.Container(height: 10),
                      pw.SizedBox(height: 5),
                      pw.Text(
                        'TECHNOWIZ COMPETITION ARENA',
                        style: pw.TextStyle(
                          fontSize: 11,
                          fontWeight: pw.FontWeight.bold,
                          color: const PdfColor.fromInt(0xFF475569),
                          letterSpacing: 3.5,
                        ),
                      ),
                      pw.SizedBox(height: 3),
                      pw.Text(
                        'OFFICIAL CERTIFICATE OF MASTERY & HALL OF FAME',
                        style: pw.TextStyle(
                          fontSize: 17,
                          fontWeight: pw.FontWeight.bold,
                          color: const PdfColor.fromInt(0xFFB45309),
                          letterSpacing: 1.5,
                        ),
                      ),
                      pw.SizedBox(height: 4),
                      pw.Container(
                        width: 220,
                        height: 2,
                        color: const PdfColor.fromInt(0xFFF59E0B),
                      ),
                    ],
                  ),

                  // Presentation
                  pw.Text(
                    'This prestigious distinction of Grandmaster is proudly conferred upon',
                    style: const pw.TextStyle(
                      fontSize: 11,
                      color: PdfColor.fromInt(0xFF64748B),
                    ),
                  ),

                  // Name
                  pw.Column(
                    children: [
                      pw.Text(
                        effectiveTeam.isNotEmpty
                            ? effectiveTeam.toUpperCase()
                            : safeName.toUpperCase(),
                        textAlign: pw.TextAlign.center,
                        style: pw.TextStyle(
                          fontSize: 26,
                          fontWeight: pw.FontWeight.bold,
                          color: const PdfColor.fromInt(0xFF0F172A),
                          letterSpacing: 1.2,
                        ),
                      ),
                      if (effectiveTeam.isNotEmpty &&
                          safeName.toLowerCase() !=
                              effectiveTeam.toLowerCase()) ...[
                        pw.SizedBox(height: 3),
                        pw.Text(
                          'Team Leader / Contestant: $safeName',
                          style: const pw.TextStyle(
                            fontSize: 10,
                            fontWeight: pw.FontWeight.bold,
                            color: PdfColor.fromInt(0xFF475569),
                          ),
                        ),
                      ],
                      if (effectiveSchool.isNotEmpty) ...[
                        pw.SizedBox(height: 2),
                        pw.Text(
                          effectiveSchool,
                          style: const pw.TextStyle(
                            fontSize: 10,
                            color: PdfColor.fromInt(0xFF64748B),
                          ),
                        ),
                      ],
                      pw.SizedBox(height: 6),
                      pw.Container(
                        width: 420,
                        height: 1.5,
                        color: const PdfColor.fromInt(0xFF0F172A),
                      ),
                    ],
                  ),

                  // Citation
                  pw.Container(
                    padding: const pw.EdgeInsets.symmetric(horizontal: 40),
                    child: pw.Text(
                      'In highest recognition of achieving 100% completion across all 19 Championship & Prestige Badges. '
                      'By virtue of superior technical problem solving, flawless accuracy, and unrelenting dedication to academic excellence, '
                      'the recipient is permanently enshrined into the TechNoWiz Hall of Fame with the honorary title of Grandmaster.',
                      textAlign: pw.TextAlign.center,
                      style: const pw.TextStyle(
                        fontSize: 10,
                        color: PdfColor.fromInt(0xFF334155),
                        lineSpacing: 2.2,
                      ),
                    ),
                  ),

                  // Career Highlights Strip
                  pw.Container(
                    padding: const pw.EdgeInsets.symmetric(
                        horizontal: 18, vertical: 6),
                    decoration: pw.BoxDecoration(
                      color: const PdfColor.fromInt(0xFFFEF3C7),
                      borderRadius: pw.BorderRadius.circular(8),
                      border: pw.Border.all(
                        color: const PdfColor.fromInt(0xFFFDE68A),
                      ),
                    ),
                    child: pw.Row(
                      mainAxisAlignment: pw.MainAxisAlignment.spaceAround,
                      children: [
                        pw.Text('CORE BADGES: 14/14 UNLOCKED (100%)',
                            style: pw.TextStyle(
                                fontSize: 9,
                                fontWeight: pw.FontWeight.bold,
                                color: const PdfColor.fromInt(0xFF92400E))),
                        pw.Text('CAREER POINTS: $_totalPoints PTS',
                            style: pw.TextStyle(
                                fontSize: 9,
                                fontWeight: pw.FontWeight.bold,
                                color: const PdfColor.fromInt(0xFF92400E))),
                        pw.Text('TOURNAMENTS: $_totalCompletedQuizzes DONE',
                            style: pw.TextStyle(
                                fontSize: 9,
                                fontWeight: pw.FontWeight.bold,
                                color: const PdfColor.fromInt(0xFF92400E))),
                        pw.Text(
                            'TROPHIES: $_goldCount GOLD • $_silverCount SILVER • $_bronzeCount BRONZE',
                            style: pw.TextStyle(
                                fontSize: 9,
                                fontWeight: pw.FontWeight.bold,
                                color: const PdfColor.fromInt(0xFF92400E))),
                      ],
                    ),
                  ),

                  // Signatures & Seal
                  pw.Row(
                    mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: pw.CrossAxisAlignment.end,
                    children: [
                      // Date
                      pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Text(
                            'DATE ISSUED',
                            style: pw.TextStyle(
                              fontSize: 8.5,
                              fontWeight: pw.FontWeight.bold,
                              color: const PdfColor.fromInt(0xFF64748B),
                            ),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Text(
                            dateString,
                            style: pw.TextStyle(
                              fontSize: 10,
                              fontWeight: pw.FontWeight.bold,
                              color: const PdfColor.fromInt(0xFF0F172A),
                            ),
                          ),
                          pw.Container(
                            width: 130,
                            height: 1,
                            color: const PdfColor.fromInt(0xFF94A3B8),
                            margin: const pw.EdgeInsets.only(top: 4),
                          ),
                        ],
                      ),

                      // Grandmaster Seal
                      pw.Column(
                        children: [
                          pw.Container(
                            width: 50,
                            height: 50,
                            decoration: pw.BoxDecoration(
                              shape: pw.BoxShape.circle,
                              border: pw.Border.all(
                                color: const PdfColor.fromInt(0xFFD97706),
                                width: 2,
                              ),
                            ),
                            child: pw.Center(
                              child: pw.Text(
                                'GRAND\nMASTER',
                                textAlign: pw.TextAlign.center,
                                style: pw.TextStyle(
                                  fontSize: 8,
                                  fontWeight: pw.FontWeight.bold,
                                  color: const PdfColor.fromInt(0xFFB45309),
                                ),
                              ),
                            ),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Text(
                            'OFFICIAL SEAL',
                            style: pw.TextStyle(
                              fontSize: 7.5,
                              fontWeight: pw.FontWeight.bold,
                              color: const PdfColor.fromInt(0xFF94A3B8),
                            ),
                          ),
                        ],
                      ),

                      // Signature
                      pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.end,
                        children: [
                          pw.Text(
                            'TECHNOWIZ ARENA COMMITTEE',
                            style: pw.TextStyle(
                              fontSize: 8.5,
                              fontWeight: pw.FontWeight.bold,
                              color: const PdfColor.fromInt(0xFF64748B),
                            ),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Text(
                            'Quizmaster & Evaluation Board',
                            style: pw.TextStyle(
                              fontSize: 10,
                              fontWeight: pw.FontWeight.bold,
                              color: const PdfColor.fromInt(0xFF0F172A),
                            ),
                          ),
                          pw.Container(
                            width: 170,
                            height: 1,
                            color: const PdfColor.fromInt(0xFF94A3B8),
                            margin: const pw.EdgeInsets.only(top: 4),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    final cleanName = safeName
        .replaceAll(' ', '_')
        .replaceAll(RegExp(r'[^\w\.-]'), '');

    await Printing.layoutPdf(
      onLayout: (format) async => pdf.save(),
      name: 'TechNoWiz_Grandmaster_Certificate_$cleanName.pdf',
    );
  }

  Widget _buildBadgeCard(BadgeItem badge) {
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => _showBadgeDetailsModal(badge),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: badge.isUnlocked
                ? badge.color.withValues(alpha: 0.5)
                : softBorder,
            width: badge.isUnlocked ? 1.8 : 1.2,
          ),
          boxShadow: [
            BoxShadow(
              color: badge.isUnlocked
                  ? badge.color.withValues(alpha: 0.14)
                  : Colors.black.withValues(alpha: 0.03),
              blurRadius: badge.isUnlocked ? 12 : 6,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // Badge / Trophy Icon with Unlocked Glow or Locked Dim
            Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      colors: badge.isUnlocked
                          ? [
                              badge.color.withValues(alpha: 0.2),
                              badge.color.withValues(alpha: 0.05),
                            ]
                          : [const Color(0xFFF1F5F9), const Color(0xFFE2E8F0)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  child: Center(
                    child: badge.trophyAsset != null
                        ? ClipOval(
                            child: Image.asset(
                              badge.trophyAsset!,
                              width: 64,
                              height: 64,
                              fit: BoxFit.cover,
                              color: badge.isUnlocked
                                  ? null
                                  : const Color(0x9964748B),
                              colorBlendMode: badge.isUnlocked
                                  ? null
                                  : BlendMode.saturation,
                            ),
                          )
                        : Icon(
                            badge.icon,
                            size: 36,
                            color: badge.isUnlocked
                                ? badge.color
                                : const Color(0xFF94A3B8),
                          ),
                  ),
                ),
                // Lock overlay if locked
                if (!badge.isUnlocked)
                  Positioned(
                    bottom: 0,
                    right: 0,
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF64748B),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2),
                      ),
                      child: const Icon(
                        Icons.lock_rounded,
                        size: 12,
                        color: Colors.white,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),

            // Badge Title
            Text(
              badge.title,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: badge.isUnlocked ? textDark : const Color(0xFF64748B),
                fontSize: 13.5,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 3),

            // Badge Subtitle
            Text(
              badge.subtitle,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: badge.isUnlocked
                    ? badge.color
                    : const Color(0xFF94A3B8),
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),

            // Unlock Tag or Progress Bar
            if (badge.isUnlocked) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFDCFCE7),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.check_rounded,
                      size: 11,
                      color: Color(0xFF15803D),
                    ),
                    const SizedBox(width: 3),
                    Text(
                      badge.earnedDetails ?? 'Earned',
                      maxLines: 1,
                      style: const TextStyle(
                        color: Color(0xFF15803D),
                        fontSize: 9.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),
            ] else ...[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: badge.progressRatio,
                    backgroundColor: const Color(0xFFE2E8F0),
                    valueColor: AlwaysStoppedAnimation<Color>(
                      badge.color.withValues(alpha: 0.6),
                    ),
                    minHeight: 4,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _SwipeableScrollBehavior extends MaterialScrollBehavior {
  const _SwipeableScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}
