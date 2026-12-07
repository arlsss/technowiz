import 'browser_nav_bridge_stub.dart'
    if (dart.library.js_interop) 'browser_nav_bridge_web.dart';

/// Returns the browser's current navigation type (`navigate`, `reload`, or
/// `back_forward` on web; `navigate` on non-web platforms).
String platformGetNavigationType() => platformGetNavigationTypeImpl();

/// Returns true (and clears the one-shot flag) if this page load/restore came
/// from browser Back/Forward history navigation.
bool platformConsumeBackForward() => platformConsumeBackForwardImpl();

/// Registers a callback invoked immediately if the browser restores this page
/// from Back-Forward Cache (BFCache) after clicking Back then Forward.
void platformListenBackForwardRestore(void Function() onRestored) =>
    platformListenBackForwardRestoreImpl(onRestored);

/// Removes a previously registered BFCache restore callback.
void platformRemoveBackForwardRestoreListener(void Function() onRestored) =>
    platformRemoveBackForwardRestoreListenerImpl(onRestored);
