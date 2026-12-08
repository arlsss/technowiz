import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'my_score_screen.dart';
import 'technowiz_theme.dart';
import '../../navigation_persistence.dart';
import '../../services/canonical_ranking_service.dart';

class QuizHistoryScoreScreen extends StatefulWidget {
  final String quizCode;
  final String? quizTitle;

  const QuizHistoryScoreScreen({
    super.key,
    required this.quizCode,
    this.quizTitle,
  });

  @override
  State<QuizHistoryScoreScreen> createState() => _QuizHistoryScoreScreenState();
}

class _QuizHistoryScoreScreenState extends State<QuizHistoryScoreScreen> {
  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color borderGreen = Color(0xFFDCEFE1);
  static const Color textDark = Color(0xFF172033);

  bool _loading = true;
  String? _error;
  int _activeTabIndex = 0; // 0 = My Score History, 1 = Final Rankings (All Contestants)
  String _filter = 'all'; // 'all', 'correct', 'wrong', 'unanswered', 'contested'
  int? _selectedLevel; // null means 'All Levels', otherwise 1, 2, 3...

  Map<String, dynamic> _sessionData = {};
  List<Map<String, dynamic>> _reviewedQuestions = [];
  int _totalScore = 0;

  StreamSubscription? _responsesSub;
  StreamSubscription? _contestRequestsSub;
  StreamSubscription? _scoreSub;
  StreamSubscription? _sessionSub;

  List<QueryDocumentSnapshot<Map<String, dynamic>>> _rawQuestions = [];
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _rawResponses = [];
  List<QueryDocumentSnapshot<Map<String, dynamic>>> _rawContests = [];
  Map<String, dynamic>? _rawScoreData;

  @override
  void initState() {
    super.initState();
    _saveCurrentState();
    _restoreSavedFilters();
    _loadQuizHistory();
  }

  Future<void> _restoreSavedFilters() async {
    final savedQuiz = await CompetitorNavPersistence.getString(
      CompetitorNavPersistence.historyScoreQuizKey,
    );
    if (savedQuiz != widget.quizCode.trim()) return;
    final savedFilter = await CompetitorNavPersistence.getString(
      CompetitorNavPersistence.historyScoreFilterKey,
    );
    final savedLevel = await CompetitorNavPersistence.getInt(
      CompetitorNavPersistence.historyScoreLevelKey,
    );
    if (!mounted) return;
    const validFilters = {'all', 'correct', 'wrong', 'unanswered', 'contested'};
    setState(() {
      if (savedFilter != null && validFilters.contains(savedFilter)) {
        _filter = savedFilter;
      }
      _selectedLevel = savedLevel;
    });
  }

  Future<void> _persistFilters() async {
    await CompetitorNavPersistence.saveHistoryScoreFilters(
      quizCode: widget.quizCode,
      filter: _filter,
      selectedLevel: _selectedLevel,
    );
  }

  @override
  void dispose() {
    _responsesSub?.cancel();
    _contestRequestsSub?.cancel();
    _scoreSub?.cancel();
    _sessionSub?.cancel();
    super.dispose();
  }

  Future<void> _saveCurrentState() async {
    await CompetitorNavPersistence.savePage(
      'quiz_history_score',
      quizCode: widget.quizCode,
      quizTitle: widget.quizTitle,
    );
  }

  Future<void> _onExitScreen() async {
    final current = await CompetitorNavPersistence.getPage();
    if (current == 'quiz_history_score') {
      await CompetitorNavPersistence.savePage(
        'my_score',
        quizCode: widget.quizCode,
      );
    }
  }

  int _parseLevel(dynamic value, {int fallback = 1}) {
    if (value is int && value == 0) return 0;
    if (value is num && value == 0) return 0;
    if (value is int && value > 0) return value;
    if (value is num && value > 0) return value.toInt();
    if (value != null) {
      final text = value.toString().trim();
      final lower = text.toLowerCase();
      if (lower.contains('tie')) return 0;
      final match = RegExp(r'\d+').firstMatch(text);
      if (match != null) {
        final parsed = int.tryParse(match.group(0)!);
        if (parsed != null && parsed > 0) return parsed;
      }
      if (lower.contains('easy')) return 1;
      if (lower.contains('moderate') || lower.contains('medium')) return 2;
      if (lower.contains('difficult') || lower.contains('hard')) return 3;
      if (lower.contains('clincher')) return 4;
    }
    return fallback;
  }

  String _getLevelTitle(int level) {
    if (level == 0) return 'Tie Breaker';
    final rawSettings = _sessionData['levelSettings'];
    if (rawSettings is Map) {
      final setting = rawSettings['Level $level'] ??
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
    final topDiff = _sessionData['level${level}Difficulty']?.toString().trim();
    if (topDiff != null && topDiff.isNotEmpty) {
      return topDiff;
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

  Color _getLevelColor(int level) {
    if (level == 0) return const Color(0xFFD97706); // Amber for Tie Breaker
    final title = _getLevelTitle(level).toLowerCase();
    if (title.contains('easy')) return const Color(0xFF16A34A); // Green
    if (title.contains('moderate') || title.contains('medium')) {
      return const Color(0xFFD97706); // Amber
    }
    if (title.contains('difficult') || title.contains('hard')) {
      return const Color(0xFFDC2626); // Red
    }
    if (title.contains('clincher')) return const Color(0xFF7C3AED); // Purple

    switch (level) {
      case 1:
        return const Color(0xFF16A34A); // Green
      case 2:
        return const Color(0xFFD97706); // Amber
      case 3:
        return const Color(0xFFDC2626); // Red
      case 4:
        return const Color(0xFF7C3AED); // Purple
      default:
        return primaryGreen;
    }
  }

  List<String> _getQuestionOptions(Map<String, dynamic> question) {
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

  String _getCorrectAnswer(Map<String, dynamic> question) {
    final rawValue = question['correctAnswer'];
    if (rawValue is List) {
      return rawValue
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .join(', ');
    }
    final rawCorrect = rawValue?.toString().trim() ?? '';
    final options = _getQuestionOptions(question);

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

  String _getQuestionType(Map<String, dynamic> question) {
    final type = question['questionType']?.toString().trim();
    if (type != null && type.isNotEmpty) {
      if (type.toLowerCase() == 'true/false' ||
          type.toLowerCase() == 'true or false') {
        return "True or False";
      }
      return type;
    }
    final rawType = question['type']?.toString().trim();
    if (rawType != null && rawType.isNotEmpty) return rawType;
    return "Multiple Choice";
  }

  int _getPointsForLevel(int level) {
    if (level == 0) return 1;
    final rawSettings = _sessionData['levelSettings'] ?? _sessionData['levels'];
    if (rawSettings is Map) {
      final target = 'level$level';
      for (final entry in rawSettings.entries) {
        final norm = entry.key
            .toString()
            .toLowerCase()
            .replaceAll(RegExp(r'[^a-z0-9]'), '');
        if ((norm == target || norm == '$level') && entry.value is Map) {
          final val = entry.value['pointsPerCorrectAnswer'] ??
              entry.value['points_per_correct_answer'] ??
              entry.value['pointsPerQuestion'] ??
              entry.value['points'];
          if (val is num && val > 0) return val.toInt();
          if (val != null) {
            final p = int.tryParse(val.toString());
            if (p != null && p > 0) return p;
          }
        }
      }
    }
    for (final key in [
      'level${level}Points',
      'level${level}PointsPerCorrectAnswer',
      'level${level}PointsPerQuestion',
      'level_${level}_points',
    ]) {
      final val = _sessionData[key];
      if (val is num && val > 0) return val.toInt();
      if (val != null) {
        final p = int.tryParse(val.toString());
        if (p != null && p > 0) return p;
      }
    }
    switch (level) {
      case 1:
        return 1;
      case 2:
        return 2;
      case 3:
        return 3;
      default:
        return level > 0 ? level : 1;
    }
  }

  String _normalizeAnswer(String input) {
    var s = input.trim().toLowerCase();
    s = s.replaceFirst(RegExp(r'^[a-d][\.\)\:\-]\s*'), '');
    s = s.replaceAll(RegExp(r'[^\w\s]'), '');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  bool _isAnswerMatch(String submitted, String accepted) {
    final subTrim = submitted.trim();
    final accTrim = accepted.trim();
    if (subTrim.isEmpty || accTrim.isEmpty) return false;

    // 1. Exact case-insensitive match
    if (subTrim.toLowerCase() == accTrim.toLowerCase()) return true;

    // 2. Normalized match
    final normSub = _normalizeAnswer(subTrim);
    final normAcc = _normalizeAnswer(accTrim);
    if (normSub == normAcc && normSub.isNotEmpty) return true;

    // 3. Option letter prefix match
    if (subTrim.length == 1 && RegExp(r'^[a-d]$', caseSensitive: false).hasMatch(subTrim)) {
      final prefix = subTrim.toLowerCase();
      if (accTrim.toLowerCase().startsWith('$prefix.') ||
          accTrim.toLowerCase().startsWith('$prefix)') ||
          accTrim.toLowerCase().startsWith('$prefix ')) {
        return true;
      }
    }
    if (accTrim.length == 1 && RegExp(r'^[a-d]$', caseSensitive: false).hasMatch(accTrim)) {
      final prefix = accTrim.toLowerCase();
      if (subTrim.toLowerCase().startsWith('$prefix.') ||
          subTrim.toLowerCase().startsWith('$prefix)') ||
          subTrim.toLowerCase().startsWith('$prefix ')) {
        return true;
      }
    }

    return false;
  }

  List<String> _getAcceptedAnswers(Map<String, dynamic> question) {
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
      if (raw.isNotEmpty) {
        accepted.add(raw);
        final norm = _normalizeAnswer(raw);
        if (norm.isNotEmpty) accepted.add(norm);
      }
    }

    addAnswer(question['correctAnswer']);
    final resolved = _getCorrectAnswer(question);
    if (resolved.isNotEmpty) addAnswer(resolved);
    addAnswer(question['correctAnswers']);
    addAnswer(question['acceptedAnswers']);
    addAnswer(question['alternateAnswers']);

    return accepted.toList();
  }

  bool _isAnswerCorrect(Map<String, dynamic> question, String submittedAnswer) {
    if (submittedAnswer.trim().isEmpty) return false;

    final type = _getQuestionType(question);

    if (type == "Identification") {
      final sub = submittedAnswer.trim();
      final rawAccepted = <String>[];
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
          rawAccepted.add(raw);
        }
      }

      addRaw(question['correctAnswers']);
      addRaw(question['acceptedAnswers']);
      addRaw(question['alternateAnswers']);
      addRaw(question['correctAnswer']);
      addRaw(question['answer']);

      if (rawAccepted.isEmpty) {
        final fallback = _getCorrectAnswer(question).trim();
        return fallback.isNotEmpty && sub == fallback;
      }
      for (final accepted in rawAccepted) {
        if (sub == accepted) {
          return true;
        }
      }
      return false;
    }

    if (type == "Fill in the Blank") {
      final singleCorrect = _getCorrectAnswer(question).trim();
      if (singleCorrect.isEmpty) return false;
      return _isAnswerMatch(submittedAnswer, singleCorrect);
    }

    if (type == "True or False") {
      final sub = submittedAnswer.trim().toLowerCase();
      final cor = _getCorrectAnswer(question).trim().toLowerCase();
      if (sub == cor) return true;
      if ((sub == "true" || sub == "t") && (cor == "true" || cor == "t")) return true;
      if ((sub == "false" || sub == "f") && (cor == "false" || cor == "f")) return true;
      return _isAnswerMatch(submittedAnswer, cor);
    }

    final acceptedList = _getAcceptedAnswers(question);
    for (final accepted in acceptedList) {
      if (_isAnswerMatch(submittedAnswer, accepted)) {
        return true;
      }
    }

    return false;
  }

  List<QueryDocumentSnapshot<Map<String, dynamic>>> _sortSessionQuestions(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    final sorted = [...docs];

    int getLevel(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
      final data = doc.data();
      final raw = data['sessionLevel'] ?? data['level'];
      if (raw is num && raw.toInt() > 0) return raw.toInt();
      final text = raw?.toString().trim().toLowerCase() ?? '';
      final match = RegExp(r'\d+').firstMatch(text);
      if (match != null) {
        final parsed = int.tryParse(match.group(0)!);
        if (parsed != null && parsed > 0) return parsed;
      }
      return 999999;
    }

    int? getOrder(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
      final raw = doc.data()['order'];
      if (raw is num) return raw.toInt();
      return int.tryParse(raw?.toString() ?? '');
    }

    DateTime? getCreatedAt(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
      final raw = doc.data()['createdAt'];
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

  Future<void> _loadQuizHistory() async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Please log in to view quiz score history.';
        });
      }
      return;
    }

    try {
      final sessionRef = FirebaseFirestore.instance
          .collection('quiz_sessions')
          .doc(widget.quizCode);

      final sessionDoc = await sessionRef.get();
      if (!sessionDoc.exists) {
        if (mounted) {
          setState(() {
            _loading = false;
            _error = 'Quiz session not found (${widget.quizCode}).';
          });
        }
        return;
      }

      _sessionData = sessionDoc.data() ?? {};

      // 1. Fetch questions and sort them
      final questionsSnap = await sessionRef.collection('questions').get();
      _rawQuestions = _sortSessionQuestions(questionsSnap.docs);

      // Cancel previous listeners if any
      await _responsesSub?.cancel();
      await _contestRequestsSub?.cancel();
      await _scoreSub?.cancel();
      await _sessionSub?.cancel();

      // 2. Real-time Responses listener
      _responsesSub = sessionRef
          .collection('answers')
          .doc(currentUser.uid)
          .collection('responses')
          .snapshots()
          .listen((snap) {
        _rawResponses = snap.docs;
        _recomputeReviewList();
      }, onError: (e) {
        debugPrint('Responses snapshot error: $e');
      });

      // 3. Real-time Contest Requests listener
      _contestRequestsSub = sessionRef
          .collection('contest_requests')
          .where('contestantUid', isEqualTo: currentUser.uid)
          .snapshots()
          .listen((snap) {
        _rawContests = snap.docs;
        _recomputeReviewList();
      }, onError: (e) {
        debugPrint('Contest requests snapshot error: $e');
      });

      // 4. Real-time Score listener
      _scoreSub = sessionRef
          .collection('scores')
          .doc(currentUser.uid)
          .snapshots()
          .listen((snap) {
        if (snap.exists) {
          _rawScoreData = snap.data();
        }
        _recomputeReviewList();
      }, onError: (e) {
        debugPrint('Score snapshot error: $e');
      });

      // 5. Real-time Session doc listener
      _sessionSub = sessionRef.snapshots().listen((snap) {
        if (snap.exists) {
          _sessionData = snap.data() ?? {};
          if (mounted) setState(() {});
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Error loading quiz history: $e';
        });
      }
    }
  }

  void _recomputeReviewList() {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) return;

    final responsesByDocId = <String, Map<String, dynamic>>{};
    final responsesByQNumber = <int, Map<String, dynamic>>{};
    final responsesByQId = <String, Map<String, dynamic>>{};
    final responsesByText = <String, Map<String, dynamic>>{};
    final tbResponsesByQId = <String, Map<String, dynamic>>{};
    final tbResponsesByIndex = <int, Map<String, dynamic>>{};
    final tbResponsesAll = <MapEntry<String, Map<String, dynamic>>>[];

    bool isTbResponse(String id, Map<String, dynamic> d) {
      if (d['isTieBreaker'] == true) return true;
      if (id.toLowerCase().startsWith('tb_')) return true;
      final lvl = (d['level'] ?? d['sessionLevel'] ?? '').toString().toLowerCase();
      return lvl == '0' || lvl.contains('tie');
    }

    for (final doc in _rawResponses) {
      final data = doc.data();
      responsesByDocId[doc.id] = data;

      if (isTbResponse(doc.id, data)) {
        tbResponsesAll.add(MapEntry(doc.id, data));
        final qId = data['questionId']?.toString().trim();
        if (qId != null && qId.isNotEmpty) tbResponsesByQId[qId] = data;
        int? qIdx = int.tryParse(data['questionIndex']?.toString() ?? '');
        if (qIdx == null) {
          final m = RegExp(r'question_(\d+)$').firstMatch(doc.id);
          if (m != null) qIdx = int.tryParse(m.group(1)!);
        }
        if (qIdx != null && qIdx >= 0) tbResponsesByIndex[qIdx] = data;
        continue;
      }

      final qNum = int.tryParse(data['questionNumber']?.toString() ?? '');
      if (qNum != null) responsesByQNumber[qNum] = data;

      final qId = data['questionId']?.toString().trim();
      if (qId != null && qId.isNotEmpty) responsesByQId[qId] = data;

      final qText = data['questionText']?.toString().trim().toLowerCase();
      if (qText != null && qText.isNotEmpty) responsesByText[qText] = data;
    }

    final contestsByQNumber = <int, Map<String, dynamic>>{};
    final contestsByQId = <String, Map<String, dynamic>>{};
    final contestsByDocId = <String, Map<String, dynamic>>{};

    for (final doc in _rawContests) {
      final data = doc.data();
      contestsByDocId[doc.id] = data;

      final qNum = int.tryParse(data['questionNumber']?.toString() ?? '');
      if (qNum != null) contestsByQNumber[qNum] = data;

      final qId = data['questionId']?.toString().trim();
      if (qId != null && qId.isNotEmpty) contestsByQId[qId] = data;
    }

    int calculatedScore = 0;
    int tbQuestionCounter = 0;
    final reviewList = <Map<String, dynamic>>[];

    for (int i = 0; i < _rawQuestions.length; i++) {
      final qDoc = _rawQuestions[i];
      final qData = qDoc.data();
      final qNumber = i + 1;
      final qDocId = qDoc.id;

      final bool isTbQuestion = qData['isTieBreaker'] == true ||
          (qData['sessionLevel'] ?? qData['level'] ?? '')
              .toString()
              .trim()
              .toLowerCase()
              .contains('tie');

      final questionText = qData['question']?.toString().trim().isNotEmpty == true
          ? qData['question'].toString().trim()
          : (qData['questionText']?.toString().trim().isNotEmpty == true
              ? qData['questionText'].toString().trim()
              : (qData['title']?.toString().trim().isNotEmpty == true
                  ? qData['title'].toString().trim()
                  : 'Question $qNumber'));

      Map<String, dynamic>? response;
      if (isTbQuestion) {
        final int tbIdx = tbQuestionCounter;
        tbQuestionCounter++;
        response = tbResponsesByQId[qDocId] ??
            responsesByDocId[qDocId] ??
            tbResponsesByIndex[tbIdx] ??
            responsesByDocId['tb_question_$tbIdx'];
        // Only display tie-breaker questions this contestant actually played.
        if (response == null) continue;
      } else {
        // Match response using multiple strategies:
        response = responsesByDocId[qDocId] ??
            responsesByQId[qDocId] ??
            responsesByDocId['question_$i'] ??
            responsesByQNumber[qNumber] ??
            responsesByText[questionText.toLowerCase()];
      }

      // Match contest request:
      final contest = contestsByQId[qDocId] ??
          contestsByQNumber[qNumber] ??
          contestsByDocId['${currentUser.uid}_question_$i'];

      final questionType = response?['questionType']?.toString().trim() ??
          _getQuestionType(qData);

      final expectedCorrect = response?['correctAnswer']?.toString().trim().isNotEmpty == true
          ? response!['correctAnswer'].toString().trim()
          : _getCorrectAnswer(qData);

      final alternateAnswers = response?['correctAnswers'] ?? qData['correctAnswers'];

      final rawSelected = response?['selectedAnswer'] ??
          response?['answer'] ??
          response?['contestantAnswer'] ??
          response?['selectedOption'] ??
          response?['value'];
      final selectedAnswer = rawSelected?.toString().trim() ?? '';

      final bool hasAnswer = selectedAnswer.isNotEmpty &&
          selectedAnswer.toLowerCase() != '(no answer / timed out)' &&
          selectedAnswer.toLowerCase() != 'no answer' &&
          selectedAnswer.toLowerCase() != 'unanswered';

      final isTimedOut = response?['timedOut'] == true || (!hasAnswer && response != null);

      final level = isTbQuestion
          ? 0
          : _parseLevel(
              response?['level'] ?? qData['level'] ?? qData['sessionLevel'],
            );

      final levelPoints = isTbQuestion ? 1 : _getPointsForLevel(level);

      final rawContestStatus = contest?['status']?.toString().toLowerCase() ??
          response?['contestStatus']?.toString().toLowerCase() ??
          (response?['answerStatus'] == 'contested' ? 'pending' : 'none');

      final String contestStatus;
      if (rawContestStatus == 'approved') {
        contestStatus = 'approved';
      } else if (rawContestStatus == 'rejected' || rawContestStatus == 'declined') {
        contestStatus = 'rejected';
      } else if (rawContestStatus == 'pending' || rawContestStatus == 'contested') {
        contestStatus = 'pending';
      } else {
        contestStatus = 'none';
      }

      final bool isContested = contestStatus != 'none' || contest != null;
      final String contestExplanation = contest?['explanation']?.toString().trim() ??
          response?['contestExplanation']?.toString().trim() ??
          '';
      final String contestComment = contest?['comment']?.toString().trim() ??
          contest?['quizmasterComment']?.toString().trim() ??
          contest?['rejectionReason']?.toString().trim() ??
          response?['contestComment']?.toString().trim() ??
          response?['quizmasterComment']?.toString().trim() ??
          response?['rejectionReason']?.toString().trim() ??
          '';

      final bool isCorrect = contestStatus == 'approved' ||
          response?['isCorrect'] == true ||
          response?['answerStatus'] == 'correct' ||
          (hasAnswer && _isAnswerCorrect(qData, selectedAnswer));

      final int points = isCorrect
          ? (isTbQuestion
                ? 1
                : (levelPoints > 0
                      ? levelPoints
                      : (int.tryParse(response?['points']?.toString() ?? '') ??
                            1)))
          : 0;

      if (isCorrect) {
        calculatedScore += points;
      }

      reviewList.add({
        'questionIndex': i,
        'questionNumber': qNumber,
        'questionId': qDocId,
        'level': level,
        'questionText': questionText,
        'questionType': questionType,
        'options': _getQuestionOptions(qData),
        'selectedAnswer': hasAnswer ? selectedAnswer : '(No Answer / Timed Out)',
        'correctAnswer': expectedCorrect,
        'alternateAnswers': alternateAnswers,
        'isCorrect': isCorrect,
        'hasAnswer': hasAnswer,
        'isTimedOut': isTimedOut,
        'points': points,
        'isContested': isContested,
        'contestStatus': contestStatus,
        'contestExplanation': contestExplanation,
        'contestComment': contestComment,
      });
    }

    final recordedScore = int.tryParse(
          (_rawScoreData?['score'] ?? _rawScoreData?['totalScore'])?.toString() ??
              '',
        ) ??
        0;
    final recordedReg = int.tryParse(_rawScoreData?['regularScore']?.toString() ?? '');
    final recordedTb = int.tryParse(
          (_rawScoreData?['tieBreakerScore'] ?? _rawScoreData?['tie_breaker_score'])
                  ?.toString() ??
              '',
        ) ??
        0;
    final int expectedFromScoreDoc = recordedReg != null
        ? (recordedReg + recordedTb)
        : (recordedScore > 0 ? recordedScore : recordedTb);
    _totalScore = calculatedScore > expectedFromScoreDoc
        ? calculatedScore
        : expectedFromScoreDoc;

    if (mounted) {
      setState(() {
        _reviewedQuestions = reviewList;
        _loading = false;
        _error = null;
      });
    }
  }

  List<int> _getUniqueLevels() {
    final set = <int>{};
    for (final q in _reviewedQuestions) {
      final lvl = q['level'] as int? ?? 1;
      set.add(lvl);
    }
    final list = set.toList()
      ..sort((a, b) {
        if (a == 0 && b != 0) return 1;
        if (b == 0 && a != 0) return -1;
        return a.compareTo(b);
      });
    return list;
  }

  Map<String, dynamic> _getLevelStats(int? level) {
    final questions = level == null
        ? _reviewedQuestions
        : _reviewedQuestions.where((q) => q['level'] == level).toList();

    final total = questions.length;
    final correct = questions.where((q) => q['isCorrect'] == true).length;
    final wrong = questions
        .where((q) => q['isCorrect'] != true && q['hasAnswer'] == true)
        .length;
    final unanswered = questions.where((q) => q['hasAnswer'] != true).length;
    final contested = questions.where((q) => q['isContested'] == true).length;
    final score = (level == null && _totalScore > 0)
        ? _totalScore
        : questions.fold<int>(
            0, (totalPoints, q) => totalPoints + (q['points'] as int));
    final accuracy = total > 0 ? ((correct / total) * 100).toStringAsFixed(0) : '0';

    return {
      'total': total,
      'correct': correct,
      'wrong': wrong,
      'unanswered': unanswered,
      'contested': contested,
      'score': score,
      'accuracy': accuracy,
      'questions': questions,
    };
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.quizTitle?.isNotEmpty == true
        ? widget.quizTitle!
        : (_sessionData['title']?.toString() ?? 'Quiz Score History');

    final uniqueLevels = _getUniqueLevels();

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
                  MaterialPageRoute(
                    builder: (_) => MyScoreScreen(quizCode: widget.quizCode),
                  ),
                );
              }
            },
          ),
          iconTheme: const IconThemeData(color: primaryGreen),
          title: const Text(
            "Quiz Results & History",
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
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 920),
              child: Column(
                children: [
                  // UNIFIED TAB SWITCHER: My Score History | Final Rankings
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: borderGreen, width: 1.2),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x0A000000),
                            blurRadius: 8,
                            offset: Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _buildUnifiedTabPill(
                              index: 0,
                              icon: Icons.assignment_turned_in_rounded,
                              label: 'My Score History',
                            ),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: _buildUnifiedTabPill(
                              index: 1,
                              icon: Icons.emoji_events_rounded,
                              label: 'Final Rankings',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Expanded(
                    child: _activeTabIndex == 1
                        ? _buildAllContestantsRankingsView(title)
                        : _loading
                            ? const Center(
                                child: CircularProgressIndicator(
                                  color: primaryGreen,
                                ),
                              )
                            : _error != null
                                ? Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: Text(
                                        _error!,
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          color: Colors.red,
                                        ),
                                      ),
                                    ),
                                  )
                                : ListView(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      8,
                                      16,
                                      28,
                                    ),
                                    children: [
                                      // SUMMARY HERO CARD (Separated per Level or Overall)
                                      _buildSummaryCard(title, uniqueLevels),

                                      const SizedBox(height: 14),

                                      // UNIFIED LEVEL & STATUS FILTER BAR
                                      // Row 1: All + Level 1 (Easy Xpts), Level 2 (...), etc.
                                      _buildLevelSelectorBar(uniqueLevels),

                                      const SizedBox(height: 8),

                                      // Row 2: Correct / Wrong / Unanswered / Contested for selected level
                                      _buildFilterChips(),

                                      const SizedBox(height: 16),

                                      // QUESTIONS CONTENT (Separated by Level Sections or Selected Level)
                                      _buildQuestionsContent(uniqueLevels),
                                    ],
                                  ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildUnifiedTabPill({
    required int index,
    required IconData icon,
    required String label,
  }) {
    final bool selected = _activeTabIndex == index;
    return GestureDetector(
      onTap: () {
        if (_activeTabIndex != index) {
          setState(() => _activeTabIndex = index);
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
        decoration: BoxDecoration(
          color: selected ? primaryGreen : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? Colors.white : const Color(0xFF475569),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : const Color(0xFF334155),
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  int _extractRankingScore(Map<String, dynamic> data) {
    final rawScore =
        data['score'] ?? data['totalScore'] ?? data['points'] ?? 0;
    if (rawScore is num) return rawScore.toInt();
    return int.tryParse(rawScore.toString()) ?? 0;
  }

  /// Unified Final Rankings tab showing all contestants in this quiz so
  /// contestants can view both their own score history and all other
  /// contestants' final standings in one screen.
  Widget _buildAllContestantsRankingsView(String quizTitle) {
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final sessionRef = FirebaseFirestore.instance
        .collection('quiz_sessions')
        .doc(widget.quizCode);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: sessionRef.collection('scores').snapshots(),
      builder: (context, scoreSnap) {
        if (scoreSnap.connectionState == ConnectionState.waiting &&
            !scoreSnap.hasData) {
          return const Center(
            child: CircularProgressIndicator(color: primaryGreen),
          );
        }

        final scoreDocs = scoreSnap.data?.docs ?? const [];
        if (scoreDocs.isEmpty) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No contestant rankings recorded yet for this quiz.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.black54, fontSize: 14),
              ),
            ),
          );
        }

        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: sessionRef.collection('join_requests').snapshots(),
          builder: (context, joinSnap) {
            final Map<String, Map<String, dynamic>> joinByUid = {
              for (final d in (joinSnap.data?.docs ?? const [])) d.id: d.data(),
            };

            final officialRanks = CanonicalRankingService.parseOfficialRanks(
              _sessionData['officialFinalRanks'] ??
                  _sessionData['officialRanks'],
            );
            final sessionHistories =
                CanonicalRankingService.parseSessionHistories(
              _sessionData['tieBreakerHistories'],
            );
            final sharedBrackets =
                CanonicalRankingService.parseSharedBrackets(
              _sessionData['sharedTieBrackets'],
            );

            final Map<String, Map<String, dynamic>> scoreByUid = {
              for (final d in scoreDocs) d.id: d.data(),
            };

            final inputs = scoreDocs.map((d) {
              final sd = d.data();
              final jd = joinByUid[d.id];
              final tbPts = int.tryParse(
                    (sd['tieBreakerScore'] ?? sd['tie_breaker_score'])
                            ?.toString() ??
                        '',
                  ) ??
                  0;
              final totalPts = _extractRankingScore(sd);
              final explicitReg =
                  int.tryParse(sd['regularScore']?.toString() ?? '');
              final regPts =
                  explicitReg ?? (totalPts - tbPts).clamp(0, totalPts);
              return CanonicalRankInput(
                uid: d.id,
                name: CanonicalRankingService.resolveDisplayName(
                  uid: d.id,
                  scoreData: sd,
                  joinData: jd,
                ),
                regularScore: regPts,
                tieBreakerScore: tbPts,
                tieBreakerHistory: sessionHistories[d.id] ??
                    CanonicalRankingService.parseHistory(
                      sd['tieBreakerHistory'],
                      fallbackTieBreakerScore: tbPts,
                      fallbackWonTieBreaker: sd['tieBreakerWon'] == true,
                    ),
                tieBreakerManualAward: sd['tieBreakerManualAward'] == true,
                isEliminated: sd['eliminated'] == true ||
                    sd['isEliminated'] == true ||
                    sd['status']?.toString().toLowerCase() == 'eliminated',
              );
            }).toList();

            final ranked = CanonicalRankingService.computeRankings(
              inputs,
              officialFinalRanks: officialRanks,
              sharedTieBrackets: sharedBrackets,
            );

            final List<Map<String, dynamic>> rows = ranked.map((r) {
              final int finalRank = officialRanks[r.uid] ?? r.rank;
              final sd = scoreByUid[r.uid] ?? const <String, dynamic>{};
              final jd = joinByUid[r.uid] ?? const <String, dynamic>{};
              final cType =
                  (sd['contestantType'] ?? jd['contestantType'] ?? '')
                      .toString()
                      .trim()
                      .toLowerCase();
              final isTeam = cType == 'team' ||
                  sd['isTeam'] == true ||
                  jd['isTeam'] == true ||
                  (sd['teamName']?.toString().trim().isNotEmpty == true) ||
                  (jd['teamName']?.toString().trim().isNotEmpty == true);
              return {
                'uid': r.uid,
                'name': r.name,
                'rank': finalRank,
                'regularScore': r.regularScore,
                'tieBreakerScore': r.tieBreakerScore,
                'isTied': r.isTied,
                'isTeam': isTeam,
              };
            }).toList()
              ..sort((a, b) {
                final cmp = (a['rank'] as int).compareTo(b['rank'] as int);
                if (cmp != 0) return cmp;
                return (b['regularScore'] as int).compareTo(
                  a['regularScore'] as int,
                );
              });

            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
              itemCount: rows.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Container(
                    margin: const EdgeInsets.only(bottom: 14),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF16A34A), Color(0xFF15803D)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(18),
                      boxShadow: [
                        BoxShadow(
                          color: primaryGreen.withValues(alpha: 0.22),
                          blurRadius: 12,
                          offset: const Offset(0, 5),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 46,
                          height: 46,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.18),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.emoji_events_rounded,
                            color: Colors.white,
                            size: 26,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'OFFICIAL FINAL RANKINGS',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.9,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                quizTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            '${rows.length} Contestants',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }

                final row = rows[index - 1];
                final String rowUid = row['uid'] as String;
                final bool isMe = rowUid == currentUid;
                final int rank = row['rank'] as int;
                final int regScore = row['regularScore'] as int;
                final int tbScore = row['tieBreakerScore'] as int;
                final bool isTeam = row['isTeam'] as bool;
                final bool isTied = row['isTied'] as bool;

                final Color rankBg = rank == 1
                    ? const Color(0xFFFEF3C7)
                    : rank == 2
                        ? const Color(0xFFF1F5F9)
                        : rank == 3
                            ? const Color(0xFFFFEDD5)
                            : const Color(0xFFECFDF5);
                final Color rankFg = rank == 1
                    ? const Color(0xFFB45309)
                    : rank == 2
                        ? const Color(0xFF475569)
                        : rank == 3
                            ? const Color(0xFFC2410C)
                            : primaryGreen;

                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: isMe ? const Color(0xFFF0FDF4) : Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: isMe ? primaryGreen : borderGreen,
                      width: isMe ? 1.8 : 1.1,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x08000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: rankBg,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '#$rank',
                          style: TextStyle(
                            color: rankFg,
                            fontSize: 14,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    row['name'] as String,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: textDark,
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                if (isMe) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: primaryGreen,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Text(
                                      'YOU',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isTeam
                                        ? const Color(0xFFFFF7ED)
                                        : const Color(0xFFF0FDF4),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: isTeam
                                          ? const Color(0xFFFED7AA)
                                          : borderGreen,
                                    ),
                                  ),
                                  child: Text(
                                    isTeam ? 'TEAM' : 'SOLO',
                                    style: TextStyle(
                                      color: isTeam
                                          ? const Color(0xFFC2410C)
                                          : primaryGreen,
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                if (isTied)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFEF3C7),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: const Text(
                                      'TIE',
                                      style: TextStyle(
                                        color: Color(0xFFB45309),
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                if (tbScore > 0)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFEF3C7),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      '+$tbScore TB',
                                      style: const TextStyle(
                                        color: Color(0xFFB45309),
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            '$regScore',
                            style: const TextStyle(
                              color: primaryGreen,
                              fontSize: 18,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          Text(
                            regScore == 1 ? 'pt' : 'pts',
                            style: const TextStyle(
                              color: Colors.black45,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  String _formatLevelPillLabel(int lvl, int score) {
    final ptsLabel = score == 1 ? '1pt' : '${score}pts';
    if (lvl == 0) {
      return 'Tie Breaker ($ptsLabel)';
    }
    final title = _getLevelTitle(lvl).trim();
    if (title.isEmpty || title.toLowerCase() == 'level $lvl') {
      return 'Level $lvl ($ptsLabel)';
    }
    return 'Level $lvl ($title $ptsLabel)';
  }

  /// Horizontal Unified Filter Pills: All + Level 1 (Easy Xpts), Level 2 (...), etc.
  Widget _buildLevelSelectorBar(List<int> uniqueLevels) {
    return ScrollConfiguration(
      behavior: const _HistorySwipeableScrollBehavior(),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.only(right: 20, top: 2, bottom: 4),
        child: Row(
          children: [
            // Unified All Pill
            _buildLevelPill(
              level: null,
              label: 'All (${_reviewedQuestions.length})',
              color: primaryGreen,
            ),
            const SizedBox(width: 8),

            // Each Level Pill: e.g. Level 1 (Easy 2pts)
            ...uniqueLevels.map((lvl) {
              final stats = _getLevelStats(lvl);
              final score = (stats['score'] as int?) ?? 0;
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: _buildLevelPill(
                  level: lvl,
                  label: _formatLevelPillLabel(lvl, score),
                  color: _getLevelColor(lvl),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _buildLevelPill({
    required int? level,
    required String label,
    required Color color,
  }) {
    final isSelected = _selectedLevel == level;

    return GestureDetector(
      onTap: () {
        setState(() {
          _selectedLevel = level;
          _filter = 'all';
        });
        _persistFilters();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? color : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? color : borderGreen,
            width: 1.5,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: color.withValues(alpha: 0.3),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ]
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.03),
                    blurRadius: 4,
                    offset: const Offset(0, 2),
                  ),
                ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isSelected)
              const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(Icons.check_circle_rounded, color: Colors.white, size: 14),
              ),
            Text(
              label,
              style: TextStyle(
                color: isSelected ? Colors.white : textDark,
                fontSize: 12.5,
                fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Summary Hero Card (Shows Level Stats if level selected, or overall stats + per-level pills)
  Widget _buildSummaryCard(String title, List<int> uniqueLevels) {
    final isSingleLevel = _selectedLevel != null;
    final currentStats = _getLevelStats(_selectedLevel);
    final cardColor = isSingleLevel ? _getLevelColor(_selectedLevel!) : primaryGreen;

    final cardTitle = isSingleLevel
        ? _getLevelTitle(_selectedLevel!)
        : title;

    final cardSubtitle = isSingleLevel
        ? 'Quiz: $title • Code: ${widget.quizCode} • Accuracy: ${currentStats['accuracy']}%'
        : 'Code: ${widget.quizCode} • Accuracy: ${currentStats['accuracy']}%';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isSingleLevel
              ? [
                  cardColor.withValues(alpha: 0.9),
                  cardColor,
                ]
              : [
                  const Color(0xFF064E25),
                  const Color(0xFF07883D),
                ],
        ),
        borderRadius: BorderRadius.circular(22),
        boxShadow: [
          BoxShadow(
            color: cardColor.withValues(alpha: 0.24),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // HEADER ROW
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  isSingleLevel
                      ? Icons.flag_rounded
                      : Icons.assignment_turned_in_rounded,
                  color: Colors.white,
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      cardTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.4,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      cardSubtitle,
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
              if (isSingleLevel) ...[
                const SizedBox(width: 8),
                Flexible(
                  flex: 0,
                  child: GestureDetector(
                    onTap: () {
                      setState(() {
                        _selectedLevel = null;
                      });
                      _persistFilters();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white30),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.close_rounded, color: Colors.white, size: 14),
                          SizedBox(width: 4),
                          Text(
                            'View All',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),

          const SizedBox(height: 18),

          // STATS ROW: CORRECT • WRONG • UNANSWERED • SCORE
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.white24),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _buildSummaryStat(
                        icon: Icons.check_circle_rounded,
                        iconColor: Colors.greenAccent.shade400,
                        value: '${currentStats['correct']}',
                        label: isSingleLevel ? 'Level Correct' : 'Correct',
                      ),
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: 34,
                  color: Colors.white24,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _buildSummaryStat(
                        icon: Icons.cancel_rounded,
                        iconColor: Colors.redAccent.shade100,
                        value: '${currentStats['wrong']}',
                        label: isSingleLevel ? 'Level Wrong' : 'Wrong',
                      ),
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: 34,
                  color: Colors.white24,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _buildSummaryStat(
                        icon: Icons.hourglass_empty_rounded,
                        iconColor: Colors.amberAccent.shade100,
                        value: '${currentStats['unanswered']}',
                        label: 'Unanswered',
                      ),
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: 34,
                  color: Colors.white24,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _buildSummaryStat(
                        icon: Icons.stars_rounded,
                        iconColor: Colors.amberAccent.shade400,
                        value: '${currentStats['score']} pts',
                        label: isSingleLevel ? 'Level Score' : 'Final Score',
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // CONTEST SUMMARY PILL (If any questions were contested)
          if ((currentStats['contested'] as int? ?? 0) > 0) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFF7C3AED).withValues(alpha: 0.25),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.purpleAccent.shade100.withValues(alpha: 0.4)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.gavel_rounded, color: Colors.purpleAccent, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    '${currentStats['contested']} Question(s) Contested',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ],

          // PER-LEVEL BREAKDOWN ROW (Shown when viewing all levels)
          if (!isSingleLevel && uniqueLevels.length > 1) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'SCORE BY LEVEL (Tap to filter):',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 6),
                  ScrollConfiguration(
                    behavior: const _HistorySwipeableScrollBehavior(),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      physics: const BouncingScrollPhysics(),
                      padding: const EdgeInsets.only(right: 12),
                      child: Row(
                        children: uniqueLevels.map((lvl) {
                        final st = _getLevelStats(lvl);
                        return GestureDetector(
                          onTap: () {
                            setState(() {
                              _selectedLevel = lvl;
                            });
                            _persistFilters();
                          },
                          child: Container(
                            margin: const EdgeInsets.only(right: 8),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.white30),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '${_getLevelTitle(lvl)}: ',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                Text(
                                  '${st['score']} pts',
                                  style: const TextStyle(
                                    color: Colors.amberAccent,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                Text(
                                  ' (${st['correct']}✓ ${st['wrong']}✗)',
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 10.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      }).toList(),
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

  Widget _buildSummaryStat({
    required IconData icon,
    required Color iconColor,
    required String value,
    required String label,
  }) {
    return Column(
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: iconColor, size: 16),
            const SizedBox(width: 5),
            Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }

  /// Status Filter Chips for the active selection (Correct, Wrong, Unanswered, Contested)
  Widget _buildFilterChips() {
    final currentStats = _getLevelStats(_selectedLevel);
    final correct = currentStats['correct'] as int;
    final wrong = currentStats['wrong'] as int;
    final unanswered = currentStats['unanswered'] as int;
    final contested = currentStats['contested'] as int;

    return ScrollConfiguration(
      behavior: const _HistorySwipeableScrollBehavior(),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        padding: const EdgeInsets.only(right: 16, top: 2, bottom: 4),
        child: Row(
          children: [
            _buildFilterChip(
              id: 'correct',
              label: 'Correct ($correct)',
              activeColor: primaryGreen,
            ),
            const SizedBox(width: 8),
            _buildFilterChip(
              id: 'wrong',
              label: 'Wrong ($wrong)',
              activeColor: Colors.red.shade600,
            ),
            if (unanswered > 0) ...[
              const SizedBox(width: 8),
              _buildFilterChip(
                id: 'unanswered',
                label: 'Unanswered ($unanswered)',
                activeColor: Colors.orange.shade700,
              ),
            ],
            if (contested > 0) ...[
              const SizedBox(width: 8),
              _buildFilterChip(
                id: 'contested',
                label: 'Contested ($contested)',
                activeColor: const Color(0xFF7C3AED),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFilterChip({
    required String id,
    required String label,
    Color activeColor = primaryGreen,
  }) {
    final isSelected = _filter == id;

    return GestureDetector(
      onTap: () {
        setState(() {
          _filter = isSelected ? 'all' : id;
        });
        _persistFilters();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? activeColor : Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isSelected ? activeColor : borderGreen,
            width: 1.4,
          ),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: activeColor.withValues(alpha: 0.25),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ]
              : null,
        ),
        child: Text(
          label,
          maxLines: 1,
          style: TextStyle(
            color: isSelected ? Colors.white : textDark,
            fontSize: 12.5,
            fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
          ),
        ),
      ),
    );
  }

  /// Questions Content: Grouped by level if 'All Levels', or showing only selected level
  Widget _buildQuestionsContent(List<int> uniqueLevels) {
    bool matchesFilter(Map<String, dynamic> q) {
      if (_filter == 'correct') return q['isCorrect'] == true;
      if (_filter == 'wrong') return q['isCorrect'] != true && q['hasAnswer'] == true;
      if (_filter == 'unanswered') return q['hasAnswer'] != true;
      if (_filter == 'contested') return q['isContested'] == true;
      return true;
    }

    if (_selectedLevel != null) {
      // SINGLE LEVEL VIEW
      final questions = _reviewedQuestions.where((q) {
        if (q['level'] != _selectedLevel) return false;
        return matchesFilter(q);
      }).toList();

      if (questions.isEmpty) {
        return _buildEmptyState();
      }

      return Column(
        children: questions.map(_buildQuestionCard).toList(),
      );
    }

    // ALL LEVELS VIEW: Grouped by Level Sections
    final sections = <Widget>[];

    for (final lvl in uniqueLevels) {
      final levelQuestions = _reviewedQuestions.where((q) {
        if (q['level'] != lvl) return false;
        return matchesFilter(q);
      }).toList();

      if (levelQuestions.isEmpty) continue;

      final stats = _getLevelStats(lvl);

      sections.add(
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 12),
          child: _buildLevelSectionHeader(lvl, stats),
        ),
      );

      for (final q in levelQuestions) {
        sections.add(_buildQuestionCard(q));
      }
    }

    if (sections.isEmpty) {
      return _buildEmptyState();
    }

    return Column(children: sections);
  }

  /// Level Section Header Banner (Clearly separating each level)
  Widget _buildLevelSectionHeader(int level, Map<String, dynamic> stats) {
    final color = _getLevelColor(level);
    final title = _getLevelTitle(level);
    final score = stats['score'];
    final correct = stats['correct'];
    final wrong = stats['wrong'];
    final total = stats['total'];
    final accuracy = stats['accuracy'];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withValues(alpha: 0.28), width: 1.4),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(7),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.flag_rounded,
              color: Colors.white,
              size: 16,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: color,
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 0.4,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$total Questions • $correct Correct • $wrong Wrong ($accuracy%)',
                  style: const TextStyle(
                    color: Colors.black54,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            flex: 0,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: color.withValues(alpha: 0.3),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Text(
                '$score pts',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    String msg = 'No questions found.';
    if (_filter == 'correct') {
      msg = 'No correct answers in this section.';
    } else if (_filter == 'wrong') {
      msg = 'No incorrect answers in this section! All correct or unanswered.';
    } else if (_filter == 'unanswered') {
      msg = 'No unanswered questions in this section! All questions were answered.';
    } else if (_filter == 'contested') {
      msg = 'No contested questions in this section.';
    }

    return Container(
      padding: const EdgeInsets.all(24),
      margin: const EdgeInsets.symmetric(vertical: 20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: borderGreen),
      ),
      child: Center(
        child: Text(
          msg,
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: Colors.black54,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _buildQuestionCard(Map<String, dynamic> item) {
    final bool isCorrect = item['isCorrect'] == true;
    final bool hasAnswer = item['hasAnswer'] == true;
    final String selectedAnswer = item['selectedAnswer'] as String;
    final String correctAnswer = item['correctAnswer'] as String;
    final alternateAnswers = item['alternateAnswers'];
    final String questionText = item['questionText'] as String;
    final int questionNumber = item['questionNumber'] as int;
    final int level = item['level'] as int;
    final int points = item['points'] as int;
    final String questionType = item['questionType'] as String;
    final bool isContested = item['isContested'] == true;
    final String contestStatus = item['contestStatus']?.toString().toLowerCase() ?? 'none';
    final String contestExplanation = item['contestExplanation']?.toString().trim() ?? '';
    final String contestComment = item['contestComment']?.toString().trim() ?? '';

    final Color statusColor;
    final Color statusBg;
    final String statusLabel;

    if (contestStatus == 'approved') {
      statusColor = const Color(0xFF0D9488); // Teal
      statusBg = const Color(0xFFCCFBF1);
      statusLabel = '⭐ CONTEST APPROVED (+$points pt${points != 1 ? 's' : ''})';
    } else if (isCorrect) {
      statusColor = primaryGreen;
      statusBg = const Color(0xFFE8F8EE);
      statusLabel = '✓ CORRECT (+$points pt${points != 1 ? 's' : ''})';
    } else if (contestStatus == 'pending') {
      statusColor = const Color(0xFF7C3AED); // Purple
      statusBg = const Color(0xFFEDE9FE);
      statusLabel = '⚖ CONTEST PENDING';
    } else if (contestStatus == 'rejected') {
      statusColor = Colors.red.shade700;
      statusBg = const Color(0xFFFEE2E2);
      statusLabel = '✗ CONTEST REJECTED (0 pts)';
    } else if (hasAnswer) {
      statusColor = Colors.red.shade600;
      statusBg = const Color(0xFFFEE2E2);
      statusLabel = '✗ INCORRECT (0 pts)';
    } else {
      statusColor = Colors.orange.shade800;
      statusBg = const Color(0xFFFFF7ED);
      statusLabel = '⏱ UNANSWERED (0 pts)';
    }

    final Color cardBorderColor = contestStatus == 'approved'
        ? Colors.teal.shade300
        : (isCorrect
            ? borderGreen
            : (isContested
                ? (contestStatus == 'rejected' ? Colors.red.shade300 : Colors.purple.shade200)
                : (hasAnswer ? Colors.red.shade200 : Colors.orange.shade200)));

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: cardBorderColor,
          width: 1.4,
        ),
        boxShadow: [
          BoxShadow(
            color: (isCorrect ? primaryGreen : Colors.black).withValues(alpha: 0.04),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // CARD HEADER: NUMBER + LEVEL + STATUS PILL
          LayoutBuilder(
            builder: (context, constraints) {
              final qPill = Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: _getLevelColor(level).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _getLevelColor(level).withValues(alpha: 0.3),
                  ),
                ),
                child: Text(
                  'Q#$questionNumber • Level $level',
                  style: TextStyle(
                    color: _getLevelColor(level),
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              );

              final typeText = Text(
                questionType,
                style: const TextStyle(
                  color: Colors.black45,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              );

              final statusBadge = Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4.5,
                ),
                decoration: BoxDecoration(
                  color: statusBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: statusColor.withValues(alpha: 0.4)),
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    statusLabel,
                    maxLines: 1,
                    style: TextStyle(
                      color: statusColor,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.3,
                    ),
                  ),
                ),
              );

              if (constraints.maxWidth < 250) {
                return SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [qPill, typeText],
                      ),
                      statusBadge,
                    ],
                  ),
                );
              }

              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [qPill, typeText],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(flex: 0, child: statusBadge),
                ],
              );
            },
          ),

          const SizedBox(height: 12),

          // QUESTION TEXT
          Text(
            questionText,
            style: const TextStyle(
              color: textDark,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              height: 1.35,
            ),
          ),

          const SizedBox(height: 14),

          // CONTESTANT ANSWER BOX
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: isCorrect
                  ? const Color(0xFFF0FDF4)
                  : (!hasAnswer ? const Color(0xFFFFFBEB) : const Color(0xFFFFF1F2)),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isCorrect
                    ? Colors.green.shade200
                    : (!hasAnswer ? Colors.orange.shade200 : Colors.red.shade200),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  isCorrect
                      ? Icons.check_circle_rounded
                      : (!hasAnswer ? Icons.hourglass_empty_rounded : Icons.cancel_rounded),
                  color: statusColor,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: RichText(
                    text: TextSpan(
                      style: const TextStyle(fontSize: 13, height: 1.3),
                      children: [
                        const TextSpan(
                          text: 'Your Answer: ',
                          style: TextStyle(
                            color: Colors.black87,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        TextSpan(
                          text: hasAnswer
                              ? selectedAnswer
                              : '(No Answer / Timed Out)',
                          style: TextStyle(
                            color: statusColor,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),

          // CORRECT ANSWER BOX (Shown if wrong or unanswered)
          if (!isCorrect) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.green.shade300),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.verified_rounded,
                    color: primaryGreen,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        RichText(
                          text: TextSpan(
                            style: const TextStyle(fontSize: 13, height: 1.3),
                            children: [
                              const TextSpan(
                                text: 'Correct Answer: ',
                                style: TextStyle(
                                  color: Colors.black87,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              TextSpan(
                                text: correctAnswer,
                                style: const TextStyle(
                                  color: primaryGreen,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (alternateAnswers is List && alternateAnswers.length > 1) ...[
                          const SizedBox(height: 3),
                          Text(
                            'Accepted: ${alternateAnswers.join(", ")}',
                            style: TextStyle(
                              color: Colors.green.shade800,
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],

          // CONTEST DETAILS BOX (Shown if contest submitted)
          if (isContested) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: contestStatus == 'approved'
                    ? const Color(0xFFF0FDFA)
                    : (contestStatus == 'rejected'
                        ? const Color(0xFFFEF2F2)
                        : const Color(0xFFFAF5FF)),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: contestStatus == 'approved'
                      ? Colors.teal.shade300
                      : (contestStatus == 'rejected'
                          ? Colors.red.shade300
                          : Colors.purple.shade300),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.gavel_rounded,
                        size: 16,
                        color: contestStatus == 'approved'
                            ? Colors.teal.shade700
                            : (contestStatus == 'rejected'
                                ? Colors.red.shade700
                                : const Color(0xFF7C3AED)),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          contestStatus == 'approved'
                              ? 'Contest Status: APPROVED (Points Credited)'
                              : (contestStatus == 'rejected'
                                  ? 'Contest Status: REJECTED by Quizmaster'
                                  : 'Contest Status: PENDING REVIEW by Quizmaster'),
                          style: TextStyle(
                            color: contestStatus == 'approved'
                                ? Colors.teal.shade900
                                : (contestStatus == 'rejected'
                                    ? Colors.red.shade900
                                    : const Color(0xFF5B21B6)),
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (contestExplanation.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Padding(
                      padding: const EdgeInsets.only(left: 24),
                      child: Text(
                        'Reason: "$contestExplanation"',
                        style: const TextStyle(
                          color: Colors.black87,
                          fontSize: 12,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                  ],
                  if (contestComment.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Padding(
                      padding: const EdgeInsets.only(left: 24),
                      child: Text(
                        'Quiz Master Note: "$contestComment"',
                        style: TextStyle(
                          color: Colors.red.shade900,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _HistorySwipeableScrollBehavior extends MaterialScrollBehavior {
  const _HistorySwipeableScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}
