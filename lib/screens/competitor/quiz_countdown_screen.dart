import 'dart:async';
import 'package:flutter/material.dart';
import 'technowiz_theme.dart';
import '../../services/server_clock_service.dart';

/// Standard synchronized countdown screen for Contestants
/// styled with the signature TechNoWiz light-mint circuit background.
///
/// When [countdownStartServerMs] is provided, computes `3 -> 2 -> 1 -> GO!`
/// directly from the shared Firestore server clock so Quiz Master and every
/// Contestant flip digits on the exact same millisecond.
class QuizCountdownScreen extends StatefulWidget {
  final int countdown;
  final int questionNumber;
  final int? currentLevel;
  final bool isTieBreaker;
  final int? countdownStartServerMs;
  final int countdownDurationSeconds;

  const QuizCountdownScreen({
    super.key,
    required this.countdown,
    this.questionNumber = 1,
    this.currentLevel,
    this.isTieBreaker = false,
    this.countdownStartServerMs,
    this.countdownDurationSeconds = 3,
  });

  static const Color primaryGreen = Color(0xFF16A34A);
  static const Color darkGreen = Color(0xFF166534);
  static const Color lightGreen = Color(0xFFF0FDF4);
  static const Color softGreen = Color(0xFFE8F7EC);
  static const Color borderGreen = Color(0xFFDCEFE1);

  @override
  State<QuizCountdownScreen> createState() => _QuizCountdownScreenState();
}

class _QuizCountdownScreenState extends State<QuizCountdownScreen> {
  Timer? _syncTimer;
  late int _displayCountdown;

  int _computeDisplayCountdown() {
    final startMs = widget.countdownStartServerMs;
    if (startMs != null && startMs > 0) {
      return ServerClockService.instance.computeCountdownValue(
        startServerMs: startMs,
        durationSeconds: widget.countdownDurationSeconds,
      );
    }
    return widget.countdown;
  }

  void _onClockSynced() {
    if (!mounted) return;
    final next = _computeDisplayCountdown();
    if (next != _displayCountdown) {
      setState(() => _displayCountdown = next);
    }
  }

  void _configureTicker() {
    _syncTimer?.cancel();
    _syncTimer = null;
    _displayCountdown = _computeDisplayCountdown();
    if (widget.countdownStartServerMs != null &&
        widget.countdownStartServerMs! > 0) {
      _syncTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
        if (!mounted) return;
        final next = _computeDisplayCountdown();
        if (next != _displayCountdown) {
          setState(() => _displayCountdown = next);
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    ServerClockService.instance.addSyncListener(_onClockSynced);
    if (!ServerClockService.instance.hasSynced) {
      ServerClockService.instance.sync();
    }
    _configureTicker();
  }

  @override
  void didUpdateWidget(covariant QuizCountdownScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.countdownStartServerMs != widget.countdownStartServerMs ||
        oldWidget.countdownDurationSeconds != widget.countdownDurationSeconds ||
        oldWidget.countdown != widget.countdown) {
      _configureTicker();
    }
  }

  @override
  void dispose() {
    ServerClockService.instance.removeSyncListener(_onClockSynced);
    _syncTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final int activeCountdown = _displayCountdown;
    final bool isGo = activeCountdown <= 0;
    final bool isTieBreaker = widget.isTieBreaker;
    final int questionNumber = widget.questionNumber;
    final int? currentLevel = widget.currentLevel;

    return TechCircuitBackground(
      baseColor: QuizCountdownScreen.lightGreen,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SizedBox.expand(
          child: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final double shortestSide =
                    constraints.maxWidth < constraints.maxHeight
                        ? constraints.maxWidth
                        : constraints.maxHeight;
                final double headingSize = (shortestSide * 0.045).clamp(
                  16.0,
                  24.0,
                );
                final double numberSize = (shortestSide * 0.22).clamp(
                  68.0,
                  116.0,
                );

                return Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 24,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // Pill badge with bolt icon
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFFDCFCE7),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: const Color(0xFF86EFAC),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.bolt_rounded,
                                size: 18,
                                color: Color(0xFF15803D),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                isTieBreaker ? 'TIE BREAKER' : 'READY!!',
                                style: const TextStyle(
                                  color: Color(0xFF15803D),
                                  fontSize: 13,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 1.0,
                                ),
                              ),
                            ],
                          ),
                        ),
                        SizedBox(height: shortestSide * 0.075),
                        // Circular badge with animated countdown number
                        Container(
                          width: (numberSize * 1.5).clamp(130.0, 175.0),
                          height: (numberSize * 1.5).clamp(130.0, 175.0),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: const Color(0xFF86EFAC),
                              width: 3.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: QuizCountdownScreen.primaryGreen
                                    .withValues(alpha: 0.12),
                                blurRadius: 24,
                                spreadRadius: 2,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          alignment: Alignment.center,
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 240),
                            transitionBuilder: (child, animation) =>
                                ScaleTransition(
                              scale: CurvedAnimation(
                                parent: animation,
                                curve: Curves.easeOutBack,
                              ),
                              child: FadeTransition(
                                opacity: animation,
                                child: child,
                              ),
                            ),
                            child: Text(
                              isGo ? 'GO!' : '$activeCountdown',
                              key: ValueKey<int>(activeCountdown),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: QuizCountdownScreen.darkGreen,
                                fontSize: isGo
                                    ? (headingSize * 2.0)
                                    : (numberSize * 0.85),
                                height: 1.0,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                        ),
                        SizedBox(height: shortestSide * 0.075),
                        // Clean card with instruction
                        Container(
                          margin: const EdgeInsets.symmetric(horizontal: 16),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 22,
                            vertical: 14,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: const Color(0xFFE2E8F0),
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.04),
                                blurRadius: 10,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Text(
                            isTieBreaker
                                ? 'Tie Breaker Question $questionNumber'
                                : (currentLevel != null
                                    ? 'Level $currentLevel, Question $questionNumber'
                                    : 'Question $questionNumber'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: QuizCountdownScreen.darkGreen,
                              fontSize:
                                  (shortestSide * 0.042).clamp(14.0, 18.0),
                              fontWeight: FontWeight.w800,
                              height: 1.3,
                              letterSpacing: 0.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
