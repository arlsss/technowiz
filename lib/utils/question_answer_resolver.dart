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
}
