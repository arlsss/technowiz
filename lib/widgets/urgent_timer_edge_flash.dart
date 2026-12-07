import 'package:flutter/material.dart';

/// Wraps a screen (e.g. the Contestant Quiz Screen) with an urgent flashing red
/// full-screen edge glow ("kidlap-kidlap" around all four sides) when [active]
/// is true (e.g. remaining timer is 5 seconds or less).
///
/// Wrapped in [IgnorePointer] so contestants can continue tapping choices or
/// typing answers without any touch interference.
class UrgentTimerEdgeFlash extends StatefulWidget {
  final bool active;
  final Widget child;

  const UrgentTimerEdgeFlash({
    super.key,
    required this.active,
    required this.child,
  });

  @override
  State<UrgentTimerEdgeFlash> createState() => _UrgentTimerEdgeFlashState();
}

class _UrgentTimerEdgeFlashState extends State<UrgentTimerEdgeFlash>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _pulse;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _pulse = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOut,
    );
    if (widget.active) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant UrgentTimerEdgeFlash oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _controller.repeat(reverse: true);
    } else if (!widget.active && oldWidget.active) {
      _controller.stop();
      _controller.value = 0.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (widget.active)
          Positioned.fill(
            child: IgnorePointer(
              ignoring: true,
              child: AnimatedBuilder(
                animation: _pulse,
                builder: (context, _) {
                  return CustomPaint(
                    key: const ValueKey('urgent_timer_edge_flash_paint'),
                    painter: _UrgentRedEdgeGlowPainter(intensity: _pulse.value),
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}

class _UrgentRedEdgeGlowPainter extends CustomPainter {
  final double intensity;

  const _UrgentRedEdgeGlowPainter({required this.intensity});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final double shortestSide =
        size.width < size.height ? size.width : size.height;
    final double edgeDepth = (shortestSide * 0.14).clamp(40.0, 92.0);

    // Smooth flashing alpha values (bright vivid crimson at peak, softer glow at trough)
    final double edgePeakAlpha = 0.22 + (0.56 * intensity);
    final double edgeMidAlpha = 0.08 + (0.24 * intensity);
    final double borderAlpha = 0.40 + (0.58 * intensity);
    final double washAlpha = 0.02 + (0.07 * intensity);

    const Color vividRed = Color(0xFFEF4444);
    const Color deepRed = Color(0xFFDC2626);

    // Subtle full-screen pulsing red wash
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = vividRed.withValues(alpha: washAlpha),
    );

    // Top edge glow
    final topRect = Rect.fromLTWH(0, 0, size.width, edgeDepth);
    canvas.drawRect(
      topRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            deepRed.withValues(alpha: edgePeakAlpha),
            vividRed.withValues(alpha: edgeMidAlpha),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(topRect),
    );

    // Bottom edge glow
    final bottomRect = Rect.fromLTWH(
      0,
      size.height - edgeDepth,
      size.width,
      edgeDepth,
    );
    canvas.drawRect(
      bottomRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            deepRed.withValues(alpha: edgePeakAlpha),
            vividRed.withValues(alpha: edgeMidAlpha),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(bottomRect),
    );

    // Left edge glow
    final leftRect = Rect.fromLTWH(0, 0, edgeDepth, size.height);
    canvas.drawRect(
      leftRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            deepRed.withValues(alpha: edgePeakAlpha),
            vividRed.withValues(alpha: edgeMidAlpha),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(leftRect),
    );

    // Right edge glow
    final rightRect = Rect.fromLTWH(
      size.width - edgeDepth,
      0,
      edgeDepth,
      size.height,
    );
    canvas.drawRect(
      rightRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.centerRight,
          end: Alignment.centerLeft,
          colors: [
            deepRed.withValues(alpha: edgePeakAlpha),
            vividRed.withValues(alpha: edgeMidAlpha),
            Colors.transparent,
          ],
          stops: const [0.0, 0.42, 1.0],
        ).createShader(rightRect),
    );

    // Crisp pulsing red frame right along all 4 outer screen edges
    final double strokeWidth = 4.0 + (4.5 * intensity);
    final frameRect = Rect.fromLTWH(
      strokeWidth / 2,
      strokeWidth / 2,
      (size.width - strokeWidth).clamp(0.0, size.width),
      (size.height - strokeWidth).clamp(0.0, size.height),
    );
    canvas.drawRect(
      frameRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..color = vividRed.withValues(alpha: borderAlpha),
    );
  }

  @override
  bool shouldRepaint(covariant _UrgentRedEdgeGlowPainter oldDelegate) {
    return oldDelegate.intensity != intensity;
  }
}
