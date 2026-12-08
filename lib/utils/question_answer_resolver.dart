/// Shared helper for resolving question answers cleanly across Admin,
/// Quiz Master, and Contestant screens — ensuring Fill in the Blank questions
/// always display and store the actual text answer (never just a legacy
/// multiple-choice letter like 'A', 'B', 'C', or 'D').
class QuestionAnswerResolver {
  QuestionAnswerResolver._();

  static String normalizedType(Map<String, dynamic> data) {
    return (data['questionType'] ?? data['type'] ?? data['question_type'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
  }

  static bool isFillInTheBlank(Map<String, dynamic> data) {
    final t = normalizedType(data);
    return t.contains('fill');
  }

  /// Extracts the option text corresponding to a choice letter (`A`–`D`) from
  /// `optionA..D`, `option_a..d`, `options` (List or Map), or `choices` (List or Map).
  static String? resolveOptionTextForLetter(
    Map<String, dynamic> data,
    String letter,
  ) {
    final upper = letter.trim().toUpperCase();
    if (!['A', 'B', 'C', 'D'].contains(upper)) return null;
    final lower = upper.toLowerCase();
    final idx = upper.codeUnitAt(0) - 65;

    String cleanOptionText(dynamic raw) {
      var text = raw?.toString().trim() ?? '';
      if (text.isEmpty) return '';
      // Strip optional leading "A. " / "A) " / "A: " prefix if stored inline
      final prefixMatch = RegExp(
        r'^[A-Da-d][\.\)\:]\s+(.+)$',
      ).firstMatch(text);
      if (prefixMatch != null) {
        text = prefixMatch.group(1)!.trim();
      }
      return text;
    }

    // 1. Direct optionA / option_a fields
    for (final candidate in [data['option$upper'], data['option_$lower']]) {
      final text = cleanOptionText(candidate);
      if (text.isNotEmpty) return text;
    }

    // 2. `options` or `choices` as List or Map
    for (final container in [data['options'], data['choices']]) {
      if (container is List) {
        if (idx >= 0 && idx < container.length) {
          final text = cleanOptionText(container[idx]);
          if (text.isNotEmpty) return text;
        }
      } else if (container is Map) {
        for (final key in [
          upper,
          lower,
          'option$upper',
          'option_$lower',
          '$idx',
          idx,
        ]) {
          if (container.containsKey(key)) {
            final text = cleanOptionText(container[key]);
            if (text.isNotEmpty) return text;
          }
        }
      }
    }

    return null;
  }

  /// Returns true if [value] is a bare single choice letter (`A`, `B`, `C`, `D`).
  static bool isBareChoiceLetter(String value) {
    final upper = value.trim().toUpperCase();
    return ['A', 'B', 'C', 'D'].contains(upper);
  }

  /// Resolves the actual text answer for a Fill in the Blank question,
  /// automatically converting legacy `A`/`B`/`C`/`D` values into the real word
  /// from `optionA..D`, `options`, `choices`, or `acceptedAnswers`.
  static String resolveFillInTheBlankAnswer(Map<String, dynamic> data) {
    final raw = (data['correctAnswer'] ??
            data['answer'] ??
            data['acceptedAnswer'] ??
            data['correctOption'] ??
            data['correct_option'] ??
            '')
        .toString()
        .trim();

    if (isBareChoiceLetter(raw)) {
      // First try explicit text fields if stored alongside the letter
      for (final textField in [
        data['correctAnswerText'],
        data['answerText'],
        data['correct_answer_text'],
      ]) {
        final t = textField?.toString().trim() ?? '';
        if (t.isNotEmpty && !isBareChoiceLetter(t)) return t;
      }

      // Next map letter -> option text across optionA..D / options / choices
      final fromOption = resolveOptionTextForLetter(data, raw);
      if (fromOption != null && fromOption.isNotEmpty) {
        return fromOption;
      }

      // Next inspect correctAnswers / acceptedAnswers for a non-letter answer
      for (final listRaw in [data['correctAnswers'], data['acceptedAnswers']]) {
        if (listRaw is List) {
          for (final item in listRaw) {
            final t = item?.toString().trim() ?? '';
            if (t.isNotEmpty && !isBareChoiceLetter(t)) {
              return t;
            }
          }
        }
      }
    }

    if (raw.isNotEmpty) return raw;

    for (final listRaw in [data['correctAnswers'], data['acceptedAnswers']]) {
      if (listRaw is List && listRaw.isNotEmpty) {
        final first = listRaw.first?.toString().trim() ?? '';
        if (first.isNotEmpty) {
          if (isBareChoiceLetter(first)) {
            final resolved = resolveOptionTextForLetter(data, first);
            if (resolved != null && resolved.isNotEmpty) return resolved;
          }
          return first;
        }
      }
    }

    return '';
  }

  /// Extracts all accepted Identification answers for a question while preserving
  /// exact case-sensitivity.
  ///
  /// Supports:
  /// - Multiple entries in `correctAnswers`, `acceptedAnswers`, `alternateAnswers`,
  ///   `correctAnswer`, and `answer`.
  /// - Space-delimited slash alternatives in a single string
  ///   (e.g. `"CPU / Central Processing Unit"` -> `"CPU"`, `"Central Processing Unit"`),
  ///   without splitting tight slashes such as `"TCP/IP"` or `"I/O"`.
  /// - Parenthetical/bracket alternatives such as `"CPU (Central Processing Unit)"`
  ///   -> `"CPU (Central Processing Unit)"`, `"CPU"`, `"Central Processing Unit"`,
  ///   and `"Central Processing Unit (CPU)"`.
  static List<String> resolveIdentificationAcceptedAnswers(
    Map<String, dynamic> data,
  ) {
    final result = <String>[];
    final seen = <String>{};

    void addCandidate(String raw) {
      final cleaned = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (cleaned.isNotEmpty && seen.add(cleaned)) {
        result.add(cleaned);
      }
    }

    void addExpanded(String raw) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return;
      addCandidate(trimmed);

      // Handle parenthetical or bracketed alternatives, e.g.:
      // "CPU (Central Processing Unit)" -> "CPU" & "Central Processing Unit"
      // Avoid breaking plural markers like "(s)" by requiring length >= 2 inside parens.
      final parenMatch = RegExp(
        r'^(.+?)\s*[\(\[\{](.+?)[\)\]\}]\s*$',
      ).firstMatch(trimmed);
      if (parenMatch != null) {
        final part1 = parenMatch.group(1)?.trim() ?? '';
        final part2 = parenMatch.group(2)?.trim() ?? '';
        if (part1.isNotEmpty && part2.length >= 2) {
          addCandidate(part1);
          addCandidate(part2);
          addCandidate('$part1 ($part2)');
          addCandidate('$part2 ($part1)');
        }
      }

      // Handle space-separated slash alternatives ("A / B") while keeping
      // compact technical terms like "TCP/IP" or "I/O" intact.
      if (RegExp(r'\s+/\s+').hasMatch(trimmed)) {
        for (final piece in trimmed.split(RegExp(r'\s+/\s+'))) {
          addExpanded(piece);
        }
      }
    }

    void collect(dynamic value) {
      if (value == null) return;
      if (value is List) {
        for (final item in value) {
          collect(item);
        }
        return;
      }
      addExpanded(value.toString());
    }

    collect(data['correctAnswers']);
    collect(data['acceptedAnswers']);
    collect(data['alternateAnswers']);
    collect(data['correctAnswer']);
    collect(data['answer']);

    return result;
  }

  /// Checks whether [submittedAnswer] matches any Admin-configured accepted
  /// answer for an Identification question (strictly case-sensitive).
  static bool isIdentificationAnswerCorrect(
    Map<String, dynamic> data,
    String submittedAnswer,
  ) {
    final sub = submittedAnswer.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (sub.isEmpty) return false;

    final accepted = resolveIdentificationAcceptedAnswers(data);
    for (final candidate in accepted) {
      if (sub == candidate) {
        return true;
      }
    }
    return false;
  }
}
