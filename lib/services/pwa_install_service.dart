import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'pwa_install_service_stub.dart'
    if (dart.library.js_interop) 'pwa_install_service_web.dart';

/// Cross-platform PWA installation helper for TechNoWiz Web.
/// On mobile/desktop native apps this is a no-op; on Web browsers it lets
/// users install TechNoWiz directly to their phone home screen.
class PwaInstallService {
  static bool get isStandalone => !kIsWeb || pwaIsStandaloneImpl();
  static bool get isIosWeb => kIsWeb && pwaIsIosImpl();
  static bool get canNativePrompt => kIsWeb && pwaCanInstallImpl();
  static bool get shouldShowInstallOption => kIsWeb && !isStandalone;

  static void addListener(void Function() onChanged) {
    if (!kIsWeb) return;
    pwaListenAvailabilityImpl(onChanged);
  }

  static void removeListener(void Function() onChanged) {
    if (!kIsWeb) return;
    pwaRemoveListenerImpl(onChanged);
  }

  static Future<String> promptInstall() async {
    if (!kIsWeb) return 'unavailable';
    return pwaPromptInstallImpl();
  }

  static Future<void> triggerInstallOrGuide(BuildContext context) async {
    if (!kIsWeb) return;

    if (canNativePrompt) {
      final outcome = await promptInstall();
      if (!context.mounted) return;
      if (outcome == 'accepted') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'TechNoWiz is being installed! Open it anytime from your Home Screen.',
            ),
            backgroundColor: Color(0xFF16A34A),
            duration: Duration(seconds: 5),
          ),
        );
        return;
      }
      if (outcome == 'dismissed') return;
    }

    if (!context.mounted) return;
    final bool ios = isIosWeb;
    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Row(
          children: [
            Icon(Icons.install_mobile_rounded, color: Color(0xFF2563EB)),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Install TechNoWiz App',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              ios
                  ? 'Install TechNoWiz directly on your iPhone/iPad from Safari:'
                  : 'Install TechNoWiz directly on your phone from your browser:',
              style: const TextStyle(
                fontSize: 13,
                color: Color(0xFF475569),
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            if (ios) ...[
              _stepRow('1', 'Tap the Share icon (↑) at the bottom of Safari.'),
              const SizedBox(height: 8),
              _stepRow('2', 'Scroll down and tap "Add to Home Screen".'),
              const SizedBox(height: 8),
              _stepRow('3', 'Tap "Add" — then open TechNoWiz from your Home Screen!'),
            ] else ...[
              _stepRow('1', 'Tap the browser menu (⋮) in the top-right corner.'),
              const SizedBox(height: 8),
              _stepRow('2', 'Tap "Install app" or "Add to Home screen".'),
              const SizedBox(height: 8),
              _stepRow('3', 'Tap "Install" — your login stays saved even when you close the app!'),
            ],
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF2563EB),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: const Text('GOT IT'),
          ),
        ],
      ),
    );
  }

  static Widget _stepRow(String number, String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: const Color(0xFFDBEAFE),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            number,
            style: const TextStyle(
              color: Color(0xFF1D4ED8),
              fontSize: 11.5,
              fontWeight: FontWeight.w900,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: Color(0xFF1E293B),
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}

/// Clean button shown only on Web when the user has not yet installed the PWA.
class PwaInstallButton extends StatefulWidget {
  const PwaInstallButton({super.key});

  @override
  State<PwaInstallButton> createState() => _PwaInstallButtonState();
}

class _PwaInstallButtonState extends State<PwaInstallButton> {
  void _onPwaStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    PwaInstallService.addListener(_onPwaStateChanged);
  }

  @override
  void dispose() {
    PwaInstallService.removeListener(_onPwaStateChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!PwaInstallService.shouldShowInstallOption) {
      return const SizedBox.shrink();
    }

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton.icon(
          onPressed: () => PwaInstallService.triggerInstallOrGuide(context),
          icon: const Icon(Icons.install_mobile_rounded, size: 18),
          label: const Text(
            'Install TechNoWiz App',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.3,
            ),
          ),
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF2563EB),
            backgroundColor: const Color(0xFFEFF6FF),
            side: const BorderSide(color: Color(0xFF93C5FD), width: 1.3),
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact pill button for dashboards/headers to install the PWA on Web.
/// Automatically hides itself once opened from the installed Home Screen app.
class PwaInstallChip extends StatefulWidget {
  final Color accentColor;

  const PwaInstallChip({
    super.key,
    this.accentColor = const Color(0xFF16A34A),
  });

  @override
  State<PwaInstallChip> createState() => _PwaInstallChipState();
}

class _PwaInstallChipState extends State<PwaInstallChip> {
  void _onPwaStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    PwaInstallService.addListener(_onPwaStateChanged);
  }

  @override
  void dispose() {
    PwaInstallService.removeListener(_onPwaStateChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!PwaInstallService.shouldShowInstallOption) {
      return const SizedBox.shrink();
    }

    return OutlinedButton.icon(
      onPressed: () => PwaInstallService.triggerInstallOrGuide(context),
      icon: Icon(
        Icons.install_mobile_rounded,
        size: 15,
        color: widget.accentColor,
      ),
      label: Text(
        'Install App',
        style: TextStyle(
          color: widget.accentColor,
          fontSize: 11.5,
          fontWeight: FontWeight.w800,
        ),
      ),
      style: OutlinedButton.styleFrom(
        backgroundColor: widget.accentColor.withValues(alpha: 0.08),
        side: BorderSide(
          color: widget.accentColor.withValues(alpha: 0.4),
          width: 1.1,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        minimumSize: const Size(0, 32),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
      ),
    );
  }
}
