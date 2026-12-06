/// Sudden-death multi-way tie-breaker evaluation engine.
///
/// Supports 2-way, 3-way, and N-way ties cleanly:
/// - In a 3-way tie for 1st Place:
///   - Q1: 1 correct, 2 wrong -> the 1 correct contestant automatically wins
///     1st Place and exits the tie-breaker; the 2 wrong contestants continue
///     to Q2 contesting 2nd Place.
///   - Q2 (between the remaining 2): 1 correct, 1 wrong -> the correct
///     contestant wins 2nd Place and the other automatically places 3rd Place.
/// - In a 3-way tie where 2 get it correct and 1 gets it wrong:
///   - The 1 wrong contestant automatically places 3rd Place and exits;
///     the 2 correct contestants continue contesting 1st Place.
/// - If all active contestants get it right or all get it wrong:
///   - Everyone stays active and proceeds to the next question.
class TieBreakerStepOutcome {
  final Map<String, int> newlyResolvedRanks;
  final Map<String, int> allResolvedRanks;
  final Map<String, bool> allResolvedAsWinner;
  final List<String> remainingActiveUids;
  final int nextTargetRank;
  final bool allResolved;
  final bool didSplit;
  final Map<String, int> stepVector;

  const TieBreakerStepOutcome({
    required this.newlyResolvedRanks,
    required this.allResolvedRanks,
    this.allResolvedAsWinner = const <String, bool>{},
    required this.remainingActiveUids,
    required this.nextTargetRank,
    required this.allResolved,
    required this.didSplit,
    required this.stepVector,
  });
}

class TieBreakerEngine {
  TieBreakerEngine._();

  static String ordinal(int rank) {
    final int r = rank > 0 ? rank : 1;
    final int mod100 = r % 100;
    if (mod100 >= 11 && mod100 <= 13) return '${r}th';
    switch (r % 10) {
      case 1:
        return '${r}st';
      case 2:
        return '${r}nd';
      case 3:
        return '${r}rd';
      default:
        return '${r}th';
    }
  }

  static String rankPlaceLabel(int rank) => '${ordinal(rank)} Place';

  static String rankPlaceUpper(int rank) => '${ordinal(rank).toUpperCase()} PLACE';

  static Map<String, int> parseResolvedRanks(dynamic raw) {
    final result = <String, int>{};
    if (raw is! Map) return result;
    raw.forEach((key, value) {
      final uid = key.toString().trim();
      if (uid.isEmpty) return;
      final parsed = value is num
          ? value.toInt()
          : int.tryParse(value?.toString().trim() ?? '');
      if (parsed != null && parsed > 0) {
        result[uid] = parsed;
      }
    });
    return result;
  }

  static Map<String, bool> parseResolvedWinners(dynamic raw) {
    final result = <String, bool>{};
    if (raw is! Map) return result;
    raw.forEach((key, value) {
      final uid = key.toString().trim();
      if (uid.isEmpty) return;
      if (value is bool) {
        result[uid] = value;
      } else if (value != null) {
        final s = value.toString().trim().toLowerCase();
        if (s == 'true') result[uid] = true;
        if (s == 'false') result[uid] = false;
      }
    });
    return result;
  }

  static List<String> parseUidList(dynamic raw) {
    if (raw is! List) return const <String>[];
    final result = <String>[];
    for (final item in raw) {
      final s = item?.toString().trim() ?? '';
      if (s.isNotEmpty && !result.contains(s)) {
        result.add(s);
      }
    }
    return result;
  }

  /// Evaluates a single tie-breaker question for [activeUids] competing starting
  /// at [targetRank], given already locked [existingResolvedRanks] and whether
  /// each active contestant answered this question correctly ([correctByUid]).
  static TieBreakerStepOutcome evaluateQuestionStep({
    required List<String> activeUids,
    required int targetRank,
    required Map<String, int> existingResolvedRanks,
    Map<String, bool> existingResolvedAsWinner = const <String, bool>{},
    required Map<String, bool> correctByUid,
  }) {
    final int baseRank = targetRank > 0 ? targetRank : 1;
    final Map<String, int> merged = Map<String, int>.from(existingResolvedRanks);
    final Map<String, bool> mergedWinners = Map<String, bool>.from(
      existingResolvedAsWinner,
    );
    final List<String> active = activeUids
        .where((u) => u.trim().isNotEmpty && !merged.containsKey(u))
        .toList();

    if (active.isEmpty) {
      return TieBreakerStepOutcome(
        newlyResolvedRanks: const <String, int>{},
        allResolvedRanks: merged,
        allResolvedAsWinner: mergedWinners,
        remainingActiveUids: const <String>[],
        nextTargetRank: baseRank,
        allResolved: true,
        didSplit: false,
        stepVector: const <String, int>{},
      );
    }

    if (active.length == 1) {
      final only = active.first;
      merged[only] = baseRank;
      mergedWinners.putIfAbsent(only, () => false);
      return TieBreakerStepOutcome(
        newlyResolvedRanks: {only: baseRank},
        allResolvedRanks: merged,
        allResolvedAsWinner: mergedWinners,
        remainingActiveUids: const <String>[],
        nextTargetRank: baseRank + 1,
        allResolved: true,
        didSplit: false,
        stepVector: const <String, int>{},
      );
    }

    final List<String> correctUids = [];
    final List<String> wrongUids = [];
    for (final uid in active) {
      if (correctByUid[uid] == true) {
        correctUids.add(uid);
      } else {
        wrongUids.add(uid);
      }
    }

    // All correct or all wrong -> no split yet; everyone continues.
    if (correctUids.isEmpty || wrongUids.isEmpty) {
      return TieBreakerStepOutcome(
        newlyResolvedRanks: const <String, int>{},
        allResolvedRanks: merged,
        allResolvedAsWinner: mergedWinners,
        remainingActiveUids: active,
        nextTargetRank: baseRank,
        allResolved: false,
        didSplit: false,
        stepVector: const <String, int>{},
      );
    }

    final Map<String, int> stepVec = {
      for (final uid in active) uid: (correctByUid[uid] == true ? 1 : 0),
    };
    final Map<String, int> newlyResolved = {};

    // Case 1: Exactly 1 contestant answered correctly -> wins baseRank immediately!
    if (correctUids.length == 1) {
      final winner = correctUids.first;
      newlyResolved[winner] = baseRank;
      merged[winner] = baseRank;
      mergedWinners[winner] = true;

      if (wrongUids.length == 1) {
        final loser = wrongUids.first;
        newlyResolved[loser] = baseRank + 1;
        merged[loser] = baseRank + 1;
        mergedWinners[loser] = false;
        return TieBreakerStepOutcome(
          newlyResolvedRanks: newlyResolved,
          allResolvedRanks: merged,
          allResolvedAsWinner: mergedWinners,
          remainingActiveUids: const <String>[],
          nextTargetRank: baseRank + 2,
          allResolved: true,
          didSplit: true,
          stepVector: stepVec,
        );
      }

      // 2+ wrong contestants remain tied -> continue for baseRank + 1!
      return TieBreakerStepOutcome(
        newlyResolvedRanks: newlyResolved,
        allResolvedRanks: merged,
        allResolvedAsWinner: mergedWinners,
        remainingActiveUids: wrongUids,
        nextTargetRank: baseRank + 1,
        allResolved: false,
        didSplit: true,
        stepVector: stepVec,
      );
    }

    // Case 2: Exactly 1 contestant answered wrong (2+ answered correctly) ->
    // sole wrong contestant automatically places at the bottom of this sub-bracket.
    if (wrongUids.length == 1) {
      final bottomRank = baseRank + active.length - 1;
      final bottomUid = wrongUids.first;
      newlyResolved[bottomUid] = bottomRank;
      merged[bottomUid] = bottomRank;
      mergedWinners[bottomUid] = false;

      return TieBreakerStepOutcome(
        newlyResolvedRanks: newlyResolved,
        allResolvedRanks: merged,
        allResolvedAsWinner: mergedWinners,
        remainingActiveUids: correctUids,
        nextTargetRank: baseRank,
        allResolved: false,
        didSplit: true,
        stepVector: stepVec,
      );
    }

    // Case 3: 2+ correct AND 2+ wrong (e.g. 4-way split 2 vs 2) ->
    // narrow active play to the top sub-group first; stepVector records the
    // exact split in tieBreakerHistories so the lower group stays cleanly
    // separated in Final Tally.
    return TieBreakerStepOutcome(
      newlyResolvedRanks: const <String, int>{},
      allResolvedRanks: merged,
      allResolvedAsWinner: mergedWinners,
      remainingActiveUids: correctUids,
      nextTargetRank: baseRank,
      allResolved: false,
      didSplit: true,
      stepVector: stepVec,
    );
  }
}
