import 'dart:async';
import 'package:flutter/widgets.dart';

import 'network_probe.dart';
import 'server_clock_service.dart';
import 'user_presence_service.dart';

/// Visual network state displayed by the global [NetworkStatusOverlay].
enum NetworkVisualState {
  /// Connection is healthy — no top banner, page interactive.
  online,

  /// Connection is lost or unstable — red/amber "Unstable Network" top banner
  /// and page frozen in place until connection recovers.
  unstable,

  /// Connection just returned — green "Stable Network" top banner for a few
  /// seconds while pages re-sync with Firestore.
  restored,
}

typedef NetworkProbeFn = Future<bool> Function({Duration timeout});

/// Centralized real-time network monitor for ALL user roles (Admin, Quiz Master,
/// Contestant, and unauthenticated screens).
///
/// - Detects instant browser `offline`/`online` events on Web and actively
///   probes internet reachability on both Web and Native without consuming
///   Firestore reads.
/// - Freezes UI interactions while [isOffline] is true.
/// - On recovery, shows the green "Stable Network" banner, re-syncs
///   [ServerClockService] + [UserPresenceService], and notifies all active
///   screens via [addReconnectListener] / [reconnectEpoch] so users immediately
///   catch up to whatever page/question other participants are currently on.
class NetworkConnectionService with WidgetsBindingObserver {
  NetworkConnectionService._();
  static final NetworkConnectionService instance = NetworkConnectionService._();

  static const Duration _onlinePollInterval = Duration(seconds: 5);
  static const Duration _offlinePollInterval = Duration(seconds: 2);
  static const Duration _quickRetryDelay = Duration(milliseconds: 1200);
  static const Duration _resumeGraceDelay = Duration(milliseconds: 650);
  static const Duration _restoredBannerDuration = Duration(milliseconds: 3200);

  final ValueNotifier<NetworkVisualState> visualState =
      ValueNotifier<NetworkVisualState>(NetworkVisualState.online);

  /// Increments every time the device recovers from an unstable/offline state.
  final ValueNotifier<int> reconnectEpoch = ValueNotifier<int>(0);

  /// True while [SplashScreen] is intentionally holding on the splash loading
  /// screen with a "No Connection" state at app startup so the splash UI stays
  /// sharp without a dark blur scrim over its own loading indicator.
  final ValueNotifier<bool> splashHoldingOffline = ValueNotifier<bool>(false);

  bool _initialized = false;
  bool _observerRegistered = false;
  bool _probeInFlight = false;
  bool _isAppInForeground = true;
  int _consecutiveFailures = 0;

  Timer? _pollTimer;
  Timer? _quickRetryTimer;
  Timer? _resumeCheckTimer;
  Timer? _restoredHideTimer;

  NetworkProbeFn _probeFn = platformProbeInternet;
  final List<VoidCallback> _reconnectListeners = [];

  bool get isOffline => visualState.value == NetworkVisualState.unstable;
  bool get isOnline => !isOffline;

  void addReconnectListener(VoidCallback listener) {
    if (!_reconnectListeners.contains(listener)) {
      _reconnectListeners.add(listener);
    }
  }

  void removeReconnectListener(VoidCallback listener) {
    _reconnectListeners.remove(listener);
  }

  /// Starts global connectivity monitoring. Safe to call multiple times.
  void init({NetworkProbeFn? customProbe}) {
    if (customProbe != null) {
      _probeFn = customProbe;
    }
    if (_initialized) return;
    _initialized = true;

    if (!_observerRegistered) {
      try {
        WidgetsBinding.instance.addObserver(this);
        _observerRegistered = true;
      } catch (_) {}
    }

    platformListenConnectivity(_handlePlatformConnectivityEvent);

    if (!platformIsNavigatorOnline()) {
      _markUnstable();
    } else {
      _scheduleNextPoll(_onlinePollInterval);
    }
  }

  void _handlePlatformConnectivityEvent(bool browserOnline) {
    if (!_isAppInForeground) return;
    if (!browserOnline) {
      _markUnstable();
    } else {
      // Confirm real reachability right away before declaring Stable Network.
      unawaited(checkNow(forceConfirmOnline: true));
    }
  }

  /// Performs a strict startup reachability check used by [SplashScreen].
  /// If the device has no internet (or is attached to a dead router), marks
  /// the app unstable right away so SplashScreen stays loading with
  /// "No Connection" until connectivity returns.
  Future<bool> verifyStartupConnection() async {
    if (isOffline || !platformIsNavigatorOnline()) {
      _markUnstable();
      return false;
    }
    final bool firstTry = await checkNow(forceConfirmOnline: true);
    if (firstTry) return true;
    if (isOffline) return false;

    await Future<void>.delayed(const Duration(milliseconds: 650));
    final bool secondTry = await checkNow(forceConfirmOnline: true);
    if (!secondTry) {
      _markUnstable();
    }
    return secondTry;
  }

  /// Runs an immediate connectivity probe (e.g., on app resume or manual check).
  Future<bool> checkNow({bool forceConfirmOnline = false}) async {
    if (!_isAppInForeground) {
      return isOnline;
    }
    if (_probeInFlight) {
      return isOnline;
    }
    _probeInFlight = true;
    try {
      if (!platformIsNavigatorOnline()) {
        if (_isAppInForeground) {
          _markUnstable();
        }
        return false;
      }
      final bool reachable = await _probeFn(
        timeout: const Duration(milliseconds: 3500),
      );
      // If the user backgrounded/minimized the app while the probe was in flight,
      // Android may have cut background socket access — ignore the result completely
      // so we never show a false Unstable/Stable Network banner on return.
      if (!_isAppInForeground) {
        return isOnline;
      }
      if (reachable) {
        _consecutiveFailures = 0;
        _quickRetryTimer?.cancel();
        _quickRetryTimer = null;
        if (isOffline || forceConfirmOnline && isOffline) {
          _markRestored();
        } else {
          _scheduleNextPoll(_onlinePollInterval);
        }
        return true;
      } else {
        _consecutiveFailures++;
        if (isOffline || _consecutiveFailures >= 2) {
          _markUnstable();
        } else {
          // Single transient failure: verify quickly before freezing UI.
          _quickRetryTimer?.cancel();
          _quickRetryTimer = Timer(_quickRetryDelay, () {
            if (_isAppInForeground) {
              unawaited(checkNow());
            }
          });
        }
        return false;
      }
    } catch (_) {
      if (!_isAppInForeground) {
        return isOnline;
      }
      _consecutiveFailures++;
      if (isOffline || _consecutiveFailures >= 2) {
        _markUnstable();
      }
      return false;
    } finally {
      _probeInFlight = false;
    }
  }

  void _markUnstable() {
    _restoredHideTimer?.cancel();
    _restoredHideTimer = null;
    _quickRetryTimer?.cancel();
    _quickRetryTimer = null;

    if (visualState.value != NetworkVisualState.unstable) {
      visualState.value = NetworkVisualState.unstable;
      debugPrint('NETWORK STATUS: Unstable Network (page frozen)');
    }
    _scheduleNextPoll(_offlinePollInterval);
  }

  void _markRestored() {
    _quickRetryTimer?.cancel();
    _quickRetryTimer = null;
    _consecutiveFailures = 0;

    final bool wasOffline = visualState.value == NetworkVisualState.unstable;
    visualState.value = NetworkVisualState.restored;
    debugPrint('NETWORK STATUS: Stable Network (connection restored)');

    if (wasOffline) {
      reconnectEpoch.value = reconnectEpoch.value + 1;
      _triggerPostReconnectSync();
      _notifyReconnectListeners();
    }

    _restoredHideTimer?.cancel();
    _restoredHideTimer = Timer(_restoredBannerDuration, () {
      if (visualState.value == NetworkVisualState.restored) {
        visualState.value = NetworkVisualState.online;
      }
    });

    _scheduleNextPoll(_onlinePollInterval);
  }

  void _triggerPostReconnectSync() {
    try {
      unawaited(
        ServerClockService.instance.sync(force: true).catchError((_) {}),
      );
    } catch (_) {}
    try {
      unawaited(
        UserPresenceService.instance.setOnline().catchError((_) {}),
      );
    } catch (_) {}
  }

  void _notifyReconnectListeners() {
    for (final listener in List<VoidCallback>.from(_reconnectListeners)) {
      try {
        listener();
      } catch (e) {
        debugPrint('NETWORK RECONNECT LISTENER ERROR: $e');
      }
    }
  }

  void _scheduleNextPoll(Duration delay) {
    _pollTimer?.cancel();
    if (!_isAppInForeground) return;
    _pollTimer = Timer(delay, () {
      if (_isAppInForeground) {
        unawaited(checkNow());
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isAppInForeground = true;
      _consecutiveFailures = 0;
      // Allow Android/iOS a brief moment to re-attach app sockets on resume
      // before probing, preventing false offline/online banners when returning
      // from background with Wi-Fi or mobile data still active.
      _resumeCheckTimer?.cancel();
      _resumeCheckTimer = Timer(_resumeGraceDelay, () {
        if (_isAppInForeground) {
          unawaited(checkNow());
        }
      });
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _isAppInForeground = false;
      _consecutiveFailures = 0;
      _pollTimer?.cancel();
      _pollTimer = null;
      _quickRetryTimer?.cancel();
      _quickRetryTimer = null;
      _resumeCheckTimer?.cancel();
      _resumeCheckTimer = null;
    }
  }

  @visibleForTesting
  void debugSetOfflineForTest() {
    _pollTimer?.cancel();
    _quickRetryTimer?.cancel();
    _restoredHideTimer?.cancel();
    _consecutiveFailures = 2;
    visualState.value = NetworkVisualState.unstable;
  }

  @visibleForTesting
  void debugSetOnlineForTest({
    Duration? restoredBannerDuration,
    bool triggerCloudSync = false,
  }) {
    _pollTimer?.cancel();
    _quickRetryTimer?.cancel();
    _consecutiveFailures = 0;

    final bool wasOffline = visualState.value == NetworkVisualState.unstable;
    visualState.value = NetworkVisualState.restored;

    if (wasOffline) {
      reconnectEpoch.value = reconnectEpoch.value + 1;
      if (triggerCloudSync) {
        _triggerPostReconnectSync();
      }
      _notifyReconnectListeners();
    }

    _restoredHideTimer?.cancel();
    _restoredHideTimer = Timer(
      restoredBannerDuration ?? _restoredBannerDuration,
      () {
        if (visualState.value == NetworkVisualState.restored) {
          visualState.value = NetworkVisualState.online;
        }
      },
    );
  }

  @visibleForTesting
  void resetForTest() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _quickRetryTimer?.cancel();
    _quickRetryTimer = null;
    _resumeCheckTimer?.cancel();
    _resumeCheckTimer = null;
    _restoredHideTimer?.cancel();
    _restoredHideTimer = null;
    _initialized = false;
    _probeInFlight = false;
    _isAppInForeground = true;
    _consecutiveFailures = 0;
    _probeFn = platformProbeInternet;
    _reconnectListeners.clear();
    visualState.value = NetworkVisualState.online;
    reconnectEpoch.value = 0;
    splashHoldingOffline.value = false;
  }
}
