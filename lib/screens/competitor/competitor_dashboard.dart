import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'my_score_screen.dart';
import 'quiz_history_score_screen.dart';
import 'technowiz_theme.dart';
import 'contestant_profile_panel.dart';
import 'badges_screen.dart';
import 'contestant_history_screen.dart';
import 'waiting_room_screen.dart';
import 'quiz_screen.dart';
import 'contestant_overall_tally_screen.dart';
import 'published_winners_dialog.dart';
import '../login_screen.dart';
import '../../navigation_persistence.dart';
import '../../utils/quiz_expiry_helper.dart';
import '../../services/canonical_ranking_service.dart';
import '../../services/quiz_screen_lock_service.dart';
import '../../services/user_presence_service.dart';

class CompetitorDashboard extends StatefulWidget {
  final String? initialPage;

  const CompetitorDashboard({super.key, this.initialPage});

  @override
  State<CompetitorDashboard> createState() => _CompetitorDashboardState();
}

class _CompetitorDashboardState extends State<CompetitorDashboard> {
  // =========================================================
  // COLORS
  // =========================================================

  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color darkGreen = Color(0xFF14532D);
  static const Color lightGreen = Color(0xFFE8FBEF);
  static const Color backgroundColor = Color(0xFFF5FBF6);
  static const Color softBorder = Color(0xFFD5F0DE);

  // =========================================================
  // PROFILE
  // =========================================================

  Map<String, dynamic> profileData = {};
  bool profileLoading = true;

  // =========================================================
  // DASHBOARD / LEADERBOARD VIEW
  // =========================================================

  bool _showLeaderboard = false;
  bool _showBadges = false;
  bool _showHistory = false;
  String _pageBeforeProfile = 'dashboard';
  // ignore: unused_field
  final GlobalKey _liveRankingButtonKey = GlobalKey();
  String? _leaderboardSelectedSessionId;
  int? _leaderboardSelectedLevel;

  // Saves the last page/view so refresh or reopening the app/browser
  // returns the contestant to the same page.
  static const String _lastPageKey = 'contestant_last_page';

  // Remembers the quiz session that became the contestant's current quiz.
  // This lets the same session become FINAL RANKING after it is finished,
  // without ever falling back to an unrelated old finished quiz.
  static const String _currentLeaderboardSessionKey =
      'contestant_current_leaderboard_session';
  String? _currentLeaderboardSessionId;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _publishedWinnersSub;
  final DateTime _dashboardOpenedAt = DateTime.now();
  bool _handlingPublishedWinners = false;
  bool _initialPublishedSnapshotProcessed = false;

  void _startPublishedWinnersListener() {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    final String myUid = user.uid;

    _publishedWinnersSub?.cancel();
    _publishedWinnersSub = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .where('publishedWinners', isEqualTo: true)
        .snapshots()
        .listen((snapshot) async {
          if (!mounted || _handlingPublishedWinners) return;
          final bool isInitialSnapshot = !_initialPublishedSnapshotProcessed;
          _initialPublishedSnapshotProcessed = true;

          // Check newly published sessions (most recent first)
          final docs = [...snapshot.docs];
          docs.sort((a, b) {
            final aTime = _dateValue(
              a.data()['publishedWinnersAt'] ??
                  a.data()['finishedAt'] ??
                  a.data()['updatedAt'],
            );
            final bTime = _dateValue(
              b.data()['publishedWinnersAt'] ??
                  b.data()['finishedAt'] ??
                  b.data()['updatedAt'],
            );
            return bTime.compareTo(aTime);
          });

          for (final doc in docs) {
            if (!mounted) return;
            final data = doc.data();
            if (data['deleted'] == true ||
                data['isDeleted'] == true ||
                data['status'] == 'deleted') {
              continue;
            }

            final String quizCode =
                data['quizCode']?.toString().trim().isNotEmpty == true
                ? data['quizCode'].toString().trim()
                : doc.id;
            final rawPublishedAt =
                data['publishedWinnersAt'] ??
                data['finishedAt'] ??
                data['updatedAt'];
            final DateTime publishedAt = _dateValue(rawPublishedAt);
            final int token =
                int.tryParse(data['publishedWinnersToken']?.toString() ?? '') ??
                (publishedAt.millisecondsSinceEpoch > 0
                    ? publishedAt.millisecondsSinceEpoch
                    : 1);

            // On initial Dashboard load, ignore old quizzes published more than
            // 10 minutes ago so historical quizzes do not pop up on login.
            // Guard against pending null serverTimestamps (year <= 2000).
            if (isInitialSnapshot &&
                publishedAt.year > 2000 &&
                _dashboardOpenedAt.difference(publishedAt).inMinutes > 10) {
              await PublishedWinnersTracker.markSeen(quizCode, token);
              continue;
            }

            if (await PublishedWinnersTracker.hasSeen(quizCode, token)) {
              continue;
            }

            // If a quiz screen (QuizScreen, ContestantOverallTallyScreen,
            // WaitingRoomScreen, PartialRankingScreen, etc.) is already open
            // for this quiz, let that active screen handle the immediate
            // transition so Dashboard never causes a push/pop race condition.
            if (PublishedWinnersTracker.hasActiveQuizScreen(quizCode)) {
              continue;
            }

            // Determine if the current contestant participated & their final rank/score
            int? myRank;
            int myScore = 0;

            final rawOfficialRanks = data['officialFinalRanks'];
            if (rawOfficialRanks is Map &&
                rawOfficialRanks.containsKey(myUid)) {
              final rVal = rawOfficialRanks[myUid];
              if (rVal is num && rVal.toInt() > 0) {
                myRank = rVal.toInt();
              } else {
                myRank = int.tryParse(rVal?.toString() ?? '');
              }
            }

            final rawOfficialScores = data['officialFinalScores'];
            if (rawOfficialScores is Map &&
                rawOfficialScores.containsKey(myUid)) {
              final sVal = rawOfficialScores[myUid];
              myScore = sVal is num
                  ? sVal.toInt()
                  : (int.tryParse(sVal?.toString() ?? '') ?? 0);
            }

            // Fallback: check join_requests/{myUid} if officialFinalRanks wasn't populated
            String contestantDisplayName = '';
            try {
              final reqSnap = await doc.reference
                  .collection('join_requests')
                  .doc(myUid)
                  .get();
              if (!reqSnap.exists) {
                if (myRank == null) {
                  // This contestant never joined this quiz session.
                  await PublishedWinnersTracker.markSeen(quizCode, token);
                  continue;
                }
              } else {
                final rData = reqSnap.data() ?? const <String, dynamic>{};
                final rStatus = (rData['status'] ?? '')
                    .toString()
                    .trim()
                    .toLowerCase();
                if (rStatus == 'pending' ||
                    rStatus == 'rejected' ||
                    rStatus == 'declined' ||
                    rStatus == 'left') {
                  await PublishedWinnersTracker.markSeen(quizCode, token);
                  continue;
                }

                final rawTeam = (rData['teamName'] ?? '').toString().trim();
                final rawName =
                    (rData['realName'] ??
                            rData['fullName'] ??
                            rData['displayName'] ??
                            rData['name'] ??
                            '')
                        .toString()
                        .trim();
                contestantDisplayName = rawTeam.isNotEmpty ? rawTeam : rawName;

                if (myRank == null) {
                  final rawR = rData['finalRank'] ?? rData['rank'];
                  if (rawR is num && rawR.toInt() > 0) {
                    myRank = rawR.toInt();
                  } else {
                    myRank = int.tryParse(rawR?.toString() ?? '');
                  }
                }
                if (myScore == 0) {
                  final rawS = rData['finalScore'] ?? rData['score'];
                  myScore = rawS is num
                      ? rawS.toInt()
                      : (int.tryParse(rawS?.toString() ?? '') ?? 0);
                }
              }
            } catch (_) {
              if (myRank == null) continue;
            }

            if (myRank == null || myRank <= 0) {
              // Last fallback: check scores/{myUid}
              try {
                final sSnap = await doc.reference
                    .collection('scores')
                    .doc(myUid)
                    .get();
                if (sSnap.exists) {
                  final sData = sSnap.data() ?? const <String, dynamic>{};
                  final rawR = sData['finalRank'] ?? sData['rank'];
                  myRank = rawR is num
                      ? rawR.toInt()
                      : int.tryParse(rawR?.toString() ?? '');
                  if (myScore == 0) {
                    final rawS =
                        sData['finalScore'] ??
                        sData['totalScore'] ??
                        sData['score'];
                    myScore = rawS is num
                        ? rawS.toInt()
                        : (int.tryParse(rawS?.toString() ?? '') ?? 0);
                  }
                }
              } catch (_) {}
            }

            if (myRank == null || myRank <= 0) continue;

            // Mark seen immediately before showing UI so it never pops up twice
            await PublishedWinnersTracker.markSeen(quizCode, token);
            if (!mounted) return;

            _handlingPublishedWinners = true;
            try {
              final String quizTitle = (data['title'] ?? 'TechNoWiz Quiz')
                  .toString()
                  .trim();
              final String fallbackName =
                  (profileData['teamName']?.toString().trim().isNotEmpty ==
                      true)
                  ? profileData['teamName'].toString().trim()
                  : (profileData['fullName'] ??
                            profileData['name'] ??
                            'Contestant')
                        .toString()
                        .trim();
              final String finalName = contestantDisplayName.isNotEmpty
                  ? contestantDisplayName
                  : fallbackName;

              if (myRank >= 1 && myRank <= 5) {
                // Rank 1 to Rank 5: open the full Winners Celebration & Party
                // Popper screen immediately (even over nested dashboard tabs).
                CompetitorNavPersistence.savePage(
                  'quiz_screen',
                  quizCode: quizCode,
                );
                if (mounted) {
                  Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
                    MaterialPageRoute(
                      builder: (_) => QuizScreen(quizCode: quizCode),
                    ),
                    (route) => route.isFirst,
                  );
                }
              } else {
                // Rank 6 and above: show a clean Rank Standing Dialog right on the Dashboard!
                if (mounted) {
                  await showContestantRankDialog(
                    context,
                    rank: myRank,
                    score: myScore,
                    quizTitle: quizTitle,
                    contestantName: finalName,
                    buttonLabel: 'OK',
                  );
                }
              }
            } finally {
              _handlingPublishedWinners = false;
            }
            break;
          }
        }, onError: (_) {});
  }

  Future<void> _restoreCurrentLeaderboardSession() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_currentLeaderboardSessionKey);
    if (!mounted) return;
    setState(() {
      _currentLeaderboardSessionId = (saved == null || saved.trim().isEmpty)
          ? null
          : saved.trim();
    });
  }

  // ignore: unused_element
  Future<void> _rememberCurrentLeaderboardSession(String sessionId) async {
    if (sessionId.trim().isEmpty) return;
    final normalized = sessionId.trim();
    if (_currentLeaderboardSessionId != normalized && mounted) {
      setState(() {
        _currentLeaderboardSessionId = normalized;
      });
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_currentLeaderboardSessionKey, normalized);
  }

  void _applyTabSelection(String page) {
    if (page == 'history') {
      _showLeaderboard = false;
      _showBadges = false;
      _showHistory = true;
    } else if (page == 'leaderboard') {
      _showLeaderboard = true;
      _showBadges = false;
      _showHistory = false;
    } else if (page == 'badges') {
      _showLeaderboard = false;
      _showBadges = true;
      _showHistory = false;
    } else {
      _showLeaderboard = false;
      _showBadges = false;
      _showHistory = false;
    }
  }

  Future<void> _restoreLastPage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final lastPage =
        widget.initialPage ?? prefs.getString(_lastPageKey) ?? 'dashboard';
    final savedLbSession = prefs.getString(
      CompetitorNavPersistence.leaderboardSelectedSessionKey,
    );
    final savedLbLevel = prefs.getInt(
      CompetitorNavPersistence.leaderboardSelectedLevelKey,
    );
    final savedBeforeProfile =
        prefs.getString(CompetitorNavPersistence.pageBeforeProfileKey) ??
        'dashboard';

    if (!mounted) return;

    if (savedLbSession != null && savedLbSession.trim().isNotEmpty) {
      _leaderboardSelectedSessionId = savedLbSession.trim();
    }
    if (savedLbLevel != null && savedLbLevel > 0) {
      _leaderboardSelectedLevel = savedLbLevel;
    }
    _pageBeforeProfile = savedBeforeProfile;

    if (lastPage == 'profile') {
      setState(() {
        _showLeaderboard = _pageBeforeProfile == 'leaderboard';
        _showBadges = _pageBeforeProfile == 'badges';
        _showHistory = _pageBeforeProfile == 'history';
      });

      // Re-open My Profile automatically after refresh/restart.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showProfileDrawer(context, savePage: false);
      });
      return;
    }

    if (lastPage == 'history') {
      setState(() {
        _showLeaderboard = false;
        _showBadges = false;
        _showHistory = true;
      });
      await _saveCurrentPage('history');
      return;
    }

    // Child quiz pages are restored by SplashScreen using these saved values.
    // Do not push them from the Dashboard itself because that would create a
    // temporary Dashboard flash during browser refresh.
    if (lastPage == 'waiting_room' ||
        lastPage == 'quiz_screen' ||
        lastPage == 'my_score' ||
        lastPage == 'quiz_history_score' ||
        lastPage == 'final_ranking' ||
        lastPage == 'partial_ranking' ||
        lastPage == 'winners_result' ||
        lastPage == 'overall_tally' ||
        lastPage == 'join_quiz') {
      setState(() {
        _showLeaderboard = false;
        _showBadges = false;
        _showHistory = false;
      });
      return;
    }

    setState(() {
      _showLeaderboard = lastPage == 'leaderboard';
      _showBadges = lastPage == 'badges';
      _showHistory = false;
    });
    await _saveCurrentPage(lastPage);
  }

  Future<void> _saveCurrentPage(String page) async {
    await CompetitorNavPersistence.savePage(page);
  }

  void _closeSidebarDrawer(BuildContext pageContext) {
    final scaffold = Scaffold.maybeOf(pageContext);
    if (scaffold?.isDrawerOpen == true) {
      // The sidebar is a Drawer route. Pop that route immediately so the
      // drawer disappears as soon as Dashboard/Leaderboard/Badges/History
      // is tapped.
      Navigator.of(pageContext).pop();
    }
  }

  Future<void> _openLeaderboard([BuildContext? drawerContext]) async {
    if (!mounted) return;

    _closeSidebarDrawer(drawerContext ?? context);

    setState(() {
      _showLeaderboard = true;
      _showBadges = false;
      _showHistory = false;
    });

    await _saveCurrentPage('leaderboard');
  }

  Future<void> _openBadges([BuildContext? drawerContext]) async {
    if (!mounted) return;

    _closeSidebarDrawer(drawerContext ?? context);

    setState(() {
      _showLeaderboard = false;
      _showBadges = true;
      _showHistory = false;
    });

    await _saveCurrentPage('badges');
  }

  Future<void> _openDashboard([BuildContext? drawerContext]) async {
    if (!mounted) return;

    _closeSidebarDrawer(drawerContext ?? context);

    setState(() {
      _showLeaderboard = false;
      _showBadges = false;
      _showHistory = false;
    });

    await _saveCurrentPage('dashboard');
  }

  Future<void> _openHistory([BuildContext? drawerContext]) async {
    if (!mounted) return;

    _closeSidebarDrawer(drawerContext ?? context);

    setState(() {
      _showLeaderboard = false;
      _showBadges = false;
      _showHistory = true;
    });

    await _saveCurrentPage('history');
  }

  DocumentReference<Map<String, dynamic>>? get userProfileRef {
    final uid = FirebaseAuth.instance.currentUser?.uid;

    if (uid == null) return null;

    return FirebaseFirestore.instance.collection('users').doc(uid);
  }

  // =========================================================
  // LOAD PROFILE
  // =========================================================

  Future<void> loadProfile() async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      if (mounted) {
        setState(() {
          profileLoading = false;
        });
      }
      return;
    }

    try {
      final ref = userProfileRef;

      if (ref == null) return;

      final snapshot = await ref.get();
      final data = snapshot.data() ?? {};

      final bool isBlocked =
          data['isBlocked'] == true ||
          (data['status']?.toString().trim().toLowerCase() == 'blocked');
      if (isBlocked) {
        if (mounted) {
          await logout(context);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  "This account has been blocked by the Administrator.",
                ),
                backgroundColor: Colors.redAccent,
                duration: Duration(seconds: 5),
              ),
            );
          }
        }
        return;
      }

      if (mounted) {
        setState(() {
          profileData = data;
          profileLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          profileLoading = false;
        });
      }
    }
  }

  // =========================================================
  // LOGOUT
  // =========================================================

  Future<void> logout(BuildContext context) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    UserPresenceService.instance.setOffline().catchError((_) {});

    navigator.pushAndRemoveUntil(
      PageRouteBuilder(
        pageBuilder: (_, _, _) => const LoginScreen(fromLogout: true),
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
      ),
      (route) => false,
    );

    try {
      await AuthNavPersistence.clearSession();
      await CompetitorNavPersistence.clearAll();
      await FirebaseAuth.instance.signOut();
    } catch (_) {}
  }

  // =========================================================
  // OPEN PAGE
  // =========================================================

  Future<void> _rememberQuizPage({
    required String page,
    required String quizCode,
    String? quizTitle,
    int? level,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(_lastPageKey, page);
    await prefs.setString('contestant_current_quiz_code', quizCode);

    if (quizTitle != null && quizTitle.trim().isNotEmpty) {
      await prefs.setString('contestant_current_quiz_title', quizTitle.trim());
    } else {
      await prefs.remove('contestant_current_quiz_title');
    }

    if (level != null) {
      await prefs.setInt('contestant_current_quiz_level', level);
    }
  }

  Future<void> openPage(BuildContext context, Widget page) async {
    // Waiting Room is a real page, so remember the exact quiz before opening it.
    if (page is WaitingRoomScreen) {
      await _rememberQuizPage(
        page: 'waiting_room',
        quizCode: page.quizCode,
        quizTitle: page.quizTitle,
        level: page.level,
      );
    } else if (page is MyScoreScreen) {
      // Keep My Score refresh-safe as well.
      await _rememberQuizPage(page: 'my_score', quizCode: page.quizCode);
    } else if (page is QuizHistoryScoreScreen) {
      await _rememberQuizPage(
        page: 'quiz_history_score',
        quizCode: page.quizCode,
        quizTitle: page.quizTitle,
      );
    } else if (page is ContestantOverallTallyScreen) {
      await CompetitorNavPersistence.saveOverallTally(
        quizCode: page.quizCode,
        currentLevel: page.currentLevel,
        fromTieBreakerEnd: page.fromTieBreakerEnd,
        fromDashboard: page.fromDashboard,
        showBackButton: page.showBackButton,
      );
    } else if (page is QuizScreen) {
      await _rememberQuizPage(page: 'quiz_screen', quizCode: page.quizCode);
    }

    if (!context.mounted) return;

    // Open child quiz pages immediately without the default Material fade/slide.
    // This keeps View Quiz Event from briefly flashing during navigation.
    await Navigator.push(
      context,
      PageRouteBuilder<void>(
        pageBuilder: (routeContext, animation, secondaryAnimation) => page,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        transitionsBuilder:
            (routeContext, animation, secondaryAnimation, child) {
              return child;
            },
      ),
    );

    // Returning from a child page restores the contestant to their previous tab.
    if (!context.mounted) return;

    final String returnPage = _showHistory
        ? 'history'
        : _showLeaderboard
        ? 'leaderboard'
        : _showBadges
        ? 'badges'
        : 'dashboard';
    await _saveCurrentPage(returnPage);
  }

  // =========================================================
  // PARTICIPATION TYPE
  // =========================================================

  String getParticipationType() {
    // IMPORTANT: contestantType is the exact field saved by RegisterScreen.
    // Registration saves it as lowercase: "solo" or "team".
    // Use this field first so old/legacy profile fields cannot override the
    // contestant's actual registration type.
    final registeredType = profileData['contestantType']?.toString().trim();

    if (registeredType != null && registeredType.isNotEmpty) {
      return registeredType.toLowerCase() == 'team' ? 'Team' : 'Solo';
    }

    // Legacy fallback for older contestant records.
    final legacyType =
        profileData['participationType'] ??
        profileData['participation'] ??
        profileData['type'];

    final result = legacyType?.toString().trim();

    if (result != null && result.isNotEmpty && result.toLowerCase() == 'team') {
      return 'Team';
    }

    return 'Solo';
  }

  // =========================================================
  // TEAM MEMBERS
  // =========================================================

  List<String> getTeamMembers() {
    // IMPORTANT: RegisterScreen saves the member names in the exact
    // Firestore field "teamMembers" as List<String>.
    final rawMembers = profileData['teamMembers'];

    if (rawMembers is! List) {
      // Legacy fallback only for older records.
      final legacyMembers = profileData['members'];
      if (legacyMembers is! List) return [];
      return _parseTeamMemberList(legacyMembers);
    }

    return _parseTeamMemberList(rawMembers);
  }

  List<String> _parseTeamMemberList(List rawMembers) {
    final List<String> names = [];

    for (final member in rawMembers) {
      if (member is String) {
        final name = member.trim();

        if (name.isNotEmpty) {
          names.add(name);
        }
      } else if (member is Map) {
        final name =
            member['name'] ?? member['displayName'] ?? member['fullName'];

        if (name != null) {
          final value = name.toString().trim();

          if (value.isNotEmpty) {
            names.add(value);
          }
        }
      }
    }

    return names;
  }

  // =========================================================
  // SCHOOL NAME
  // =========================================================

  String getSchoolName() {
    final school = profileData['schoolName']?.toString().trim();

    if (school != null && school.isNotEmpty) {
      return school;
    }

    final oldAddress = profileData['address']?.toString().trim();

    if (oldAddress != null && oldAddress.isNotEmpty) {
      return oldAddress;
    }

    return "Not yet set";
  }

  // =========================================================
  // ENTER QUIZ CODE
  // =========================================================

  void showJoinQuizDialog(
    BuildContext pageContext, {
    String? expectedQuizCode,
    String? expectedQuizTitle,
  }) {
    final codeController = TextEditingController();
    bool checking = false;

    showDialog(
      context: context,
      barrierDismissible: !checking,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogBodyContext, setDialogState) {
            Future<void> submitCode() async {
              final code = codeController.text.trim().toUpperCase();

              if (code.isEmpty) {
                showTopSnackBar(
                  pageContext,
                  const SnackBar(
                    content: Text('Please enter the quiz code.'),
                    backgroundColor: Colors.red,
                  ),
                );
                return;
              }

              setDialogState(() => checking = true);

              try {
                final quizRef = FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .doc(code);

                final quizSnapshot = await quizRef.get();

                if (!quizSnapshot.exists ||
                    quizSnapshot.data()?['deleted'] == true ||
                    quizSnapshot.data()?['isDeleted'] == true ||
                    quizSnapshot.data()?['status'] == 'deleted') {
                  if (pageContext.mounted) {
                    setDialogState(() => checking = false);
                    showTopSnackBar(
                      pageContext,
                      const SnackBar(
                        content: Text('Quiz code not found.'),
                        backgroundColor: Colors.red,
                      ),
                    );
                  }
                  return;
                }

                final data = quizSnapshot.data() ?? {};
                final published =
                    data['published'] == true || data['isPublished'] == true;
                final status =
                    data['status']?.toString().trim().toLowerCase() ?? '';

                // When Join Quiz is opened from a published quiz card,
                // require the contestant to enter the same quiz code shown
                // on that card. This prevents accidentally joining another
                // quiz from the wrong card.
                if (expectedQuizCode != null &&
                    code.toUpperCase() !=
                        expectedQuizCode.trim().toUpperCase()) {
                  if (pageContext.mounted) {
                    setDialogState(() => checking = false);
                    showTopSnackBar(
                      pageContext,
                      const SnackBar(
                        content: Text(
                          'The quiz code does not match the selected quiz.',
                        ),
                        backgroundColor: Colors.red,
                      ),
                    );
                  }
                  return;
                }

                if (!published || (status != 'waiting' && status != 'active')) {
                  if (pageContext.mounted) {
                    setDialogState(() => checking = false);
                    showTopSnackBar(
                      pageContext,
                      const SnackBar(
                        content: Text(
                          'This quiz is not currently available for joining.',
                        ),
                        backgroundColor: Colors.red,
                      ),
                    );
                  }
                  return;
                }

                final title =
                    data['title']?.toString().trim().isNotEmpty == true
                    ? data['title'].toString().trim()
                    : 'TechNoWiz Quiz';

                if (!context.mounted) return;

                Navigator.of(dialogContext).pop();

                final shouldJoin = await _showJoinConfirmationDialog(
                  pageContext,
                  quizCode: code,
                  quizTitle: expectedQuizTitle ?? title,
                );

                if (!shouldJoin || !pageContext.mounted) return;

                await joinQuiz(
                  context: pageContext,
                  quizCode: code,
                  quizTitle: expectedQuizTitle ?? title,
                );
              } catch (e) {
                if (!context.mounted) return;

                setDialogState(() => checking = false);
                showTopSnackBar(
                  pageContext,
                  SnackBar(
                    content: Text('Unable to check quiz code: $e'),
                    backgroundColor: Colors.red,
                  ),
                );
              }
            }

            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
              title: const Row(
                children: [
                  Icon(Icons.login_rounded, color: primaryGreen),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Join Quiz',
                      style: TextStyle(
                        color: darkGreen,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              content: TextField(
                controller: codeController,
                enabled: !checking,
                autofocus: true,
                textCapitalization: TextCapitalization.characters,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) {
                  if (!checking) submitCode();
                },
                decoration: InputDecoration(
                  labelText: 'Quiz Code',
                  hintText: 'Enter the code from the Admin',
                  prefixIcon: const Icon(Icons.key_rounded),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: checking
                      ? null
                      : () => Navigator.of(dialogContext).pop(),
                  child: const Text('CANCEL'),
                ),
                ElevatedButton(
                  onPressed: checking ? null : submitCode,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: primaryGreen,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: checking
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text(
                          'JOIN',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(codeController.dispose);
  }

  // =========================================================
  // JOIN CONFIRMATION
  // =========================================================

  Future<bool> _showJoinConfirmationDialog(
    BuildContext context, {
    required String quizCode,
    required String quizTitle,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          title: const Row(
            children: [
              Icon(Icons.help_outline_rounded, color: primaryGreen),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Confirm Join',
                  style: TextStyle(
                    color: darkGreen,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            'Are you sure you want to join "$quizTitle"?\r\n\r\n'
            'Quiz Code: $quizCode\r\n\r\n'
            'After you confirm, your request will be sent to the Admin. '
            'You will enter the waiting room only after the Admin approves your request.',
            style: const TextStyle(
              color: Colors.black54,
              height: 1.5,
              fontSize: 14,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text(
                'CANCEL',
                style: TextStyle(
                  color: Colors.grey,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryGreen,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: const Text(
                'YES, JOIN',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        );
      },
    );

    return result == true;
  }

  // =========================================================
  // JOIN QUIZ
  // =========================================================

  Future<void> joinQuiz({
    required BuildContext context,
    required String quizCode,
    required String quizTitle,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text("Please login first."),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final uid = user.uid;

    final requestRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(quizCode)
        .collection('join_requests')
        .doc(uid);

    // Show the existing Waiting for Approval dialog immediately on tap.
    // Firestore checks/writes continue afterward, without delaying the UI.
    _showPendingDialog(context, quizCode: quizCode, quizTitle: quizTitle);

    try {
      final requestSnapshot = await requestRef.get();

      if (requestSnapshot.exists) {
        final data = requestSnapshot.data() ?? {};

        final status = data['status']?.toString().trim().toLowerCase() ?? '';

        final isElim =
            data['eliminated'] == true ||
            data['isEliminated'] == true ||
            status == 'eliminated' ||
            data['contestantDecision']?.toString().trim().toLowerCase() ==
                'eliminated';

        if (isElim) {
          if (context.mounted) {
            Navigator.of(context, rootNavigator: true).maybePop();
            showTopSnackBar(
              context,
              const SnackBar(
                content: Text(
                  'You have been eliminated from this quiz and cannot rejoin.',
                ),
                backgroundColor: Colors.red,
              ),
            );
          }
          return;
        }

        // The already-open Waiting for Approval dialog listens to this
        // document and handles approved/rejected states automatically.
        if (status == 'approved' ||
            status == 'pending' ||
            status == 'rejected' ||
            status == 'declined') {
          return;
        }
      }

      final contestantType =
          profileData['contestantType']?.toString().trim().toLowerCase() ?? '';
      final teamName = profileData['teamName']?.toString().trim() ?? '';
      final bool isTeam = contestantType == 'team' || teamName.isNotEmpty;
      final teamMembers = isTeam ? getTeamMembers() : <String>[];

      final personalName = user.displayName?.trim().isNotEmpty == true
          ? user.displayName!.trim()
          : (profileData['fullName'] ??
                    profileData['name'] ??
                    user.email?.split('@').first ??
                    'Contestant')
                .toString()
                .trim();

      final String effectiveName = isTeam && teamName.isNotEmpty
          ? teamName
          : personalName;

      final currentSchool = getSchoolName();
      await requestRef.set({
        'uid': uid,
        'email': user.email ?? '',
        'displayName': effectiveName,
        'name': effectiveName,
        'realName': personalName,
        'contestantType': isTeam ? 'team' : 'solo',
        'isTeam': isTeam,
        'teamName': isTeam ? teamName : '',
        'teamMembers': teamMembers,
        'members': teamMembers,
        if (currentSchool.isNotEmpty && currentSchool != 'Not yet set')
          'school': currentSchool,
        if (currentSchool.isNotEmpty && currentSchool != 'Not yet set')
          'schoolName': currentSchool,
        'quizCode': quizCode,
        'quizTitle': quizTitle,
        'status': 'pending',
        'requestedAt': FieldValue.serverTimestamp(),
        'respondedAt': null,
      }, SetOptions(merge: true));

      // The Waiting for Approval dialog is already visible while this write
      // completes; its Firestore stream will continue monitoring the decision.
    } catch (e) {
      if (!context.mounted) return;

      showTopSnackBar(
        context,
        SnackBar(
          content: Text("Failed to join quiz: $e"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // =========================================================
  // PENDING DIALOG
  // =========================================================

  void _showPendingDialog(
    BuildContext context, {
    required String quizCode,
    required String quizTitle,
  }) {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    final requestRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(quizCode)
        .collection('join_requests')
        .doc(user.uid);

    bool navigating = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
          stream: requestRef.snapshots(),
          builder: (context, snapshot) {
            final data = snapshot.data?.data() ?? {};
            final status =
                data['status']?.toString().trim().toLowerCase() ?? 'pending';

            if (status == 'approved' && !navigating) {
              navigating = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!dialogContext.mounted || !context.mounted) return;
                Navigator.of(dialogContext).pop();
                openPage(
                  context,
                  WaitingRoomScreen(
                    quizCode: quizCode,
                    level: 1,
                    quizTitle: quizTitle,
                  ),
                );
              });
            } else if ((status == 'rejected' || status == 'declined') &&
                !navigating) {
              navigating = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!dialogContext.mounted || !context.mounted) return;
                Navigator.of(dialogContext).pop();
                _showRejectedDialog(context, quizTitle: quizTitle);
              });
            }

            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
              title: const Row(
                children: [
                  Icon(Icons.hourglass_top_rounded, color: primaryGreen),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Waiting for Approval',
                      style: TextStyle(
                        color: darkGreen,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(color: primaryGreen),
                  const SizedBox(height: 18),
                  Text(
                    'Your request to join "$quizTitle" has been sent to the Admin.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.black54, height: 1.45),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Please wait for Admin to approve.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.black45,
                      fontSize: 12,
                      height: 1.4,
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

  // =========================================================
  // REJECTED DIALOG
  // =========================================================

  void _showRejectedDialog(BuildContext context, {required String quizTitle}) {
    showDialog(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          title: const Row(
            children: [
              Icon(Icons.cancel_rounded, color: Colors.red),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  "Request Rejected",
                  style: TextStyle(
                    color: darkGreen,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            'Your request to join "$quizTitle" was rejected by the Admin.',
            style: const TextStyle(color: Colors.black54, height: 1.45),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(dialogContext);
              },
              child: const Text(
                "CLOSE",
                style: TextStyle(
                  color: primaryGreen,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // =========================================================
  // OPEN QUIZ
  // =========================================================

  Future<void> openQuiz({
    required BuildContext context,
    required String quizCode,
    required String quizTitle,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text("Please login first."),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final requestRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(quizCode)
        .collection('join_requests')
        .doc(user.uid);

    try {
      final requestSnapshot = await requestRef.get();

      if (!context.mounted) return;

      if (!requestSnapshot.exists) {
        await joinQuiz(
          context: context,
          quizCode: quizCode,
          quizTitle: quizTitle,
        );
        return;
      }

      final data = requestSnapshot.data() ?? {};

      final status = data['status']?.toString().trim().toLowerCase() ?? '';

      final isElim =
          data['eliminated'] == true ||
          data['isEliminated'] == true ||
          status == 'eliminated' ||
          data['contestantDecision']?.toString().trim().toLowerCase() ==
              'eliminated';

      if (isElim) {
        if (!context.mounted) return;
        showTopSnackBar(
          context,
          const SnackBar(
            content: Text(
              'You have been eliminated from this quiz and cannot rejoin.',
            ),
            backgroundColor: Colors.red,
          ),
        );
        return;
      }

      if (status == 'pending') {
        _showPendingDialog(context, quizCode: quizCode, quizTitle: quizTitle);
        return;
      }

      if (status == 'rejected' || status == 'declined') {
        _showRejectedDialog(context, quizTitle: quizTitle);
        return;
      }

      if (status == 'approved') {
        final sessionSnap = await FirebaseFirestore.instance
            .collection('quiz_sessions')
            .doc(quizCode)
            .get();
        if (!context.mounted) return;

        final sessionData = sessionSnap.data() ?? <String, dynamic>{};
        final sessionStatus = (sessionData['status'] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        final bool isTieBreakerEnded =
            sessionData['tieBreakerEnded'] == true ||
            sessionData['tieBreakerResolved'] == true ||
            sessionStatus == 'tie_breaker_ended';
        final bool isTieBreakerOngoing =
            !isTieBreakerEnded &&
            (sessionData['tieBreakerActive'] == true ||
                sessionData['isTieBreakerActive'] == true ||
                sessionStatus.contains('tie_breaker') ||
                sessionStatus.contains('tiebreaker') ||
                sessionStatus == 'tie');

        if (isTieBreakerOngoing || isTieBreakerEnded) {
          openPage(
            context,
            ContestantOverallTallyScreen(
              quizCode: quizCode,
              fromTieBreakerEnd: isTieBreakerEnded,
              fromDashboard: true,
              showBackButton: true,
            ),
          );
          return;
        }

        openPage(
          context,
          WaitingRoomScreen(quizCode: quizCode, level: 1, quizTitle: quizTitle),
        );
        return;
      }

      await joinQuiz(
        context: context,
        quizCode: quizCode,
        quizTitle: quizTitle,
      );
    } catch (e) {
      if (!context.mounted) return;

      showTopSnackBar(
        context,
        SnackBar(
          content: Text("Unable to open quiz: $e"),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  // =========================================================
  // QUIZ CARD
  // =========================================================

  Widget quizCard(BuildContext context, QueryDocumentSnapshot quiz) {
    final data = quiz.data() as Map<String, dynamic>;

    final quizCode = data['quizCode']?.toString().trim().isNotEmpty == true
        ? data['quizCode'].toString().trim()
        : quiz.id;

    final title = data['title']?.toString().trim().isNotEmpty == true
        ? data['title'].toString().trim()
        : "TechNoWiz Quiz";

    final status = data['status']?.toString().trim().toLowerCase() ?? "waiting";

    final published = data['published'] == true || data['isPublished'] == true;

    // These are the exact fields saved by the Admin Create Quiz screen:
    // date, startTime, endTime, and location.
    DateTime? toDate(dynamic value) {
      if (value is Timestamp) return value.toDate();
      if (value is DateTime) return value;
      return null;
    }

    String formatDate(dynamic value) {
      final date = toDate(value);
      if (date == null) return 'Date not set';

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
        'December',
      ];

      return '${months[date.month - 1]} ${date.day}, ${date.year}';
    }

    String formatTime(dynamic value) {
      final date = toDate(value);
      if (date == null) return 'Time not set';

      final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
      final minute = date.minute.toString().padLeft(2, '0');
      final period = date.hour >= 12 ? 'PM' : 'AM';

      return '$hour:$minute $period';
    }

    final dateText = formatDate(
      data['date'] ?? data['quizDate'] ?? data['startDate'],
    );

    final startTimeText = formatTime(
      data['startTime'] ?? data['time'] ?? data['quizTime'],
    );

    final endTimeText = formatTime(
      data['endTime'] ?? data['quizEndTime'] ?? data['finishTime'],
    );

    final locationValue = data['location'] ?? data['venue'] ?? data['where'];

    final locationText = locationValue?.toString().trim().isNotEmpty == true
        ? locationValue.toString().trim()
        : 'Location not set';

    final descriptionValue =
        data['description'] ?? data['quizDescription'] ?? data['desc'];

    final descriptionText =
        descriptionValue?.toString().trim().isNotEmpty == true
        ? descriptionValue.toString().trim()
        : 'No description provided';

    final String normalizedStatus = status
        .trim()
        .toLowerCase()
        .replaceAll('-', '_')
        .replaceAll(' ', '_');
    final bool isTieBreakerEnded =
        data['tieBreakerEnded'] == true ||
        data['tieBreakerResolved'] == true ||
        normalizedStatus == 'tie_breaker_ended';
    final bool isTieBreakerOngoing =
        !isTieBreakerEnded &&
        (data['tieBreakerActive'] == true ||
            normalizedStatus.contains('tie_breaker') ||
            normalizedStatus.contains('tiebreaker') ||
            normalizedStatus == 'tie');

    final bool isOngoing =
        status == 'active' || status == 'ongoing' || status == 'started';
    final bool isCountdown = status == 'countdown';
    final bool isLevelPause = status == 'level_pause';
    final bool isReview = status == 'contest_review';

    final String statusLabel = isTieBreakerOngoing
        ? 'ONGOING TIE BREAKER'
        : !published
        ? 'QUIZ DRAFT'
        : isOngoing
        ? 'QUIZ ONGOING'
        : isCountdown
        ? 'GET READY'
        : isLevelPause
        ? 'WAITING FOR NEXT LEVEL'
        : isReview
        ? 'CONTEST REVIEW'
        : 'QUIZ AVAILABLE';

    final Color statusColor = isTieBreakerOngoing
        ? const Color(0xFFD97706)
        : !published
        ? Colors.grey
        : isOngoing
        ? primaryGreen
        : isCountdown
        ? const Color(0xFFD97706)
        : isLevelPause
        ? const Color(0xFF0284C7)
        : isReview
        ? const Color(0xFF7E22CE)
        : primaryGreen;

    final Color statusBg = isTieBreakerOngoing
        ? const Color(0xFFFEF3C7)
        : !published
        ? Colors.grey.shade100
        : isOngoing
        ? const Color(0xFFE8FBEF)
        : isCountdown
        ? const Color(0xFFFEF3C7)
        : isLevelPause
        ? const Color(0xFFE0F2FE)
        : isReview
        ? const Color(0xFFF3E8FF)
        : const Color(0xFFE8FBEF);

    final IconData statusIcon = isTieBreakerOngoing
        ? Icons.balance_rounded
        : isOngoing
        ? Icons.sensors_rounded
        : isCountdown
        ? Icons.timer_outlined
        : isLevelPause
        ? Icons.pause_circle_outline_rounded
        : isReview
        ? Icons.rate_review_outlined
        : Icons.check_circle_outline_rounded;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 620;

        return Container(
          width: double.infinity,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Colors.white, Color(0xFFF8FCFA)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: softBorder, width: 1.5),
            boxShadow: const [
              BoxShadow(
                color: Color(0x1416A34A),
                blurRadius: 18,
                offset: Offset(0, 6),
              ),
              BoxShadow(
                color: Color(0x06000000),
                blurRadius: 4,
                offset: Offset(0, 2),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Top accent header
              Container(
                height: 4,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFF34D399), primaryGreen, darkGreen],
                  ),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                ),
              ),

              Padding(
                padding: EdgeInsets.all(compact ? 16 : 22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // TOP ROW: Status badge & Quiz Code
                    Row(
                      children: [
                        // Status badge
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 11,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: statusBg,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: statusColor.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isOngoing)
                                Container(
                                  width: 7,
                                  height: 7,
                                  margin: const EdgeInsets.only(right: 6),
                                  decoration: const BoxDecoration(
                                    color: primaryGreen,
                                    shape: BoxShape.circle,
                                  ),
                                )
                              else
                                Padding(
                                  padding: const EdgeInsets.only(right: 5),
                                  child: Icon(
                                    statusIcon,
                                    size: 13,
                                    color: statusColor,
                                  ),
                                ),
                              Text(
                                statusLabel,
                                style: TextStyle(
                                  color: statusColor,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 0.6,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const Spacer(),
                        // Quiz code chip with copy
                        Tooltip(
                          message: 'Tap to copy quiz code',
                          child: InkWell(
                            onTap: () {
                              Clipboard.setData(ClipboardData(text: quizCode));
                              showTopSnackBar(
                                context,
                                SnackBar(
                                  content: Row(
                                    children: [
                                      const Icon(
                                        Icons.check_circle_rounded,
                                        color: Colors.white,
                                        size: 16,
                                      ),
                                      const SizedBox(width: 8),
                                      Text('Quiz Code $quizCode copied!'),
                                    ],
                                  ),
                                  backgroundColor: darkGreen,
                                  duration: const Duration(seconds: 2),
                                  behavior: SnackBarBehavior.floating,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                ),
                              );
                            },
                            borderRadius: BorderRadius.circular(12),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 4.5,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF0FDF4),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: const Color(0xFFBBF7D0),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.qr_code_rounded,
                                    size: 13,
                                    color: primaryGreen,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    quizCode,
                                    style: const TextStyle(
                                      color: darkGreen,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: 0.5,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  const Icon(
                                    Icons.copy_rounded,
                                    size: 11.5,
                                    color: Color(0xFF16A34A),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 14),

                    // TITLE
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: darkGreen,
                        fontSize: compact ? 20 : 23,
                        fontWeight: FontWeight.w900,
                        letterSpacing: -0.3,
                        height: 1.25,
                      ),
                    ),

                    if (descriptionValue?.toString().trim().isNotEmpty ==
                        true) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF7FCF9),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE4F6E9)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 2),
                              child: Icon(
                                Icons.format_quote_rounded,
                                size: 15,
                                color: primaryGreen,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                descriptionText,
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Color(0xFF2E4E38),
                                  fontSize: 12,
                                  height: 1.45,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],

                    const SizedBox(height: 14),

                    // EVENT DETAILS GRID (Bento Tiles)
                    if (compact) ...[
                      _buildEventInfoTile(
                        icon: Icons.calendar_today_rounded,
                        label: 'SCHEDULE & TIME',
                        value: dateText,
                        subValue: endTimeText == 'Time not set'
                            ? startTimeText
                            : '$startTimeText - $endTimeText',
                      ),
                      const SizedBox(height: 8),
                      _buildEventInfoTile(
                        icon: Icons.location_on_rounded,
                        label: 'VENUE / ARENA',
                        value: locationText,
                        subValue: locationText == 'Location not set'
                            ? 'Check with Quiz Master'
                            : 'Official Quiz Venue',
                      ),
                    ] else ...[
                      Row(
                        children: [
                          Expanded(
                            child: _buildEventInfoTile(
                              icon: Icons.calendar_today_rounded,
                              label: 'SCHEDULE & TIME',
                              value: dateText,
                              subValue: endTimeText == 'Time not set'
                                  ? startTimeText
                                  : '$startTimeText - $endTimeText',
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _buildEventInfoTile(
                              icon: Icons.location_on_rounded,
                              label: 'VENUE / ARENA',
                              value: locationText,
                              subValue: locationText == 'Location not set'
                                  ? 'Check with Quiz Master'
                                  : 'Official Quiz Venue',
                            ),
                          ),
                        ],
                      ),
                    ],

                    const SizedBox(height: 18),

                    // JOIN / APPROVAL / VIEW EVENT BUTTON
                    StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                      stream: FirebaseAuth.instance.currentUser == null
                          ? null
                          : FirebaseFirestore.instance
                                .collection('quiz_sessions')
                                .doc(quizCode)
                                .collection('join_requests')
                                .doc(FirebaseAuth.instance.currentUser!.uid)
                                .snapshots(),
                      builder: (context, requestSnapshot) {
                        final requestData = requestSnapshot.data?.data() ?? {};
                        final requestStatus =
                            requestData['status']
                                ?.toString()
                                .trim()
                                .toLowerCase() ??
                            '';

                        final isEliminated =
                            requestData['eliminated'] == true ||
                            requestData['isEliminated'] == true ||
                            requestStatus == 'eliminated' ||
                            requestData['contestantDecision']
                                    ?.toString()
                                    .trim()
                                    .toLowerCase() ==
                                'eliminated';

                        if (isEliminated) {
                          return Container(
                            width: double.infinity,
                            height: 50,
                            decoration: BoxDecoration(
                              color: const Color(0xFFF3F4F6),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: const Color(0xFFE5E7EB),
                              ),
                            ),
                            child: InkWell(
                              onTap: () {
                                showTopSnackBar(
                                  context,
                                  const SnackBar(
                                    content: Text(
                                      'You have been eliminated from this quiz and cannot rejoin.',
                                    ),
                                    backgroundColor: Colors.red,
                                  ),
                                );
                              },
                              borderRadius: BorderRadius.circular(16),
                              child: const Center(
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.block_rounded,
                                      size: 18,
                                      color: Color(0xFF6B7280),
                                    ),
                                    SizedBox(width: 8),
                                    Text(
                                      'ELIMINATED FROM THIS SESSION',
                                      style: TextStyle(
                                        color: Color(0xFF4B5563),
                                        fontWeight: FontWeight.w800,
                                        fontSize: 12.5,
                                        letterSpacing: 0.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }

                        final bool isApproved = requestStatus == 'approved';
                        final bool isPending = requestStatus == 'pending';

                        final String buttonLabel = isApproved
                            ? 'VIEW QUIZ EVENT'
                            : isPending
                            ? 'WAITING FOR APPROVAL'
                            : 'JOIN QUIZ EVENT';

                        final IconData buttonIcon = isApproved
                            ? Icons.event_available_rounded
                            : isPending
                            ? Icons.hourglass_top_rounded
                            : Icons.rocket_launch_rounded;

                        final List<Color> buttonGradient = isApproved
                            ? const [Color(0xFF16A34A), Color(0xFF15803D)]
                            : isPending
                            ? const [Color(0xFFF59E0B), Color(0xFFD97706)]
                            : const [Color(0xFF16A34A), Color(0xFF15803D)];

                        final Color shadowColor = isPending
                            ? const Color(0x40F59E0B)
                            : const Color(0x4016A34A);

                        return Container(
                          width: double.infinity,
                          height: 50,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: buttonGradient,
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: BorderRadius.circular(16),
                            boxShadow: [
                              BoxShadow(
                                color: shadowColor,
                                blurRadius: 14,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: ElevatedButton.icon(
                            onPressed: () {
                              if (isApproved) {
                                openQuiz(
                                  context: context,
                                  quizCode: quizCode,
                                  quizTitle: title,
                                );
                                return;
                              }

                              joinQuiz(
                                context: context,
                                quizCode: quizCode,
                                quizTitle: title,
                              );
                            },
                            icon: Icon(buttonIcon, size: 20),
                            label: Text(
                              buttonLabel,
                              style: const TextStyle(
                                fontWeight: FontWeight.w900,
                                fontSize: 13.5,
                                letterSpacing: 0.5,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.transparent,
                              foregroundColor: Colors.white,
                              shadowColor: Colors.transparent,
                              elevation: 0,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildEventInfoTile({
    required IconData icon,
    required String label,
    required String value,
    required String subValue,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FCFA),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: softBorder),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: const Color(0xFFE8FBEF),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, size: 18, color: primaryGreen),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    color: Color(0xFF64816D),
                    fontSize: 9.5,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.6,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: darkGreen,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                Text(
                  subValue,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFF4B6354),
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // =========================================================
  // PUBLISHED QUIZ FOR CONTESTANTS
  // =========================================================

  Widget publishedQuizSection({required bool mobile}) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: FirebaseFirestore.instance
          .collection('quiz_sessions')
          .limit(50)
          .snapshots(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return welcomeQuizMessage();
        }

        if (!snapshot.hasData) {
          return Container(
            width: double.infinity,
            padding: EdgeInsets.symmetric(
              horizontal: mobile ? 18 : 24,
              vertical: mobile ? 24 : 30,
            ),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: softBorder),
            ),
            child: const Center(
              child: CircularProgressIndicator(color: primaryGreen),
            ),
          );
        }

        final quizzes = snapshot.data!.docs.where((doc) {
          final data = doc.data();

          if (data['deleted'] == true ||
              data['isDeleted'] == true ||
              data['status'] == 'deleted') {
            return false;
          }

          final published =
              data['published'] == true || data['isPublished'] == true;

          final status = (data['status']?.toString() ?? '')
              .trim()
              .toLowerCase()
              .replaceAll('-', '_')
              .replaceAll(' ', '_');

          final isTieBreakerActive =
              data['tieBreakerActive'] == true ||
              status.contains('tie_breaker') ||
              status.contains('tiebreaker') ||
              status.contains('tie');

          final isFinished =
              data['isFinished'] == true ||
              data['isCompleted'] == true ||
              data['completed'] == true ||
              data['finished'] == true ||
              status == 'finished' ||
              status == 'completed' ||
              status == 'closed' ||
              status == 'archived';

          if (!isTieBreakerActive &&
              (isFinished || QuizExpiryHelper.isExpiredUnusedQuiz(data))) {
            return false;
          }

          // Ipakita ang published quiz sa dashboard samtang nagpadayon pa kini (apil tie breaker),
          // aron makita gihapon kini sa mga contestant bisan na-eliminate na sila
          return published || isTieBreakerActive;
        }).toList();

        if (quizzes.isEmpty) {
          return welcomeQuizMessage();
        }

        quizzes.sort((a, b) {
          final aData = a.data();
          final bData = b.data();

          final aDate = _dateValue(aData['updatedAt'] ?? aData['createdAt']);
          final bDate = _dateValue(bData['updatedAt'] ?? bData['createdAt']);

          return bDate.compareTo(aDate);
        });

        return quizCard(context, quizzes.first);
      },
    );
  }

  // =========================================================
  // WELCOME MESSAGE
  // =========================================================

  Widget welcomeQuizMessage() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 30),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Colors.white, Color(0xFFF7FCF9)],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: softBorder, width: 1.5),
        boxShadow: const [
          BoxShadow(
            color: Color(0x1016A34A),
            blurRadius: 18,
            offset: Offset(0, 6),
          ),
          BoxShadow(
            color: Color(0x06000000),
            blurRadius: 4,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        children: [
          const TechArenaBadge(
            label: 'ARENA STANDBY',
            icon: Icons.radar_rounded,
          ),
          const SizedBox(height: 18),
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: const Color(0xFFE8FBEF),
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: primaryGreen.withValues(alpha: 0.16),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Center(
              child: Image.asset(
                'assets/images/brand_trophy.png',
                width: 44,
                height: 44,
                errorBuilder: (_, _, _) => const Icon(
                  Icons.emoji_events_rounded,
                  color: primaryGreen,
                  size: 38,
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            'No Active Quiz Right Now',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: darkGreen,
              fontSize: 19,
              fontWeight: FontWeight.w900,
              letterSpacing: -0.3,
            ),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: const Text(
              'Please standby! When the Admin publishes a new quiz session, it will automatically appear here.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Color(0xFF4B6354),
                fontSize: 12.5,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
  // =========================================================
  // PROFILE IMAGE
  // =========================================================

  String get profileImageUrl {
    final value = profileData['profileImageUrl']?.toString().trim() ?? '';
    return value;
  }

  ImageProvider<Object>? get profileImageProvider {
    final url = profileImageUrl;
    if (url.isEmpty) return null;
    return NetworkImage(url);
  }

  // =========================================================
  // PROFILE DRAWER
  // =========================================================

  void showProfileDrawer(BuildContext context, {bool savePage = true}) {
    if (savePage) {
      _pageBeforeProfile = _showLeaderboard
          ? 'leaderboard'
          : _showBadges
          ? 'badges'
          : _showHistory
          ? 'history'
          : 'dashboard';

      CompetitorNavPersistence.saveProfileReturnPage(_pageBeforeProfile);
      _saveCurrentPage('profile');
    }

    showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: "Profile",
      barrierColor: Colors.black.withValues(alpha: 0.35),
      transitionDuration: const Duration(milliseconds: 280),
      pageBuilder: (dialogContext, animation, secondaryAnimation) {
        final screenWidth = MediaQuery.of(context).size.width;
        final drawerWidth = (screenWidth * 0.88).clamp(280.0, 400.0);

        return Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: Colors.transparent,
            child: SafeArea(
              child: SizedBox(
                width: drawerWidth,
                height: double.infinity,
                child: ContestantProfilePanel(
                  profileData: profileData,
                  profileImageProvider: profileImageProvider,
                  onClose: () => _closeProfileDrawer(dialogContext),
                  onEdit: () => _showEditProfileDialog(dialogContext),
                  onLogout: () => logout(dialogContext),
                ),
              ),
            ),
          ),
        );
      },
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        final slide = Tween<Offset>(begin: const Offset(1, 0), end: Offset.zero)
            .animate(
              CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
            );

        return SlideTransition(position: slide, child: child);
      },
    ).then((_) {
      if (!mounted || FirebaseAuth.instance.currentUser == null) return;
      _saveCurrentPage(_pageBeforeProfile);
    });
  }

  Future<void> _closeProfileDrawer(BuildContext context) async {
    await _saveCurrentPage(_pageBeforeProfile);

    if (!context.mounted) return;
    Navigator.pop(context);
  }

  // =========================================================
  // PROFILE PANEL
  // =========================================================

  // ignore: unused_element
  Widget _profilePanel(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;

    final name = profileData['name']?.toString().trim().isNotEmpty == true
        ? profileData['name'].toString()
        : user?.displayName?.trim().isNotEmpty == true
        ? user!.displayName!
        : "Contestant";

    final email = profileData['email']?.toString().trim().isNotEmpty == true
        ? profileData['email'].toString()
        : user?.email ?? "";

    final participation = getParticipationType();

    final education =
        profileData['educationLevel']?.toString().trim().isNotEmpty == true
        ? profileData['educationLevel'].toString()
        : "Not yet set";

    final grade =
        profileData['gradeLevel']?.toString().trim().isNotEmpty == true
        ? profileData['gradeLevel'].toString()
        : "Not yet set";

    final schoolName = getSchoolName();

    final teamMembers = getTeamMembers();

    return Column(
      children: [
        // =====================================================
        // HEADER
        // =====================================================
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(22, 18, 18, 25),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [primaryGreen, Color(0xFF006B30)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.only(
              bottomLeft: Radius.circular(28),
              bottomRight: Radius.circular(28),
            ),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () {
                      _closeProfileDrawer(context);
                    },
                    icon: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      color: Colors.white,
                      size: 21,
                    ),
                  ),

                  const Expanded(
                    child: Text(
                      "Profile",
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),

                  IconButton(
                    onPressed: () {
                      _showEditProfileDialog(context);
                    },
                    icon: const Icon(Icons.edit_rounded, color: Colors.white),
                  ),
                ],
              ),

              const SizedBox(height: 12),

              Container(
                width: 82,
                height: 82,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.4),
                    width: 2,
                  ),
                  image: profileImageProvider == null
                      ? null
                      : DecorationImage(
                          image: profileImageProvider!,
                          fit: BoxFit.cover,
                        ),
                ),
                child: profileImageProvider == null
                    ? const Icon(
                        Icons.person_rounded,
                        color: Colors.white,
                        size: 45,
                      )
                    : null,
              ),

              const SizedBox(height: 12),

              Text(
                name,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 21,
                  fontWeight: FontWeight.bold,
                ),
              ),

              const SizedBox(height: 5),

              Text(
                email,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
            ],
          ),
        ),

        // =====================================================
        // DETAILS
        // =====================================================
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                _profileInfoTile(
                  icon: Icons.location_on_outlined,
                  title: "School Name",
                  value: schoolName,
                ),

                _profileInfoTile(
                  icon: Icons.groups_outlined,
                  title: "Participation",
                  value: participation,
                ),

                if (participation == "Team") ...[
                  _profileInfoTile(
                    icon: Icons.badge_outlined,
                    title: "Team Name",
                    value:
                        profileData['teamName']?.toString().trim().isNotEmpty ==
                            true
                        ? profileData['teamName'].toString()
                        : "Not yet set",
                  ),
                  _teamMembersTile(teamMembers),
                ],

                _profileInfoTile(
                  icon: Icons.school_outlined,
                  title: "Education",
                  value: education,
                ),

                _profileInfoTile(
                  icon: Icons.menu_book_outlined,
                  title: "Grade / Year",
                  value: grade,
                ),

                const SizedBox(height: 15),

                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      await _saveCurrentPage('dashboard');
                      if (!mounted || !context.mounted) return;
                      Navigator.pop(context);
                      logout(this.context);
                    },
                    icon: const Icon(Icons.logout_rounded, color: Colors.red),
                    label: const Text(
                      "LOGOUT",
                      style: TextStyle(
                        color: Colors.red,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: Colors.red.shade200),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(15),
                      ),
                    ),
                  ),
                ),

                const SizedBox(height: 20),

                const Text(
                  "TechNoWiz • Contestant Profile",
                  style: TextStyle(color: Colors.black38, fontSize: 11),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // =========================================================
  // TEAM MEMBERS TILE
  // =========================================================

  Widget _teamMembersTile(List<String> teamMembers) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 11),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: softBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: lightGreen,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.groups_rounded,
                  color: primaryGreen,
                  size: 21,
                ),
              ),

              const SizedBox(width: 13),

              const Expanded(
                child: Text(
                  "Team Members",
                  style: TextStyle(color: Colors.black45, fontSize: 11),
                ),
              ),
            ],
          ),

          const SizedBox(height: 12),

          if (teamMembers.isEmpty)
            const Text(
              "Team members not yet set",
              style: TextStyle(
                color: darkGreen,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            )
          else
            ...teamMembers.asMap().entries.map((entry) {
              final index = entry.key;
              final name = entry.value;

              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    Container(
                      width: 27,
                      height: 27,
                      decoration: const BoxDecoration(
                        color: lightGreen,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        "${index + 1}",
                        style: const TextStyle(
                          color: primaryGreen,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),

                    const SizedBox(width: 10),

                    Expanded(
                      child: Text(
                        name,
                        style: const TextStyle(
                          color: darkGreen,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),
        ],
      ),
    );
  }

  // =========================================================
  // PROFILE INFO TILE
  // =========================================================

  Widget _profileInfoTile({
    required IconData icon,
    required String title,
    required String value,
  }) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 11),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: softBorder),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: lightGreen,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(icon, color: primaryGreen, size: 21),
          ),

          const SizedBox(width: 13),

          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(color: Colors.black45, fontSize: 11),
                ),

                const SizedBox(height: 4),

                Text(
                  value,
                  style: const TextStyle(
                    color: darkGreen,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _buildProfileUpdateMessage({
    required bool emailVerificationSent,
    String? authEmailError,
    String? authNameError,
  }) {
    final parts = <String>[
      'Your profile information has been successfully updated.',
    ];

    if (emailVerificationSent) {
      parts.add(
        'A verification email was sent to your new email address. Please verify it to complete the email change.',
      );
    }

    if (authNameError != null) {
      parts.add('Name: $authNameError');
    }

    return parts.join('\r\n\r\n');
  }

  // =========================================================
  // EDIT PROFILE DIALOG
  // =========================================================

  void _showEditProfileDialog(BuildContext context) {
    final user = FirebaseAuth.instance.currentUser;

    final nameController = TextEditingController(
      text: profileData['name']?.toString() ?? user?.displayName ?? '',
    );

    final emailController = TextEditingController(
      text: profileData['email']?.toString() ?? user?.email ?? '',
    );

    final schoolController = TextEditingController(
      text:
          profileData['schoolName']?.toString() ??
          profileData['address']?.toString() ??
          '',
    );

    final gradeController = TextEditingController(
      text: profileData['gradeLevel']?.toString() ?? '',
    );

    final participation = getParticipationType();

    String education =
        profileData['educationLevel']?.toString() ?? "High School";

    if (!["College", "High School", "Senior High"].contains(education)) {
      education = "High School";
    }

    // Keep the profile drawer's route context. The StatefulBuilder below
    // has its own BuildContext, so we must not accidentally use that one
    // when closing the drawer after a successful save.
    final profileDrawerContext = context;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        String selectedEducation = education;

        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
              title: const Row(
                children: [
                  Icon(Icons.edit_rounded, color: primaryGreen),
                  SizedBox(width: 10),
                  Text(
                    "Edit Profile",
                    style: TextStyle(
                      color: darkGreen,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // =================================================
                    // PROFILE PICTURE (READ-ONLY)
                    // =================================================
                    Column(
                      children: [
                        Container(
                          width: 96,
                          height: 96,
                          decoration: BoxDecoration(
                            color: lightGreen,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Color(0x4016A34A),
                              width: 2,
                            ),
                            image: profileImageProvider == null
                                ? null
                                : DecorationImage(
                                    image: profileImageProvider!,
                                    fit: BoxFit.cover,
                                  ),
                          ),
                          child: profileImageProvider == null
                              ? const Icon(
                                  Icons.person_rounded,
                                  color: primaryGreen,
                                  size: 48,
                                )
                              : null,
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          "Profile picture cannot be changed.",
                          style: TextStyle(color: Colors.black45, fontSize: 12),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    // =================================================
                    // NAME
                    // =================================================
                    TextField(
                      controller: nameController,
                      decoration: InputDecoration(
                        labelText: "Full Name",
                        prefixIcon: const Icon(Icons.person_outline_rounded),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: primaryGreen),
                        ),
                      ),
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // EMAIL
                    // =================================================
                    TextField(
                      controller: emailController,
                      keyboardType: TextInputType.emailAddress,
                      decoration: InputDecoration(
                        labelText: "Email",
                        prefixIcon: const Icon(Icons.email_outlined),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: primaryGreen),
                        ),
                      ),
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // SCHOOL
                    // =================================================
                    TextField(
                      controller: schoolController,
                      decoration: InputDecoration(
                        labelText: "School Name",
                        prefixIcon: const Icon(Icons.location_city_rounded),
                        hintText: "Enter your school name",
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: primaryGreen),
                        ),
                      ),
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // PARTICIPATION READ ONLY
                    // =================================================
                    _readOnlyProfileField(
                      icon: Icons.groups_outlined,
                      label: "Participation",
                      value: participation,
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // EDUCATION LEVEL
                    // =================================================
                    DropdownButtonFormField<String>(
                      initialValue: selectedEducation,
                      decoration: InputDecoration(
                        labelText: "Education Level",
                        prefixIcon: const Icon(Icons.school_outlined),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: primaryGreen),
                        ),
                      ),
                      items: const [
                        DropdownMenuItem(
                          value: "College",
                          child: Text("College"),
                        ),
                        DropdownMenuItem(
                          value: "High School",
                          child: Text("High School"),
                        ),
                        DropdownMenuItem(
                          value: "Senior High",
                          child: Text("Senior High"),
                        ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;

                        setDialogState(() {
                          selectedEducation = value;
                        });
                      },
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // GRADE / YEAR
                    // =================================================
                    TextField(
                      controller: gradeController,
                      decoration: InputDecoration(
                        labelText: selectedEducation == "College"
                            ? "Year Level"
                            : "Grade Level",
                        prefixIcon: const Icon(Icons.menu_book_outlined),
                        hintText: selectedEducation == "College"
                            ? "e.g. 1st Year"
                            : "e.g. Grade 12",
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: primaryGreen),
                        ),
                      ),
                    ),

                    const SizedBox(height: 13),

                    // =================================================
                    // TEAM MEMBERS
                    // =================================================
                    if (participation == "Team")
                      _editTeamMembersPreview(getTeamMembers()),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    Navigator.pop(dialogContext);
                  },
                  child: const Text(
                    "CANCEL",
                    style: TextStyle(
                      color: Colors.grey,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),

                ElevatedButton(
                  onPressed: () async {
                    await _confirmSaveProfile(
                      dialogContext: dialogContext,
                      profileDrawerContext: profileDrawerContext,
                      name: nameController.text.trim(),
                      email: emailController.text.trim(),
                      schoolName: schoolController.text.trim(),
                      gradeLevel: gradeController.text.trim(),
                      educationLevel: selectedEducation,
                    );
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: primaryGreen,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    "SAVE",
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(() {
      nameController.dispose();
      emailController.dispose();
      schoolController.dispose();
      gradeController.dispose();
    });
  }

  // =========================================================
  // READ ONLY FIELD
  // =========================================================

  Widget _readOnlyProfileField({
    required IconData icon,
    required String label,
    required String value,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: Row(
        children: [
          Icon(icon, color: primaryGreen, size: 22),

          const SizedBox(width: 12),

          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(color: Colors.black45, fontSize: 11),
                ),

                const SizedBox(height: 3),

                Text(
                  value,
                  style: const TextStyle(
                    color: darkGreen,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),

          const Icon(
            Icons.lock_outline_rounded,
            size: 17,
            color: Colors.black26,
          ),
        ],
      ),
    );
  }

  // =========================================================
  // TEAM MEMBERS PREVIEW
  // =========================================================

  Widget _editTeamMembersPreview(List<String> members) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: lightGreen,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: softBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.groups_rounded, color: primaryGreen, size: 21),
              SizedBox(width: 9),
              Text(
                "Team Members",
                style: TextStyle(
                  color: darkGreen,
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),

          if (members.isEmpty)
            const Text(
              "No team members registered.",
              style: TextStyle(color: Colors.black54, fontSize: 12),
            )
          else
            ...members.asMap().entries.map((entry) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 5),
                child: Text(
                  "${entry.key + 1}. ${entry.value}",
                  style: const TextStyle(color: darkGreen, fontSize: 13),
                ),
              );
            }),
        ],
      ),
    );
  }

  // =========================================================
  // CONFIRM SAVE PROFILE
  // =========================================================

  Future<void> _confirmSaveProfile({
    required BuildContext dialogContext,
    required BuildContext profileDrawerContext,
    required String name,
    required String email,
    required String schoolName,
    required String gradeLevel,
    required String educationLevel,
  }) async {
    final confirmed = await showDialog<bool>(
      context: dialogContext,
      barrierDismissible: false,
      builder: (confirmContext) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          title: const Row(
            children: [
              Icon(Icons.save_rounded, color: primaryGreen),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  "Save Changes?",
                  style: TextStyle(
                    color: darkGreen,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: const Text(
            "Are you sure you want to save these changes?",
            style: TextStyle(color: Colors.black54, height: 1.5, fontSize: 14),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(confirmContext, false),
              child: const Text(
                "CANCEL",
                style: TextStyle(
                  color: Colors.grey,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(confirmContext, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryGreen,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: const Text(
                "SAVE CHANGES",
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        );
      },
    );

    if (confirmed != true ||
        !mounted ||
        !dialogContext.mounted ||
        !profileDrawerContext.mounted) {
      return;
    }

    await _saveProfile(
      context: dialogContext,
      profileDrawerContext: profileDrawerContext,
      name: name,
      email: email,
      schoolName: schoolName,
      gradeLevel: gradeLevel,
      educationLevel: educationLevel,
    );
  }

  // =========================================================
  // SAVE PROFILE
  // =========================================================

  Future<void> _saveProfile({
    required BuildContext context,
    required BuildContext profileDrawerContext,
    required String name,
    required String email,
    required String schoolName,
    required String gradeLevel,
    required String educationLevel,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      if (context.mounted) {
        showTopSnackBar(
          context,
          const SnackBar(
            content: Text("Please login first."),
            backgroundColor: Colors.red,
          ),
        );
      }
      return;
    }

    if (name.trim().isEmpty) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text("Please enter your name."),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    if (email.trim().isEmpty) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text("Please enter your email."),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final ref = userProfileRef;

    if (ref == null) {
      showTopSnackBar(
        context,
        const SnackBar(
          content: Text("Unable to find your profile. Please login again."),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    bool emailVerificationSent = false;
    String? authEmailError;
    String? authNameError;

    try {
      // =====================================================
      // 1. SAVE NORMAL PROFILE FIELDS FIRST
      // =====================================================
      // Profile picture upload is intentionally NOT awaited here.
      // This prevents Firebase Storage from blocking the normal profile
      // save when Storage is slow, unavailable, or has a rules problem.
      // Registration-controlled fields are intentionally untouched.
      final Map<String, dynamic> updatedData = {
        'uid': user.uid,
        'name': name.trim(),
        'displayName': name.trim(),
        'schoolName': schoolName.trim(),
        'address': schoolName.trim(),
        'educationLevel': educationLevel.trim(),
        'gradeLevel': gradeLevel.trim(),
        'updatedAt': FieldValue.serverTimestamp(),
      };

      final currentAuthEmail = user.email?.trim() ?? '';
      final requestedEmail = email.trim();

      if (requestedEmail == currentAuthEmail) {
        updatedData['email'] = requestedEmail;
      }

      await ref
          .set(updatedData, SetOptions(merge: true))
          .timeout(const Duration(seconds: 15));

      // =====================================================
      // 2. FIREBASE AUTH NAME
      // =====================================================
      if ((user.displayName ?? '').trim() != name.trim()) {
        try {
          await user.updateDisplayName(name.trim());
        } on FirebaseAuthException catch (e) {
          authNameError = e.message?.trim().isNotEmpty == true
              ? e.message!.trim()
              : 'Unable to update the Firebase Auth display name (${e.code}).';
        } catch (e) {
          authNameError = 'Unable to update the Firebase Auth display name: $e';
        }
      }

      // =====================================================
      // 3. FIREBASE AUTH EMAIL
      // =====================================================
      if (currentAuthEmail != requestedEmail) {
        try {
          await user.verifyBeforeUpdateEmail(requestedEmail);
          emailVerificationSent = true;

          await ref
              .set({
                'email': requestedEmail,
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true))
              .timeout(const Duration(seconds: 15));
        } on FirebaseAuthException catch (e) {
          if (e.code == 'requires-recent-login') {
            authEmailError =
                'Please login again before changing your email. Your other profile changes were still saved.';
          } else if (e.code == 'email-already-in-use') {
            authEmailError =
                'That email is already being used by another account. Your other profile changes were still saved.';
          } else if (e.code == 'invalid-email') {
            authEmailError =
                'Please enter a valid email address. Your other profile changes were still saved.';
          } else {
            authEmailError = e.message?.trim().isNotEmpty == true
                ? '${e.message!.trim()} Your other profile changes were still saved.'
                : 'Unable to change the email (${e.code}). Your other profile changes were still saved.';
          }
        } catch (e) {
          authEmailError =
              'Unable to change the email: $e\r\nYour other profile changes were still saved.';
        }
      }

      // =====================================================
      // 4. RELOAD NORMAL PROFILE DATA NOW
      // =====================================================
      final freshSnapshot = await ref.get().timeout(
        const Duration(seconds: 15),
      );
      final freshData = freshSnapshot.data() ?? {};

      if (mounted) {
        setState(() {
          profileData = freshData;
        });
      }

      if (!context.mounted) return;

      // =====================================================
      // 5. CLOSE EDIT PROFILE + PROFILE DRAWER
      // =====================================================
      Navigator.of(context).pop();

      if (profileDrawerContext.mounted) {
        Navigator.of(profileDrawerContext).pop();
      }

      if (!mounted) return;

      // =====================================================
      // 6. SHOW SUCCESS IMMEDIATELY FOR THE NORMAL PROFILE SAVE
      // =====================================================
      _showProfileUpdatedDialog(
        this.context,
        emailVerificationSent: emailVerificationSent,
        authEmailError: authEmailError,
        authNameError: authNameError,
      );
    } on TimeoutException {
      if (!context.mounted) return;

      showTopSnackBar(
        context,
        const SnackBar(
          content: Text(
            'Profile save timed out. Please check your internet connection and try again.',
          ),
          backgroundColor: Colors.red,
          duration: Duration(seconds: 6),
        ),
      );
    } on FirebaseException catch (e) {
      if (!context.mounted) return;

      final message = e.message?.trim().isNotEmpty == true
          ? e.message!.trim()
          : 'Firebase error (${e.code}).';

      showTopSnackBar(
        context,
        SnackBar(
          content: Text('Profile could not be saved: $message'),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 6),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;

      showTopSnackBar(
        context,
        SnackBar(
          content: Text('Profile could not be saved: $e'),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  // =========================================================
  // PROFILE UPDATED DIALOG
  // =========================================================

  void _showProfileUpdatedDialog(
    BuildContext context, {
    required bool emailVerificationSent,
    String? authEmailError,
    String? authNameError,
  }) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return AlertDialog(
          backgroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          contentPadding: const EdgeInsets.fromLTRB(25, 28, 25, 10),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 68,
                height: 68,
                decoration: const BoxDecoration(
                  color: lightGreen,
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.check_rounded,
                  color: primaryGreen,
                  size: 40,
                ),
              ),

              const SizedBox(height: 17),

              const Text(
                "Profile Updated!",
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: darkGreen,
                  fontSize: 21,
                  fontWeight: FontWeight.bold,
                ),
              ),

              const SizedBox(height: 9),

              Text(
                _buildProfileUpdateMessage(
                  emailVerificationSent: emailVerificationSent,
                  authEmailError: authEmailError,
                  authNameError: authNameError,
                ),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.black54,
                  fontSize: 13,
                  height: 1.5,
                ),
              ),
            ],
          ),
          actions: [
            Center(
              child: ElevatedButton(
                onPressed: () {
                  Navigator.pop(dialogContext);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryGreen,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(130, 45),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                  ),
                ),
                child: const Text(
                  "DONE",
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  // =========================================================
  // MODERN CONTESTANT DASHBOARD UI
  // =========================================================

  Widget _sidebarItem({
    required IconData icon,
    required String title,
    required bool active,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Material(
        color: active ? Colors.white : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 20,
                  color: active ? primaryGreen : Color(0xC714532D),
                ),
                const SizedBox(width: 13),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      color: active ? primaryGreen : Color(0xC714532D),
                      fontSize: 13,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
                if (active)
                  Container(
                    width: 5,
                    height: 22,
                    decoration: BoxDecoration(
                      color: primaryGreen,
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // =========================================================
  // LEADERBOARD DATA
  // =========================================================

  int _scoreToInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  DateTime _dateValue(dynamic value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  // ignore: unused_element
  Future<QueryDocumentSnapshot<Map<String, dynamic>>?> _getLatestQuiz() async {
    final snapshot = await FirebaseFirestore.instance
        .collection('quiz_sessions')
        .limit(50)
        .get();

    // IMPORTANT:
    // Only published quizzes are allowed to appear in the contestant
    // leaderboard/live ranking. Unpublished/admin-draft quizzes must be
    // completely ignored.
    final docs = snapshot.docs.where((doc) {
      final data = doc.data();
      final published =
          data['published'] == true || data['isPublished'] == true;
      final status = data['status']?.toString().trim().toLowerCase() ?? '';
      return published &&
          (status == 'active' || status == 'ongoing' || status == 'started');
    }).toList();

    if (docs.isEmpty) return null;

    docs.sort((a, b) {
      final aData = a.data();
      final bData = b.data();
      final aDate = _dateValue(aData['updatedAt'] ?? aData['createdAt']);
      final bDate = _dateValue(bData['updatedAt'] ?? bData['createdAt']);
      return bDate.compareTo(aDate);
    });

    return docs.first;
  }

  final Map<String, Map<String, dynamic>> _userDocCache = {};

  Future<List<Map<String, dynamic>>> _buildLeaderboardRows(
    String quizCode,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> scoreDocs,
    List<QueryDocumentSnapshot<Map<String, dynamic>>> joinDocs,
  ) async {
    final uids = <String>{};

    for (final doc in joinDocs) {
      final data = doc.data();
      final uid = data['uid']?.toString().trim();
      if (uid != null && uid.isNotEmpty) uids.add(uid);
    }

    for (final doc in scoreDocs) {
      final data = doc.data();
      final uid = data['uid']?.toString().trim().isNotEmpty == true
          ? data['uid'].toString().trim()
          : doc.id;
      if (uid.isNotEmpty) uids.add(uid);
    }

    final uidsToFetch = uids
        .where((u) => !_userDocCache.containsKey(u))
        .toList();
    if (uidsToFetch.isNotEmpty) {
      await Future.wait(
        uidsToFetch.map((uid) async {
          try {
            final snap = await FirebaseFirestore.instance
                .collection('users')
                .doc(uid)
                .get();
            _userDocCache[uid] = snap.data() ?? {};
          } catch (_) {
            _userDocCache[uid] = {};
          }
        }),
      );
    }

    final users = _userDocCache;

    final grouped = <String, Map<String, dynamic>>{};

    void addParticipant({
      required String uid,
      required String fallbackName,
      required String fallbackTeamName,
      required int score,
      int regularScore = 0,
      int tieBreakerScore = 0,
      bool isEliminated = false,
      List<String> fallbackTeamMembers = const [],
      String fallbackPhotoUrl = '',
    }) {
      final user = users[uid] ?? {};
      final teamName =
          (fallbackTeamName.isNotEmpty
                  ? fallbackTeamName
                  : user['teamName']?.toString() ?? '')
              .trim();
      final personalName =
          (user['name']?.toString().trim().isNotEmpty == true
                  ? user['name'].toString().trim()
                  : fallbackName.isNotEmpty
                  ? fallbackName
                  : 'Contestant')
              .trim();

      // Team member names are stored in users/{uid}.teamMembers.
      // Keep a fallback for older records that used "members".
      final userRawMembers = user['teamMembers'] ?? user['members'];
      final userMembers = userRawMembers is List
          ? _parseTeamMemberList(userRawMembers)
          : <String>[];
      final members = userMembers.isNotEmpty
          ? userMembers
          : List<String>.from(fallbackTeamMembers);

      final isTeam = teamName.isNotEmpty;
      // Key strictly by UID so team accounts never duplicate across join_requests & scores.
      final key = uid;

      String photoUrl =
          (user['photoUrl'] ??
                  user['photoURL'] ??
                  user['profileImageUrl'] ??
                  user['avatarUrl'] ??
                  fallbackPhotoUrl)
              .toString()
              .trim();
      if (photoUrl.isEmpty && uid == FirebaseAuth.instance.currentUser?.uid) {
        photoUrl = profileImageUrl;
      }

      final existing = grouped[key];
      if (existing == null) {
        grouped[key] = {
          'displayName': isTeam ? teamName : personalName,
          'score': score,
          'regularScore': regularScore,
          'tieBreakerScore': tieBreakerScore,
          'eliminated': isEliminated,
          'isEliminated': isEliminated,
          'isTeam': isTeam,
          'teamMembers': isTeam ? members : <String>[],
          'uid': uid,
          'uids': [uid],
          'photoUrl': photoUrl,
        };
      } else {
        existing['score'] = _scoreToInt(existing['score']) + score;
        existing['regularScore'] =
            _scoreToInt(existing['regularScore']) + regularScore;
        existing['tieBreakerScore'] =
            _scoreToInt(existing['tieBreakerScore']) + tieBreakerScore;
        if (isEliminated) {
          existing['eliminated'] = true;
          existing['isEliminated'] = true;
        }

        if (isTeam && members.isNotEmpty) {
          final currentMembers = List<String>.from(
            existing['teamMembers'] ?? const [],
          );
          for (final member in members) {
            if (!currentMembers.contains(member)) {
              currentMembers.add(member);
            }
          }
          existing['teamMembers'] = currentMembers;
        }

        final currentUids = List<String>.from(existing['uids'] ?? const []);
        if (!currentUids.contains(uid)) {
          currentUids.add(uid);
          existing['uids'] = currentUids;
        }

        if ((existing['photoUrl'] == null ||
                existing['photoUrl'].toString().trim().isEmpty) &&
            photoUrl.isNotEmpty) {
          existing['photoUrl'] = photoUrl;
        }
      }
    }

    int extractTieBreakerScore(Map<String, dynamic> data) {
      final direct = _scoreToInt(
        data['tieBreakerScore'] ??
            data['tie_breaker_score'] ??
            data['tbScore'] ??
            data['tieScore'],
      );
      int scoredTbCount = 0;
      if (data['scoredQuestions'] is Map) {
        final Set<String> tbKeys = {};
        (data['scoredQuestions'] as Map).forEach((k, v) {
          final ks = k.toString();
          if (ks.startsWith('tb_') && _scoreToInt(v) > 0) {
            tbKeys.add(ks);
          }
        });
        scoredTbCount = tbKeys.length;
      }
      return direct > scoredTbCount ? direct : scoredTbCount;
    }

    int extractRegularScore(
      Map<String, dynamic> data,
      int totalScore,
      int tbScore,
    ) {
      int scoredLvlSum = 0;
      if (data['scoredQuestions'] is Map) {
        (data['scoredQuestions'] as Map).forEach((k, v) {
          if (k.toString().startsWith('lvl_')) {
            final pts = _scoreToInt(v);
            if (pts > 0) scoredLvlSum += pts;
          }
        });
      }
      if (scoredLvlSum > 0) return scoredLvlSum;

      int levelSum = 0;
      for (int l = 1; l <= 20; l++) {
        levelSum += _scoreToInt(data['level${l}Score'] ?? data['level_$l']);
      }
      if (data['levelScores'] is Map) {
        int mapSum = 0;
        for (final v in (data['levelScores'] as Map).values) {
          mapSum += _scoreToInt(v);
        }
        if (mapSum > levelSum) levelSum = mapSum;
      }
      if (levelSum > 0) return levelSum;

      return (totalScore - tbScore).clamp(0, totalScore);
    }

    // Approved/joined contestants are included even when their score is 0.
    for (final doc in joinDocs) {
      final data = doc.data();
      final status = data['status']?.toString().trim().toLowerCase() ?? '';
      if (status.isNotEmpty &&
          status != 'approved' &&
          status != 'accepted' &&
          status != 'joined') {
        continue;
      }

      final uid = data['uid']?.toString().trim() ?? doc.id;
      if (uid.isEmpty) continue;

      final rawMembers = data['teamMembers'] ?? data['members'];
      final requestMembers = rawMembers is List
          ? _parseTeamMemberList(rawMembers)
          : <String>[];

      final docPhoto =
          (data['photoUrl'] ??
                  data['photoURL'] ??
                  data['profileImageUrl'] ??
                  '')
              .toString();

      addParticipant(
        uid: uid,
        fallbackName:
            data['displayName']?.toString() ?? data['name']?.toString() ?? '',
        fallbackTeamName: data['teamName']?.toString() ?? '',
        score: 0,
        fallbackTeamMembers: requestMembers,
        fallbackPhotoUrl: docPhoto,
      );
    }

    // Replace/add the actual score for contestants who have answered.
    for (final doc in scoreDocs) {
      final data = doc.data();
      final uid = data['uid']?.toString().trim().isNotEmpty == true
          ? data['uid'].toString().trim()
          : doc.id;
      if (uid.isEmpty) continue;

      final user = users[uid] ?? {};
      final teamName =
          (data['teamName']?.toString() ?? user['teamName']?.toString() ?? '')
              .trim();
      final name =
          data['name']?.toString() ?? user['name']?.toString() ?? 'Contestant';
      final isTeam = teamName.isNotEmpty;
      final key = uid;

      final score = _scoreToInt(data['totalScore'] ?? data['score']);
      final tbScore = extractTieBreakerScore(data);
      final storedReg = data['regularScore'] != null
          ? _scoreToInt(data['regularScore'])
          : -1;
      final regScore = storedReg >= 0
          ? storedReg
          : extractRegularScore(data, score, tbScore);
      final effectiveTotal = regScore + tbScore;
      final tbHistory = CanonicalRankingService.parseHistory(
        data['tieBreakerHistory'],
        fallbackTieBreakerScore: tbScore,
        fallbackWonTieBreaker: data['tieBreakerWon'] == true,
      );
      final int? docRank =
          (data['finalRank'] is num && (data['finalRank'] as num).toInt() > 0)
          ? (data['finalRank'] as num).toInt()
          : ((data['rank'] is num && (data['rank'] as num).toInt() > 0)
                ? (data['rank'] as num).toInt()
                : null);
      final isElim =
          data['eliminated'] == true ||
          data['isEliminated'] == true ||
          (data['status'] ?? '').toString().toLowerCase() == 'eliminated';

      if (grouped.containsKey(key)) {
        grouped[key]!['score'] = effectiveTotal;
        grouped[key]!['regularScore'] = regScore;
        grouped[key]!['tieBreakerScore'] = tbScore;
        grouped[key]!['tieBreakerHistory'] = tbHistory;
        if (docRank != null) grouped[key]!['officialRank'] = docRank;
        if (isTeam &&
            (grouped[key]!['displayName']?.toString().isEmpty ?? true)) {
          grouped[key]!['displayName'] = teamName;
          grouped[key]!['isTeam'] = true;
        }
        if (isElim) {
          grouped[key]!['eliminated'] = true;
          grouped[key]!['isEliminated'] = true;
        }
        if (grouped[key]!['photoUrl'] == null ||
            grouped[key]!['photoUrl'].toString().trim().isEmpty) {
          final p =
              (user['photoUrl'] ??
                      user['photoURL'] ??
                      user['profileImageUrl'] ??
                      user['avatarUrl'] ??
                      data['photoUrl'] ??
                      data['photoURL'] ??
                      data['profileImageUrl'] ??
                      '')
                  .toString()
                  .trim();
          if (p.isNotEmpty) grouped[key]!['photoUrl'] = p;
        }
      } else {
        final rawMembers = data['teamMembers'] ?? data['members'];
        final scoreMembers = rawMembers is List
            ? _parseTeamMemberList(rawMembers)
            : <String>[];

        final docPhoto =
            (data['photoUrl'] ??
                    data['photoURL'] ??
                    data['profileImageUrl'] ??
                    '')
                .toString();

        addParticipant(
          uid: uid,
          fallbackName: name,
          fallbackTeamName: teamName,
          score: effectiveTotal,
          regularScore: regScore,
          tieBreakerScore: tbScore,
          isEliminated: isElim,
          fallbackTeamMembers: scoreMembers,
          fallbackPhotoUrl: docPhoto,
        );
      }
    }

    final result = grouped.values.toList();
    result.sort((a, b) {
      final aElim =
          a['eliminated'] == true ||
          a['isEliminated'] == true ||
          (a['status'] ?? '').toString().toLowerCase() == 'eliminated';
      final bElim =
          b['eliminated'] == true ||
          b['isEliminated'] == true ||
          (b['status'] ?? '').toString().toLowerCase() == 'eliminated';
      if (aElim != bElim) {
        return aElim ? 1 : -1;
      }
      final regCompare = _scoreToInt(
        b['regularScore'],
      ).compareTo(_scoreToInt(a['regularScore']));
      if (regCompare != 0) return regCompare;
      final histA = (a['tieBreakerHistory'] is List)
          ? (a['tieBreakerHistory'] as List)
                .map((e) => int.tryParse(e.toString()) ?? 0)
                .toList()
          : <int>[];
      final histB = (b['tieBreakerHistory'] is List)
          ? (b['tieBreakerHistory'] as List)
                .map((e) => int.tryParse(e.toString()) ?? 0)
                .toList()
          : <int>[];
      if (histA.isNotEmpty || histB.isNotEmpty) {
        final hc = CanonicalRankingService.compareHistories(histB, histA);
        if (hc != 0) return hc;
      }
      final tbCompare = _scoreToInt(
        b['tieBreakerScore'],
      ).compareTo(_scoreToInt(a['tieBreakerScore']));
      if (tbCompare != 0) return tbCompare;
      return (a['displayName']?.toString() ?? '').toLowerCase().compareTo(
        (b['displayName']?.toString() ?? '').toLowerCase(),
      );
    });

    return result;
  }

  bool _canDeclareCompetitorRankings({
    required Map<String, dynamic> sessionData,
    required List<Map<String, dynamic>> rows,
  }) {
    if (rows.isEmpty) return false;

    final status = (sessionData['status'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final officialRanks = CanonicalRankingService.parseOfficialRanks(
      sessionData['officialFinalRanks'] ?? sessionData['officialRanks'],
    );
    if (sessionData['publishedWinners'] == true ||
        sessionData['isFinished'] == true ||
        sessionData['finished'] == true ||
        officialRanks.isNotEmpty ||
        status == 'finished' ||
        status == 'completed' ||
        status == 'ended' ||
        status == 'tie_breaker_ended') {
      return true;
    }

    final bool hasAnyScore = rows.any((r) => _scoreToInt(r['score']) > 0);
    if (!hasAnyScore) return false;

    if (status == 'level_pause' ||
        status == 'contest_review' ||
        status.startsWith('tie_breaker')) {
      return true;
    }

    final int currentLevel = _scoreToInt(sessionData['currentLevel'] ?? 1);
    final int currentQuestion = _scoreToInt(
      sessionData['currentQuestion'] ?? 0,
    );
    final bool answerRevealed =
        sessionData['showResult'] == true ||
        sessionData['answerRevealed'] == true ||
        sessionData['showAnswer'] == true;
    final int timerLeft = _scoreToInt(sessionData['timer'] ?? 0);

    if (currentLevel <= 1 &&
        currentQuestion == 0 &&
        !answerRevealed &&
        (status == 'waiting' ||
            status == 'published' ||
            status == 'countdown' ||
            status == 'paused' ||
            (status == 'active' && timerLeft > 0))) {
      return false;
    }

    return true;
  }

  _LeaderboardProcessedData _processLeaderboardData(
    List<Map<String, dynamic>> rows, {
    bool rankingsDeclared = true,
  }) {
    if (rows.isEmpty) {
      return const _LeaderboardProcessedData(tiers: [], tableRows: []);
    }

    if (!rankingsDeclared) {
      final unrankedRows = rows.map((row) {
        final copy = Map<String, dynamic>.from(row);
        copy['rank'] = 0;
        copy['isTied'] = false;
        copy['isEliminated'] =
            row['eliminated'] == true ||
            row['isEliminated'] == true ||
            (row['status'] ?? '').toString().toLowerCase() == 'eliminated';
        return copy;
      }).toList();
      return _LeaderboardProcessedData(
        tiers: const [],
        tableRows: unrankedRows,
      );
    }

    // Partition into active vs eliminated
    final activeRows = <Map<String, dynamic>>[];
    final eliminatedRows = <Map<String, dynamic>>[];
    for (final row in rows) {
      final isElim =
          row['eliminated'] == true ||
          row['isEliminated'] == true ||
          (row['status'] ?? '').toString().toLowerCase() == 'eliminated';
      if (isElim) {
        eliminatedRows.add(Map<String, dynamic>.from(row));
      } else {
        activeRows.add(Map<String, dynamic>.from(row));
      }
    }

    int regularOf(Map<String, dynamic> row) {
      final total = _scoreToInt(row['score']);
      final tb = _scoreToInt(row['tieBreakerScore']);
      if (row.containsKey('regularScore')) {
        return _scoreToInt(row['regularScore']);
      }
      return (total - tb).clamp(0, total);
    }

    List<int> historyOf(Map<String, dynamic> row) {
      final raw = row['tieBreakerHistory'];
      if (raw is List) {
        return raw.map((e) => int.tryParse(e.toString()) ?? 0).toList();
      }
      return CanonicalRankingService.parseHistory(
        null,
        fallbackTieBreakerScore: _scoreToInt(row['tieBreakerScore']),
      );
    }

    int? officialRankOf(Map<String, dynamic> row) {
      final r = row['officialRank'];
      if (r is num && r.toInt() > 0) return r.toInt();
      return null;
    }

    // Sort canonically: officialRank (when published), regularScore DESC,
    // lexicographic tieBreakerHistory DESC, then name.
    activeRows.sort((a, b) {
      final oa = officialRankOf(a);
      final ob = officialRankOf(b);
      if (oa != null && ob != null && oa != ob) return oa.compareTo(ob);
      final regCompare = regularOf(b).compareTo(regularOf(a));
      if (regCompare != 0) return regCompare;
      final histCompare = CanonicalRankingService.compareHistories(
        historyOf(b),
        historyOf(a),
      );
      if (histCompare != 0) return histCompare;
      final tbCompare = _scoreToInt(
        b['tieBreakerScore'],
      ).compareTo(_scoreToInt(a['tieBreakerScore']));
      if (tbCompare != 0) return tbCompare;
      return (a['displayName']?.toString() ?? '').toLowerCase().compareTo(
        (b['displayName']?.toString() ?? '').toLowerCase(),
      );
    });

    // Group consecutive rows sharing the same canonical rank / bracket
    final List<_PodiumTierData> tiers = [];
    int currentRank = 1;
    int idx = 0;
    while (idx < activeRows.length) {
      final first = activeRows[idx];
      final firstOfficial = officialRankOf(first);
      final firstReg = regularOf(first);
      final firstHist = historyOf(first);
      final firstDisplayScore = _scoreToInt(first['score']);
      final assignedRank = firstOfficial ?? currentRank;

      final group = <Map<String, dynamic>>[first];
      int j = idx + 1;
      while (j < activeRows.length) {
        final next = activeRows[j];
        final nextOfficial = officialRankOf(next);
        final bool sameGroup = (firstOfficial != null && nextOfficial != null)
            ? nextOfficial == firstOfficial
            : (regularOf(next) == firstReg &&
                  CanonicalRankingService.compareHistories(
                        historyOf(next),
                        firstHist,
                      ) ==
                      0);
        if (sameGroup) {
          group.add(next);
          j++;
        } else {
          break;
        }
      }

      final isTied = group.length > 1;
      for (final item in group) {
        item['rank'] = assignedRank;
        item['isTied'] = isTied;
      }
      tiers.add(
        _PodiumTierData(
          rank: assignedRank,
          score: firstDisplayScore,
          entries: group,
          isTied: isTied,
        ),
      );
      currentRank += group.length;
      idx = j;
    }

    // Top 3 rank slots (rank <= 3 and score > 0) go to podium
    final Set<String> top3Ids = {};
    final List<_PodiumTierData> podiumTiers = [];
    for (final t in tiers) {
      if (t.rank <= 3 && t.score > 0) {
        podiumTiers.add(t);
        for (final e in t.entries) {
          final id = e['uid']?.toString() ?? e['displayName']?.toString() ?? '';
          if (id.isNotEmpty) top3Ids.add(id);
        }
      }
    }

    // Table rows: active contestants outside podium (rank 4+ or 0 pts) and eliminated contestants
    final tableRows = <Map<String, dynamic>>[];
    for (final row in activeRows) {
      final id = row['uid']?.toString() ?? row['displayName']?.toString() ?? '';
      if (!top3Ids.contains(id)) {
        if (_scoreToInt(row['score']) <= 0) {
          row['rank'] = 0;
          row['isTied'] = false;
        }
        tableRows.add(row);
      }
    }
    for (final row in eliminatedRows) {
      row['rank'] = currentRank;
      row['isEliminated'] = true;
      row['isTied'] = false;
      tableRows.add(row);
    }

    return _LeaderboardProcessedData(tiers: podiumTiers, tableRows: tableRows);
  }

  Widget _buildRankTrophyBadge(
    int rank, {
    bool isEliminated = false,
    bool isTied = false,
  }) {
    Widget badge;
    if (isEliminated) {
      badge = Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFFFEE2E2),
          border: Border.all(color: const Color(0xFFFCA5A5), width: 1.2),
        ),
        alignment: Alignment.center,
        child: Text(
          rank > 0 ? '$rank' : '—',
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w900,
            color: Color(0xFFDC2626),
          ),
        ),
      );
    } else if (rank <= 0) {
      badge = Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFFF8FAFC),
          border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        ),
        alignment: Alignment.center,
        child: const Text(
          '—',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w800,
            color: Color(0xFF64748B),
          ),
        ),
      );
    } else if (rank <= 3) {
      final trophyAsset = rank == 1
          ? 'assets/trophies/gold_trophy_3d.jpg'
          : (rank == 2
                ? 'assets/trophies/silver_trophy_3d.jpg'
                : 'assets/trophies/bronze_trophy_3d.jpg');

      final rankColor = rank == 1
          ? const Color(0xFFF59E0B)
          : (rank == 2 ? const Color(0xFF94A3B8) : const Color(0xFFD97706));

      badge = Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: rankColor, width: 1.8),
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
                  rank == 1
                      ? Icons.emoji_events_rounded
                      : (rank == 2
                            ? Icons.workspace_premium_rounded
                            : Icons.military_tech_rounded),
                  size: 18,
                  color: rankColor,
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -2,
            right: -3,
            child: Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: rankColor,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.2),
              ),
              alignment: Alignment.center,
              child: Text(
                '$rank',
                style: const TextStyle(
                  fontSize: 8,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1,
                ),
              ),
            ),
          ),
        ],
      );
    } else if (rank >= 4 && rank <= 10) {
      const badgeAsset = 'assets/trophies/top10_badge_3d.jpg';
      const rankColor = Color(0xFF16A34A);

      badge = Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: rankColor, width: 1.8),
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
                badgeAsset,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const Icon(
                  Icons.workspace_premium_rounded,
                  size: 18,
                  color: rankColor,
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -2,
            right: -3,
            child: Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: rankColor,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.2),
              ),
              alignment: Alignment.center,
              child: Text(
                '$rank',
                style: const TextStyle(
                  fontSize: 8,
                  fontWeight: FontWeight.w900,
                  color: Colors.white,
                  height: 1,
                ),
              ),
            ),
          ),
        ],
      );
    } else {
      badge = Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFFF8FAFC),
          border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
        ),
        alignment: Alignment.center,
        child: Text(
          '$rank',
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            color: Color(0xFF64748B),
          ),
        ),
      );
    }

    if (isTied) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          badge,
          const SizedBox(height: 2),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: const Color(0xFFFEF3C7),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: const Color(0xFFFDE68A), width: 0.8),
            ),
            child: const Text(
              'TIE',
              style: TextStyle(
                fontSize: 6.5,
                fontWeight: FontWeight.w900,
                color: Color(0xFFB45309),
                letterSpacing: 0.3,
              ),
            ),
          ),
        ],
      );
    }

    return badge;
  }

  Widget _leaderboardRows(List<Map<String, dynamic>> standingsRows) {
    if (standingsRows.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24, horizontal: 16),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.leaderboard_outlined,
                size: 28,
                color: Color(0xFF94A3B8),
              ),
              SizedBox(height: 8),
              Text(
                'All current active contestants are in the Top 3 podium above.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.black54,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          color: const Color(0xFFF7FAF8),
          child: const Row(
            children: [
              SizedBox(
                width: 42,
                child: Text(
                  '#',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: Colors.black45,
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  'TEAM / CONTESTANT',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: Colors.black45,
                  ),
                ),
              ),
              Text(
                'SCORE',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: Colors.black45,
                ),
              ),
            ],
          ),
        ),
        ...List.generate(standingsRows.length, (index) {
          final row = standingsRows[index];
          final rank = row['rank'] as int? ?? (index + 4);
          final isTied = row['isTied'] == true;
          final score = _scoreToInt(row['score']);
          final isEliminated =
              row['eliminated'] == true ||
              row['isEliminated'] == true ||
              (row['status'] ?? '').toString().toLowerCase() == 'eliminated';

          final currentUid = FirebaseAuth.instance.currentUser?.uid;
          final isCurrentUser =
              currentUid != null &&
              (row['uid'] == currentUid ||
                  (row['uids'] as List?)?.contains(currentUid) == true);

          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: isEliminated
                  ? const Color(0xFFFFF7F7)
                  : (isCurrentUser
                        ? const Color(0xFFF0FDF4)
                        : (rank == 1
                              ? const Color(0xFFFFFDF5)
                              : (rank == 2
                                    ? const Color(0xFFFAFBFC)
                                    : (rank == 3
                                          ? const Color(0xFFFFFBF7)
                                          : Colors.transparent)))),
              border: Border(
                top: BorderSide(
                  color: isEliminated ? const Color(0xFFFECACA) : softBorder,
                ),
              ),
            ),
            child: Row(
              children: [
                SizedBox(
                  width: 42,
                  child: Center(
                    child: _buildRankTrophyBadge(
                      rank,
                      isEliminated: isEliminated,
                      isTied: isTied,
                    ),
                  ),
                ),
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: isEliminated
                              ? const Color(0xFFFEE2E2)
                              : (rank == 1
                                    ? const Color(0xFFFEF3C7)
                                    : (rank == 2
                                          ? const Color(0xFFF1F5F9)
                                          : (rank == 3
                                                ? const Color(0xFFFFEDD5)
                                                : (rank <= 10
                                                      ? lightGreen
                                                      : const Color(
                                                          0xFFF8FAFC,
                                                        ))))),
                          borderRadius: BorderRadius.circular(10),
                          border: isEliminated
                              ? Border.all(
                                  color: const Color(0xFFFCA5A5),
                                  width: 1,
                                )
                              : (rank <= 3
                                    ? Border.all(
                                        color: rank == 1
                                            ? const Color(0xFFFDE68A)
                                            : (rank == 2
                                                  ? const Color(0xFFCBD5E1)
                                                  : const Color(0xFFFED7AA)),
                                        width: 1,
                                      )
                                    : (rank <= 10
                                          ? Border.all(
                                              color: const Color(0xFFBBF7D0),
                                              width: 1,
                                            )
                                          : Border.all(
                                              color: const Color(0xFFE2E8F0),
                                              width: 1,
                                            ))),
                        ),
                        child: Icon(
                          row['isTeam'] == true
                              ? Icons.groups_rounded
                              : Icons.person_rounded,
                          color: isEliminated
                              ? const Color(0xFFDC2626)
                              : (rank == 1
                                    ? const Color(0xFFD97706)
                                    : (rank == 2
                                          ? const Color(0xFF64748B)
                                          : (rank == 3
                                                ? const Color(0xFFB45309)
                                                : (rank <= 10
                                                      ? primaryGreen
                                                      : const Color(
                                                          0xFF64748B,
                                                        ))))),
                          size: 19,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: row['isTeam'] == true
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          row['displayName']?.toString() ??
                                              'Team',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                            color: darkGreen,
                                          ),
                                        ),
                                      ),
                                      if (isEliminated) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 5,
                                            vertical: 1.5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFFEE2E2),
                                            borderRadius: BorderRadius.circular(
                                              4,
                                            ),
                                            border: Border.all(
                                              color: const Color(0xFFFCA5A5),
                                              width: 0.8,
                                            ),
                                          ),
                                          child: const Text(
                                            'ELIMINATED',
                                            style: TextStyle(
                                              fontSize: 7.5,
                                              fontWeight: FontWeight.w900,
                                              color: Color(0xFFDC2626),
                                              letterSpacing: 0.3,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  if ((row['teamMembers'] as List?)
                                          ?.isNotEmpty ==
                                      true) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      'Members: ${(row['teamMembers'] as List).join(', ')}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w500,
                                        color: Colors.black45,
                                        height: 1.25,
                                      ),
                                    ),
                                  ],
                                ],
                              )
                            : Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      row['displayName']?.toString() ??
                                          'Contestant',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: darkGreen,
                                      ),
                                    ),
                                  ),
                                  if (isEliminated) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFFEE2E2),
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: const Color(0xFFFCA5A5),
                                          width: 0.8,
                                        ),
                                      ),
                                      child: const Text(
                                        'ELIMINATED',
                                        style: TextStyle(
                                          fontSize: 7.5,
                                          fontWeight: FontWeight.w900,
                                          color: Color(0xFFDC2626),
                                          letterSpacing: 0.3,
                                        ),
                                      ),
                                    ),
                                  ],
                                  if (isCurrentUser) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: primaryGreen,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: const Text(
                                        'YOU',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 9,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                      ),
                    ],
                  ),
                ),
                Text(
                  '$score',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: isEliminated
                        ? const Color(0xFFDC2626)
                        : primaryGreen,
                  ),
                ),
              ],
            ),
          );
        }),
      ],
    );
  }

  Widget _rankingMessageCard(String message) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 42),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: softBorder),
      ),
      child: Column(
        children: [
          const Icon(
            Icons.hourglass_empty_rounded,
            color: primaryGreen,
            size: 48,
          ),
          const SizedBox(height: 14),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.black54,
              fontSize: 13,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }

  Widget _badgesContent({required bool mobile}) {
    return ContestantBadgesView(
      mobile: mobile,
      mobileHeader: mobile ? _mobileHeader() : null,
    );
  }

  // =========================================================
  // LEADERBOARD / REAL-TIME LIVE RANKING & HISTORY
  // =========================================================

  int _parseLeaderboardLevel(dynamic value, {int fallback = 1}) {
    if (value is int && value > 0) return value;
    if (value is num && value > 0) return value.toInt();
    if (value is String) {
      final trimmed = value.trim();
      final direct = int.tryParse(trimmed);
      if (direct != null && direct > 0) return direct;

      final match = RegExp(r'\d+').firstMatch(trimmed);
      if (match != null) {
        final parsed = int.tryParse(match.group(0)!);
        if (parsed != null && parsed > 0) return parsed;
      }

      final lower = trimmed.toLowerCase();
      if (lower.contains('easy') || lower == 'level 1') return 1;
      if (lower.contains('moderate') ||
          lower.contains('medium') ||
          lower == 'level 2') {
        return 2;
      }
      if (lower.contains('difficult') ||
          lower.contains('hard') ||
          lower == 'level 3') {
        return 3;
      }
      if (lower.contains('clincher') || lower == 'level 4') return 4;
    }
    return fallback;
  }

  String _getLeaderboardLevelTitle(
    int level, [
    Map<String, dynamic>? sessionData,
  ]) {
    if (sessionData != null) {
      final rawSettings = sessionData['levelSettings'];
      if (rawSettings is Map) {
        final setting =
            rawSettings['Level $level'] ??
            rawSettings['level $level'] ??
            rawSettings['$level'] ??
            rawSettings['Level$level'] ??
            rawSettings['level_$level'];
        if (setting is Map) {
          final diff = setting['difficulty']?.toString().trim();
          if (diff != null && diff.isNotEmpty) {
            return diff;
          }
        }
      }
      final topDiff = sessionData['level${level}Difficulty']?.toString().trim();
      if (topDiff != null && topDiff.isNotEmpty) {
        return topDiff;
      }
    }

    switch (level) {
      case 1:
        return 'Easy';
      case 2:
        return 'Moderate';
      case 3:
        return 'Difficult';
      case 4:
        return 'Clincher';
      default:
        return 'Level $level';
    }
  }

  Color _getLeaderboardLevelColor(
    int level, [
    Map<String, dynamic>? sessionData,
  ]) {
    final title = _getLeaderboardLevelTitle(level, sessionData).toLowerCase();
    if (title.contains('easy')) return const Color(0xFF16A34A);
    if (title.contains('moderate') || title.contains('medium')) {
      return const Color(0xFFD97706);
    }
    if (title.contains('difficult') || title.contains('hard')) {
      return const Color(0xFFDC2626);
    }
    if (title.contains('clincher')) return const Color(0xFF7C3AED);

    switch (level) {
      case 1:
        return const Color(0xFF16A34A);
      case 2:
        return const Color(0xFFD97706);
      case 3:
        return const Color(0xFFDC2626);
      case 4:
        return const Color(0xFF7C3AED);
      default:
        return primaryGreen;
    }
  }

  Future<List<Map<String, dynamic>>> _buildLevelLeaderboardRows({
    required DocumentSnapshot<Map<String, dynamic>> sessionDoc,
    required String quizCode,
    required int selectedLevel,
    required List<QueryDocumentSnapshot<Map<String, dynamic>>> scoreDocs,
    required List<QueryDocumentSnapshot<Map<String, dynamic>>> joinDocs,
  }) async {
    final baseRows = await _buildLeaderboardRows(quizCode, scoreDocs, joinDocs);
    if (baseRows.isEmpty) return [];

    final allUids = <String>{};
    for (final row in baseRows) {
      final u = row['uid']?.toString();
      if (u != null && u.isNotEmpty) allUids.add(u);
      final list = row['uids'] as List?;
      if (list != null) {
        for (final item in list) {
          final s = item?.toString();
          if (s != null && s.isNotEmpty) allUids.add(s);
        }
      }
    }

    // Read per-level scores directly from scores/{uid} (readable by all signed-in
    // contestants) instead of querying other contestants' private answers/{uid}/responses
    // which firestore.rules denies.
    final uidLevelScores = <String, int>{};
    for (final doc in scoreDocs) {
      final data = doc.data();
      final uid = (data['uid']?.toString().trim().isNotEmpty == true)
          ? data['uid'].toString().trim()
          : doc.id;
      int lvlScore = 0;
      if (data['levelScores'] is Map) {
        final ls = data['levelScores'] as Map;
        final raw = ls['Level $selectedLevel'] ?? ls['$selectedLevel'];
        lvlScore = _scoreToInt(raw);
      }
      final direct = _scoreToInt(
        data['level${selectedLevel}Score'] ?? data['level_$selectedLevel'],
      );
      if (direct > lvlScore) lvlScore = direct;
      uidLevelScores[uid] = lvlScore;
    }

    final levelRows = <Map<String, dynamic>>[];
    for (final base in baseRows) {
      int rowLevelScore = 0;
      final uidsList =
          (base['uids'] as List?)?.cast<String>() ??
          (base['uid'] != null ? [base['uid'].toString()] : <String>[]);

      for (final u in uidsList) {
        rowLevelScore += uidLevelScores[u] ?? 0;
      }

      levelRows.add({
        ...base,
        'score': rowLevelScore,
        'regularScore': rowLevelScore,
        'tieBreakerScore': 0,
        'level': selectedLevel,
      });
    }

    levelRows.sort((a, b) {
      final aElim =
          a['eliminated'] == true ||
          a['isEliminated'] == true ||
          (a['status'] ?? '').toString().toLowerCase() == 'eliminated';
      final bElim =
          b['eliminated'] == true ||
          b['isEliminated'] == true ||
          (b['status'] ?? '').toString().toLowerCase() == 'eliminated';
      if (aElim != bElim) {
        return aElim ? 1 : -1;
      }
      final scoreCompare = _scoreToInt(
        b['score'],
      ).compareTo(_scoreToInt(a['score']));
      if (scoreCompare != 0) return scoreCompare;
      return (a['displayName']?.toString() ?? '').toLowerCase().compareTo(
        (b['displayName']?.toString() ?? '').toLowerCase(),
      );
    });

    return levelRows;
  }

  Widget _buildLeaderboardQuizHistoryPicker({
    required List<QueryDocumentSnapshot<Map<String, dynamic>>>
    publishedSessions,
    required QueryDocumentSnapshot<Map<String, dynamic>> selectedSession,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: softBorder),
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
                  color: lightGreen,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(
                  Icons.history_rounded,
                  color: primaryGreen,
                  size: 16,
                ),
              ),
              const SizedBox(width: 8),
              const Text(
                'QUIZ SESSION HISTORY',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF047857),
                  letterSpacing: 0.5,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFFF9FBF9),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: softBorder),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: selectedSession.id,
                isExpanded: true,
                icon: const Icon(
                  Icons.keyboard_arrow_down_rounded,
                  color: primaryGreen,
                ),
                items: publishedSessions.map((session) {
                  final data = session.data();
                  final title =
                      data['quizTitle']?.toString().trim().isNotEmpty == true
                      ? data['quizTitle'].toString().trim()
                      : (data['title']?.toString().trim().isNotEmpty == true
                            ? data['title'].toString().trim()
                            : 'Quiz Session');
                  final code =
                      data['quizCode']?.toString().trim().isNotEmpty == true
                      ? data['quizCode'].toString().trim()
                      : session.id;
                  final s =
                      data['status']?.toString().toLowerCase().trim() ?? '';
                  final live =
                      s == 'active' || s == 'ongoing' || s == 'started';
                  final waiting = s == 'waiting';

                  final tag = live
                      ? '🔴 LIVE'
                      : (waiting ? '⏳ WAITING' : '🏁 FINISHED');

                  return DropdownMenuItem<String>(
                    value: session.id,
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: live
                                ? const Color(0xFFDCFCE7)
                                : (waiting
                                      ? const Color(0xFFFEF3C7)
                                      : const Color(0xFFF1F5F9)),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            tag,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                              color: live
                                  ? const Color(0xFF15803D)
                                  : (waiting
                                        ? const Color(0xFFB45309)
                                        : const Color(0xFF475569)),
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
                onChanged: (newId) {
                  if (newId != null && newId != selectedSession.id) {
                    setState(() {
                      _leaderboardSelectedSessionId = newId;
                      _leaderboardSelectedLevel = null;
                    });
                    CompetitorNavPersistence.saveLeaderboardSelection(
                      sessionId: newId,
                      clearLevel: true,
                    );
                  }
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLeaderboardLevelSelectorBar(
    DocumentSnapshot<Map<String, dynamic>> sessionDoc,
  ) {
    final sessionData = sessionDoc.data() ?? {};

    return FutureBuilder<QuerySnapshot<Map<String, dynamic>>>(
      future: sessionDoc.reference.collection('questions').get(),
      builder: (context, questionsSnapshot) {
        final distinctLevels = <int>{};

        // 1. Check questions in this session
        if (questionsSnapshot.hasData &&
            questionsSnapshot.data!.docs.isNotEmpty) {
          for (final qDoc in questionsSnapshot.data!.docs) {
            final qData = qDoc.data();
            final lvl = _parseLeaderboardLevel(
              qData['sessionLevel'] ?? qData['level'],
            );
            if (lvl > 0) distinctLevels.add(lvl);
          }
        }

        // 2. Check admin-configured levels and levelSettings
        final rawSettings = sessionData['levelSettings'];
        if (rawSettings is Map) {
          for (final key in rawSettings.keys) {
            final lvl = _parseLeaderboardLevel(key);
            if (lvl > 0) distinctLevels.add(lvl);
          }
        }
        final rawLevels = sessionData['levels'];
        if (rawLevels is List) {
          for (final item in rawLevels) {
            final lvl = _parseLeaderboardLevel(item);
            if (lvl > 0) distinctLevels.add(lvl);
          }
        }

        final sortedLevels = distinctLevels.toList()..sort();
        if (sortedLevels.isEmpty) {
          sortedLevels.addAll([1, 2, 3]);
        }

        return ScrollConfiguration(
          behavior: const _LeaderboardSwipeableScrollBehavior(),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                _buildLeaderboardLevelPill(
                  title: 'Overall Live Ranking',
                  level: null,
                  color: primaryGreen,
                  isSelected: _leaderboardSelectedLevel == null,
                ),
                const SizedBox(width: 8),
                ...sortedLevels.map((lvl) {
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: _buildLeaderboardLevelPill(
                      title: _getLeaderboardLevelTitle(lvl, sessionData),
                      level: lvl,
                      color: _getLeaderboardLevelColor(lvl, sessionData),
                      isSelected: _leaderboardSelectedLevel == lvl,
                    ),
                  );
                }),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildLeaderboardLevelPill({
    required String title,
    required int? level,
    required Color color,
    required bool isSelected,
  }) {
    return InkWell(
      onTap: () {
        setState(() {
          _leaderboardSelectedLevel = level;
        });
        CompetitorNavPersistence.saveLeaderboardSelection(
          sessionId: _leaderboardSelectedSessionId,
          level: level,
          clearLevel: level == null,
        );
      },
      borderRadius: BorderRadius.circular(24),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? color : Colors.white,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(
            color: isSelected ? color : softBorder,
            width: isSelected ? 1.5 : 1,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: color.withValues(alpha: 0.28),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isSelected) ...[
              const Icon(
                Icons.check_circle_rounded,
                size: 14,
                color: Colors.white,
              ),
              const SizedBox(width: 6),
            ],
            Text(
              title,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                color: isSelected ? Colors.white : const Color(0xFF374151),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveLeaderboardTable({
    required DocumentSnapshot<Map<String, dynamic>> session,
    required String quizCode,
    required bool isLive,
    required bool isWaiting,
    required bool isFinished,
  }) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: session.reference.collection('scores').snapshots(),
      builder: (context, scoreSnapshot) {
        if (!scoreSnapshot.hasData) {
          return const Center(
            child: CircularProgressIndicator(color: primaryGreen),
          );
        }

        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: session.reference.collection('join_requests').snapshots(),
          builder: (context, joinSnapshot) {
            if (!joinSnapshot.hasData) {
              return const Center(
                child: CircularProgressIndicator(color: primaryGreen),
              );
            }

            final scoreDocs = scoreSnapshot.data!.docs;
            final joinDocs = joinSnapshot.data!.docs;

            if (_leaderboardSelectedLevel == null) {
              return FutureBuilder<List<Map<String, dynamic>>>(
                future: _buildLeaderboardRows(quizCode, scoreDocs, joinDocs),
                builder: (context, rowsSnapshot) {
                  if (!rowsSnapshot.hasData) {
                    return const Padding(
                      padding: EdgeInsets.all(30),
                      child: Center(
                        child: CircularProgressIndicator(color: primaryGreen),
                      ),
                    );
                  }

                  return _buildLeaderboardCardContainer(
                    rows: rowsSnapshot.data!,
                    isLive: isLive,
                    isWaiting: isWaiting,
                    levelTitle: 'Overall',
                    sessionData: session.data() ?? const <String, dynamic>{},
                  );
                },
              );
            }

            return FutureBuilder<List<Map<String, dynamic>>>(
              future: _buildLevelLeaderboardRows(
                sessionDoc: session,
                quizCode: quizCode,
                selectedLevel: _leaderboardSelectedLevel!,
                scoreDocs: scoreDocs,
                joinDocs: joinDocs,
              ),
              builder: (context, rowsSnapshot) {
                if (!rowsSnapshot.hasData) {
                  return const Padding(
                    padding: EdgeInsets.all(30),
                    child: Center(
                      child: CircularProgressIndicator(color: primaryGreen),
                    ),
                  );
                }

                return _buildLeaderboardCardContainer(
                  rows: rowsSnapshot.data!,
                  isLive: isLive,
                  isWaiting: isWaiting,
                  levelTitle: _getLeaderboardLevelTitle(
                    _leaderboardSelectedLevel!,
                    session.data(),
                  ),
                  sessionData: session.data() ?? const <String, dynamic>{},
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildPodiumCard(
    List<_PodiumTierData> tiers, {
    bool rankingsDeclared = true,
  }) {
    _PodiumTierData? tierForRank(int targetRank) {
      if (!rankingsDeclared) return null;
      for (final t in tiers) {
        if (t.rank == targetRank && t.score > 0) return t;
      }
      return null;
    }

    final first = tierForRank(1);
    final second = tierForRank(2);
    final third = tierForRank(3);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 18, 14, 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: softBorder),
        boxShadow: const [
          BoxShadow(
            color: Color(0x08000000),
            blurRadius: 10,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 4,
                height: 18,
                decoration: BoxDecoration(
                  color: primaryGreen,
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Top Performers',
                  style: TextStyle(
                    color: darkGreen,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: rankingsDeclared
                      ? lightGreen
                      : const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  rankingsDeclared ? 'TOP 3 PODIUM' : 'PENDING',
                  style: TextStyle(
                    color: rankingsDeclared
                        ? primaryGreen
                        : const Color(0xFFB45309),
                    fontSize: 8.5,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
            ],
          ),
          if (!rankingsDeclared) ...[
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFFFFBEB),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFFDE68A)),
              ),
              child: const Row(
                children: [
                  Icon(
                    Icons.info_outline_rounded,
                    size: 16,
                    color: Color(0xFFD97706),
                  ),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Rankings will appear once Question 1 is completed and contestants earn points.',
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
          ],
          const SizedBox(height: 18),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Expanded(
                child: _buildPodiumPerson(tier: second, rank: 2, height: 95),
              ),
              Expanded(
                child: _buildPodiumPerson(tier: first, rank: 1, height: 125),
              ),
              Expanded(
                child: _buildPodiumPerson(tier: third, rank: 3, height: 80),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPodiumPerson({
    required _PodiumTierData? tier,
    required int rank,
    required double height,
  }) {
    final nonNullTier = tier;
    final bool isFirst = rank == 1;

    final rankColor = rank == 1
        ? const Color(0xFFF59E0B)
        : (rank == 2 ? const Color(0xFF94A3B8) : const Color(0xFFD97706));

    final pedestalGradient = rank == 1
        ? const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
          )
        : (rank == 2
              ? const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFFF8FAFC), Color(0xFFE2E8F0)],
                )
              : const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFFFFF7ED), Color(0xFFFED7AA)],
                ));

    final bool hasEntries =
        nonNullTier != null && nonNullTier.entries.isNotEmpty;
    final bool isTied = nonNullTier?.isTied == true;
    final score = nonNullTier?.score ?? 0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Contestant Profile Circle Avatar (Replaces Trophy)
        Container(
          width: isFirst ? 58 : 50,
          height: isFirst ? 58 : 50,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: rankColor, width: 2),
            boxShadow: [
              BoxShadow(
                color: rankColor.withValues(alpha: isFirst ? 0.35 : 0.22),
                blurRadius: 8,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: ClipOval(
            child: hasEntries
                ? _buildPodiumContestantAvatar(
                    tier: nonNullTier,
                    rank: rank,
                    rankColor: rankColor,
                    isFirst: isFirst,
                  )
                : Container(
                    color: const Color(0xFFF1F5F9),
                    child: Icon(
                      Icons.person_outline_rounded,
                      size: 24,
                      color: Colors.grey.shade400,
                    ),
                  ),
          ),
        ),
        const SizedBox(height: 6),

        // TIED Badge if multiple contestants share this podium step
        if (isTied && nonNullTier != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(
              color: const Color(0xFFFEF3C7),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFFFDE68A), width: 0.8),
            ),
            child: Text(
              'TIED (${nonNullTier.entries.length})',
              style: const TextStyle(
                fontSize: 7.5,
                fontWeight: FontWeight.w900,
                color: Color(0xFFB45309),
                letterSpacing: 0.3,
              ),
            ),
          ),
          const SizedBox(height: 2),
        ],

        // Contestant / Team Name(s)
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: isTied ? 36 : 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (!hasEntries)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    '---',
                    maxLines: 1,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: Colors.black38,
                    ),
                  ),
                )
              else ...[
                for (int i = 0; i < nonNullTier.entries.length && i < 2; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 1,
                    ),
                    child: Text(
                      nonNullTier.entries[i]['displayName']?.toString() ??
                          'Contestant',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: isTied ? 10 : 11,
                        fontWeight: FontWeight.w800,
                        color: darkGreen,
                      ),
                    ),
                  ),
                if (nonNullTier.entries.length > 2)
                  Text(
                    '+${nonNullTier.entries.length - 2} more',
                    style: const TextStyle(
                      fontSize: 8,
                      fontWeight: FontWeight.w700,
                      color: primaryGreen,
                    ),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 2),

        // Score
        Text(
          hasEntries ? '$score pts' : '-',
          style: const TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w800,
            color: primaryGreen,
          ),
        ),
        const SizedBox(height: 8),

        // Pedestal
        Container(
          height: height,
          width: double.infinity,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            gradient: pedestalGradient,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
            border: Border.all(
              color: rankColor.withValues(alpha: 0.4),
              width: 1,
            ),
          ),
          child: Center(
            child: Container(
              width: isFirst ? 38 : 32,
              height: isFirst ? 38 : 32,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white,
                border: Border.all(color: rankColor, width: 1.5),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x10000000),
                    blurRadius: 4,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '$rank',
                      style: TextStyle(
                        fontSize: isTied
                            ? (isFirst ? 14 : 12)
                            : (isFirst ? 18 : 15),
                        fontWeight: FontWeight.w900,
                        color: rankColor,
                        height: 1,
                      ),
                    ),
                    if (isTied)
                      Text(
                        'TIE',
                        style: TextStyle(
                          fontSize: isFirst ? 6.5 : 5.5,
                          fontWeight: FontWeight.w900,
                          color: rankColor,
                          letterSpacing: 0.3,
                          height: 1,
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
  }

  Widget _buildPodiumContestantAvatar({
    required _PodiumTierData tier,
    required int rank,
    required Color rankColor,
    required bool isFirst,
  }) {
    final entries = tier.entries;
    final isTied = tier.isTied;

    String photoUrl = '';
    for (final e in entries) {
      final p = (e['photoUrl'] ?? e['profileImageUrl'] ?? '').toString().trim();
      if (p.isNotEmpty &&
          (p.startsWith('http://') || p.startsWith('https://'))) {
        photoUrl = p;
        break;
      }
    }

    final primaryEntry = entries.isNotEmpty
        ? entries.first
        : <String, dynamic>{};
    final bool isTeam = primaryEntry['isTeam'] == true;

    if (photoUrl.isNotEmpty) {
      return Image.network(
        photoUrl,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => _buildPodiumAvatarFallback(
          isTeam: isTeam,
          isTied: isTied,
          isFirst: isFirst,
          rankColor: rankColor,
        ),
      );
    }

    return _buildPodiumAvatarFallback(
      isTeam: isTeam,
      isTied: isTied,
      isFirst: isFirst,
      rankColor: rankColor,
    );
  }

  Widget _buildPodiumAvatarFallback({
    required bool isTeam,
    required bool isTied,
    required bool isFirst,
    required Color rankColor,
  }) {
    final IconData icon = (isTeam || isTied)
        ? Icons.groups_rounded
        : Icons.person_rounded;

    return Container(
      color: const Color(0xFFF1F5F9),
      child: Center(
        child: Icon(icon, size: isFirst ? 28 : 24, color: rankColor),
      ),
    );
  }

  Widget _buildLeaderboardCardContainer({
    required List<Map<String, dynamic>> rows,
    required bool isLive,
    required bool isWaiting,
    required String levelTitle,
    required Map<String, dynamic> sessionData,
  }) {
    if (rows.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: softBorder),
        ),
        child: Column(
          children: [
            const Icon(
              Icons.people_outline_rounded,
              color: primaryGreen,
              size: 44,
            ),
            const SizedBox(height: 12),
            Text(
              isWaiting
                  ? 'Waiting for contestants to join and start answering...\r\nQuiz will begin shortly.'
                  : 'No contestants or scores recorded for this quiz yet.',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.black54,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
        ),
      );
    }

    final rankingsDeclared = _canDeclareCompetitorRankings(
      sessionData: sessionData,
      rows: rows,
    );
    final processed = _processLeaderboardData(
      rows,
      rankingsDeclared: rankingsDeclared,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (rows.isNotEmpty) ...[
          _buildPodiumCard(processed.tiers, rankingsDeclared: rankingsDeclared),
          const SizedBox(height: 16),
        ],
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: softBorder),
            boxShadow: const [
              BoxShadow(
                color: Color(0x08000000),
                blurRadius: 10,
                offset: Offset(0, 4),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                decoration: const BoxDecoration(
                  color: Color(0xFFF7FAF8),
                  border: Border(bottom: BorderSide(color: softBorder)),
                ),
                child: Row(
                  children: [
                    Icon(
                      isLive
                          ? Icons.sensors_rounded
                          : Icons.leaderboard_rounded,
                      size: 16,
                      color: isLive ? primaryGreen : const Color(0xFF64748B),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '$levelTitle Ranking (${rows.length} Contestants)',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: darkGreen,
                      ),
                    ),
                    const Spacer(),
                    if (isLive)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDCFCE7),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Text(
                          'REAL-TIME',
                          style: TextStyle(
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF15803D),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              _leaderboardRows(processed.tableRows),
            ],
          ),
        ),
      ],
    );
  }

  Widget _leaderboardContent({required bool mobile}) {
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        mobile ? 18 : 30,
        mobile ? 20 : 28,
        mobile ? 18 : 30,
        35,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (mobile) ...[_mobileHeader(), const SizedBox(height: 20)],
              StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: FirebaseFirestore.instance
                    .collection('quiz_sessions')
                    .limit(50)
                    .snapshots(),
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return _rankingMessageCard(
                      'Unable to load the leaderboard right now.',
                    );
                  }

                  if (!snapshot.hasData) {
                    return const Center(
                      child: CircularProgressIndicator(color: primaryGreen),
                    );
                  }

                  final allDocs = snapshot.data!.docs;
                  final published = allDocs.where((doc) {
                    final data = doc.data();
                    if (data['deleted'] == true ||
                        data['isDeleted'] == true ||
                        data['status'] == 'deleted') {
                      return false;
                    }
                    return data['published'] == true ||
                        data['isPublished'] == true;
                  }).toList();

                  if (published.isEmpty) {
                    return _rankingMessageCard(
                      'No published quizzes found yet.',
                    );
                  }

                  published.sort((a, b) {
                    final aStatus =
                        a.data()['status']?.toString().toLowerCase() ?? '';
                    final bStatus =
                        b.data()['status']?.toString().toLowerCase() ?? '';
                    final aIsLive =
                        aStatus == 'active' ||
                        aStatus == 'ongoing' ||
                        aStatus == 'started' ||
                        aStatus == 'waiting';
                    final bIsLive =
                        bStatus == 'active' ||
                        bStatus == 'ongoing' ||
                        bStatus == 'started' ||
                        bStatus == 'waiting';
                    if (aIsLive && !bIsLive) return -1;
                    if (!aIsLive && bIsLive) return 1;

                    final aDate = _dateValue(
                      a.data()['updatedAt'] ?? a.data()['createdAt'],
                    );
                    final bDate = _dateValue(
                      b.data()['updatedAt'] ?? b.data()['createdAt'],
                    );
                    return bDate.compareTo(aDate);
                  });

                  QueryDocumentSnapshot<Map<String, dynamic>>? selectedSession;
                  if (_leaderboardSelectedSessionId != null) {
                    for (final doc in published) {
                      if (doc.id == _leaderboardSelectedSessionId) {
                        selectedSession = doc;
                        break;
                      }
                    }
                  }

                  selectedSession ??= published.first;

                  final sessionData = selectedSession.data();
                  final status =
                      sessionData['status']?.toString().trim().toLowerCase() ??
                      '';
                  final isLive =
                      status == 'active' ||
                      status == 'ongoing' ||
                      status == 'started';
                  final isWaiting = status == 'waiting';
                  final isFinished =
                      status == 'finished' ||
                      status == 'completed' ||
                      status == 'ended';
                  final quizCode =
                      sessionData['quizCode']?.toString().trim().isNotEmpty ==
                          true
                      ? sessionData['quizCode'].toString().trim()
                      : selectedSession.id;

                  final quizTitle =
                      sessionData['quizTitle']?.toString().trim().isNotEmpty ==
                          true
                      ? sessionData['quizTitle'].toString().trim()
                      : (sessionData['title']?.toString().trim().isNotEmpty ==
                                true
                            ? sessionData['title'].toString().trim()
                            : 'TechNoWiz Quiz');

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Dark Green Hero Header Card (matching Badges format)
                      Container(
                        width: double.infinity,
                        padding: EdgeInsets.all(mobile ? 14 : 20),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            colors: [Color(0xFF14532D), Color(0xFF16A34A)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          borderRadius: BorderRadius.circular(mobile ? 20 : 24),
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
                                Expanded(
                                  child: Row(
                                    children: [
                                      Container(
                                        padding: EdgeInsets.all(
                                          mobile ? 8 : 10,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withValues(
                                            alpha: 0.16,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                        child: Icon(
                                          Icons.emoji_events_rounded,
                                          color: Colors.white,
                                          size: mobile ? 22 : 26,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              'Live Leaderboard',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: Colors.white,
                                                fontSize: mobile ? 16 : 18,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: -0.3,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              quizTitle,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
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
                                ),
                                const SizedBox(width: 6),
                                if (isLive)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.white.withValues(
                                        alpha: 0.2,
                                      ),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: Colors.white30),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: const BoxDecoration(
                                            color: Color(0xFF4ADE80),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        const Text(
                                          'LIVE',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.5,
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                else if (isWaiting)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.white.withValues(
                                        alpha: 0.2,
                                      ),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: Colors.white30),
                                    ),
                                    child: const Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.hourglass_top_rounded,
                                          color: Colors.white,
                                          size: 12,
                                        ),
                                        SizedBox(width: 4),
                                        Text(
                                          'WAITING',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.5,
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                else if (isFinished)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.white.withValues(
                                        alpha: 0.2,
                                      ),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: Colors.white30),
                                    ),
                                    child: const Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.check_circle_rounded,
                                          color: Colors.white,
                                          size: 12,
                                        ),
                                        SizedBox(width: 4),
                                        Text(
                                          'FINISHED',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            letterSpacing: 0.5,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: mobile ? 10 : 14,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const Text(
                                          'QUIZ CODE',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: Colors.white60,
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          quizCode,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: mobile ? 11.5 : 13,
                                            fontWeight: FontWeight.w800,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Container(
                                    width: 1,
                                    height: 24,
                                    color: Colors.white24,
                                  ),
                                  Expanded(
                                    child: Padding(
                                      padding: EdgeInsets.symmetric(
                                        horizontal: mobile ? 6 : 10,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          const Text(
                                            'STATUS',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: Colors.white60,
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            isLive
                                                ? 'Active'
                                                : (isWaiting
                                                      ? 'Waiting'
                                                      : 'Final Results'),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: Colors.white,
                                              fontSize: mobile ? 11.5 : 13,
                                              fontWeight: FontWeight.w800,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  Container(
                                    width: 1,
                                    height: 24,
                                    color: Colors.white24,
                                  ),
                                  Expanded(
                                    child: Padding(
                                      padding: EdgeInsets.only(
                                        left: mobile ? 6 : 10,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          const Text(
                                            'ACTIVE FILTER',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: Colors.white60,
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            _leaderboardSelectedLevel == null
                                                ? 'Overall'
                                                : 'Level $_leaderboardSelectedLevel',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: const Color(0xFF86EFAC),
                                              fontSize: mobile ? 11.5 : 13,
                                              fontWeight: FontWeight.w900,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),

                      // 1. QUIZ HISTORY SELECTOR (History dropdown at top)
                      _buildLeaderboardQuizHistoryPicker(
                        publishedSessions: published,
                        selectedSession: selectedSession,
                      ),
                      const SizedBox(height: 14),

                      // 2. LEVEL SELECTOR TABS (Overall, Level 1, Level 2, Level 3)
                      _buildLeaderboardLevelSelectorBar(selectedSession),
                      const SizedBox(height: 16),

                      // 3. REAL-TIME LIVE TABLE
                      _buildLiveLeaderboardTable(
                        session: selectedSession,
                        quizCode: quizCode,
                        isLive: isLive,
                        isWaiting: isWaiting,
                        isFinished: isFinished,
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 25),
              const Center(
                child: Text(
                  'TechNoWiz • Leaderboard',
                  style: TextStyle(color: Colors.black26, fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _desktopSidebar([BuildContext? sidebarContext]) {
    final actionContext = sidebarContext ?? context;
    final user = FirebaseAuth.instance.currentUser;
    final name = profileData['name']?.toString().trim().isNotEmpty == true
        ? profileData['name'].toString()
        : user?.displayName?.trim().isNotEmpty == true
        ? user!.displayName!
        : 'Contestant';

    final role = getParticipationType();

    return Container(
      width: 238,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFFF0FFF4), Color(0xFFE5F9EB), Color(0xFFD8F5E1)],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 22, 18, 24),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [primaryGreen, darkGreen],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: const Icon(
                      Icons.school_rounded,
                      color: Colors.white,
                      size: 23,
                    ),
                  ),
                  const SizedBox(width: 11),
                  const Text(
                    'TechNoWiz',
                    style: TextStyle(
                      color: darkGreen,
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.4,
                    ),
                  ),
                ],
              ),
            ),

            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'CONTESTANT',
                  style: TextStyle(
                    color: Color(0x8C14532D),
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.4,
                  ),
                ),
              ),
            ),

            const SizedBox(height: 8),

            _sidebarItem(
              icon: Icons.dashboard_rounded,
              title: 'Dashboard',
              active: !_showLeaderboard && !_showBadges && !_showHistory,
              onTap: () => _openDashboard(actionContext),
            ),
            _sidebarItem(
              icon: Icons.leaderboard_rounded,
              title: 'Leaderboard',
              active: _showLeaderboard,
              onTap: () => _openLeaderboard(actionContext),
            ),
            _sidebarItem(
              icon: Icons.workspace_premium_rounded,
              title: 'Badges',
              active: _showBadges,
              onTap: () => _openBadges(actionContext),
            ),
            _sidebarItem(
              icon: Icons.history_rounded,
              title: 'History',
              active: _showHistory,
              onTap: () => _openHistory(actionContext),
            ),
            const Spacer(),

            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 18),
              child: Material(
                color: Colors.white.withValues(alpha: 0.82),
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => showProfileDrawer(actionContext),
                  child: Padding(
                    padding: const EdgeInsets.all(11),
                    child: Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: const Color(0xFFD0F4DA),
                            image: profileImageProvider == null
                                ? null
                                : DecorationImage(
                                    image: profileImageProvider!,
                                    fit: BoxFit.cover,
                                  ),
                          ),
                          child: profileImageProvider == null
                              ? const Icon(
                                  Icons.person_rounded,
                                  color: Colors.white,
                                )
                              : null,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: darkGreen,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                role,
                                style: const TextStyle(
                                  color: Color(0xA614532D),
                                  fontSize: 10,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const Icon(
                          Icons.chevron_right_rounded,
                          color: Color(0x8C14532D),
                          size: 19,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mobileHeader() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 600;
        final iconBox = compact ? 38.0 : 42.0;
        final logoSize = compact ? 22.0 : 25.0;
        final titleSize = compact ? 20.0 : 20.0;

        return Row(
          children: [
            Container(
              width: iconBox,
              height: iconBox,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [primaryGreen, darkGreen],
                ),
                borderRadius: BorderRadius.circular(compact ? 11 : 12),
              ),
              child: Icon(
                Icons.school_rounded,
                color: Colors.white,
                size: logoSize,
              ),
            ),
            SizedBox(width: compact ? 10 : 12),
            Expanded(
              child: Text(
                'TechNoWiz',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: darkGreen,
                  fontSize: titleSize,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _welcomeHero() {
    final user = FirebaseAuth.instance.currentUser;

    final participation = getParticipationType();
    final teamMembers = getTeamMembers();

    final personalName =
        profileData['name']?.toString().trim().isNotEmpty == true
        ? profileData['name'].toString().trim()
        : user?.displayName?.trim().isNotEmpty == true
        ? user!.displayName!.trim()
        : 'Contestant';

    final teamName =
        profileData['teamName']?.toString().trim().isNotEmpty == true
        ? profileData['teamName'].toString().trim()
        : 'Team';

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final compact = width < 600;
        final horizontalPadding = compact ? 16.0 : 26.0;
        final verticalPadding = compact ? 16.0 : 24.0;
        final titleSize = compact ? 20.0 : 25.0;
        final memberSize = compact ? 11.0 : 12.5;

        return Container(
          width: double.infinity,
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: verticalPadding,
          ),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF093E22), Color(0xFF14532D), Color(0xFF15803D)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(compact ? 20 : 24),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.16),
              width: 1.2,
            ),
            boxShadow: const [
              BoxShadow(
                color: Color(0x3514532D),
                blurRadius: 18,
                offset: Offset(0, 7),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TechArenaBadge(
                label: participation == 'Team'
                    ? 'TECHNOWIZ • TEAM ARENA'
                    : 'TECHNOWIZ • CONTESTANT PORTAL',
                icon: participation == 'Team'
                    ? Icons.groups_rounded
                    : Icons.sports_esports_rounded,
                darkTheme: true,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Text(
                    () {
                      final rawCount = profileData['loginCount'];
                      final int? count = rawCount is num
                          ? rawCount.toInt()
                          : int.tryParse(rawCount?.toString() ?? '');
                      return (count != null && count <= 1)
                          ? 'WELCOME,'
                          : 'WELCOME BACK,';
                    }(),
                    style: const TextStyle(
                      color: Color(0xFFA7F3D0),
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.2,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(
                      color: Color(0xFF4ADE80),
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (participation == 'Team') ...[
                Text(
                  teamName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: titleSize,
                    fontWeight: FontWeight.w900,
                    height: 1.2,
                    letterSpacing: -0.3,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'Team Roster (${teamMembers.length})',
                  style: TextStyle(
                    color: const Color(0xFFD1FAE5),
                    fontSize: memberSize,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                if (teamMembers.isEmpty)
                  Text(
                    'No team members registered yet',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.7),
                      fontSize: memberSize,
                    ),
                  )
                else
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: teamMembers
                        .map(
                          (member) => Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.22),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.person_rounded,
                                  size: 11.5,
                                  color: Color(0xFFA7F3D0),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  member,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: memberSize,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                        .toList(),
                  ),
              ] else ...[
                Text(
                  personalName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: titleSize,
                    fontWeight: FontWeight.w900,
                    height: 1.2,
                    letterSpacing: -0.3,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _dashboardContent({required bool mobile}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final compact = width < 600;

        // Keep Dashboard spacing consistent with the Leaderboard.
        final horizontalPadding = compact ? 18.0 : 30.0;
        final topPadding = compact ? 20.0 : 28.0;
        final bottomPadding = 35.0;

        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            topPadding,
            horizontalPadding,
            bottomPadding,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1100),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (mobile) ...[_mobileHeader(), const SizedBox(height: 20)],
                  _welcomeHero(),
                  const SizedBox(height: 18),
                  publishedQuizSection(mobile: mobile),
                  const SizedBox(height: 25),
                  const Center(
                    child: Text(
                      'TechNoWiz • Contestant Dashboard',
                      style: TextStyle(color: Colors.black26, fontSize: 11),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // =========================================================
  // BUILD
  // =========================================================

  int get _selectedBottomNavigationIndex {
    if (_showLeaderboard) return 1;
    if (_showBadges) return 2;
    if (_showHistory) return 3;
    return 0;
  }

  Widget _buildContestantBottomNavigation() {
    final items = <({IconData icon, String label, int index})>[
      (icon: Icons.dashboard_rounded, label: 'Dashboard', index: 0),
      (icon: Icons.bar_chart_rounded, label: 'Leaderboard', index: 1),
      (icon: Icons.workspace_premium_rounded, label: 'Badges', index: 2),
      (icon: Icons.history_rounded, label: 'History', index: 3),
      (icon: Icons.person_rounded, label: 'Profile', index: 4),
    ];

    return SafeArea(
      top: false,
      child: Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          border: Border(top: BorderSide(color: softBorder)),
          boxShadow: [
            BoxShadow(
              color: Color(0x10000000),
              blurRadius: 10,
              offset: Offset(0, -3),
            ),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(5, 7, 5, 4),
        child: Row(
          children: items.map((item) {
            final selected = item.index == _selectedBottomNavigationIndex;
            return Expanded(
              child: InkWell(
                mouseCursor: SystemMouseCursors.click,
                borderRadius: BorderRadius.circular(13),
                hoverColor: lightGreen,
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
                splashFactory: NoSplash.splashFactory,
                onTap: () {
                  switch (item.index) {
                    case 0:
                      _openDashboard();
                      break;
                    case 1:
                      _openLeaderboard();
                      break;
                    case 2:
                      _openBadges();
                      break;
                    case 3:
                      _openHistory();
                      break;
                    case 4:
                      showProfileDrawer(context);
                      break;
                  }
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: selected ? lightGreen : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        item.icon,
                        size: 22,
                        color: selected
                            ? primaryGreen
                            : const Color(0xFF64816D),
                      ),
                      const SizedBox(height: 3),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: selected
                                ? primaryGreen
                                : const Color(0xFF64816D),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: backgroundColor,
      bottomNavigationBar: MediaQuery.of(context).size.width < 900
          ? _buildContestantBottomNavigation()
          : null,
      body: TechCircuitBackground(
        child: SafeArea(
          bottom: false,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final desktop = constraints.maxWidth >= 900;

              if (desktop) {
                return Row(
                  children: [
                    _desktopSidebar(),
                    Expanded(
                      child: IndexedStack(
                        index: _selectedBottomNavigationIndex,
                        children: [
                          _dashboardContent(mobile: false),
                          _leaderboardContent(mobile: false),
                          _badgesContent(mobile: false),
                          const ContestantHistoryScreen(mobile: false),
                        ],
                      ),
                    ),
                  ],
                );
              }

              return IndexedStack(
                index: _selectedBottomNavigationIndex,
                children: [
                  _dashboardContent(mobile: true),
                  _leaderboardContent(mobile: true),
                  _badgesContent(mobile: true),
                  ContestantHistoryScreen(
                    mobile: true,
                    mobileHeader: _mobileHeader(),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  // =========================================================
  // RESULT QUIZ PICKER
  // =========================================================

  void showResultQuizPicker(BuildContext context) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: StreamBuilder<QuerySnapshot>(
            stream: FirebaseFirestore.instance
                .collection('quiz_sessions')
                .orderBy('createdAt', descending: true)
                .limit(10)
                .snapshots(),
            builder: (context, snapshot) {
              if (!snapshot.hasData) {
                return const SizedBox(
                  height: 220,
                  child: Center(
                    child: CircularProgressIndicator(color: primaryGreen),
                  ),
                );
              }

              final quizzes = snapshot.data!.docs.where((doc) {
                final data = doc.data();
                if (data is Map) {
                  return data['deleted'] != true &&
                      data['isDeleted'] != true &&
                      data['status'] != 'deleted';
                }
                return true;
              }).toList();

              if (quizzes.isEmpty) {
                return const SizedBox(
                  height: 220,
                  child: Center(child: Text("No quiz results available.")),
                );
              }

              return Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      "Select Quiz",
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                        color: darkGreen,
                      ),
                    ),

                    const SizedBox(height: 15),

                    ...quizzes.map((quiz) {
                      final data = quiz.data() as Map<String, dynamic>;

                      final code = data['quizCode']?.toString() ?? quiz.id;

                      final title =
                          data['title']?.toString() ?? "TechNoWiz Quiz";

                      return ListTile(
                        leading: const CircleAvatar(
                          backgroundColor: lightGreen,
                          child: Icon(
                            Icons.emoji_events_rounded,
                            color: primaryGreen,
                          ),
                        ),
                        title: Text(
                          title,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        subtitle: Text("Code: $code"),
                        trailing: const Icon(
                          Icons.arrow_forward_ios_rounded,
                          size: 17,
                        ),
                        onTap: () {
                          Navigator.pop(sheetContext);

                          openPage(context, MyScoreScreen(quizCode: code));
                        },
                      );
                    }),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  // =========================================================
  // INIT
  // =========================================================

  @override
  void initState() {
    super.initState();
    QuizScreenLockService.instance.stopLock(force: true);
    UserPresenceService.instance.setOnline();
    if (widget.initialPage != null) {
      _applyTabSelection(widget.initialPage!);
    }
    loadProfile();
    _restoreLastPage();
    _restoreCurrentLeaderboardSession();
    _startPublishedWinnersListener();
  }

  @override
  void dispose() {
    _publishedWinnersSub?.cancel();
    super.dispose();
  }
}

class _LeaderboardSwipeableScrollBehavior extends MaterialScrollBehavior {
  const _LeaderboardSwipeableScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
  };
}

class _PodiumTierData {
  final int rank;
  final int score;
  final List<Map<String, dynamic>> entries;
  final bool isTied;

  const _PodiumTierData({
    required this.rank,
    required this.score,
    required this.entries,
    required this.isTied,
  });
}

class _LeaderboardProcessedData {
  final List<_PodiumTierData> tiers;
  final List<Map<String, dynamic>> tableRows;

  const _LeaderboardProcessedData({
    required this.tiers,
    required this.tableRows,
  });
}
