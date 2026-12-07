import 'dart:js_interop';

@JS('technowizBrowserNav')
extension type _TechNoWizBrowserNavJS(JSObject _) implements JSObject {
  external String getNavigationType();
  external bool isBackForwardPending();
  external bool consumeBackForward();
}

@JS('technowizBrowserNav')
external _TechNoWizBrowserNavJS? get _browserNavBridge;

@JS('window.addEventListener')
external void _addWindowEventListener(String type, JSFunction listener);

bool _listenerAttached = false;
final List<void Function()> _listeners = [];

void _ensureListenerAttached() {
  if (_listenerAttached) return;
  _listenerAttached = true;
  try {
    _addWindowEventListener(
      'technowiz-back-forward',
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

String platformGetNavigationTypeImpl() {
  try {
    return _browserNavBridge?.getNavigationType() ?? 'navigate';
  } catch (_) {
    return 'navigate';
  }
}

bool platformConsumeBackForwardImpl() {
  try {
    return _browserNavBridge?.consumeBackForward() ?? false;
  } catch (_) {
    return false;
  }
}

void platformListenBackForwardRestoreImpl(void Function() onRestored) {
  _ensureListenerAttached();
  if (!_listeners.contains(onRestored)) {
    _listeners.add(onRestored);
  }
}

void platformRemoveBackForwardRestoreListenerImpl(void Function() onRestored) {
  _listeners.remove(onRestored);
}
