import 'network_probe_stub.dart'
    if (dart.library.js_interop) 'network_probe_web.dart'
    if (dart.library.io) 'network_probe_io.dart';

/// Returns the platform's immediate online hint (e.g. `navigator.onLine` on web).
bool platformIsNavigatorOnline() => platformIsNavigatorOnlineImpl();

/// Registers a callback invoked immediately when the OS/browser reports an
/// online/offline link change.
void platformListenConnectivity(void Function(bool online) onChanged) =>
    platformListenConnectivityImpl(onChanged);

/// Removes a previously registered connectivity callback.
void platformRemoveConnectivityListener(void Function(bool online) onChanged) =>
    platformRemoveConnectivityListenerImpl(onChanged);

/// Actively probes live internet/Firebase reachability without burning
/// Firestore reads or being fooled by Service Worker caches.
Future<bool> platformProbeInternet({
  Duration timeout = const Duration(milliseconds: 3500),
}) =>
    platformProbeInternetImpl(timeout: timeout);
