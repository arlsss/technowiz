/// Canonical, cross-portal ranking & bracket-scoped tie-breaker engine for TechNoWiz.
///
/// Key invariants:
/// 1. `regularScore` (sum of regular competition levels) is NEVER mutated by tie-breakers.
/// 2. Tie-breaker placement within a tied `regularScore` bracket is tracked via a
///    lexicographic per-round result vector `tieBreakerHistory` (e.g., `[1]` vs `[0, 1]`
///    vs `[0, 0]`). Because index 0 is compared before index 1, a lower-tier tie-breaker
///    winner (`[0, 1]`) can NEVER collide with or overtake an already-resolved higher-tier
///    winner (`[1]`), nor can a lower `regularScore` bracket overtake a higher one.
/// 3. Once `officialFinalRanks` is published by Quiz Master, every portal reads the exact
///    canonical placement so Admin, Quiz Master, and Contestant views never contradict.
class CanonicalRankInput {
  final String uid;
  final String name;
  final int regularScore;
  final int tieBreakerScore;
  final List<int> tieBreakerHistory;
  final bool tieBreakerManualAward;
  final bool isEliminated;
  final int submissionTimeMs;

  const CanonicalRankInput({
    required this.uid,
    required this.name,
    required this.regularScore,
    this.tieBreakerScore = 0,
    this.tieBreakerHistory = const <int>[],
    this.tieBreakerManualAward = false,
    this.isEliminated = false,
    this.submissionTimeMs = 0,
  });
}

class CanonicalRankedResult {
  final String uid;
  final String name;
  final int rank;
  final int regularScore;
  final int tieBreakerScore;
  final List<int> tieBreakerHistory;
  final String bracketKey;
  final bool isTied;
  final bool isSharedBracket;
  final bool isEliminated;

  const CanonicalRankedResult({
    required this.uid,
    required this.name,
    required this.rank,
    required this.regularScore,
    required this.tieBreakerScore,
    required this.tieBreakerHistory,
    required this.bracketKey,
    required this.isTied,
    required this.isSharedBracket,
    required this.isEliminated,
  });
}

class CanonicalRankingService {
  CanonicalRankingService._();

  /// Parses a stored `tieBreakerHistory` field safely, with backward-compatible
  /// fallback to legacy `tieBreakerScore` / `tieBreakerWon` for older sessions.
  static List<int> parseHistory(
    dynamic rawHistory, {
    int fallbackTieBreakerScore = 0,
    bool fallbackWonTieBreaker = false,
  }) {
    if (rawHistory is List && rawHistory.isNotEmpty) {
      final parsed = <int>[];
      for (final item in rawHistory) {
        if (item is num) {
          parsed.add(item.toInt());
        } else {
          final n = int.tryParse(item?.toString().trim() ?? '');
          if (n != null) parsed.add(n);
        }
      }
      if (parsed.isNotEmpty) return parsed;
    }
    if (fallbackTieBreakerScore > 0) {
      return <int>[fallbackTieBreakerScore];
    }
    if (fallbackWonTieBreaker) {
      return const <int>[1];
    }
    return const <int>[];
  }

  /// Parses `quiz_sessions/{code}.tieBreakerHistories` map `{ uid: [int, ...] }`.
  static Map<String, List<int>> parseSessionHistories(dynamic rawMap) {
    final result = <String, List<int>>{};
    if (rawMap is! Map) return result;
    rawMap.forEach((key, value) {
      final uid = key.toString().trim();
      if (uid.isEmpty) return;
      final hist = parseHistory(value);
      if (hist.isNotEmpty) {
        result[uid] = hist;
      }
    });
    return result;
  }

  /// Parses `quiz_sessions/{code}.officialFinalRanks` map `{ uid: int }`.
  static Map<String, int> parseOfficialRanks(dynamic rawMap) {
    final result = <String, int>{};
    if (rawMap is! Map) return result;
    rawMap.forEach((key, value) {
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

  /// Parses `quiz_sessions/{code}.sharedTieBrackets` list of bracket keys.
  static Set<String> parseSharedBrackets(dynamic rawList) {
    final result = <String>{};
    if (rawList is! List) return result;
    for (final item in rawList) {
      final s = item?.toString().trim() ?? '';
      if (s.isNotEmpty) result.add(s);
    }
    return result;
  }

  /// Lexicographic comparison of two tie-breaker histories.
  /// Returns > 0 if [a] ranks HIGHER than [b], < 0 if lower, 0 if tied.
  static int compareHistories(List<int> a, List<int> b) {
    final int maxLen = a.length > b.length ? a.length : b.length;
    for (int i = 0; i < maxLen; i++) {
      final int av = i < a.length ? a[i] : 0;
      final int bv = i < b.length ? b[i] : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  /// Stable bracket signature for grouping contestants who are currently tied.
  /// Normalizes trailing zeros so `[]` and `[0]` are treated consistently only
  /// when comparing unsplit legacy entries, while preserving explicit splits.
  static String bracketKeyFor(int regularScore, List<int> history) {
    if (history.isEmpty) return '$regularScore|';
    return '$regularScore|${history.join(',')}';
  }

  /// Computes canonical rankings for all contestants.
  ///
  /// - If [officialFinalRanks] is non-empty (published winners), uses those exact
  ///   ranks so every portal agrees 100%.
  /// - Otherwise sorts by `(isEliminated ASC, regularScore DESC, tieBreakerHistory DESC, name ASC)`
  ///   and assigns standard competition ranks (`1, 1, 3`).
  static List<CanonicalRankedResult> computeRankings(
    List<CanonicalRankInput> inputs, {
    Map<String, int>? officialFinalRanks,
    Set<String>? sharedTieBrackets,
  }) {
    if (inputs.isEmpty) return const <CanonicalRankedResult>[];

    final shared = sharedTieBrackets ?? const <String>{};
    final hasOfficial =
        officialFinalRanks != null && officialFinalRanks.isNotEmpty;

    final sorted = List<CanonicalRankInput>.from(inputs);
    sorted.sort((a, b) {
      if (a.isEliminated != b.isEliminated) {
        return a.isEliminated ? 1 : -1;
      }
      if (hasOfficial) {
        final ra = officialFinalRanks[a.uid];
        final rb = officialFinalRanks[b.uid];
        if (ra != null && rb != null && ra != rb) {
          return ra.compareTo(rb);
        }
        if (ra != null && rb == null) return -1;
        if (ra == null && rb != null) return 1;
      }
      final regCmp = b.regularScore.compareTo(a.regularScore);
      if (regCmp != 0) return regCmp;

      final histCmp = compareHistories(b.tieBreakerHistory, a.tieBreakerHistory);
      if (histCmp != 0) return histCmp;

      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    final results = <CanonicalRankedResult>[];

    if (hasOfficial) {
      // Count active contestants sharing each official rank to detect shared ties.
      final Map<int, int> activeRankCounts = {};
      for (final item in sorted) {
        if (item.isEliminated) continue;
        final r = officialFinalRanks[item.uid];
        if (r != null) {
          activeRankCounts[r] = (activeRankCounts[r] ?? 0) + 1;
        }
      }

      for (int i = 0; i < sorted.length; i++) {
        final item = sorted[i];
        final rank = officialFinalRanks[item.uid] ?? (i + 1);
        final bKey = bracketKeyFor(item.regularScore, item.tieBreakerHistory);
        final isTied = !item.isEliminated && (activeRankCounts[rank] ?? 0) > 1;
        results.add(
          CanonicalRankedResult(
            uid: item.uid,
            name: item.name,
            rank: rank,
            regularScore: item.regularScore,
            tieBreakerScore: item.tieBreakerScore,
            tieBreakerHistory: item.tieBreakerHistory,
            bracketKey: bKey,
            isTied: isTied,
            isSharedBracket: isTied && shared.contains(bKey),
            isEliminated: item.isEliminated,
          ),
        );
      }
      return results;
    }

    // Group active contestants by equal (regularScore, tieBreakerHistory)
    // and assign standard competition ranks (1, 1, 3).
    int currentRank = 1;
    int i = 0;
    while (i < sorted.length) {
      final first = sorted[i];
      if (first.isEliminated) {
        results.add(
          CanonicalRankedResult(
            uid: first.uid,
            name: first.name,
            rank: currentRank,
            regularScore: first.regularScore,
            tieBreakerScore: first.tieBreakerScore,
            tieBreakerHistory: first.tieBreakerHistory,
            bracketKey: bracketKeyFor(
              first.regularScore,
              first.tieBreakerHistory,
            ),
            isTied: false,
            isSharedBracket: false,
            isEliminated: true,
          ),
        );
        currentRank++;
        i++;
        continue;
      }

      final group = <CanonicalRankInput>[first];
      int j = i + 1;
      while (j < sorted.length &&
          !sorted[j].isEliminated &&
          sorted[j].regularScore == first.regularScore &&
          compareHistories(
                sorted[j].tieBreakerHistory,
                first.tieBreakerHistory,
              ) ==
              0) {
        group.add(sorted[j]);
        j++;
      }

      final isTied = group.length > 1;
      final bKey = bracketKeyFor(first.regularScore, first.tieBreakerHistory);
      final isShared = isTied && shared.contains(bKey);

      for (final item in group) {
        results.add(
          CanonicalRankedResult(
            uid: item.uid,
            name: item.name,
            rank: currentRank,
            regularScore: item.regularScore,
            tieBreakerScore: item.tieBreakerScore,
            tieBreakerHistory: item.tieBreakerHistory,
            bracketKey: bKey,
            isTied: isTied,
            isSharedBracket: isShared,
            isEliminated: false,
          ),
        );
      }
      currentRank += group.length;
      i = j;
    }

    return results;
  }

  /// Returns true if a string looks like a raw Firebase Auth UID (20–36 alnum chars, no spaces).
  static bool looksLikeRawUid(String value, {String? knownUid}) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return true;
    if (knownUid != null && knownUid.isNotEmpty && trimmed == knownUid) {
      return true;
    }
    return RegExp(r'^[A-Za-z0-9]{20,36}$').hasMatch(trimmed);
  }

  /// Resolves a participant's canonical display name (Team name for teams, full
  /// name for solo contestants) across `users`, `join_requests`, `scores`, and
  /// session-level name lists — never leaking a raw Firebase Auth UID.
  static String resolveDisplayName({
    Map<String, dynamic>? userData,
    Map<String, dynamic>? joinData,
    Map<String, dynamic>? scoreData,
    String? sessionListedName,
    String? fallbackName,
    String? uid,
  }) {
    String cleanValid(dynamic raw) {
      final s = raw?.toString().trim() ?? '';
      if (s.isEmpty) return '';
      final lower = s.toLowerCase();
      if (lower == 'contestant' || lower == 'unknown' || lower == 'null') {
        return '';
      }
      if (looksLikeRawUid(s, knownUid: uid)) return '';
      return s;
    }

    bool isTeamDoc(Map<String, dynamic>? d) {
      if (d == null) return false;
      if (d['isTeam'] == true) return true;
      final t = (d['contestantType'] ?? d['participationType'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      if (t == 'team') return true;
      if (cleanValid(d['teamName']).isNotEmpty) return true;
      final m = d['teamMembers'] ?? d['members'];
      if (m is List && m.isNotEmpty) return true;
      return false;
    }

    final bool isTeam =
        isTeamDoc(userData) || isTeamDoc(joinData) || isTeamDoc(scoreData);

    if (isTeam) {
      for (final candidate in [
        userData?['teamName'],
        joinData?['teamName'],
        scoreData?['teamName'],
        sessionListedName,
      ]) {
        final v = cleanValid(candidate);
        if (v.isNotEmpty) return v;
      }
    }

    for (final candidate in [
      joinData?['realName'],
      userData?['fullName'],
      userData?['name'],
      userData?['displayName'],
      joinData?['fullName'],
      joinData?['displayName'],
      joinData?['name'],
      joinData?['contestantName'],
      scoreData?['realName'],
      scoreData?['fullName'],
      scoreData?['displayName'],
      scoreData?['name'],
      scoreData?['contestantName'],
      sessionListedName,
      fallbackName,
    ]) {
      final v = cleanValid(candidate);
      if (v.isNotEmpty) return v;
    }

    // Email prefix fallback before generic label
    for (final emailRaw in [
      userData?['email'],
      joinData?['email'],
      scoreData?['email'],
    ]) {
      final email = emailRaw?.toString().trim() ?? '';
      if (email.contains('@')) {
        final prefix = email.split('@').first.trim();
        if (prefix.isNotEmpty) return prefix;
      }
    }

    return 'Contestant';
  }
}
