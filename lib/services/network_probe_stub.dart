bool platformIsNavigatorOnlineImpl() => true;

void platformListenConnectivityImpl(void Function(bool online) onChanged) {}

void platformRemoveConnectivityListenerImpl(
  void Function(bool online) onChanged,
) {}

Future<bool> platformProbeInternetImpl({
  Duration timeout = const Duration(milliseconds: 3500),
}) async {
  return true;
}
