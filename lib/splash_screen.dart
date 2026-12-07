import 'dart:async';
import 'package:flutter/material.dart';

import 'package:firebase_auth/firebase_auth.dart';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'services/browser_navigation_service.dart';
import 'services/network_connection_service.dart';
import 'services/user_presence_service.dart';

import 'screens/login_screen.dart';
import 'screens/register_screen.dart';

import 'screens/admin/admin_dashboard.dart';

import 'screens/admin/add_question_screen.dart';

import 'screens/admin/question_list_screen.dart';

import 'screens/admin/create_quiz_screen.dart';

import 'screens/admin/manage_users_screen.dart';

import 'screens/admin/admin_report_screen.dart';

import 'screens/admin/admin_leaderboard_screen.dart';

import 'screens/admin/manage_quiz_sessions_screen.dart';
import 'screens/admin/manage_quiz_screen.dart';
import 'screens/admin/edit_question_screen.dart';
import 'navigation_persistence.dart';

import 'screens/quizmaster/quizmaster_dashboard.dart';

import 'screens/quizmaster/quiz_control_screen.dart';
import 'screens/quizmaster/quiz_sessions_screen.dart';
import 'screens/quizmaster/leaderboard_screen.dart';
import 'screens/quizmaster/manage_participants_screen.dart';
import 'screens/quizmaster/profile_screen.dart';
import 'screens/quizmaster/contestant_readiness_page.dart';
import 'screens/quizmaster/submitted_answers_screen.dart';

import 'screens/competitor/competitor_dashboard.dart';
import 'screens/competitor/join_quiz_screen.dart';
import 'screens/competitor/my_score_screen.dart';
import 'screens/competitor/quiz_history_score_screen.dart';

import 'screens/competitor/waiting_room_screen.dart';

import 'screens/competitor/quiz_screen.dart';
import 'screens/competitor/contestant_overall_tally_screen.dart';

import 'screens/quizmaster/final_ranking_screen.dart';
import 'screens/quizmaster/final_tally_screen.dart';

class SplashScreen extends StatefulWidget {
  final bool showSplash;

  const SplashScreen({super.key, this.showSplash = true});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  static const String _adminLastPageKey = 'technowiz_admin_last_page';

  static const String _adminDetailQuizCodeKey =
      'technowiz_admin_detail_quiz_code';

  static const String _contestantLastPageKey = 'contestant_last_page';

  static const String _contestantQuizCodeKey = 'contestant_current_quiz_code';

  static const String _contestantQuizTitleKey = 'contestant_current_quiz_title';

  static const String _contestantQuizLevelKey = 'contestant_current_quiz_level';

  bool _waitingForConnection = false;
  bool _bootInProgress = false;
  bool _hasNavigatedAway = false;

  @override
  void initState() {
    super.initState();

    debugPrint('🔥 SPLASH STARTED (2.5 SECONDS DURATION)');

    NetworkConnectionService.instance.visualState.addListener(
      _onNetworkVisualStateChanged,
    );
    NetworkConnectionService.instance.addReconnectListener(
      _onNetworkReconnected,
    );

    if (NetworkConnectionService.instance.isOffline) {
      _waitingForConnection = true;
      NetworkConnectionService.instance.splashHoldingOffline.value = true;
    }

    _startBootFlow();
  }

  @override
  void dispose() {
    NetworkConnectionService.instance.visualState.removeListener(
      _onNetworkVisualStateChanged,
    );
    NetworkConnectionService.instance.removeReconnectListener(
      _onNetworkReconnected,
    );
    NetworkConnectionService.instance.splashHoldingOffline.value = false;
    super.dispose();
  }

  void _onNetworkVisualStateChanged() {
    if (!mounted || _hasNavigatedAway) return;
    final bool offline = NetworkConnectionService.instance.isOffline;
    if (offline != _waitingForConnection) {
      NetworkConnectionService.instance.splashHoldingOffline.value = offline;
      setState(() {
        _waitingForConnection = offline;
      });
    }
    if (!offline && !_bootInProgress && !_hasNavigatedAway) {
      _startBootFlow();
    }
  }

  void _onNetworkReconnected() {
    if (!mounted || _hasNavigatedAway) return;
    NetworkConnectionService.instance.splashHoldingOffline.value = false;
    if (_waitingForConnection) {
      setState(() {
        _waitingForConnection = false;
      });
    }
    if (!_bootInProgress) {
      _startBootFlow();
    }
  }

  Future<void> _startBootFlow() async {
    if (_bootInProgress || _hasNavigatedAway || !mounted) return;
    _bootInProgress = true;
    try {
      final bool online =
          await NetworkConnectionService.instance.verifyStartupConnection();
      if (!mounted || _hasNavigatedAway) return;

      if (!online || NetworkConnectionService.instance.isOffline) {
        NetworkConnectionService.instance.splashHoldingOffline.value = true;
        if (!_waitingForConnection) {
          setState(() {
            _waitingForConnection = true;
          });
        }
        return;
      }

      NetworkConnectionService.instance.splashHoldingOffline.value = false;
      if (_waitingForConnection) {
        setState(() {
          _waitingForConnection = false;
        });
      }

      await _goToNextScreen();
    } finally {
      _bootInProgress = false;
    }
  }

  Future<void> _goToNextScreen() async {
    final DateTime startTime = DateTime.now();

    // 0. If the user navigated back out of the website and clicked Forward
    //    (browser back/forward history), sign out cleanly and open LoginScreen
    //    (preserving Remember Me). Browser Refresh (reload) skips this and
    //    restores the exact last page where the user stopped.
    if (BrowserNavigationService.instance.consumePendingBackForward()) {
      debugPrint('🔁 BROWSER BACK/FORWARD DETECTED → REDIRECTING TO LOGIN');
      await BrowserNavigationService.instance.handleBackForwardToLogin(
        navigate: false,
      );
      if (!mounted) return;
      _hasNavigatedAway = true;
      NetworkConnectionService.instance.splashHoldingOffline.value = false;
      Navigator.pushReplacement(
        context,
        PageRouteBuilder<void>(
          pageBuilder: (_, _, _) => const LoginScreen(fromLogout: true),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
        ),
      );
      return;
    }

    // 1. Check whether a previous authenticated session exists locally.
    final String? cachedUid = await AuthNavPersistence.getUid();
    final bool hasCachedSession = cachedUid != null && cachedUid.isNotEmpty;

    // 2. Resolve FirebaseAuth user cleanly, ignoring transient initial null events
    // while IndexedDB/local persistence finishes hydrating on Web/PWA/mobile reload.
    User? user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      try {
        user = await FirebaseAuth.instance
            .authStateChanges()
            .firstWhere((u) => u != null)
            .timeout(Duration(milliseconds: hasCachedSession ? 6000 : 2500));
      } catch (_) {
        user = FirebaseAuth.instance.currentUser;
      }
    }

    Future<void> Function() navigateAction = _goToLogin;

    // Give slow mobile PWA cold boots one final check after the minimum splash time
    // if a cached session exists and user was still null.
    if (user == null && hasCachedSession) {
      final int preElapsed = DateTime.now().difference(startTime).inMilliseconds;
      final int preWait = 2500 - preElapsed;
      if (preWait > 0) {
        await Future.delayed(Duration(milliseconds: preWait));
      }
      user = FirebaseAuth.instance.currentUser;
    }

    if (user == null) {
      debugPrint('❌ NO USER → DESTINATION IS LOGIN');
      navigateAction = _goToLogin;
    } else {
      debugPrint('✅ USER FOUND: ${user.uid}, GETTING ROLE...');

      String role = '';
      bool confirmedMissingDoc = false;
      bool isBlockedAccount = false;

      try {
        final doc = await FirebaseFirestore.instance
            .collection('users')
            .doc(user.uid)
            .get()
            .timeout(const Duration(seconds: 5));

        if (doc.exists) {
          final data = doc.data() ?? {};
          final String status =
              (data['status'] ?? '').toString().trim().toLowerCase();
          if (data['isBlocked'] == true || status == 'blocked') {
            isBlockedAccount = true;
          }
          final String rawRole = data['role']?.toString().trim() ?? '';
          role = rawRole.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
        } else if (!doc.metadata.isFromCache) {
          // Fallback: support Firebase-Console-created accounts whose Firestore
          // users doc used an Auto-ID instead of the Auth UID.
          bool foundByEmail = false;
          final String userEmail = (user.email ?? '').trim();
          if (userEmail.isNotEmpty) {
            for (final candidate in <String>{userEmail, userEmail.toLowerCase()}) {
              final emailSnap = await FirebaseFirestore.instance
                  .collection('users')
                  .where('email', isEqualTo: candidate)
                  .limit(1)
                  .get()
                  .timeout(const Duration(seconds: 4));
              if (emailSnap.docs.isNotEmpty) {
                final data = emailSnap.docs.first.data();
                final String status =
                    (data['status'] ?? '').toString().trim().toLowerCase();
                if (data['isBlocked'] == true || status == 'blocked') {
                  isBlockedAccount = true;
                }
                final String rawRole = data['role']?.toString().trim() ?? '';
                role = rawRole.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
                foundByEmail = true;
                break;
              }
            }
          }
          if (!foundByEmail) {
            confirmedMissingDoc = true;
          }
        }
      } catch (e) {
        debugPrint('⚠️ SPLASH FIRESTORE ERROR (trying cache): $e');
        try {
          final cacheDoc = await FirebaseFirestore.instance
              .collection('users')
              .doc(user.uid)
              .get(const GetOptions(source: Source.cache));
          if (cacheDoc.exists) {
            final data = cacheDoc.data() ?? {};
            final String status =
                (data['status'] ?? '').toString().trim().toLowerCase();
            if (data['isBlocked'] == true || status == 'blocked') {
              isBlockedAccount = true;
            }
            final String rawRole = data['role']?.toString().trim() ?? '';
            role = rawRole.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
          }
        } catch (_) {}
      }

      if (role.isEmpty && !confirmedMissingDoc && !isBlockedAccount) {
        role = (await AuthNavPersistence.getRole(forUid: user.uid)) ?? '';
      }

      debugPrint('🔥 RESOLVED ROLE: $role');

      if (confirmedMissingDoc || isBlockedAccount) {
        debugPrint(
          isBlockedAccount
              ? '❌ BLOCKED ACCOUNT → SIGNING OUT TO LOGIN'
              : '❌ USER DOCUMENT NOT FOUND ON SERVER',
        );
        await AuthNavPersistence.clearSession();
        await FirebaseAuth.instance.signOut();
        navigateAction = _goToLogin;
      } else if (role == 'admin' || role == 'administrator') {
        UserPresenceService.instance.setOnline(user.uid);
        await AuthNavPersistence.saveSession(uid: user.uid, role: 'admin');
        navigateAction = _restoreAdminPage;
      } else if (role == 'quizmaster') {
        UserPresenceService.instance.setOnline(user.uid);
        await AuthNavPersistence.saveSession(uid: user.uid, role: 'quizmaster');
        navigateAction = _restoreQuizMasterPage;
      } else if (role == 'contestant' || role == 'competitor') {
        UserPresenceService.instance.setOnline(user.uid);
        await AuthNavPersistence.saveSession(uid: user.uid, role: 'contestant');
        navigateAction = _restoreContestantPage;
      } else if (role.isNotEmpty) {
        await AuthNavPersistence.clearSession();
        await FirebaseAuth.instance.signOut();
        navigateAction = _goToLogin;
      } else {
        // Role unknown (e.g., offline first boot with empty cache) — keep signed in
        // and open Login safely without signing out their credentials.
        navigateAction = _goToLogin;
      }
    }

    // 3. Guarantee at least 2.5 full seconds on SplashScreen before navigating
    final int elapsedMs = DateTime.now().difference(startTime).inMilliseconds;
    final int remainingMs = 2500 - elapsedMs;
    if (remainingMs > 0) {
      await Future.delayed(Duration(milliseconds: remainingMs));
    }

    if (!mounted) return;

    // If connection dropped during the splash loading window, keep the user
    // on the Splash Screen continuously loading with "No Connection" until
    // internet recovers instead of navigating into a broken offline screen.
    if (NetworkConnectionService.instance.isOffline) {
      NetworkConnectionService.instance.splashHoldingOffline.value = true;
      setState(() {
        _waitingForConnection = true;
      });
      return;
    }

    // 4. Execute navigation to destination
    _hasNavigatedAway = true;
    NetworkConnectionService.instance.splashHoldingOffline.value = false;
    try {
      await navigateAction();
    } catch (e) {
      debugPrint('❌ RESTORE NAVIGATION ERROR: $e');
      if (mounted) {
        await _goToLogin();
      }
    }
  }

  // ==========================================================

  // RESTORE ADMIN PAGE

  // ==========================================================

  // ==========================================================

  // ==========================================================

  // RESTORE CONTESTANT PAGE

  // ==========================================================

  Future<void> _restoreContestantPage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final String? page = prefs.getString(_contestantLastPageKey);

    final String? quizCode = prefs.getString(_contestantQuizCodeKey);

    final String? quizTitle = prefs.getString(_contestantQuizTitleKey);

    final int? level = prefs.getInt(_contestantQuizLevelKey);

    debugPrint('🔥 SAVED CONTESTANT PAGE: $page');

    debugPrint('🔥 SAVED CONTESTANT QUIZ CODE: $quizCode');

    if (!mounted) return;

    // Restore dashboard tabs through CompetitorDashboard itself.
    // It reads contestant_last_page and restores Dashboard, Leaderboard,
    // Badges, History, or Profile without forcing the user back to Dashboard.
    if (page == 'dashboard' ||
        page == 'leaderboard' ||
        page == 'badges' ||
        page == 'history' ||
        page == 'profile') {
      debugPrint('✅ RESTORING CONTESTANT DASHBOARD TAB: $page');
      _replaceWith(CompetitorDashboard(initialPage: page));
      return;
    }

    if (page == 'join_quiz' &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      debugPrint('✅ RESTORING CONTESTANT JOIN QUIZ: $quizCode');
      _replaceWith(JoinQuizScreen(quizCode: quizCode.trim()));
      return;
    }

    if (page == 'waiting_room' &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      try {
        final quizDoc = await FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(quizCode.trim())
            .get();

        if (!mounted) return;

        if (quizDoc.exists) {
          final data = quizDoc.data() ?? {};
          final title = quizTitle ?? data['title']?.toString() ?? 'Quiz';

          debugPrint('✅ RESTORING CONTESTANT WAITING ROOM: $quizCode');

          _replaceWith(
            WaitingRoomScreen(
              quizCode: quizCode.trim(),
              level: level ?? 1,
              quizTitle: title,
            ),
          );
          return;
        } else {
          _replaceWith(
            WaitingRoomScreen(
              quizCode: quizCode.trim(),
              level: level ?? 1,
              quizTitle: quizTitle ?? 'Quiz',
            ),
          );
          return;
        }
      } catch (e) {
        debugPrint('Waiting room restore query error: $e');
        if (!mounted) return;
        _replaceWith(
          WaitingRoomScreen(
            quizCode: quizCode.trim(),
            level: level ?? 1,
            quizTitle: quizTitle ?? 'Quiz',
          ),
        );
        return;
      }
    }

    if (page == 'quiz_screen' &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      try {
        final quizDoc = await FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(quizCode.trim())
            .get()
            .timeout(const Duration(seconds: 5));

        if (!mounted) return;

        if (quizDoc.exists) {
          debugPrint('✅ RESTORING CONTESTANT QUIZ SCREEN: $quizCode');
          _replaceWith(QuizScreen(quizCode: quizCode.trim()));
          return;
        } else {
          _replaceWith(QuizScreen(quizCode: quizCode.trim()));
          return;
        }
      } catch (e) {
        debugPrint('Quiz screen restore query error: $e');
        if (!mounted) return;
        _replaceWith(QuizScreen(quizCode: quizCode.trim()));
        return;
      }
    }

    if (page == 'my_score' && quizCode != null && quizCode.trim().isNotEmpty) {
      debugPrint('âœ… RESTORING CONTESTANT MY SCORE: ');
      _replaceWith(MyScoreScreen(quizCode: quizCode.trim()));
      return;
    }

    if (page == 'quiz_history_score' &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      debugPrint('RESTORING CONTESTANT QUIZ HISTORY SCORE: $quizCode');
      _replaceWith(
        QuizHistoryScoreScreen(quizCode: quizCode.trim(), quizTitle: quizTitle),
      );
      return;
    }

    if (page == 'overall_tally' &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      final bool fromTieBreakerEnd =
          prefs.getBool(CompetitorNavPersistence.tallyFromTieBreakerEndKey) ??
          false;
      final bool fromDashboard =
          prefs.getBool(CompetitorNavPersistence.tallyFromDashboardKey) ??
          false;
      final bool showBackButton =
          prefs.getBool(CompetitorNavPersistence.tallyShowBackButtonKey) ??
          false;
      debugPrint('✅ RESTORING CONTESTANT OVERALL TALLY: $quizCode');
      _replaceWith(
        ContestantOverallTallyScreen(
          quizCode: quizCode.trim(),
          currentLevel: level,
          fromTieBreakerEnd: fromTieBreakerEnd,
          fromDashboard: fromDashboard,
          showBackButton: showBackButton,
        ),
      );
      return;
    }

    if ((page == 'final_ranking' ||
            page == 'winners_result' ||
            page == 'partial_ranking') &&
        quizCode != null &&
        quizCode.trim().isNotEmpty) {
      final bool isFinal = page != 'partial_ranking';
      debugPrint('✅ RESTORING CONTESTANT RANKING ($page): $quizCode');
      _replaceWith(
        PartialRankingScreen(quizCode: quizCode.trim(), isFinal: isFinal),
      );
      return;
    }

    await CompetitorNavPersistence.savePage('dashboard');
    await prefs.remove(_contestantQuizCodeKey);
    await prefs.remove(_contestantQuizTitleKey);
    await prefs.remove(_contestantQuizLevelKey);

    _replaceWith(const CompetitorDashboard(initialPage: 'dashboard'));
  }

  // RESTORE QUIZ MASTER PAGE

  // ==========================================================

  Future<void> _restoreQuizMasterPage() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    const String lastPageKey = 'technowiz_quizmaster_last_page';
    const String quizCodeKey = 'technowiz_quizmaster_current_quiz_code';

    final String? page = prefs.getString(lastPageKey);
    final String? rawQuizCode = prefs.getString(quizCodeKey);
    final String quizCode = rawQuizCode?.trim() ?? '';

    debugPrint('🔥 SAVED QUIZ MASTER PAGE: $page');
    debugPrint('🔥 SAVED QUIZ CODE: $quizCode');

    if (!mounted) return;

    // 1. Dashboard
    if (page == 'dashboard' || page == null || page.isEmpty) {
      _replaceWith(const QuizMasterDashboard(restoreLastPage: false));
      return;
    }

    // 2. Profile
    if (page == 'profile') {
      _replaceWith(const QuizMasterProfileScreen());
      return;
    }

    // 3. Quizzes / Quiz Sessions (including resultMode sessions)
    if (page == 'quiz_sessions' || page == 'result') {
      final savedResultMode =
          prefs.getString(QuizMasterNavPersistence.resultModeKey);
      _replaceWith(QuizSessionsScreen(resultMode: savedResultMode));
      return;
    }

    // 4. Leaderboard & Leaderboard History (works with or without a specific quiz code)
    if (page == 'leaderboard' || page == 'leaderboard_history') {
      final String savedLevel =
          prefs.getString(QuizMasterNavPersistence.leaderboardLevelKey) ??
          'Overall';
      final bool showHist = page == 'leaderboard_history';
      _replaceWith(
        LeaderboardScreen(
          quizCode: quizCode,
          initialShowHistory: showHist,
          initialLevel: savedLevel,
        ),
      );
      return;
    }

    // 5. Participants / Contestants (works with or without a specific quiz code)
    if (page == 'participants' ||
        page == 'contestant' ||
        page == 'participants_history') {
      final bool showHist = page == 'participants_history';
      _replaceWith(
        ManageParticipantsScreen(
          quizCode: quizCode,
          initialShowHistory: showHist,
        ),
      );
      return;
    }

    // 6. Submitted Answers
    if (page == 'submitted_answers') {
      if (quizCode.isNotEmpty) {
        final int? qIndex = prefs.getInt(
          QuizMasterNavPersistence.submittedQuestionIndexKey,
        );
        _replaceWith(
          SubmittedAnswersScreen(quizCode: quizCode, questionIndex: qIndex),
        );
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // 7. Final Tally
    if (page == 'tally') {
      if (quizCode.isNotEmpty) {
        final int savedLevel =
            prefs.getInt(QuizMasterNavPersistence.rankingLevelKey) ?? 1;
        final bool isFinal =
            prefs.getBool(QuizMasterNavPersistence.rankingIsFinalKey) ?? true;
        _replaceWith(
          FinalTallyScreen(
            quizCode: quizCode,
            level: savedLevel,
            isFinal: isFinal,
          ),
        );
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // 8. Ranking / Final Ranking
    if (page == 'ranking' || page == 'final_ranking') {
      if (quizCode.isNotEmpty) {
        final int savedLevel =
            prefs.getInt(QuizMasterNavPersistence.rankingLevelKey) ?? 1;
        final bool isFinal =
            prefs.getBool(QuizMasterNavPersistence.rankingIsFinalKey) ?? true;
        _replaceWith(
          FinalRankingScreen(
            quizCode: quizCode,
            level: savedLevel,
            isFinal: isFinal,
          ),
        );
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // 9. Events Guidelines / Quizmaster Overview
    if (page == 'quizmaster_overview') {
      if (quizCode.isNotEmpty) {
        _replaceWith(ParticipantReadinessPage(quizCode: quizCode));
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // 10. Contestant Readiness (Normal Level & Tie Breaker Readiness)
    if (page == 'participant_readiness' || page == 'contestant_readiness') {
      if (quizCode.isNotEmpty) {
        final int savedLevel =
            prefs.getInt(QuizMasterNavPersistence.readinessLevelKey) ?? 1;
        final bool isTieBreaker =
            prefs.getBool(QuizMasterNavPersistence.readinessIsTieBreakerKey) ??
            false;
        final String? tieBreakerFor = prefs.getString(
          QuizMasterNavPersistence.readinessTieBreakerForKey,
        );
        _replaceWith(
          ContestantReadinessPage(
            quizCode: quizCode,
            startLevel: savedLevel,
            closeParentPagesOnStart: false,
            isTieBreaker: isTieBreaker,
            tieBreakerFor: tieBreakerFor,
          ),
        );
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // 11. History
    if (page == 'history') {
      _replaceWith(const QuizHistoryScreen());
      return;
    }

    // 12. Quiz Control (Directly restore quiz control including Tie Breaker mode)
    if (page == 'quiz_control') {
      if (quizCode.isNotEmpty) {
        final bool isTieBreaker =
            prefs.getBool(QuizMasterNavPersistence.controlIsTieBreakerKey) ??
            false;
        _replaceWith(
          QuizControlScreen(quizCode: quizCode, isTieBreaker: isTieBreaker),
        );
        return;
      }
      _replaceWith(const QuizSessionsScreen());
      return;
    }

    // Safe fallback
    await QuizMasterNavPersistence.savePage('dashboard');
    _replaceWith(const QuizMasterDashboard(restoreLastPage: false));
  }

  Future<void> _restoreAdminPage() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    final String? page = prefs.getString(_adminLastPageKey);

    debugPrint('🔥 SAVED ADMIN PAGE: $page');

    if (!mounted) return;

    switch (page) {
      // ======================================================

      // MANAGE USERS

      // ======================================================

      case 'manage_users':
        _replaceWith(const ManageUsersScreen());

        return;

      // ======================================================

      // ADD QUESTION

      // ======================================================

      case 'add_question':
        _replaceWith(const AddQuestionScreen());

        return;

      // ======================================================

      // QUESTION LIST

      // ======================================================

      case 'question_list':
        _replaceWith(const QuestionListScreen());

        return;

      // ======================================================

      // CREATE QUIZ

      // ======================================================

      case 'create_quiz':
        _replaceWith(const CreateQuizScreen());

        return;

      // ======================================================

      // QUIZ SESSIONS

      // ======================================================

      case 'quiz_sessions':
        _replaceWith(const ManageQuizSessionsScreen());

        return;

      // ======================================================

      // LEADERBOARD

      // ======================================================

      case 'leaderboard':
      case 'admin_leaderboard_history':
        final String savedLevel =
            prefs.getString(AdminNavPersistence.leaderboardLevelKey) ??
            'Overall';
        final String? savedQuizCode = prefs.getString(
          AdminNavPersistence.leaderboardQuizCodeKey,
        );
        final bool showHist =
            (page == 'admin_leaderboard_history') ||
            (prefs.getBool(AdminNavPersistence.leaderboardShowHistoryKey) ??
                false);
        _replaceWith(
          AdminLeaderboardScreen(
            initialShowHistory: showHist,
            initialQuizCode: savedQuizCode,
            initialLevel: savedLevel,
          ),
        );
        return;

      // ======================================================

      // REPORTS

      // ======================================================

      case 'reports':
        final String? savedTab = prefs.getString(
          AdminNavPersistence.reportTabKey,
        );
        final String? savedQuizCode = prefs.getString(
          AdminNavPersistence.reportQuizCodeKey,
        );
        _replaceWith(
          AdminReportScreen(
            initialTab: savedTab,
            initialQuizCode: savedQuizCode,
          ),
        );
        return;

      // ======================================================

      // MANAGE QUIZ

      // ======================================================

      case 'manage_quiz':
        _replaceWith(const ManageQuizScreen());

        return;

      // ======================================================

      // QUIZ HISTORY

      // ======================================================

      case 'quiz_history':
        _replaceWith(const AdminQuizHistoryScreen());

        return;

      // ======================================================

      // QUIZ HISTORY RESULTS

      // ======================================================

      case 'quiz_history_results':
        final String? historyQuizCode = prefs.getString(
          AdminNavPersistence.historyQuizCodeKey,
        );
        final String historyQuizTitle =
            prefs.getString(AdminNavPersistence.historyQuizTitleKey) ??
            'Quiz Results';
        final String historyQuizDate =
            prefs.getString(AdminNavPersistence.historyQuizDateKey) ?? '';
        final String historyDocId =
            prefs.getString(AdminNavPersistence.historyDocIdKey) ??
            (historyQuizCode ?? '');

        if (historyQuizCode == null || historyQuizCode.trim().isEmpty) {
          await prefs.setString(_adminLastPageKey, 'quiz_history');
          _replaceWith(const AdminQuizHistoryScreen());
          return;
        }

        debugPrint('✅ RESTORING QUIZ HISTORY RESULTS: $historyQuizCode');
        _replaceWith(
          AdminFinishedQuizResultsScreen(
            quizCode: historyQuizCode,
            quizTitle: historyQuizTitle,
            quizDate: historyQuizDate,
            docId: historyDocId.isNotEmpty ? historyDocId : historyQuizCode,
          ),
        );
        return;

      // ======================================================

      // EDIT QUESTION

      // ======================================================

      case 'edit_question':
        final String? questionId = prefs.getString(
          AdminNavPersistence.editQuestionIdKey,
        );
        if (questionId == null || questionId.trim().isEmpty) {
          await prefs.setString(_adminLastPageKey, 'question_list');
          _replaceWith(const QuestionListScreen());
          return;
        }

        try {
          final DocumentSnapshot<Map<String, dynamic>> questionDoc =
              await FirebaseFirestore.instance
                  .collection('questions')
                  .doc(questionId)
                  .get()
                  .timeout(const Duration(seconds: 5));

          if (!mounted) return;

          if (!questionDoc.exists) {
            await prefs.setString(_adminLastPageKey, 'question_list');
            _replaceWith(const QuestionListScreen());
            return;
          }

          debugPrint('✅ RESTORING EDIT QUESTION: $questionId');
          _replaceWith(
            EditQuestionScreen(
              questionId: questionId,
              questionData: questionDoc.data() ?? <String, dynamic>{},
            ),
          );
          return;
        } catch (e) {
          debugPrint('⚠️ EDIT QUESTION RESTORE ERROR: $e');
          if (!mounted) return;
          _replaceWith(
            EditQuestionScreen(
              questionId: questionId,
              questionData: const <String, dynamic>{},
            ),
          );
          return;
        }

      // ======================================================

      // QUIZ LEADERBOARD

      // ======================================================

      case 'quiz_leaderboard':
        final String? lbQuizCode = prefs.getString(
          AdminNavPersistence.leaderboardQuizCodeKey,
        );
        if (lbQuizCode == null || lbQuizCode.trim().isEmpty) {
          await prefs.setString(_adminLastPageKey, 'leaderboard');
          _replaceWith(const AdminLeaderboardScreen());
          return;
        }

        debugPrint('✅ RESTORING QUIZ LEADERBOARD: $lbQuizCode');
        _replaceWith(AdminQuizLeaderboardScreen(quizCode: lbQuizCode));
        return;

      // ======================================================

      // QUIZ SESSION DETAIL

      // ======================================================

      case 'quiz_session_detail':
        final String? quizCode = prefs.getString(_adminDetailQuizCodeKey);

        if (quizCode == null || quizCode.trim().isEmpty) {
          debugPrint('⚠️ NO SAVED QUIZ CODE → QUIZ SESSIONS');

          await prefs.setString(_adminLastPageKey, 'quiz_sessions');

          _replaceWith(const ManageQuizSessionsScreen());

          return;
        }

        try {
          final DocumentSnapshot<Map<String, dynamic>> quizDoc =
              await FirebaseFirestore.instance
                  .collection('quiz_sessions')
                  .doc(quizCode)
                  .get()
                  .timeout(const Duration(seconds: 5));

          if (!mounted) return;

          if (!quizDoc.exists) {
            debugPrint('⚠️ SAVED QUIZ NO LONGER EXISTS');

            await prefs.setString(_adminLastPageKey, 'quiz_sessions');

            await prefs.remove(_adminDetailQuizCodeKey);

            _replaceWith(const ManageQuizSessionsScreen());

            return;
          }

          debugPrint('✅ RESTORING QUIZ DETAIL: $quizCode');

          _replaceWith(
            QuizSessionDetailScreen(
              quizCode: quizCode,
              quizData: quizDoc.data() ?? <String, dynamic>{},
            ),
          );

          return;
        } catch (e) {
          debugPrint('⚠️ QUIZ DETAIL RESTORE ERROR: $e');
          if (!mounted) return;
          _replaceWith(
            QuizSessionDetailScreen(
              quizCode: quizCode,
              quizData: const <String, dynamic>{},
            ),
          );
          return;
        }

      // ======================================================

      // DASHBOARD

      // ======================================================

      case null:
      case 'dashboard':
      default:
        _replaceWith(const AdminDashboard(restoreLastPage: false));

        return;
    }
  }

  // ==========================================================

  // RESTORE NORMAL ADMIN PAGE

  // ==========================================================

  // ==========================================================

  // RESTORE QUIZ DETAIL

  // ==========================================================

  // ==========================================================

  // REPLACE CURRENT PAGE

  // ==========================================================

  void _replaceWith(Widget page) {
    if (!mounted) return;

    // Restore the saved page directly after refresh. Do not briefly build
    // the dashboard underneath it, which can cause a visible dashboard flash.
    Navigator.pushReplacement(
      context,
      PageRouteBuilder(
        pageBuilder: (_, _, _) => page,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      ),
    );
  }

  // ==========================================================

  // LOGIN

  // ==========================================================

  Future<void> _goToLogin() async {
    final String? unauthPage = await AuthNavPersistence.getUnauthPage();
    if (!mounted) return;

    final Widget destination = unauthPage == 'register'
        ? const RegisterScreen()
        : const LoginScreen();

    Navigator.pushReplacement(
      context,
      PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => destination,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      ),
    );
  }

  // ==========================================================

  // SPLASH UI

  // =================================
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF0F6FF),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final double screenWidth = constraints.maxWidth;
          final double screenHeight = constraints.maxHeight;
          final bool isCompact = screenHeight < 680 || screenWidth < 360;
          final bool isLandscape =
              screenWidth > screenHeight && screenHeight < 550;

          final double horizontalPadding = screenWidth < 360 ? 14.0 : 20.0;
          final double maxCardWidth = screenWidth > 800 ? 440.0 : 400.0;
          final double cardWidth = (screenWidth - (horizontalPadding * 2))
              .clamp(260.0, maxCardWidth);

          final double robotWidth = isLandscape
              ? 100.0
              : (isCompact ? 130.0 : 165.0);
          final double verticalSpacing = isLandscape
              ? 10.0
              : (isCompact ? 14.0 : 22.0);

          return Stack(
            fit: StackFit.expand,
            children: [
              // 1. Radiant Clean Sky-Blue Tech Background
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Color(0xFFE8F3FF),
                      Color(0xFFDCEBFC),
                      Color(0xFFD0E4FB),
                      Color(0xFFE5F1FE),
                      Color(0xFFF2F7FE),
                    ],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: [0.0, 0.25, 0.55, 0.82, 1.0],
                  ),
                ),
              ),

              // 2. High-Tech PCB Electronic Circuit Traces & Nodes
              CustomPaint(painter: _TechCircuitBackgroundPainter()),

              // 3. Center Content
              SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    padding: EdgeInsets.symmetric(
                      horizontal: horizontalPadding,
                      vertical: 20,
                    ),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: cardWidth),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // 3D Robot Mascot (Heroic Splash Size)
                          Stack(
                            alignment: Alignment.center,
                            clipBehavior: Clip.none,
                            children: [
                              // Soft Cyber Ambient Glow behind the robot
                              Positioned(
                                bottom: 12,
                                child: Container(
                                  width: 140,
                                  height: 56,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(
                                          0xFF00E5FF,
                                        ).withValues(alpha: 0.45),
                                        blurRadius: 36,
                                        spreadRadius: 8,
                                      ),
                                      BoxShadow(
                                        color: const Color(
                                          0xFF2563EB,
                                        ).withValues(alpha: 0.35),
                                        blurRadius: 46,
                                        spreadRadius: 14,
                                      ),
                                    ],
                                  ),
                                ),
                              ),

                              // Free-standing Transparent 3D Robot Mascot Image
                              Image.asset(
                                'assets/images/robot_peeking.png',
                                width: robotWidth,
                                fit: BoxFit.contain,
                                errorBuilder: (context, error, stackTrace) {
                                  return Image.asset(
                                    'assets/images/robot_mascot.png',
                                    width: robotWidth * 0.9,
                                    fit: BoxFit.contain,
                                    errorBuilder: (ctx, err, st) => Icon(
                                      Icons.smart_toy_rounded,
                                      color: const Color(0xFF2563EB),
                                      size: robotWidth * 0.55,
                                    ),
                                  );
                                },
                              ),
                            ],
                          ),

                          // 3D Extruded Metallic "TechNoWiz" Typography Logo
                          Transform.translate(
                            offset: const Offset(0, -10),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      // Ambient Floor Drop Shadow with Cyan Glow
                                      Transform.translate(
                                        offset: const Offset(0, 8),
                                        child: Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            foreground: Paint()
                                              ..style = PaintingStyle.fill
                                              ..color = const Color(
                                                0xFF00E5FF,
                                              ).withValues(alpha: 0.35)
                                              ..maskFilter =
                                                  const MaskFilter.blur(
                                                    BlurStyle.normal,
                                                    16,
                                                  ),
                                          ),
                                        ),
                                      ),

                                      // 3D Extrusion Layer 4: Deep Midnight Blue Base
                                      Transform.translate(
                                        offset: const Offset(0, 5.0),
                                        child: const Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            color: Color(0xFF091E42),
                                          ),
                                        ),
                                      ),

                                      // 3D Extrusion Layer 3: Dark Navy Bevel
                                      Transform.translate(
                                        offset: const Offset(0, 3.8),
                                        child: const Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            color: Color(0xFF0F3E8A),
                                          ),
                                        ),
                                      ),

                                      // 3D Extrusion Layer 2: Cobalt Mid-Tone Bevel
                                      Transform.translate(
                                        offset: const Offset(0, 2.4),
                                        child: const Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            color: Color(0xFF1D4ED8),
                                          ),
                                        ),
                                      ),

                                      // 3D Extrusion Layer 1: Bright Blue Top Bevel
                                      Transform.translate(
                                        offset: const Offset(0, 1.2),
                                        child: const Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            color: Color(0xFF3B82F6),
                                          ),
                                        ),
                                      ),

                                      // 3D Front Face: Radiant Metallic Ice-Cyan to Deep Cobalt Gradient
                                      ShaderMask(
                                        shaderCallback: (bounds) =>
                                            const LinearGradient(
                                              colors: [
                                                Color(0xFFF0F9FF),
                                                Color(0xFF38BDF8),
                                                Color(0xFF2563EB),
                                                Color(0xFF1E40AF),
                                              ],
                                              stops: [0.0, 0.25, 0.65, 1.0],
                                              begin: Alignment.topCenter,
                                              end: Alignment.bottomCenter,
                                            ).createShader(bounds),
                                        child: Text(
                                          "TechNoWiz",
                                          style: TextStyle(
                                            fontSize: 52,
                                            fontWeight: FontWeight.w900,
                                            letterSpacing: 1.6,
                                            color: Colors.white,
                                            shadows: [
                                              Shadow(
                                                color: Colors.white.withValues(
                                                  alpha: 0.9,
                                                ),
                                                offset: const Offset(0, -1),
                                                blurRadius: 1.5,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),

                                const SizedBox(height: 8),

                                // Tech Subtitle Pill Badge
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 4.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.92),
                                    borderRadius: BorderRadius.circular(16),
                                    border: Border.all(
                                      color: const Color(0xFFBFDBFE),
                                      width: 1.2,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(
                                          0xFF2563EB,
                                        ).withValues(alpha: 0.10),
                                        blurRadius: 10,
                                        offset: const Offset(0, 2),
                                      ),
                                    ],
                                  ),
                                  child: const FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.hub_rounded,
                                          color: Color(0xFF2563EB),
                                          size: 14,
                                        ),
                                        SizedBox(width: 6),
                                        Text(
                                          "TECH QUIZ ARENA  •  COMPETE  •  WIN",
                                          style: TextStyle(
                                            color: Color(0xFF1E40AF),
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 1.1,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),

                          SizedBox(height: verticalSpacing),

                          // Clean Light Glass Loading Card (2.5s Duration / Continuous No Connection State)
                          Container(
                            width: double.infinity,
                            padding: EdgeInsets.symmetric(
                              horizontal: isCompact ? 18 : 24,
                              vertical: isCompact ? 14 : 18,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.95),
                              borderRadius: BorderRadius.circular(22),
                              border: Border.all(
                                color: _waitingForConnection
                                    ? const Color(0xFFFCA5A5)
                                    : const Color(0xFFBFDBFE),
                                width: 1.5,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: (_waitingForConnection
                                          ? const Color(0xFFDC2626)
                                          : const Color(0xFF1E40AF))
                                      .withValues(alpha: 0.09),
                                  blurRadius: 30,
                                  offset: const Offset(0, 10),
                                ),
                                BoxShadow(
                                  color: const Color(
                                    0xFF3B82F6,
                                  ).withValues(alpha: 0.06),
                                  blurRadius: 12,
                                  offset: const Offset(0, 4),
                                ),
                              ],
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_waitingForConnection) ...[
                                  const Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.wifi_off_rounded,
                                        color: Color(0xFFDC2626),
                                        size: 18,
                                      ),
                                      SizedBox(width: 8),
                                      Text(
                                        "No Connection",
                                        style: TextStyle(
                                          color: Color(0xFFDC2626),
                                          fontSize: 15,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: 0.3,
                                        ),
                                      ),
                                      SizedBox(width: 8),
                                      SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          valueColor:
                                              AlwaysStoppedAnimation<Color>(
                                            Color(0xFFDC2626),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 12),
                                ],
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    height: 6,
                                    child: LinearProgressIndicator(
                                      backgroundColor: _waitingForConnection
                                          ? const Color(0xFFFEE2E2)
                                          : const Color(0xFFE2E8F0),
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                        _waitingForConnection
                                            ? const Color(0xFFDC2626)
                                            : const Color(0xFF2563EB),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _waitingForConnection
                                      ? "No internet connection. Waiting to reconnect..."
                                      : "A Multi-level Technology Competition",
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: _waitingForConnection
                                        ? const Color(0xFF991B1B)
                                        : const Color(0xFF64748B),
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.2,
                                  ),
                                ),
                              ],
                            ),
                          ),

                          const SizedBox(height: 22),

                          // Slogan Footer
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(
                                    color: Color(0xFF2563EB),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                const Text(
                                  "TECHNOWIZ",
                                  style: TextStyle(
                                    color: Color(0xFF64748B),
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: const BoxDecoration(
                                    color: Color(0xFF2563EB),
                                    shape: BoxShape.circle,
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
            ],
          );
        },
      ),
    );
  }
}

// =========================================================
// HIGH-TECH PCB ELECTRONIC CIRCUIT BACKGROUND PAINTER
// =========================================================
class _TechCircuitBackgroundPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;

    final tracePaint = Paint()
      ..color = const Color(0xFF2563EB).withValues(alpha: 0.22)
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final glowPaint = Paint()
      ..color = const Color(0xFF00E5FF).withValues(alpha: 0.12)
      ..strokeWidth = 3.2
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final nodeFillPaint = Paint()
      ..color = const Color(0xFF2563EB).withValues(alpha: 0.35)
      ..style = PaintingStyle.fill;

    final nodeRingPaint = Paint()
      ..color = const Color(0xFF00E5FF).withValues(alpha: 0.40)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;

    final dotPaint = Paint()
      ..color = const Color(0xFF1D4ED8).withValues(alpha: 0.30)
      ..style = PaintingStyle.fill;

    void drawCircuitTrace(
      List<Offset> points, {
      bool endRing = true,
      bool drawGlow = true,
    }) {
      if (points.length < 2) return;
      final path = Path()..moveTo(points[0].dx, points[0].dy);
      for (int i = 1; i < points.length; i++) {
        path.lineTo(points[i].dx, points[i].dy);
      }
      if (drawGlow) {
        canvas.drawPath(path, glowPaint);
      }
      canvas.drawPath(path, tracePaint);

      // Solder via pads
      canvas.drawCircle(points.first, 3.2, nodeFillPaint);
      canvas.drawCircle(points.last, 3.8, nodeFillPaint);
      if (endRing) {
        canvas.drawCircle(points.last, 7.5, nodeRingPaint);
      }
    }

    void drawChipFootprint(
      Offset center,
      double width,
      double height,
      int pinsPerSide,
    ) {
      final chipRect = Rect.fromCenter(
        center: center,
        width: width,
        height: height,
      );
      final chipPaint = Paint()
        ..color = const Color(0xFF1E40AF).withValues(alpha: 0.16)
        ..style = PaintingStyle.fill;
      final chipBorder = Paint()
        ..color = const Color(0xFF2563EB).withValues(alpha: 0.35)
        ..strokeWidth = 1.2
        ..style = PaintingStyle.stroke;

      canvas.drawRRect(
        RRect.fromRectAndRadius(chipRect, const Radius.circular(3)),
        chipPaint,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(chipRect, const Radius.circular(3)),
        chipBorder,
      );

      final pinPaint = Paint()
        ..color = const Color(0xFF2563EB).withValues(alpha: 0.35)
        ..strokeWidth = 1.0;
      final pinStep = height / (pinsPerSide + 1);
      for (int i = 1; i <= pinsPerSide; i++) {
        final py = chipRect.top + i * pinStep;
        canvas.drawLine(
          Offset(chipRect.left - 4, py),
          Offset(chipRect.left, py),
          pinPaint,
        );
        canvas.drawLine(
          Offset(chipRect.right, py),
          Offset(chipRect.right + 4, py),
          pinPaint,
        );
      }
    }

    // Top-Left PCB Traces
    drawCircuitTrace([
      Offset(0, h * 0.08),
      Offset(w * 0.16, h * 0.08),
      Offset(w * 0.24, h * 0.16),
      Offset(w * 0.38, h * 0.16),
    ]);
    drawCircuitTrace([
      Offset(0, h * 0.12),
      Offset(w * 0.13, h * 0.12),
      Offset(w * 0.19, h * 0.18),
      Offset(w * 0.28, h * 0.18),
    ], endRing: false);
    drawCircuitTrace([
      Offset(w * 0.09, 0),
      Offset(w * 0.09, h * 0.05),
      Offset(w * 0.15, h * 0.11),
    ]);

    // Top-Right PCB Traces
    drawCircuitTrace([
      Offset(w, h * 0.09),
      Offset(w * 0.84, h * 0.09),
      Offset(w * 0.76, h * 0.17),
      Offset(w * 0.62, h * 0.17),
    ]);
    drawCircuitTrace([
      Offset(w, h * 0.14),
      Offset(w * 0.86, h * 0.14),
      Offset(w * 0.79, h * 0.21),
      Offset(w * 0.70, h * 0.21),
    ], endRing: false);
    drawCircuitTrace([
      Offset(w * 0.91, 0),
      Offset(w * 0.91, h * 0.06),
      Offset(w * 0.85, h * 0.12),
    ]);

    // Mid-Left Traces
    drawCircuitTrace([
      Offset(0, h * 0.36),
      Offset(w * 0.08, h * 0.36),
      Offset(w * 0.14, h * 0.42),
      Offset(w * 0.22, h * 0.42),
    ]);
    drawCircuitTrace([
      Offset(0, h * 0.62),
      Offset(w * 0.09, h * 0.62),
      Offset(w * 0.15, h * 0.56),
      Offset(w * 0.20, h * 0.56),
    ], endRing: false);

    // Mid-Right Traces
    drawCircuitTrace([
      Offset(w, h * 0.38),
      Offset(w * 0.91, h * 0.38),
      Offset(w * 0.84, h * 0.45),
      Offset(w * 0.78, h * 0.45),
    ]);
    drawCircuitTrace([
      Offset(w, h * 0.66),
      Offset(w * 0.89, h * 0.66),
      Offset(w * 0.83, h * 0.60),
      Offset(w * 0.76, h * 0.60),
    ], endRing: false);

    // Bottom-Left Traces
    drawCircuitTrace([
      Offset(0, h * 0.88),
      Offset(w * 0.16, h * 0.88),
      Offset(w * 0.23, h * 0.81),
      Offset(w * 0.36, h * 0.81),
    ]);
    drawCircuitTrace([
      Offset(w * 0.08, h),
      Offset(w * 0.08, h * 0.93),
      Offset(w * 0.14, h * 0.87),
    ]);

    // Bottom-Right Traces
    drawCircuitTrace([
      Offset(w, h * 0.86),
      Offset(w * 0.82, h * 0.86),
      Offset(w * 0.75, h * 0.79),
      Offset(w * 0.62, h * 0.79),
    ]);
    drawCircuitTrace([
      Offset(w * 0.90, h),
      Offset(w * 0.90, h * 0.92),
      Offset(w * 0.83, h * 0.85),
    ]);

    // SMD IC Chip Footprints along the motherboard
    drawChipFootprint(Offset(w * 0.38, h * 0.16), 18, 14, 3);
    drawChipFootprint(Offset(w * 0.62, h * 0.17), 18, 14, 3);
    drawChipFootprint(Offset(w * 0.22, h * 0.42), 16, 12, 2);
    drawChipFootprint(Offset(w * 0.78, h * 0.45), 16, 12, 2);
    drawChipFootprint(Offset(w * 0.36, h * 0.81), 20, 15, 3);
    drawChipFootprint(Offset(w * 0.62, h * 0.79), 20, 15, 3);

    // Micro Solder Vias (Scattered in tech clusters)
    final viaPoints = [
      Offset(w * 0.05, h * 0.22),
      Offset(w * 0.07, h * 0.25),
      Offset(w * 0.93, h * 0.24),
      Offset(w * 0.95, h * 0.28),
      Offset(w * 0.06, h * 0.72),
      Offset(w * 0.94, h * 0.74),
    ];
    for (final pt in viaPoints) {
      canvas.drawCircle(pt, 2.4, dotPaint);
      canvas.drawCircle(pt, 5.0, nodeRingPaint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
