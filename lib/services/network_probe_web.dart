import 'dart:js_interop';

@JS('technowizNetwork')
extension type _TechNoWizNetworkJS(JSObject _) implements JSObject {
  external bool isOnline();
  external JSPromise<JSBoolean> probe(int timeoutMs);
}

@JS('technowizNetwork')
external _TechNoWizNetworkJS? get _networkBridge;

@JS('navigator.onLine')
external bool? get _navigatorOnLine;

@JS('window.addEventListener')
external void _addWindowEventListener(String type, JSFunction listener);

bool _listenersAttached = false;
final List<void Function(bool online)> _listeners = [];

void _notify(bool online) {
  for (final cb in List<void Function(bool online)>.from(_listeners)) {
    try {
      cb(online);
    } catch (_) {}
  }
}

void _ensureListenersAttached() {
  if (_listenersAttached) return;
  _listenersAttached = true;
  try {
    _addWindowEventListener(
      'online',
      (() => _notify(true)).toJS,
    );
    _addWindowEventListener(
      'offline',
      (() => _notify(false)).toJS,
    );
  } catch (_) {}
}

bool platformIsNavigatorOnlineImpl() {
  try {
    final bridge = _networkBridge;
    if (bridge != null) return bridge.isOnline();
    return _navigatorOnLine ?? true;
  } catch (_) {
    return true;
  }
}

void platformListenConnectivityImpl(void Function(bool online) onChanged) {
  _ensureListenersAttached();
  if (!_listeners.contains(onChanged)) {
    _listeners.add(onChanged);
  }
}

void platformRemoveConnectivityListenerImpl(
  void Function(bool online) onChanged,
) {
  _listeners.remove(onChanged);
}

Future<bool> platformProbeInternetImpl({
  Duration timeout = const Duration(milliseconds: 3500),
}) async {
  if (!platformIsNavigatorOnlineImpl()) {
    return false;
  }
  try {
    final bridge = _networkBridge;
    if (bridge != null) {
      final result = await bridge.probe(timeout.inMilliseconds).toDart;
      return result.toDart;
    }
    return platformIsNavigatorOnlineImpl();
  } catch (_) {
    return false;
  }
}
