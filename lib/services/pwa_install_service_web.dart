import 'dart:js_interop';

@JS('technowizPwa')
extension type _TechNoWizPwaJS(JSObject _) implements JSObject {
  external bool isStandalone();
  external bool isIos();
  external bool canInstall();
  external JSPromise<JSString> promptInstall();
}

@JS('technowizPwa')
external _TechNoWizPwaJS? get _pwaBridge;

@JS('window.addEventListener')
external void _addWindowEventListener(String type, JSFunction listener);

bool _listenerAttached = false;
final List<void Function()> _listeners = [];

void _ensureListenerAttached() {
  if (_listenerAttached) return;
  _listenerAttached = true;
  try {
    _addWindowEventListener(
      'technowiz-pwa-change',
      (() {
        for (final cb in List<void Function()>.from(_listeners)) {
          try {
            cb();
          } catch (_) {}
        }
      }).toJS,
    );
  } catch (_) {}
}

bool pwaIsStandaloneImpl() {
  try {
    return _pwaBridge?.isStandalone() ?? false;
  } catch (_) {
    return false;
  }
}

bool pwaIsIosImpl() {
  try {
    return _pwaBridge?.isIos() ?? false;
  } catch (_) {
    return false;
  }
}

bool pwaCanInstallImpl() {
  try {
    return _pwaBridge?.canInstall() ?? false;
  } catch (_) {
    return false;
  }
}

Future<String> pwaPromptInstallImpl() async {
  try {
    final bridge = _pwaBridge;
    if (bridge == null) return 'unavailable';
    final result = await bridge.promptInstall().toDart;
    return result.toDart;
  } catch (_) {
    return 'unavailable';
  }
}

void pwaListenAvailabilityImpl(void Function() onChanged) {
  _ensureListenerAttached();
  if (!_listeners.contains(onChanged)) {
    _listeners.add(onChanged);
  }
}

void pwaRemoveListenerImpl(void Function() onChanged) {
  _listeners.remove(onChanged);
}
