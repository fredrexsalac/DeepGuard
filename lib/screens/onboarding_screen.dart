import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../theme/app_theme.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Onboarding slide data — clear, user-friendly presentation
// ─────────────────────────────────────────────────────────────────────────────

class _OnboardingSlideData {
  final String stepLabel;
  final String headline;
  final String body;

  const _OnboardingSlideData({
    required this.stepLabel,
    required this.headline,
    required this.body,
  });
}

const List<_OnboardingSlideData> _kPages = [
  _OnboardingSlideData(
    stepLabel: 'Welcome to DeepGuard',
    headline: 'Assess Media Authenticity',
    body:
        'Analyze photos and videos directly on your device to check for signs of AI generation or facial manipulation.',
  ),
  _OnboardingSlideData(
    stepLabel: 'Images & Videos',
    headline: 'Upload or Capture Media',
    body:
        'Select an image or video from your gallery, or capture a new sample with your camera and preview it before starting analysis.',
  ),
  _OnboardingSlideData(
    stepLabel: 'Transparent Analysis',
    headline: 'Clear AUTHENTIC & MANIPULATED Results',
    body:
        'Follow real-time facial and frame analysis stages and review clear AUTHENTIC or MANIPULATED verdicts with Grad-CAM visual explanations.',
  ),
];

// ─────────────────────────────────────────────────────────────────────────────
// Splash screen — biometric reticle & cyan forensic scan launch
// ─────────────────────────────────────────────────────────────────────────────

class SplashScreen extends StatefulWidget {
  final VoidCallback onDone;
  const SplashScreen({super.key, required this.onDone});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _scale;
  late final Animation<double> _scanSweep;
  late final Animation<double> _ringPulse;
  late final Animation<double> _textReveal;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1850),
    );
    _scale = Tween<double>(begin: 0.82, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.50, curve: Curves.easeOutBack),
      ),
    );
    _scanSweep = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.15, 0.86, curve: Curves.easeInOutCubic),
    );
    _ringPulse = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 0.92, curve: Curves.easeOutCubic),
    );
    _textReveal = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.28, 0.72, curve: Curves.easeOutCubic),
    );
    _controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        widget.onDone();
      }
    });
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = DeepGuardPalette.of(context);
    final reduceMotion = shouldReduceMotion(context);

    final emblem = ExcludeSemantics(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final sweep = reduceMotion ? 0.5 : _scanSweep.value;
          final pulse = reduceMotion ? 1.0 : _ringPulse.value;
          return SizedBox(
            width: 176,
            height: 176,
            child: CustomPaint(
              painter: _SplashReticlePainter(
                progress: pulse,
                scanProgress: sweep,
                primaryColor: palette.primary,
                accentColor: palette.accent,
              ),
              child: Center(
                child: ScaleTransition(
                  scale: reduceMotion ? const AlwaysStoppedAnimation(1.0) : _scale,
                  child: Container(
                    width: 102,
                    height: 102,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: palette.accent, width: 2),
                      boxShadow: [
                        BoxShadow(
                          color: palette.primary.withValues(alpha: 0.24),
                          blurRadius: 22,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(22),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.asset(
                            'assets/images/deepguard_logo.png',
                            fit: BoxFit.cover,
                          ),
                          if (!reduceMotion)
                            CustomPaint(
                              painter: _ScanBeamPainter(
                                progress: sweep,
                                accentColor: palette.accent,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );

    return Scaffold(
      backgroundColor: palette.backgroundPrimary,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                emblem,
                const SizedBox(height: 24),
                AnimatedBuilder(
                  animation: _controller,
                  builder: (context, child) {
                    final reveal = reduceMotion ? 1.0 : _textReveal.value;
                    return Opacity(
                      opacity: reveal,
                      child: Transform.translate(
                        offset: Offset(0, (1.0 - reveal) * 14.0),
                        child: child,
                      ),
                    );
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          'DEEPGUARD',
                          style: TextStyle(
                            color: palette.textPrimary,
                            fontSize: 28,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 3.0,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'AI-Powered Deepfake Detection',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: palette.primaryText,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SplashReticlePainter extends CustomPainter {
  final double progress;
  final double scanProgress;
  final Color primaryColor;
  final Color accentColor;

  const _SplashReticlePainter({
    required this.progress,
    required this.scanProgress,
    required this.primaryColor,
    required this.accentColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final outerRadius = (size.width / 2) - 4;

    // Expanding cyber-shockwave pulse ring
    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..color = primaryColor.withValues(
        alpha: (0.55 * (1.0 - progress * 0.65)).clamp(0.08, 0.55),
      );
    canvas.drawCircle(center, outerRadius * (0.72 + 0.28 * progress), ringPaint);

    // 12 orbital HUD tick marks
    final tickPaint = Paint()
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..color = primaryColor.withValues(alpha: 0.45);
    for (var i = 0; i < 12; i++) {
      final a = (i * math.pi / 6) + scanProgress * math.pi * 0.35;
      final rIn = outerRadius - (i % 3 == 0 ? 10.0 : 6.0);
      final rOut = outerRadius - 2.0;
      canvas.drawLine(
        center + Offset(math.cos(a) * rIn, math.sin(a) * rIn),
        center + Offset(math.cos(a) * rOut, math.sin(a) * rOut),
        tickPaint,
      );
    }

    // Outer clockwise segmented forensic arc
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..color = accentColor.withValues(alpha: 0.85);
    final startAngle = scanProgress * math.pi * 1.5;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: outerRadius - 10),
      startAngle,
      math.pi * 0.55,
      false,
      arcPaint,
    );
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: outerRadius - 10),
      startAngle + math.pi,
      math.pi * 0.55,
      false,
      arcPaint,
    );

    // Inner counter-rotating telemetry ring
    final innerArcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..color = primaryColor.withValues(alpha: 0.65);
    final innerAngle = -scanProgress * math.pi * 2.0;
    for (var k = 0; k < 3; k++) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: outerRadius - 18),
        innerAngle + k * (math.pi * 2 / 3),
        math.pi * 0.32,
        false,
        innerArcPaint,
      );
    }

    // Corner lock-on reticle snapping inward around the logo
    final snap = Curves.easeOutBack.transform(progress.clamp(0.0, 1.0));
    final bracketHalf = 66.0 - 8.0 * snap;
    final rect = Rect.fromCenter(
      center: center,
      width: bracketHalf * 2,
      height: bracketHalf * 2,
    );
    final bPaint = Paint()
      ..color = accentColor.withValues(alpha: 0.9)
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;
    const len = 12.0;
    canvas.drawLine(rect.topLeft, rect.topLeft + const Offset(len, 0), bPaint);
    canvas.drawLine(rect.topLeft, rect.topLeft + const Offset(0, len), bPaint);
    canvas.drawLine(rect.topRight, rect.topRight + const Offset(-len, 0), bPaint);
    canvas.drawLine(rect.topRight, rect.topRight + const Offset(0, len), bPaint);
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + const Offset(len, 0), bPaint);
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + const Offset(0, -len), bPaint);
    canvas.drawLine(rect.bottomRight, rect.bottomRight + const Offset(-len, 0), bPaint);
    canvas.drawLine(rect.bottomRight, rect.bottomRight + const Offset(0, -len), bPaint);
  }

  @override
  bool shouldRepaint(covariant _SplashReticlePainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.scanProgress != scanProgress;
}

class _ScanBeamPainter extends CustomPainter {
  final double progress;
  final Color accentColor;

  const _ScanBeamPainter({
    required this.progress,
    required this.accentColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0.01 || progress >= 0.99) return;
    final y = size.height * progress;
    final beamRect = Rect.fromLTWH(0, (y - 16).clamp(0.0, size.height), size.width, 32);
    final beamPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          accentColor.withValues(alpha: 0.0),
          accentColor.withValues(alpha: 0.45),
          accentColor.withValues(alpha: 0.0),
        ],
      ).createShader(beamRect);
    canvas.drawRect(beamRect, beamPaint);

    final linePaint = Paint()
      ..color = accentColor.withValues(alpha: 0.92)
      ..strokeWidth = 2.0;
    canvas.drawLine(Offset(0, y), Offset(size.width, y), linePaint);
  }

  @override
  bool shouldRepaint(covariant _ScanBeamPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

// ─────────────────────────────────────────────────────────────────────────────
// Onboarding carousel — deepfake-forensics animations + full accessibility
// ─────────────────────────────────────────────────────────────────────────────

class OnboardingScreen extends StatefulWidget {
  final VoidCallback onDone;
  const OnboardingScreen({super.key, required this.onDone});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with SingleTickerProviderStateMixin {
  final PageController _pageController = PageController();
  late final AnimationController _slideAnimController;
  int _page = 0;

  @override
  void initState() {
    super.initState();
    // Finite per-slide animation cycle so motion feels alive without blocking
    // automated test pumpAndSettle().
    _slideAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    )..forward();
  }

  @override
  void dispose() {
    _slideAnimController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  void _onPageChanged(int index) {
    setState(() => _page = index);
    if (!shouldReduceMotion(context)) {
      _slideAnimController
        ..reset()
        ..forward();
    }
  }

  void _next() {
    if (_page < _kPages.length - 1) {
      if (shouldReduceMotion(context)) {
        _pageController.jumpToPage(_page + 1);
      } else {
        _pageController.nextPage(
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
        );
      }
    } else {
      widget.onDone();
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = DeepGuardPalette.of(context);
    final isLastPage = _page == _kPages.length - 1;
    final reduceMotion = shouldReduceMotion(context);

    return Scaffold(
      backgroundColor: palette.backgroundPrimary,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar with accessible Skip button (omitted on final slide so
            // screen readers never focus an invisible element)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 16, 4),
              child: Row(
                children: [
                  Semantics(
                    label: 'Onboarding step ${_page + 1} of ${_kPages.length}',
                    child: ExcludeSemantics(
                      child: Text(
                        'Step ${_page + 1} of ${_kPages.length}',
                        style: TextStyle(
                          color: palette.textMuted,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (!isLastPage)
                    TextButton(
                      onPressed: widget.onDone,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(64, 48),
                      ),
                      child: const Text('Skip'),
                    )
                  else
                    const SizedBox(height: 48),
                ],
              ),
            ),

            // Slide pages — scrollable to support 200%+ dynamic font scaling
            Expanded(
              child: PageView.builder(
                controller: _pageController,
                itemCount: _kPages.length,
                onPageChanged: _onPageChanged,
                itemBuilder: (context, index) {
                  final slide = _kPages[index];
                  return SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(24, 12, 24, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const SizedBox(height: 12),
                        ExcludeSemantics(
                          child: AnimatedBuilder(
                            animation: _slideAnimController,
                            builder: (context, _) {
                              final t = reduceMotion
                                  ? 0.72
                                  : _slideAnimController.value;
                              return _ForensicOnboardingHero(
                                slideIndex: index,
                                progress: t,
                                palette: palette,
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: 26),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: palette.surfaceElevated,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: palette.border),
                          ),
                          child: Text(
                            slide.stepLabel,
                            style: TextStyle(
                              color: palette.primaryText,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                        Semantics(
                          header: true,
                          child: Text(
                            slide.headline,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: palette.textPrimary,
                              fontSize: 26,
                              fontWeight: FontWeight.w800,
                              height: 1.25,
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          slide.body,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: palette.textSecondary,
                            fontSize: 16,
                            height: 1.55,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),

            // Progress bar & primary navigation button
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: List.generate(_kPages.length, (i) {
                        final active = i == _page;
                        return AnimatedContainer(
                          duration: reduceMotion
                              ? Duration.zero
                              : const Duration(milliseconds: 220),
                          margin: const EdgeInsets.symmetric(horizontal: 4),
                          width: active ? 28 : 10,
                          height: 8,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(4),
                            color: active
                                ? palette.primaryButton
                                : palette.border,
                          ),
                        );
                      }),
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _next,
                      icon: Icon(
                        isLastPage
                            ? Icons.shield_rounded
                            : Icons.arrow_forward_rounded,
                        size: 20,
                      ),
                      label: Text(isLastPage ? 'Get Started' : 'Next'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Custom animated deepfake-forensics illustration per onboarding slide.
class _ForensicOnboardingHero extends StatelessWidget {
  final int slideIndex;
  final double progress;
  final DeepGuardPalette palette;

  const _ForensicOnboardingHero({
    required this.slideIndex,
    required this.progress,
    required this.palette,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 188,
      height: 188,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [
            palette.brandNavy.withValues(alpha: 0.96),
            palette.processingContainer,
          ],
        ),
        border: Border.all(
          color: palette.accent.withValues(alpha: 0.55),
          width: 2,
        ),
        boxShadow: [
          BoxShadow(
            color: palette.accent.withValues(alpha: 0.18),
            blurRadius: 20,
            spreadRadius: 1,
          ),
        ],
      ),
      child: ClipOval(
        child: CustomPaint(
          painter: _OnboardingHeroPainter(
            slideIndex: slideIndex,
            progress: progress,
            palette: palette,
          ),
        ),
      ),
    );
  }
}

class _OnboardingHeroPainter extends CustomPainter {
  final int slideIndex;
  final double progress;
  final DeepGuardPalette palette;

  const _OnboardingHeroPainter({
    required this.slideIndex,
    required this.progress,
    required this.palette,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    // Cyber-forensic coordinate grid + rotating orbital HUD arc
    final gridPaint = Paint()
      ..color = palette.accent.withValues(alpha: 0.12)
      ..strokeWidth = 1.0;
    for (double x = 22; x < size.width; x += 22) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
    }
    for (double y = 22; y < size.height; y += 22) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }

    final hudArc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..color = palette.accent.withValues(alpha: 0.55);
    final spin = progress * math.pi * 1.4;
    canvas.drawArc(
      Rect.fromCircle(center: Offset(cx, cy), radius: (size.width / 2) - 8),
      spin,
      math.pi * 0.45,
      false,
      hudArc,
    );
    canvas.drawArc(
      Rect.fromCircle(center: Offset(cx, cy), radius: (size.width / 2) - 8),
      spin + math.pi,
      math.pi * 0.45,
      false,
      hudArc,
    );

    if (slideIndex == 0) {
      _paintFaceScan(canvas, size, cx, cy);
    } else if (slideIndex == 1) {
      _paintMediaFrames(canvas, size, cx, cy);
    } else {
      _paintGradCamVerdict(canvas, size, cx, cy);
    }
  }

  /// Slide 1: 3D-style biometric face mesh + triangulation + dual cyan laser scan.
  void _paintFaceScan(Canvas canvas, Size size, double cx, double cy) {
    final facePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..color = Colors.white.withValues(alpha: 0.9);
    canvas.drawCircle(Offset(cx, cy - 10), 28, facePaint);
    final shoulderPath = Path()
      ..moveTo(cx - 36, cy + 46)
      ..quadraticBezierTo(cx, cy + 16, cx + 36, cy + 46);
    canvas.drawPath(shoulderPath, facePaint);

    // Biometric landmark nodes + wireframe triangulation
    final nodes = [
      Offset(cx - 11, cy - 16), // left eye
      Offset(cx + 11, cy - 16), // right eye
      Offset(cx, cy - 5), // nose bridge
      Offset(cx - 9, cy + 6), // left mouth
      Offset(cx + 9, cy + 6), // right mouth
      Offset(cx, cy + 14), // chin
    ];
    final meshPaint = Paint()
      ..color = palette.accent.withValues(alpha: 0.52)
      ..strokeWidth = 1.2;
    const edges = [
      [0, 1],
      [0, 2],
      [1, 2],
      [2, 3],
      [2, 4],
      [3, 4],
      [3, 5],
      [4, 5],
      [0, 3],
      [1, 4],
    ];
    for (final e in edges) {
      canvas.drawLine(nodes[e[0]], nodes[e[1]], meshPaint);
    }

    final pulse = 0.65 + 0.35 * math.sin(progress * math.pi * 4);
    for (final pt in nodes) {
      canvas.drawCircle(
        pt,
        4.2 * pulse,
        Paint()..color = palette.accent.withValues(alpha: 0.25),
      );
      canvas.drawCircle(pt, 2.3, Paint()..color = palette.accent);
    }

    // Locking corner reticle
    final lock = Curves.easeOutBack.transform(progress.clamp(0.0, 1.0));
    final half = 54.0 - 7.0 * lock;
    final box = Rect.fromCenter(
      center: Offset(cx, cy + 2),
      width: half * 2,
      height: half * 2,
    );
    _drawCornerBrackets(canvas, box, palette.accent, 14, 2.6);

    // Glowing cyan laser scan beam
    final wave = 0.5 - 0.5 * math.cos(progress * math.pi * 2);
    final beamY = box.top + box.height * wave;
    final glowRect = Rect.fromLTWH(box.left + 3, beamY - 10, box.width - 6, 20);
    canvas.drawRect(
      glowRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            palette.accent.withValues(alpha: 0.0),
            palette.accent.withValues(alpha: 0.40),
            palette.accent.withValues(alpha: 0.0),
          ],
        ).createShader(glowRect),
    );
    canvas.drawLine(
      Offset(box.left + 4, beamY),
      Offset(box.right - 4, beamY),
      Paint()
        ..color = palette.accent
        ..strokeWidth = 2.2,
    );
  }

  /// Slide 2: Multi-frame temporal sequence stack + traveling neural waveform.
  void _paintMediaFrames(Canvas canvas, Size size, double cx, double cy) {
    final shift = (1.0 - Curves.easeOutCubic.transform(progress)) * 18.0;
    final activeIdx = ((progress * 3).floor()).clamp(0, 2);

    for (var i = 0; i < 3; i++) {
      final offset = (i - 1) * 40.0 + shift * (i - 1) * 0.4;
      final isActive = i == activeIdx;
      final rect = Rect.fromCenter(
        center: Offset(cx + offset, cy + (isActive ? -10 : 0)),
        width: isActive ? 56 : 44,
        height: isActive ? 70 : 56,
      );
      final cardRect = RRect.fromRectAndRadius(rect, const Radius.circular(8));
      canvas.drawRRect(
        cardRect,
        Paint()
          ..color = const Color(0xFF0F172A).withValues(alpha: isActive ? 0.98 : 0.72),
      );
      canvas.drawRRect(
        cardRect,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = isActive ? 2.4 : 1.4
          ..color = isActive
              ? palette.accent
              : palette.primary.withValues(alpha: 0.48),
      );

      // Mini biometric target inside each frame
      canvas.drawCircle(
        Offset(cx + offset, cy + (isActive ? -14 : -2)),
        isActive ? 10 : 7,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..color = isActive ? palette.accent : Colors.white70,
      );
      if (isActive) {
        _drawCornerBrackets(canvas, rect.deflate(6), palette.accent, 7, 1.8);
      }
    }

    // Traveling neural-temporal waveform trace below frames
    final wavePath = Path();
    const waveW = 108.0;
    final startX = cx - waveW / 2;
    final baseY = cy + 44.0;
    for (var i = 0; i <= 36; i++) {
      final t = i / 36.0;
      final x = startX + t * waveW;
      final amp = 7.0 * math.sin((t * 4.0 - progress * 3.0) * math.pi);
      final y = baseY + amp;
      if (i == 0) {
        wavePath.moveTo(x, y);
      } else {
        wavePath.lineTo(x, y);
      }
    }
    canvas.drawPath(
      wavePath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round
        ..color = palette.accent,
    );
  }

  /// Slide 3: Grad-CAM multi-hotspot thermal glow + AUTHENTIC / MANIPULATED verdict.
  void _paintGradCamVerdict(Canvas canvas, Size size, double cx, double cy) {
    final frameRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy - 8), width: 88, height: 88),
      const Radius.circular(14),
    );
    canvas.drawRRect(frameRect, Paint()..color = const Color(0xFF0B1220));
    canvas.drawRRect(
      frameRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..color = palette.accent.withValues(alpha: 0.5),
    );

    final pulse = Curves.easeOut.transform(progress);
    for (final spot in [
      (Offset(cx - 8, cy - 16), 34.0),
      (Offset(cx + 12, cy - 2), 24.0),
    ]) {
      final center = spot.$1;
      final radius = spot.$2 * (0.68 + 0.32 * pulse);
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              const Color(0xFFFF1744).withValues(alpha: 0.80 * pulse),
              const Color(0xFFFFFF00).withValues(alpha: 0.56 * pulse),
              const Color(0xFF00E5FF).withValues(alpha: 0.28 * pulse),
              Colors.transparent,
            ],
            stops: const [0.0, 0.36, 0.72, 1.0],
          ).createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }

    canvas.drawCircle(
      Offset(cx, cy - 12),
      21,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..color = Colors.white.withValues(alpha: 0.88),
    );

    // Neural trace lines down to verdict pills
    final tracePaint = Paint()
      ..color = palette.accent.withValues(alpha: 0.75)
      ..strokeWidth = 1.6;
    canvas.drawLine(Offset(cx, cy + 36), Offset(cx - 24, cy + 44), tracePaint);
    canvas.drawLine(Offset(cx, cy + 36), Offset(cx + 24, cy + 44), tracePaint);

    // Split AUTHENTIC / MANIPULATED verdict pills
    final authPill = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx - 24, cy + 52), width: 40, height: 18),
      const Radius.circular(9),
    );
    final manipPill = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx + 24, cy + 52), width: 40, height: 18),
      const Radius.circular(9),
    );
    canvas.drawRRect(authPill, Paint()..color = palette.realClassification);
    canvas.drawRRect(manipPill, Paint()..color = palette.aiClassification);
  }

  void _drawCornerBrackets(
    Canvas canvas,
    Rect rect,
    Color color,
    double len,
    double strokeWidth,
  ) {
    final p = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    // Top-left
    canvas.drawLine(rect.topLeft, rect.topLeft + Offset(len, 0), p);
    canvas.drawLine(rect.topLeft, rect.topLeft + Offset(0, len), p);
    // Top-right
    canvas.drawLine(rect.topRight, rect.topRight + Offset(-len, 0), p);
    canvas.drawLine(rect.topRight, rect.topRight + Offset(0, len), p);
    // Bottom-left
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + Offset(len, 0), p);
    canvas.drawLine(rect.bottomLeft, rect.bottomLeft + Offset(0, -len), p);
    // Bottom-right
    canvas.drawLine(rect.bottomRight, rect.bottomRight + Offset(-len, 0), p);
    canvas.drawLine(rect.bottomRight, rect.bottomRight + Offset(0, -len), p);
  }

  @override
  bool shouldRepaint(covariant _OnboardingHeroPainter oldDelegate) =>
      oldDelegate.slideIndex != slideIndex || oldDelegate.progress != progress;
}
