import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:deepfake_flutter_app/models/analysis_framing.dart';
import 'package:deepfake_flutter_app/models/gradcam_evidence.dart';
import 'package:deepfake_flutter_app/models/history_entry.dart';
import 'package:deepfake_flutter_app/models/prediction_result.dart';
import 'package:deepfake_flutter_app/models/provenance_snapshot.dart';
import 'package:deepfake_flutter_app/screens/about_screen.dart';
import 'package:deepfake_flutter_app/screens/result_screen.dart';
import 'package:deepfake_flutter_app/services/ai_service.dart';
import 'package:deepfake_flutter_app/services/media_provenance_service.dart';
import 'package:deepfake_flutter_app/services/video_frame_extractor_service.dart';
import 'package:deepfake_flutter_app/theme/app_theme.dart';
import 'package:deepfake_flutter_app/widgets/upload_confirmation_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File sampleImg;
  late String sampleCropB64;

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (call) async => <String>['none'],
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
      (call) async => null,
    );

    tempDir = Directory.systemTemp.createTempSync('dg_gradcam_test_');
    final canvas = img.Image(width: 256, height: 256);
    img.fill(canvas, color: img.ColorRgb8(42, 86, 160));
    final png = img.encodePng(canvas);
    sampleCropB64 = base64Encode(png);
    sampleImg = File('${tempDir.path}/sample_face.png')..writeAsBytesSync(png);
  });

  tearDownAll(() {
    PaintingBinding.instance.imageCache.clear();
    try {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    } catch (_) {}
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('AboutScreen displays the original DeepGuard logo asset',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: const AboutScreen(),
      ),
    );
    await tester.pump();

    final logoFinder = find.byWidgetPredicate(
      (w) =>
          w is Image &&
          w.image is AssetImage &&
          (w.image as AssetImage).assetName == 'assets/images/deepguard_logo.png',
    );
    expect(logoFinder, findsNWidgets(2));
  });

  testWidgets(
      'UploadConfirmationSheet shows explicit Are you sure confirmation dialog before analyzing',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    bool? sheetResult;

    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  sheetResult = await UploadConfirmationSheet.show(
                    context: ctx,
                    filePath: sampleImg.path,
                  );
                },
                child: const Text('Open Sheet'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Sheet'));
    await tester.pump();
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('Validation Checks').evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.text('Ready for Analysis'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Authorization Confirmation'),
      250,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();

    // Check authorization confirmation
    final authBox = find.text('Authorization Confirmation');
    expect(authBox, findsOneWidget);
    await tester.ensureVisible(authBox);
    await tester.tap(authBox);
    await tester.pumpAndSettle();

    // Tap Analyze Now -> must present explicit confirmation warning dialog
    final analyzeNow = find.text('Analyze Now');
    await tester.ensureVisible(analyzeNow);
    await tester.tap(analyzeNow);
    await tester.pumpAndSettle();

    expect(find.text('Confirm Media Analysis'), findsOneWidget);
    expect(
      find.textContaining('Are you sure you want to analyze this image'),
      findsOneWidget,
    );

    // Confirming with "Yes, Analyze" returns true
    await tester.tap(find.text('Yes, Analyze'));
    await tester.pumpAndSettle();
    expect(sheetResult, isTrue);
  });

  test('GradCamEvidence round-trips through HistoryEntry JSON cleanly', () {
    final heatmap = List<double>.generate(64 * 64, (i) => (i % 64) / 63.0);
    final evidence = GradCamEvidence(
      targetLabel: 'MANIPULATED',
      heatmap: heatmap,
      analyzedCropPngBase64: sampleCropB64,
      topVideoFrames: [
        VideoFrameGradCam(
          frameIndex: 2,
          totalFrames: 10,
          importanceScore: 0.42,
          heatmap: heatmap,
          thumbnailPngBase64: sampleCropB64,
        ),
        VideoFrameGradCam(
          frameIndex: 5,
          totalFrames: 10,
          importanceScore: 0.31,
          heatmap: heatmap,
          thumbnailPngBase64: sampleCropB64,
        ),
        VideoFrameGradCam(
          frameIndex: 8,
          totalFrames: 10,
          importanceScore: 0.19,
          heatmap: heatmap,
          thumbnailPngBase64: sampleCropB64,
        ),
      ],
    );

    final entry = HistoryEntry(
      id: 'gc-json-1',
      filePath: sampleImg.path,
      mediaType: 'video',
      detectionResult: 'manipulated',
      confidence: 0.89,
      timestamp: DateTime(2026, 11, 25, 18, 0),
      gradCam: evidence,
    );

    final decoded = HistoryEntry.fromJson(
      jsonDecode(jsonEncode(entry.toJson())) as Map<String, dynamic>,
    );
    expect(decoded.gradCam, isNotNull);
    expect(decoded.gradCam!.targetLabel, 'MANIPULATED');
    expect(decoded.gradCam!.heatmap.length, 64 * 64);
    expect(decoded.gradCam!.topVideoFrames.length, 3);
    expect(decoded.gradCam!.topVideoFrames.first.frameIndex, 2);
  });

  testWidgets(
      'ResultScreen renders Image Grad-CAM card and Top 3 Video Key Frames with heatmap toggle',
      (tester) async {
    final heatmap = List<double>.generate(64 * 64, (i) => (i % 64) / 63.0);

    // 1. Image Grad-CAM
    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: ResultScreen(
          result: PredictionResult(
            id: 'img-gc-ui',
            filePath: sampleImg.path,
            mediaType: MediaType.image,
            status: PredictionStatus.completed,
            result: DetectionResult.manipulated,
            confidence: 0.91,
            gradCam: GradCamEvidence(
              targetLabel: 'MANIPULATED',
              heatmap: heatmap,
              analyzedCropPngBase64: sampleCropB64,
            ),
          ),
          filePath: sampleImg.path,
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 150));

    expect(find.text('View Grad-CAM Evidence'), findsOneWidget);
    await tester.ensureVisible(find.text('View Grad-CAM Evidence'));
    await tester.pump();
    await tester.tap(find.text('View Grad-CAM Evidence'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Grad-CAM Evidence'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.text('Grad-CAM Model Explanation'), findsOneWidget);
    expect(find.text('Heatmap On'), findsOneWidget);
    await tester.ensureVisible(find.text('Heatmap On'));
    await tester.pump();
    await tester.tap(find.text('Heatmap On'));
    await tester.pump();
    expect(find.text('Heatmap Off'), findsOneWidget);

    // 2. Video Top 3 Key Frames Grad-CAM
    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.darkTheme,
        home: ResultScreen(
          result: PredictionResult(
            id: 'vid-gc-ui',
            filePath: '${tempDir.path}/missing_video.mp4',
            mediaType: MediaType.video,
            status: PredictionStatus.completed,
            result: DetectionResult.authentic,
            confidence: 0.84,
            gradCam: GradCamEvidence(
              targetLabel: 'AUTHENTIC',
              heatmap: heatmap,
              topVideoFrames: [
                VideoFrameGradCam(
                  frameIndex: 1,
                  totalFrames: 10,
                  importanceScore: 0.55,
                  heatmap: heatmap,
                  thumbnailPngBase64: sampleCropB64,
                ),
                VideoFrameGradCam(
                  frameIndex: 4,
                  totalFrames: 10,
                  importanceScore: 0.30,
                  heatmap: heatmap,
                  thumbnailPngBase64: sampleCropB64,
                ),
                VideoFrameGradCam(
                  frameIndex: 8,
                  totalFrames: 10,
                  importanceScore: 0.15,
                  heatmap: heatmap,
                  thumbnailPngBase64: sampleCropB64,
                ),
              ],
            ),
          ),
          filePath: '${tempDir.path}/missing_video.mp4',
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 150));

    expect(find.text('Key Video Frames (Grad-CAM)'), findsOneWidget);
    expect(find.text('Frame 2/10'), findsOneWidget);
    expect(find.text('Frame 5/10'), findsOneWidget);
    expect(find.text('Frame 9/10'), findsOneWidget);
    expect(find.textContaining('Top #1'), findsOneWidget);
    expect(find.textContaining('Top #2'), findsOneWidget);
    expect(find.textContaining('Top #3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ResultScreen displays FAILED classification when no human face is detected',
      (tester) async {
    final failedResult = PredictionResult(
      id: 'no-face-1',
      filePath: sampleImg.path,
      mediaType: MediaType.image,
      status: PredictionStatus.error,
      errorMessage:
          'No human face or subject was detected in this image. DeepGuard requires a face-centric image to evaluate authenticity.',
    );
    expect(failedResult.resultLabel, 'FAILED');

    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: ResultScreen(
          result: failedResult,
          filePath: sampleImg.path,
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 150));

    expect(find.text('FAILED'), findsOneWidget);
    expect(find.text('Analysis Failed'), findsOneWidget);
    expect(
      find.textContaining('No human face or subject was detected'),
      findsOneWidget,
    );
    expect(find.text('View Grad-CAM Evidence'), findsNothing);
    expect(find.text('Origin & Digital Provenance'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  group('Video Key Frames: TikTok outro filtering & face-focused framing', () {
    img.Image buildTikTokOutroFrame() {
      // Pitch-black 240x426 frame with centered neon cyan/magenta/white logo
      final frame = img.Image(width: 240, height: 426);
      for (var y = 0; y < 426; y++) {
        for (var x = 0; x < 240; x++) {
          frame.setPixelRgb(x, y, 6, 6, 8);
        }
      }
      for (var y = 170; y < 250; y++) {
        for (var x = 85; x < 155; x++) {
          frame.setPixelRgb(x, y, 37, 244, 238);
        }
      }
      return frame;
    }

    img.Image buildRealSubjectFrame({int seed = 0}) {
      final frame = img.Image(width: 240, height: 426);
      for (var y = 0; y < 426; y++) {
        for (var x = 0; x < 240; x++) {
          final r = 110 + ((x * 5 + y * 3 + seed) % 80);
          final g = 95 + ((x * 3 + y * 7 + seed) % 75);
          final b = 85 + ((x * 7 + y * 5 + seed) % 70);
          frame.setPixelRgb(x, y, r, g, b);
        }
      }
      return frame;
    }

    test('computeSampleTimestamps trims trailing 2-3s TikTok outro window', () {
      final ts = VideoFrameExtractorService.computeSampleTimestamps(15000, 16);
      expect(ts.length, 16);
      expect(ts.first, greaterThan(0));
      expect(ts.last, lessThanOrEqualTo(13000));
    });

    test('isOutroOrBlankFrame flags TikTok black logo/avatar outro but keeps person frame', () {
      expect(
        VideoFrameExtractorService.isOutroOrBlankFrame(buildTikTokOutroFrame()),
        isTrue,
      );
      expect(
        VideoFrameExtractorService.isOutroOrBlankFrame(buildRealSubjectFrame()),
        isFalse,
      );
    });

    test('prepareFaceFocusedVideoSequence drops outro cards and crops onto detected faces', () {
      final raw = <img.Image>[
        for (var i = 0; i < 6; i++) buildRealSubjectFrame(seed: i * 11),
        buildTikTokOutroFrame(),
        buildTikTokOutroFrame(),
      ];
      final rects = <BoxRect?>[
        for (var i = 0; i < 6; i++) const BoxRect(70, 90, 80, 90),
        null,
        // Even if a tiny avatar circle on an outro had a spurious box, outro flag drops it
        const BoxRect(95, 180, 50, 50),
      ];

      final prepared = AIService.prepareFaceFocusedVideoSequence(
        raw,
        rects,
        targetFrames: 16,
      );
      expect(prepared.frames.length, 16);
      expect(prepared.isOutro.every((o) => !o), isTrue);
      expect(prepared.hasFace.every((h) => h), isTrue);
      // Every prepared frame is a square face-centered crop (80 * 1.75 = 140x140),
      // NOT the uncropped 240x426 portrait frame.
      for (final f in prepared.frames) {
        expect(f.width, f.height);
        expect(f.width, lessThan(240));
      }
      // None of the resampled slots came from outro indices 6 or 7.
      expect(prepared.sourceKeys.any((k) => k >= 6), isFalse);
    });

    test('selectTopKeyVideoFrameIndices ignores high-scoring outro frames and picks 3 distinct face frames', () {
      // Suppose slots 13, 14, 15 were non-face/outro frames with huge 0.99 scores
      final scores = <double>[
        0.35, 0.40, 0.72, 0.41, 0.65, 0.38, 0.81, 0.44,
        0.52, 0.49, 0.58, 0.36, 0.30, 0.99, 0.98, 0.97,
      ];
      final hasFace = <bool>[
        for (var i = 0; i < 13; i++) true,
        false, false, false,
      ];
      final isOutro = <bool>[
        for (var i = 0; i < 13; i++) false,
        true, true, true,
      ];
      final sourceKeys = List<int>.generate(16, (i) => i);

      final top = AIService.selectTopKeyVideoFrameIndices(
        scores: scores,
        hasFace: hasFace,
        isOutro: isOutro,
        sourceKeys: sourceKeys,
        topK: 3,
      );
      expect(top, [6, 2, 4]);
    });

    test('evaluateVideoWithSpatialFaceCheck catches StyleGAN videos missed by weak temporal branch', () {
      // Case 1: Video model says AUTHENTIC (0.42), majority of face keyframes say A.I.
      final majorityHit = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.42,
        spatialKeyframeFakeProbs: const [0.64, 0.71, 0.38],
      );
      expect(majorityHit.isFake, isTrue);
      expect(majorityHit.strongSpatialFake, isTrue);
      expect(majorityHit.effectiveFakeProbability, closeTo(0.71, 1e-6));

      // Case 2: Video model says AUTHENTIC (0.39), one strong synthetic face keyframe (>= 0.78)
      final strongSingle = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.39,
        spatialKeyframeFakeProbs: const [0.91, 0.30, 0.41],
      );
      expect(strongSingle.isFake, isTrue);
      expect(strongSingle.strongSpatialFake, isTrue);
      expect(strongSingle.effectiveFakeProbability, closeTo(0.91, 1e-6));

      // Case 3: Real video with single borderline blur frame stays AUTHENTIC
      final realWithOneNoise = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.22,
        spatialKeyframeFakeProbs: const [0.55, 0.15, 0.18],
      );
      expect(realWithOneNoise.isFake, isFalse);
      expect(realWithOneNoise.strongSpatialFake, isFalse);

      // Case 3b: Mean spatial fake >= 0.50 across face keyframes catches AI video
      final meanFake = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.36,
        spatialKeyframeFakeProbs: const [0.73, 0.45, 0.48],
      );
      expect(meanFake.isFake, isTrue);
      expect(meanFake.strongSpatialFake, isTrue);
      expect(meanFake.effectiveFakeProbability, closeTo(0.73, 1e-6));

      // Case 4: Video model already flags MANIPULATED
      final temporalFake = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.76,
        spatialKeyframeFakeProbs: const [0.20, 0.30, 0.25],
      );
      expect(temporalFake.isFake, isTrue);
      expect(temporalFake.strongSpatialFake, isFalse);
      expect(temporalFake.effectiveFakeProbability, closeTo(0.76, 1e-6));

      // Case 5: Small-PiP livestream HUD where video model is AUTHENTIC (0.15) stays AUTHENTIC,
      // while main-subject screen-recorded / TikTok A.I. Ads, A.I. Drama, and A.I. Politics
      // (flag=false) stay at full sensitivity and trigger MANIPULATED via spatial keyframes.
      final tiktokStreamReal = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.15,
        spatialKeyframeFakeProbs: const [0.95, 0.90, 0.59],
        suppressWeakVideoSpatialOverride: true,
      );
      expect(tiktokStreamReal.isFake, isFalse);
      expect(tiktokStreamReal.strongSpatialFake, isFalse);
      expect(tiktokStreamReal.effectiveFakeProbability, closeTo(0.15, 1e-6));

      final screenRecordedAiDrama = AIService.evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: 0.35,
        spatialKeyframeFakeProbs: const [0.88, 0.82, 0.79],
        suppressWeakVideoSpatialOverride: false,
      );
      expect(screenRecordedAiDrama.isFake, isTrue);
      expect(screenRecordedAiDrama.strongSpatialFake, isTrue);
      expect(screenRecordedAiDrama.effectiveFakeProbability, closeTo(0.88, 1e-6));
    });

    test('shouldDemoteAiToReal keeps strong A.I. faces MANIPULATED on social/screen-recording files', () {
      bool demote({
        required double p,
        bool live = false,
        bool camOrig = false,
        bool screen = false,
        bool aiMeta = false,
        bool social = false,
      }) =>
          AIService.shouldDemoteAiToReal(
            fakeProbability: p,
            isLiveCamera: live,
            isCameraOriginal: camOrig,
            isCapturingAnotherScreen: screen,
            hasAiGeneratorProvenance: aiMeta,
            isSocialOrScreenCapture: social,
          );

      // Screen recording / TikTok / screenshot of an obvious A.I. face: stays fake
      expect(demote(p: 0.92, social: true), isFalse);
      expect(demote(p: 0.76, social: true), isFalse);
      // Borderline livestream filter false-positive is still protected
      expect(demote(p: 0.62, social: true), isTrue);
      // Direct hardware-camera selfie stays AUTHENTIC even at high scores
      expect(demote(p: 0.94, live: true), isTrue);
      // Camera pointed at another phone/laptop: trust the model
      expect(demote(p: 0.94, live: true, screen: true), isFalse);
      // Embedded A.I. generator metadata is never demoted
      expect(demote(p: 0.60, social: true, aiMeta: true), isFalse);
    });

    test('MediaProvenanceService skips MP4 mdat payload so random bytes cannot fake camera tags', () async {
      List<int> box(String type, List<int> payload) {
        final size = 8 + payload.length;
        return [
          (size >> 24) & 0xFF,
          (size >> 16) & 0xFF,
          (size >> 8) & 0xFF,
          size & 0xFF,
          ...ascii.encode(type),
          ...payload,
        ];
      }

      final ftyp = box('ftyp', ascii.encode('isom\x00\x00\x02\x00isom'));
      final mdat = box('mdat', ascii.encode('... sony oppo vivo asus ...'));
      final moov = box('moov', ascii.encode('udta\x00\x00\x00\x00Lavf60.16.100'));

      final fakeMp4 = File('${tempDir.path}/stylegan_sample.mp4');
      await fakeMp4.writeAsBytes([...ftyp, ...mdat, ...moov], flush: true);

      final report = await MediaProvenanceService().analyzeFile(fakeMp4.path);
      expect(report.isCameraOriginal, isFalse);

      // Verify moov metadata IS still read when genuinely present
      final camMoov = box('moov', ascii.encode('udta sony camera'));
      final camMp4 = File('${tempDir.path}/camera_sample.mp4');
      await camMp4.writeAsBytes([...ftyp, ...mdat, ...camMoov], flush: true);
      final camReport = await MediaProvenanceService().analyzeFile(camMp4.path);
      expect(camReport.isCameraOriginal, isTrue);
    });
  });

  testWidgets('ResultScreen displays provenance category answer when MANIPULATED',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DeepGuardTheme.darkTheme,
        home: ResultScreen(
          result: PredictionResult(
            id: 'manip-prov-1',
            filePath: sampleImg.path,
            mediaType: MediaType.image,
            status: PredictionStatus.completed,
            result: DetectionResult.manipulated,
            confidence: 0.92,
          ),
          filePath: sampleImg.path,
          isHistory: true,
          historyProvenance: const ProvenanceSnapshot(
            sourceApp: 'Grok / Aurora (xAI)',
            category: 'Generative AI',
            isAiGenerated: true,
            isCameraOriginal: false,
            generatorModel: 'Grok / Aurora generative model (xAI)',
            generatorFamily: 'Diffusion / Autoregressive',
          ),
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ),
    );
    await tester.pump();

    await tester.ensureVisible(find.text('Origin & Digital Provenance'));
    await tester.pump();
    expect(find.text('Origin & Digital Provenance'), findsOneWidget);
    expect(find.text('Category: MANIPULATED — Generative AI'), findsOneWidget);
    expect(
      find.textContaining('Confirmed A.I. / synthetic content'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
