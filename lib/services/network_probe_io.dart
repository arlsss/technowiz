import 'dart:async';
import 'dart:io';

bool platformIsNavigatorOnlineImpl() => true;

void platformListenConnectivityImpl(void Function(bool online) onChanged) {}

void platformRemoveConnectivityListenerImpl(
  void Function(bool online) onChanged,
) {}

Future<bool> platformProbeInternetImpl({
  Duration timeout = const Duration(milliseconds: 3500),
}) async {
  // Fast-path: if there are zero active non-loopback network interfaces
  // (Wi-Fi and mobile data are literally off), report offline immediately.
  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      includeLinkLocal: false,
    );
    if (interfaces.isEmpty) {
      return false;
    }
  } catch (_) {
    // Some restricted environments block interface listing; continue to DNS probe.
  }

  for (final host in const ['firestore.googleapis.com', 'google.com']) {
    try {
      final result = await InternetAddress.lookup(host).timeout(timeout);
      if (result.isNotEmpty && result.first.rawAddress.isNotEmpty) {
        return true;
      }
    } catch (_) {
      // Try fallback host before reporting offline.
    }
  }
  return false;
}
