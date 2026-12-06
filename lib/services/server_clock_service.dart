import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

/// Synchronizes wall-clock timestamps across Quiz Master and Contestant devices
/// using Firestore's authoritative UTC server clock (`FieldValue.serverTimestamp()`),
/// and provides one canonical resolver for Admin-configured question/level timers.
class ServerClockService {
  ServerClockService._();
  static final ServerClockService instance = ServerClockService._();

  int _offsetMs = 0;
  int _bestRttMs = 1 << 30;
  bool _hasSynced = false;
  DateTime? _lastSyncedAt;
  Future<void>? _inFlightSync;
  final List<VoidCallback> _syncListeners = [];

  /// Registers a callback invoked whenever clock offset updates cleanly.
  void addSyncListener(VoidCallback listener) {
    if (!_syncListeners.contains(listener)) {
      _syncListeners.add(listener);
    }
  }

  void removeSyncListener(VoidCallback listener) {
    _syncListeners.remove(listener);
  }

  void _notifySyncListeners() {
    for (final listener in List<VoidCallback>.from(_syncListeners)) {
      try {
        listener();
      } catch (_) {}
    }
  }

  /// Current estimated Firestore server UTC time in milliseconds.
  int get nowMs => DateTime.now().millisecondsSinceEpoch + _offsetMs;

  bool get hasSynced => _hasSynced;
  int get offsetMs => _offsetMs;

  /// Measures `serverNowMs - localNowMs` via a minimum-RTT multi-probe NTP
  /// filter on the signed-in user's own `users/{uid}` document (allowed for all
  /// roles) so Quiz Master and Contestant devices stay tightly synchronized.
  Future<void> sync({bool force = false}) async {
    if (!force &&
        _hasSynced &&
        _lastSyncedAt != null &&
        DateTime.now().difference(_lastSyncedAt!) < const Duration(minutes: 2)) {
      return;
    }
    if (_inFlightSync != null) {
      return _inFlightSync;
    }

    final future = _performSync();
    _inFlightSync = future;
    try {
      await future;
    } finally {
      _inFlightSync = null;
    }
  }

  Future<void> _performSync() async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null || uid.isEmpty) return;

      final userRef = FirebaseFirestore.instance.collection('users').doc(uid);
      int? bestOffsetMs;
      int bestRttMs = 1 << 30;

      // Take 4 rapid probes (probe 0 warms up WebChannel/TLS if cold) and keep
      // the lowest-RTT sample (standard NTP minimum-delay clock filter) so both
      // Quiz Master and Contestant agree on server time to within ~20-50ms.
      for (int probe = 0; probe < 4; probe++) {
        try {
          final int t0 = DateTime.now().millisecondsSinceEpoch;
          await userRef.set({
            'clockSyncAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
          final int tWriteEnd = DateTime.now().millisecondsSinceEpoch;

          final snap = await userRef.get(
            const GetOptions(source: Source.server),
          );
          final dynamic rawTs = snap.data()?['clockSyncAt'];
          if (rawTs is Timestamp) {
            final int writeRtt = (tWriteEnd - t0).clamp(0, 10000);
            final int writeHalf = writeRtt ~/ 2;
            final int serverMs = rawTs.millisecondsSinceEpoch;
            final int sampleOffset = serverMs - (t0 + writeHalf);
            if (writeRtt < bestRttMs) {
              bestRttMs = writeRtt;
              bestOffsetMs = sampleOffset;
            }
            // Stop early once we have a crisp low-latency sample after warmup.
            if (probe >= 2 && bestRttMs <= 90) {
              break;
            }
          }
        } catch (_) {
          // Continue to remaining probes if one probe fails transiently.
        }
      }

      if (bestOffsetMs != null) {
        // Do not let a noisy >1500ms spike replace an already-accurate sync.
        final bool shouldAdopt = !_hasSynced ||
            bestRttMs <= _bestRttMs + 150 ||
            bestRttMs <= 600;
        if (shouldAdopt) {
          _offsetMs = bestOffsetMs;
          _bestRttMs = bestRttMs;
        }
        _hasSynced = true;
        _lastSyncedAt = DateTime.now();
        debugPrint(
          'SERVER CLOCK SYNCED: offset=${_offsetMs}ms (bestWriteRtt=${bestRttMs}ms)',
        );
        _notifySyncListeners();
      }
    } catch (e) {
      debugPrint('SERVER CLOCK SYNC WARNING (falling back to local clock): $e');
    }
  }

  /// Resolves the authoritative server-clock start time (epoch ms) for the
  /// synchronized `3 -> 2 -> 1 -> GO!` countdown. Prefers Firestore's own
  /// server-stamped `countdownAnchorAt` + `countdownLeadInMs`, eliminating
  /// sender write-RTT and clock bias completely.
  static int? resolveAuthoritativeCountdownStartMs(
    Map<String, dynamic>? quizData,
  ) {
    if (quizData == null) return null;
    final dynamic rawAnchor = quizData['countdownAnchorAt'];
    final dynamic rawLead = quizData['countdownLeadInMs'];
    final int leadMs = rawLead is num
        ? rawLead.toInt().clamp(0, 5000)
        : (int.tryParse(rawLead?.toString() ?? '') ?? 0).clamp(0, 5000);
    if (rawAnchor is Timestamp) {
      return rawAnchor.millisecondsSinceEpoch + leadMs;
    }

    final dynamic rawStart = quizData['countdownStartServerMs'];
    final int? parsedStart = rawStart is num
        ? rawStart.toInt()
        : int.tryParse(rawStart?.toString() ?? '');
    return (parsedStart != null && parsedStart > 0) ? parsedStart : null;
  }

  /// Resolves the exact server-clock timestamp when an active question's timer
  /// begins (used for zero-lag pre-committed `GO! -> Question` handoff).
  static int? resolveAuthoritativeQuestionStartMs(
    Map<String, dynamic>? quizData,
  ) {
    if (quizData == null) return null;
    final dynamic rawStart = quizData['questionStartsAtServerMs'];
    final int? parsedExplicit = rawStart is num
        ? rawStart.toInt()
        : int.tryParse(rawStart?.toString() ?? '');
    if (parsedExplicit != null && parsedExplicit > 0) {
      return parsedExplicit;
    }

    final dynamic rawAnchor = quizData['timerAnchorAt'];
    final dynamic rawLead = quizData['timerLeadInMs'];
    final int leadMs = rawLead is num
        ? rawLead.toInt().clamp(0, 5000)
        : (int.tryParse(rawLead?.toString() ?? '') ?? 0).clamp(0, 5000);
    if (rawAnchor is Timestamp) {
      return rawAnchor.millisecondsSinceEpoch + leadMs;
    }
    return null;
  }

  /// Resolves the authoritative server-clock deadline (in epoch ms) for an
  /// active question. Prefers Firestore's server-stamped `timerAnchorAt` +
  /// `timerLeadInMs` + `timerAnchorDurationMs` (which eliminates client
  /// write-RTT and sender clock bias completely), falling back cleanly to
  /// `questionEndsAtServerMs` / `questionEndsAtMs` while pending server ack.
  static int? resolveAuthoritativeEndsAtMs(Map<String, dynamic>? quizData) {
    if (quizData == null) return null;
    final dynamic rawAnchor = quizData['timerAnchorAt'];
    final dynamic rawDurationMs = quizData['timerAnchorDurationMs'];
    final dynamic rawLead = quizData['timerLeadInMs'];
    final int leadMs = rawLead is num
        ? rawLead.toInt().clamp(0, 5000)
        : (int.tryParse(rawLead?.toString() ?? '') ?? 0).clamp(0, 5000);
    final int? durationMs = rawDurationMs is num
        ? rawDurationMs.toInt()
        : int.tryParse(rawDurationMs?.toString() ?? '');
    if (rawAnchor is Timestamp && durationMs != null && durationMs > 0) {
      return rawAnchor.millisecondsSinceEpoch + leadMs + durationMs;
    }

    final dynamic rawEnds =
        quizData['questionEndsAtServerMs'] ?? quizData['questionEndsAtMs'];
    final int? parsedEnds = rawEnds is num
        ? rawEnds.toInt()
        : int.tryParse(rawEnds?.toString() ?? '');
    return (parsedEnds != null && parsedEnds > 0) ? parsedEnds : null;
  }

  /// Computes the synchronized 3-2-1-GO countdown display value (`3`, `2`, `1`,
  /// or `0` for `GO!`) from a shared Firestore server-clock start timestamp.
  int computeCountdownValue({
    required int startServerMs,
    int durationSeconds = 3,
  }) {
    final int elapsedMs = nowMs - startServerMs;
    if (elapsedMs < 0) return durationSeconds;
    final int step = elapsedMs ~/ 1000;
    final int remaining = durationSeconds - step;
    return remaining > 0 ? remaining : 0;
  }

  /// Computes the synchronized remaining question seconds from a shared
  /// server-clock deadline timestamp, clamped strictly to [maxSeconds] so
  /// Contestants never display more time than Admin configured.
  int computeRemainingSeconds({
    required int endsAtServerMs,
    int? maxSeconds,
  }) {
    final int remMs = endsAtServerMs - nowMs;
    if (remMs <= 0) return 0;
    final int secs = (remMs + 999) ~/ 1000;
    if (maxSeconds != null && maxSeconds > 0 && secs > maxSeconds) {
      return maxSeconds;
    }
    return secs;
  }

  static int? _asPositiveInt(dynamic value) {
    if (value is num) {
      final v = value.toInt();
      return v > 0 ? v : null;
    }
    if (value is String) {
      final parsed = int.tryParse(value.trim());
      if (parsed != null && parsed > 0) return parsed;
    }
    return null;
  }

  static String _normKey(String raw) =>
      raw.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  static int? _extractTimerFromMap(dynamic raw) {
    if (raw is! Map) return null;
    return _asPositiveInt(
      raw['timerSeconds'] ??
          raw['timer_seconds'] ??
          raw['timer'] ??
          raw['timeLimit'] ??
          raw['time_limit'] ??
          raw['seconds'] ??
          raw['duration'] ??
          raw['durationSeconds'] ??
          raw['questionTimer'],
    );
  }

  /// Resolves the exact Admin-configured timer duration (in seconds) for a
  /// regular level or tie-breaker question.
  ///
  /// Priority for Tie Breaker:
  ///   1. Per-question explicit override (`questionData.timerSeconds/timer/timeLimit`)
  ///   2. Session `tieBreakerTimerSeconds` / `tieBreakerSettings.timerSeconds`
  ///   3. Session `levelSettings['Tie Breaker'].timerSeconds`
  ///   4. Default 30s
  ///
  /// Priority for Regular Levels:
  ///   1. Session `levelSettings` matching `Level X` (case/spacing insensitive)
  ///   2. Session top-level `levelXTimer` / `timerSeconds`
  ///   3. Per-question explicit `timerSeconds/timer/timeLimit`
  ///   4. Default 30s
  static int resolveConfiguredTimerSeconds({
    required Map<String, dynamic>? quizData,
    required int level,
    Map<String, dynamic>? questionData,
    bool isTieBreaker = false,
  }) {
    final data = quizData ?? const <String, dynamic>{};

    // Helper to search levelSettings maps flexibly (case/whitespace insensitive).
    int? findInLevelSettings(bool searchTieBreaker) {
      final sources = <dynamic>[
        data['levelSettings'],
        data['level_settings'],
        if (data['settings'] is Map) (data['settings'] as Map)['levelSettings'],
        if (data['quizSettings'] is Map)
          (data['quizSettings'] as Map)['levelSettings'],
      ];
      for (final rawSettings in sources) {
        if (rawSettings is! Map) continue;
        for (final entry in rawSettings.entries) {
          final norm = _normKey(entry.key.toString());
          final bool matches = searchTieBreaker
              ? (norm == 'tiebreaker' || norm == 'tb')
              : (norm == 'level$level' || norm == '$level');
          if (matches) {
            final found = _extractTimerFromMap(entry.value) ??
                _asPositiveInt(entry.value);
            if (found != null) return found;
          }
        }
      }
      return null;
    }

    if (isTieBreaker) {
      final qTimer = _extractTimerFromMap(questionData);
      if (qTimer != null) return qTimer;

      final tbTop = _asPositiveInt(data['tieBreakerTimerSeconds']) ??
          _extractTimerFromMap(data['tieBreakerSettings']) ??
          findInLevelSettings(true);
      if (tbTop != null) return tbTop;

      return 30;
    }

    // Regular level: Admin's Level Settings ALWAYS takes precedence so stale
    // question-bank defaults never override the Admin-configured level timer.
    final levelTimer = findInLevelSettings(false);
    if (levelTimer != null) return levelTimer;

    // Top-level session level timer keys (backward compatibility)
    final topLevelTimer = _asPositiveInt(
      data['level${level}Timer'] ??
          data['level${level}TimerSeconds'] ??
          data['level_${level}_timer'] ??
          data['level_${level}_timer_seconds'] ??
          data['timerSeconds'] ??
          data['timeLimit'],
    );
    if (topLevelTimer != null) return topLevelTimer;

    // Fallback to per-question timer if configured without levelSettings
    final qTimer = _extractTimerFromMap(questionData);
    if (qTimer != null) return qTimer;

    return 30;
  }
}
