import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../services/network_connection_service.dart';

/// App-wide overlay mounted in [MaterialApp.builder] so ALL roles (Admin,
/// Quiz Master, Contestant, and Login/Registration screens) share the exact
/// same network resilience UX:
///
/// - Offline / unstable: displays a top "Unstable Network" banner and freezes
///   the current screen right where it stopped (blocking touches/inputs while
///   keeping the page visible behind a subtle frosted scrim).
/// - Back online: immediately unfreezes the page and displays a green
///   "Stable Network" top banner while screens catch up to live server state.
class NetworkStatusOverlay extends StatefulWidget {
  final Widget child;

  const NetworkStatusOverlay({super.key, required this.child});

  @override
  State<NetworkStatusOverlay> createState() => _NetworkStatusOverlayState();
}

class _NetworkStatusOverlayState extends State<NetworkStatusOverlay> {
  NetworkVisualState _lastState = NetworkConnectionService.instance.visualState.value;

  @override
  void initState() {
    super.initState();
    NetworkConnectionService.instance.visualState.addListener(_onStateChanged);
    NetworkConnectionService.instance.splashHoldingOffline.addListener(
      _onSplashHoldingChanged,
    );
  }

  void _safeRebuild() {
    if (!mounted) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.transientCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          setState(() {});
        }
      });
    } else {
      setState(() {});
    }
  }

  void _onSplashHoldingChanged() {
    _safeRebuild();
  }

  void _onStateChanged() {
    final next = NetworkConnectionService.instance.visualState.value;
    if (next == NetworkVisualState.unstable &&
        _lastState != NetworkVisualState.unstable) {
      // Dismiss any open soft keyboard / text focus while the screen is frozen.
      FocusManager.instance.primaryFocus?.unfocus();
    }
    _lastState = next;
    _safeRebuild();
  }

  @override
  void dispose() {
    NetworkConnectionService.instance.visualState.removeListener(_onStateChanged);
    NetworkConnectionService.instance.splashHoldingOffline.removeListener(
      _onSplashHoldingChanged,
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final NetworkVisualState state =
        NetworkConnectionService.instance.visualState.value;
    final bool isFrozen = state == NetworkVisualState.unstable;
    final bool isSplashHolding =
        NetworkConnectionService.instance.splashHoldingOffline.value;
    final bool showBanner = state != NetworkVisualState.online;

    return Stack(
      fit: StackFit.expand,
      children: [
        // Freeze the active screen right where connection was lost without
        // unmounting or losing visual context.
        AbsorbPointer(
          absorbing: isFrozen && !isSplashHolding,
          child: widget.child,
        ),

        // Subtle frosted freeze layer so the user immediately sees the page
        // is paused in place while reconnecting. Skipped while SplashScreen
        // itself displays its crisp continuous "No Connection" loading view.
        if (isFrozen && !isSplashHolding)
          Positioned.fill(
            child: AbsorbPointer(
              absorbing: true,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 1.5, sigmaY: 1.5),
                child: const ColoredBox(
                  color: Color(0x380F172A),
                ),
              ),
            ),
          ),

        // Top floating status banner ("Unstable Network" / green "Stable Network")
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: IgnorePointer(
            ignoring: !showBanner,
            child: SafeArea(
              bottom: false,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 260),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) {
                  return SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, -1),
                      end: Offset.zero,
                    ).animate(animation),
                    child: FadeTransition(opacity: animation, child: child),
                  );
                },
                child: showBanner
                    ? _buildTopBanner(state)
                    : const SizedBox.shrink(key: ValueKey('network_hidden')),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTopBanner(NetworkVisualState state) {
    final bool isUnstable = state == NetworkVisualState.unstable;
    final Color bgColor = isUnstable
        ? const Color(0xFFDC2626) // Vivid alert red
        : const Color(0xFF16A34A); // Vibrant stable green
    final Color borderColor = isUnstable
        ? const Color(0xFFFCA5A5)
        : const Color(0xFF86EFAC);

    return Material(
      key: ValueKey<NetworkVisualState>(state),
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: borderColor.withValues(alpha: 0.65),
                  width: 1.2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: bgColor.withValues(alpha: 0.35),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.18),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isUnstable
                          ? Icons.wifi_off_rounded
                          : Icons.wifi_rounded,
                      color: Colors.white,
                      size: 18,
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isUnstable ? 'Unstable Network' : 'Stable Network',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.2,
                            height: 1.15,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isUnstable
                              ? 'Connection lost. Waiting to reconnect...'
                              : 'Back online. Syncing latest screen...',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.92),
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            height: 1.2,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isUnstable)
                    const Padding(
                      padding: EdgeInsets.only(left: 8),
                      child: SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            Colors.white,
                          ),
                        ),
                      ),
                    )
                  else
                    const Padding(
                      padding: EdgeInsets.only(left: 8),
                      child: Icon(
                        Icons.check_circle_rounded,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
