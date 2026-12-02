import 'package:shared_preferences/shared_preferences.dart';

class NavigationPersistence {
  static const String roleKey = 'technowiz_current_role';
  static const String pageKey = 'technowiz_current_page';
  static const String quizCodeKey = 'technowiz_current_quiz_code';
  static const String levelKey = 'technowiz_current_level';

  static Future<void> save({
    required String role,
    required String page,
    String? quizCode,
    int? level,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(roleKey, role);
    await prefs.setString(pageKey, page);

    if (quizCode != null && quizCode.trim().isNotEmpty) {
      await prefs.setString(quizCodeKey, quizCode);
    } else {
      await prefs.remove(quizCodeKey);
    }

    if (level != null) {
      await prefs.setInt(levelKey, level);
    } else {
      await prefs.remove(levelKey);
    }
  }

  static Future<String?> getRole() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(roleKey);
  }

  static Future<String?> getPage() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(pageKey);
  }

  static Future<String?> getQuizCode() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(quizCodeKey);
  }

  static Future<int?> getLevel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(levelKey);
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(roleKey);
    await prefs.remove(pageKey);
    await prefs.remove(quizCodeKey);
    await prefs.remove(levelKey);
  }
}

/// Centralized navigation state persistence for all Admin screens and sub-screens.
/// Ensures that when the browser is refreshed or reloaded, the exact Admin page
/// is restored seamlessly without dropping back to the dashboard.
class AdminNavPersistence {
  static const String lastPageKey = 'technowiz_admin_last_page';
  static const String detailQuizCodeKey = 'technowiz_admin_detail_quiz_code';
  static const String detailSelectedLevelKey = 'technowiz_admin_detail_selected_level';
  static const String historyQuizCodeKey = 'technowiz_admin_history_quiz_code';
  static const String historyQuizTitleKey = 'technowiz_admin_history_quiz_title';
  static const String historyQuizDateKey = 'technowiz_admin_history_quiz_date';
  static const String historyDocIdKey = 'technowiz_admin_history_doc_id';
  static const String editQuestionIdKey = 'technowiz_admin_edit_question_id';
  static const String leaderboardQuizCodeKey = 'technowiz_admin_leaderboard_quiz_code';
  static const String leaderboardLevelKey = 'technowiz_admin_leaderboard_level';
  static const String leaderboardShowHistoryKey = 'technowiz_admin_leaderboard_show_history';
  static const String reportTabKey = 'technowiz_admin_report_tab';
  static const String reportQuizCodeKey = 'technowiz_admin_report_quiz_code';
  static const String manageUsersFilterKey = 'technowiz_admin_manage_users_filter';
  static const String questionListFilterKey = 'technowiz_admin_question_list_filter';
  static const String quizSessionsFilterKey = 'technowiz_admin_quiz_sessions_filter';

  /// Saves the current Admin page and any optional contextual identifiers.
  static Future<void> savePage(
    String pageKey, {
    String? detailQuizCode,
    String? detailSelectedLevel,
    String? historyQuizCode,
    String? historyQuizTitle,
    String? historyQuizDate,
    String? historyDocId,
    String? editQuestionId,
    String? leaderboardQuizCode,
    String? leaderboardLevel,
    bool? leaderboardShowHistory,
    String? reportTab,
    String? reportQuizCode,
    String? manageUsersFilter,
    String? questionListFilter,
    String? quizSessionsFilter,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(lastPageKey, pageKey);

      if (detailQuizCode != null && detailQuizCode.isNotEmpty) {
        await prefs.setString(detailQuizCodeKey, detailQuizCode);
      } else if (pageKey != 'quiz_session_detail') {
        await prefs.remove(detailQuizCodeKey);
        await prefs.remove(detailSelectedLevelKey);
      }

      if (detailSelectedLevel != null && detailSelectedLevel.isNotEmpty) {
        await prefs.setString(detailSelectedLevelKey, detailSelectedLevel);
      }

      if (historyQuizCode != null && historyQuizCode.isNotEmpty) {
        await prefs.setString(historyQuizCodeKey, historyQuizCode);
      }
      if (historyQuizTitle != null) {
        await prefs.setString(historyQuizTitleKey, historyQuizTitle);
      }
      if (historyQuizDate != null) {
        await prefs.setString(historyQuizDateKey, historyQuizDate);
      }
      if (historyDocId != null && historyDocId.isNotEmpty) {
        await prefs.setString(historyDocIdKey, historyDocId);
      }
      if (editQuestionId != null && editQuestionId.isNotEmpty) {
        await prefs.setString(editQuestionIdKey, editQuestionId);
      }
      if (leaderboardQuizCode != null && leaderboardQuizCode.isNotEmpty) {
        await prefs.setString(leaderboardQuizCodeKey, leaderboardQuizCode);
      }
      if (leaderboardLevel != null && leaderboardLevel.isNotEmpty) {
        await prefs.setString(leaderboardLevelKey, leaderboardLevel);
      }
      if (leaderboardShowHistory != null) {
        await prefs.setBool(leaderboardShowHistoryKey, leaderboardShowHistory);
      } else if (pageKey == 'leaderboard') {
        await prefs.setBool(leaderboardShowHistoryKey, false);
      }
      if (reportTab != null && reportTab.isNotEmpty) {
        await prefs.setString(reportTabKey, reportTab);
      }
      if (reportQuizCode != null && reportQuizCode.isNotEmpty) {
        await prefs.setString(reportQuizCodeKey, reportQuizCode);
      }
      if (manageUsersFilter != null && manageUsersFilter.isNotEmpty) {
        await prefs.setString(manageUsersFilterKey, manageUsersFilter);
      }
      if (questionListFilter != null && questionListFilter.isNotEmpty) {
        await prefs.setString(questionListFilterKey, questionListFilter);
      }
      if (quizSessionsFilter != null && quizSessionsFilter.isNotEmpty) {
        await prefs.setString(quizSessionsFilterKey, quizSessionsFilter);
      }
    } catch (_) {
      // SharedPreferences failures should not crash the UI
    }
  }

  /// Retrieves any saved Admin navigation string preference cleanly.
  static Future<String?> getString(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final value = prefs.getString(key);
      return (value == null || value.trim().isEmpty) ? null : value.trim();
    } catch (_) {
      return null;
    }
  }

  /// Retrieves the last recorded Admin page key.
  static Future<String?> getPage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final page = prefs.getString(lastPageKey);
      return (page == null || page.trim().isEmpty) ? null : page.trim();
    } catch (_) {
      return null;
    }
  }

  /// Completely clears all Admin navigation state (used during logout).
  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(lastPageKey);
      await prefs.remove(detailQuizCodeKey);
      await prefs.remove(detailSelectedLevelKey);
      await prefs.remove(historyQuizCodeKey);
      await prefs.remove(historyQuizTitleKey);
      await prefs.remove(historyQuizDateKey);
      await prefs.remove(historyDocIdKey);
      await prefs.remove(editQuestionIdKey);
      await prefs.remove(leaderboardQuizCodeKey);
      await prefs.remove(leaderboardLevelKey);
      await prefs.remove(leaderboardShowHistoryKey);
      await prefs.remove(reportTabKey);
      await prefs.remove(reportQuizCodeKey);
      await prefs.remove(manageUsersFilterKey);
      await prefs.remove(questionListFilterKey);
      await prefs.remove(quizSessionsFilterKey);
    } catch (_) {}
    await AuthNavPersistence.clearSession();
  }

  static Future<void> clearAll() => clear();
}

/// Centralized navigation state persistence for all Competitor screens and tabs.
/// Ensures that when the browser is refreshed or reloaded, the exact Competitor
/// tab or sub-screen is restored seamlessly without jumping back to Dashboard.
class CompetitorNavPersistence {
  static const String lastPageKey = 'contestant_last_page';
  static const String quizCodeKey = 'contestant_current_quiz_code';
  static const String quizTitleKey = 'contestant_current_quiz_title';
  static const String quizLevelKey = 'contestant_current_quiz_level';
  static const String currentLeaderboardSessionKey =
      'contestant_current_leaderboard_session';
  static const String pageBeforeProfileKey = 'contestant_page_before_profile';
  static const String leaderboardSelectedSessionKey =
      'contestant_leaderboard_selected_session';
  static const String leaderboardSelectedLevelKey =
      'contestant_leaderboard_selected_level';
  static const String badgesCategoryKey = 'contestant_badges_category';
  static const String historyScoreFilterKey = 'contestant_history_score_filter';
  static const String historyScoreLevelKey = 'contestant_history_score_level';
  static const String historyScoreQuizKey = 'contestant_history_score_quiz';
  static const String tallyFromTieBreakerEndKey =
      'contestant_tally_from_tie_breaker_end';
  static const String tallyFromDashboardKey = 'contestant_tally_from_dashboard';
  static const String tallyShowBackButtonKey =
      'contestant_tally_show_back_button';

  /// Saves the current Competitor page and any optional quiz parameters.
  static Future<void> savePage(
    String pageKey, {
    String? quizCode,
    String? quizTitle,
    int? level,
    bool clearQuiz = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      await prefs.setString(lastPageKey, pageKey);
      if (clearQuiz) {
        await prefs.remove(quizCodeKey);
        await prefs.remove(quizTitleKey);
        await prefs.remove(quizLevelKey);
        await prefs.remove(tallyFromTieBreakerEndKey);
        await prefs.remove(tallyFromDashboardKey);
        await prefs.remove(tallyShowBackButtonKey);
      } else {
        if (quizCode != null && quizCode.isNotEmpty) {
          await prefs.setString(quizCodeKey, quizCode);
        }
        if (quizTitle != null && quizTitle.isNotEmpty) {
          await prefs.setString(quizTitleKey, quizTitle);
        }
        if (level != null) {
          await prefs.setInt(quizLevelKey, level);
        }
      }
    } catch (_) {}
  }

  /// Saves Overall Tally route flags so browser refresh restores the exact view.
  static Future<void> saveOverallTally({
    required String quizCode,
    int? currentLevel,
    bool fromTieBreakerEnd = false,
    bool fromDashboard = false,
    bool showBackButton = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(lastPageKey, 'overall_tally');
      if (quizCode.trim().isNotEmpty) {
        await prefs.setString(quizCodeKey, quizCode.trim());
      }
      if (currentLevel != null) {
        await prefs.setInt(quizLevelKey, currentLevel);
      } else {
        await prefs.remove(quizLevelKey);
      }
      await prefs.setBool(tallyFromTieBreakerEndKey, fromTieBreakerEnd);
      await prefs.setBool(tallyFromDashboardKey, fromDashboard);
      await prefs.setBool(tallyShowBackButtonKey, showBackButton);
    } catch (_) {}
  }

  static Future<void> saveProfileReturnPage(String page) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(pageBeforeProfileKey, page);
    } catch (_) {}
  }

  static Future<void> saveLeaderboardSelection({
    String? sessionId,
    int? level,
    bool clearLevel = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (sessionId != null && sessionId.trim().isNotEmpty) {
        await prefs.setString(leaderboardSelectedSessionKey, sessionId.trim());
      }
      if (clearLevel || level == null) {
        await prefs.remove(leaderboardSelectedLevelKey);
      } else {
        await prefs.setInt(leaderboardSelectedLevelKey, level);
      }
    } catch (_) {}
  }

  static Future<void> saveBadgesCategory(String category) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(badgesCategoryKey, category);
    } catch (_) {}
  }

  static Future<void> saveHistoryScoreFilters({
    required String quizCode,
    required String filter,
    int? selectedLevel,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(historyScoreQuizKey, quizCode.trim());
      await prefs.setString(historyScoreFilterKey, filter);
      if (selectedLevel != null) {
        await prefs.setInt(historyScoreLevelKey, selectedLevel);
      } else {
        await prefs.remove(historyScoreLevelKey);
      }
    } catch (_) {}
  }

  static Future<String?> getString(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final val = prefs.getString(key);
      return (val == null || val.trim().isEmpty) ? null : val.trim();
    } catch (_) {
      return null;
    }
  }

  static Future<int?> getInt(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getInt(key);
    } catch (_) {
      return null;
    }
  }

  /// Clears quiz-specific parameters while leaving the current page intact.
  static Future<void> clearQuizParams() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(quizCodeKey);
      await prefs.remove(quizTitleKey);
      await prefs.remove(quizLevelKey);
      await prefs.remove(tallyFromTieBreakerEndKey);
      await prefs.remove(tallyFromDashboardKey);
      await prefs.remove(tallyShowBackButtonKey);
    } catch (_) {}
  }

  /// Retrieves the last recorded Competitor page key.
  static Future<String?> getPage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getString(lastPageKey);
    } catch (_) {
      return null;
    }
  }

  /// Completely clears all Competitor navigation state (used during logout).
  static Future<void> clearAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(lastPageKey);
      await prefs.remove(quizCodeKey);
      await prefs.remove(quizTitleKey);
      await prefs.remove(quizLevelKey);
      await prefs.remove(currentLeaderboardSessionKey);
      await prefs.remove(pageBeforeProfileKey);
      await prefs.remove(leaderboardSelectedSessionKey);
      await prefs.remove(leaderboardSelectedLevelKey);
      await prefs.remove(badgesCategoryKey);
      await prefs.remove(historyScoreFilterKey);
      await prefs.remove(historyScoreLevelKey);
      await prefs.remove(historyScoreQuizKey);
      await prefs.remove(tallyFromTieBreakerEndKey);
      await prefs.remove(tallyFromDashboardKey);
      await prefs.remove(tallyShowBackButtonKey);
    } catch (_) {}
    await AuthNavPersistence.clearSession();
  }
}

/// Centralized navigation state persistence for all Quiz Master screens and tabs.
/// Ensures that when the browser is refreshed or reloaded, the exact Quiz Master
/// screen is restored seamlessly without jumping back to Dashboard or another quiz.
class QuizMasterNavPersistence {
  static const String lastPageKey = 'technowiz_quizmaster_last_page';
  static const String quizCodeKey = 'technowiz_quizmaster_current_quiz_code';
  static const String resultModeKey = 'technowiz_quizmaster_result_mode';
  static const String leaderboardLevelKey =
      'technowiz_quizmaster_leaderboard_level';
  static const String leaderboardShowHistoryKey =
      'technowiz_quizmaster_leaderboard_show_history';
  static const String participantsShowHistoryKey =
      'technowiz_quizmaster_participants_show_history';
  static const String rankingLevelKey = 'technowiz_quizmaster_ranking_level';
  static const String rankingIsFinalKey =
      'technowiz_quizmaster_ranking_is_final';
  static const String readinessLevelKey =
      'technowiz_quizmaster_readiness_level';
  static const String readinessIsTieBreakerKey =
      'technowiz_quizmaster_readiness_is_tie_breaker';
  static const String readinessTieBreakerForKey =
      'technowiz_quizmaster_readiness_tie_breaker_for';
  static const String controlIsTieBreakerKey =
      'technowiz_quizmaster_control_is_tie_breaker';
  static const String submittedQuestionIndexKey =
      'technowiz_quizmaster_submitted_question_index';

  /// Saves the current Quiz Master page and any optional contextual identifiers.
  static Future<void> savePage(
    String pageKey, {
    String? quizCode,
    String? resultMode,
    String? leaderboardLevel,
    bool? leaderboardShowHistory,
    bool? participantsShowHistory,
    int? rankingLevel,
    bool? rankingIsFinal,
    int? readinessLevel,
    bool? readinessIsTieBreaker,
    String? readinessTieBreakerFor,
    bool? controlIsTieBreaker,
    int? submittedQuestionIndex,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(lastPageKey, pageKey);

      if (quizCode != null && quizCode.trim().isNotEmpty) {
        await prefs.setString(quizCodeKey, quizCode.trim());
      } else if (pageKey == 'dashboard') {
        await prefs.remove(quizCodeKey);
      }

      if (resultMode != null && resultMode.trim().isNotEmpty) {
        await prefs.setString(resultModeKey, resultMode.trim());
      } else if (pageKey == 'quiz_sessions' || pageKey != 'result') {
        await prefs.remove(resultModeKey);
      }

      if (leaderboardLevel != null && leaderboardLevel.isNotEmpty) {
        await prefs.setString(leaderboardLevelKey, leaderboardLevel);
      }
      if (leaderboardShowHistory != null) {
        await prefs.setBool(leaderboardShowHistoryKey, leaderboardShowHistory);
      } else if (pageKey == 'leaderboard') {
        await prefs.setBool(leaderboardShowHistoryKey, false);
      } else if (pageKey == 'leaderboard_history') {
        await prefs.setBool(leaderboardShowHistoryKey, true);
      }
      if (participantsShowHistory != null) {
        await prefs.setBool(
          participantsShowHistoryKey,
          participantsShowHistory,
        );
      } else if (pageKey == 'participants' || pageKey == 'contestant') {
        await prefs.setBool(participantsShowHistoryKey, false);
      } else if (pageKey == 'participants_history') {
        await prefs.setBool(participantsShowHistoryKey, true);
      }
      if (rankingLevel != null) {
        await prefs.setInt(rankingLevelKey, rankingLevel);
      }
      if (rankingIsFinal != null) {
        await prefs.setBool(rankingIsFinalKey, rankingIsFinal);
      }
      if (readinessLevel != null) {
        await prefs.setInt(readinessLevelKey, readinessLevel);
      }
      if (readinessIsTieBreaker != null) {
        await prefs.setBool(readinessIsTieBreakerKey, readinessIsTieBreaker);
      } else if (pageKey == 'participant_readiness' ||
          pageKey == 'contestant_readiness') {
        await prefs.setBool(readinessIsTieBreakerKey, false);
      }
      if (readinessTieBreakerFor != null &&
          readinessTieBreakerFor.trim().isNotEmpty) {
        await prefs.setString(
          readinessTieBreakerForKey,
          readinessTieBreakerFor.trim(),
        );
      } else if (readinessIsTieBreaker == false) {
        await prefs.remove(readinessTieBreakerForKey);
      }
      if (controlIsTieBreaker != null) {
        await prefs.setBool(controlIsTieBreakerKey, controlIsTieBreaker);
      } else if (pageKey == 'quiz_control') {
        await prefs.setBool(controlIsTieBreakerKey, false);
      }
      if (submittedQuestionIndex != null) {
        await prefs.setInt(submittedQuestionIndexKey, submittedQuestionIndex);
      } else if (pageKey == 'submitted_answers') {
        await prefs.remove(submittedQuestionIndexKey);
      }
    } catch (_) {}
  }

  /// Retrieves the last recorded Quiz Master page key.
  static Future<String?> getPage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final page = prefs.getString(lastPageKey);
      return (page == null || page.trim().isEmpty) ? null : page.trim();
    } catch (_) {
      return null;
    }
  }

  /// Completely clears all Quiz Master navigation state (used during logout).
  static Future<void> clearAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(lastPageKey);
      await prefs.remove(quizCodeKey);
      await prefs.remove(resultModeKey);
      await prefs.remove(leaderboardLevelKey);
      await prefs.remove(leaderboardShowHistoryKey);
      await prefs.remove(participantsShowHistoryKey);
      await prefs.remove(rankingLevelKey);
      await prefs.remove(rankingIsFinalKey);
      await prefs.remove(readinessLevelKey);
      await prefs.remove(readinessIsTieBreakerKey);
      await prefs.remove(readinessTieBreakerForKey);
      await prefs.remove(controlIsTieBreakerKey);
      await prefs.remove(submittedQuestionIndexKey);
    } catch (_) {}
    await AuthNavPersistence.clearSession();
  }
}

/// Persists the signed-in user's UID and normalized role across browser reloads
/// and restarts so transient storage/network delays during Splash never bounce
/// an authenticated user back to LoginScreen. Cleared strictly on logout.
class AuthNavPersistence {
  static const String uidKey = 'technowiz_auth_uid';
  static const String roleKey = 'technowiz_auth_role';
  static const String unauthPageKey = 'technowiz_unauth_page';

  static Future<void> saveUnauthPage(String page) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(unauthPageKey, page);
    } catch (_) {}
  }

  static Future<String?> getUnauthPage() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getString(unauthPageKey);
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveSession({
    required String uid,
    required String role,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(uidKey, uid);
      await prefs.setString(roleKey, role);
      await prefs.setString(unauthPageKey, 'login');
    } catch (_) {}
  }

  static Future<String?> getUid() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final value = prefs.getString(uidKey)?.trim();
      return (value == null || value.isEmpty) ? null : value;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> getRole({String? forUid}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (forUid != null && prefs.getString(uidKey) != forUid) {
        return null;
      }
      final role = prefs.getString(roleKey)?.trim();
      return (role == null || role.isEmpty) ? null : role;
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(uidKey);
      await prefs.remove(roleKey);
      await prefs.setString(unauthPageKey, 'login');
    } catch (_) {}
  }
}


