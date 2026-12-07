import 'dart:js_interop';

@JS('technowizQuizLock')
extension type _TechNoWizQuizLockJS(JSObject _) implements JSObject {
  external void enable();
  external void disable();
  external bool isLocked();
}

@JS('technowizQuizLock')
external _TechNoWizQuizLockJS? get _quizLockBridge;

@JS('window.addEventListener')
external void _addWindowEventListener(String type, JSFunction listener);

bool _listenerAttached = false;
void Function(String reason)? _activeCallback;

void _ensureListenerAttached() {
  if (_listenerAttached) return;
  _listenerAttached = true;
  try {
    _addWindowEventListener(
      'technowiz-quiz-nav-blocked',
      ((JSAny? event) {
        String reason = 'navigation';
        try {
          if (event != null && event.isA<JSObject>()) {
            final obj = event as JSObject;
            final detail = _getEventDetail(obj);
            if (detail != null && detail.isNotEmpty) {
              reason = detail;
            }
          }
        } catch (_) {}
        try {
          _activeCallback?.call(reason);
        } catch (_) {}
      }).toJS,
    );
  } catch (_) {}
}

@JS('Reflect.get')
external JSAny? _reflectGet(JSObject target, JSString key);

String? _getEventDetail(JSObject event) {
  final raw = _reflectGet(event, 'detail'.toJS);
  if (raw != null && raw.isA<JSString>()) {
    return (raw as JSString).toDart;
  }
  return null;
}

void enableRefreshBlocker({void Function(String reason)? onBlockedAttempt}) {
  _activeCallback = onBlockedAttempt;
  _ensureListenerAttached();
  try {
    _quizLockBridge?.enable();
  } catch (_) {}
}

void disableRefreshBlocker() {
  _activeCallback = null;
  try {
    _quizLockBridge?.disable();
  } catch (_) {}
}
