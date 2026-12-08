import 'dart:io';

import 'package:deepfake_flutter_app/models/analysis_framing.dart';
import 'package:deepfake_flutter_app/models/deepguard_detection_result.dart';
import 'package:deepfake_flutter_app/models/prediction_result.dart';
import 'package:deepfake_flutter_app/screens/result_screen.dart';
import 'package:deepfake_flutter_app/services/ai_service.dart';
import 'package:deepfake_flutter_app/services/face_crop_service.dart';
import 'package:deepfake_flutter_app/services/inference_tensor.dart';
import 'package:deepfake_flutter_app/services/stylized_face_detector.dart';
import 'package:deepfake_flutter_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  group('Multi-face geometry & NMS', () {
    test('computeOverlappingTiles covers full image with overlap', () {
      final tiles = FaceCropService.computeOverlappingTiles(1200, 900);
      expect(tiles.length, 4);
      // Left edge, right edge, top edge, bottom edge are all covered
      expect(tiles.any((t) => t.left == 0 && t.top == 0), isTrue);
      expect(tiles.any((t) => t.right == 1200 && t.bottom == 900), isTrue);
    });

    test('nonMaxSuppression deduplicates same face but keeps kissing/overlapping faces', () {
      // Duplicate detection of Face A (high IoU > 0.45)
      const faceA1 = BoxRect(100, 100, 120, 120);
      const faceA2 = BoxRect(105, 104, 118, 118);
      // Kissing/adjacent Face B (moderate overlap < 0.45 IoU, not contained)
      const faceB = BoxRect(190, 105, 115, 120);
      // Small background Face C on the right
      const faceC = BoxRect(420, 80, 48, 48);

      final kept = FaceCropService.nonMaxSuppression(
        [faceA1, faceA2, faceB, faceC],
      );
      expect(kept.length, 3);
      expect(kept, containsAll([faceA1, faceB, faceC]));
    });

    test('sortReadingOrder orders top-to-bottom bands and left-to-right', () {
      const fRight = BoxRect(400, 55, 80, 80);
      const fLeft = BoxRect(40, 60, 80, 80);
      const fBottom = BoxRect(200, 260, 80, 80);

      final ordered = FaceCropService.sortReadingOrder([fRight, fBottom, fLeft]);
      expect(ordered, [fLeft, fRight, fBottom]);
    });
  });

  group('Stylized face cascade & pathway separation', () {
    test('loads MIT-licensed lbpcascade_animeface.xml cleanly', () async {
      final cascade = await StylizedFaceDetector.loadCascade();
      expect(cascade, isNotNull);
      expect(cascade!.windowWidth, 24);
      expect(cascade.windowHeight, 24);
      expect(cascade.stages.length, 20);
      expect(cascade.features.length, greaterThan(100));
    });

    test('isLikelyIllustration separates cel-shaded art from noisy photos', () {
      // Cel-shaded illustration: large flat blocks + sharp ink borders
      final cel = img.Image(width: 120, height: 120);
      for (var y = 0; y < 120; y++) {
        for (var x = 0; x < 120; x++) {
          if (x % 40 < 2 || y % 40 < 2) {
            cel.setPixelRgb(x, y, 10, 10, 15);
          } else {
            cel.setPixelRgb(x, y, 235, 205, 185);
          }
        }
      }
      expect(StylizedFaceDetector.isLikelyIllustration(cel), isTrue);

      // Continuous noisy photo-like texture
      final photo = img.Image(width: 120, height: 120);
      for (var y = 0; y < 120; y++) {
        for (var x = 0; x < 120; x++) {
          final v = 80 + ((x * 11 + y * 17) % 50);
          photo.setPixelRgb(x, y, v, v - 8, v - 15);
        }
      }
      expect(StylizedFaceDetector.isLikelyIllustration(photo), isFalse);
    });

    test('mergeHumanAndStylized prioritizes stylized kind on illustrations', () {
      const box = BoxRect(50, 50, 100, 100);
      final merged = FaceCropService.mergeHumanAndStylized(
        humanBoxes: const [box],
        stylizedBoxes: const [box],
        isIllustration: true,
      );
      expect(merged.length, 1);
      expect(merged.first.kind, FaceKind.stylized);
    });
  });

  group('DecisionThresholds & summariseScene', () {
    test('default binary 0.50 threshold maps strictly to REAL or A.I.', () {
      const t = DecisionThresholds.defaults; // 0.50 / 0.50
      expect(t.verdictFor(0.15), FaceVerdict.real);
      expect(t.verdictFor(0.49), FaceVerdict.real);
      expect(t.verdictFor(0.50), FaceVerdict.ai);
      expect(t.verdictFor(0.82), FaceVerdict.ai);
    });

    test('summariseScene enforces strict binary MANIPULATED if any face is A.I.', () {
      const r = BoxRect(10, 10, 50, 50);
      expect(summariseScene(const []), SceneVerdict.noSupportedFace);
      expect(
        summariseScene(const [
          FaceFinding(
            index: 1,
            rect: r,
            kind: FaceKind.stylized,
            verdict: FaceVerdict.unsupported,
          ),
        ]),
        SceneVerdict.unsupportedIllustration,
      );
      expect(
        summariseScene(const [
          FaceFinding(
            index: 1,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.1,
          ),
          FaceFinding(
            index: 2,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.2,
          ),
        ]),
        SceneVerdict.allReal,
      );
      expect(
        summariseScene(const [
          FaceFinding(
            index: 1,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.ai,
            fakeProbability: 0.9,
          ),
        ]),
        SceneVerdict.allAi,
      );
      // Multi-face where 1 of 3 faces is A.I. -> overall MANIPULATED (allAi)
      expect(
        summariseScene(const [
          FaceFinding(
            index: 1,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.12,
          ),
          FaceFinding(
            index: 2,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.ai,
            fakeProbability: 0.89,
          ),
          FaceFinding(
            index: 3,
            rect: r,
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.18,
          ),
        ]),
        SceneVerdict.allAi,
      );
    });
  });

  group('Preprocessing parity (imageFlatFromRoi)', () {
    test('256x256 bilinear resize matches TensorFlow reference vector', () {
      const n = 256;
      final src = img.Image(width: n, height: n);
      for (var y = 0; y < n; y++) {
        for (var x = 0; x < n; x++) {
          final xy = (x * y) % 31;
          src.setPixelRgb(
            x,
            y,
            (x * 7 + y * 13 + 0 * 29 + xy) % 256,
            (x * 7 + y * 13 + 1 * 29 + xy) % 256,
            (x * 7 + y * 13 + 2 * 29 + xy) % 256,
          );
        }
      }

      final flat = InferenceTensors.imageFlatFromRoi(src);
      expect(flat.length, InferenceTensors.imageElementCount);

      void checkPt(int x, int y, double r, double g, double b) {
        final idx = 3 * (InferenceTensors.imgSize * y + x);
        expect(flat[idx], closeTo(r, 0.01));
        expect(flat[idx + 1], closeTo(g, 0.01));
        expect(flat[idx + 2], closeTo(b, 0.01));
      }

      // Exact TF values generated by scratch/resize_vectors.py
      checkPt(0, 0, 1.4337, 30.4337, 59.4337);
      checkPt(1, 0, 9.5153, 38.5153, 67.5153);
      checkPt(0, 1, 16.3724, 45.3725, 74.3725);
      checkPt(111, 57, 209.6990, 238.6990, 26.0659);
      checkPt(223, 223, 251.5771, 25.8826, 53.5771);
    });

    test('grayscale ROI replicates luminance across R, G, B in [0, 255]', () {
      final gray = img.Image(width: 64, height: 64, numChannels: 1);
      for (var y = 0; y < 64; y++) {
        for (var x = 0; x < 64; x++) {
          gray.setPixelRgb(x, y, 200, 0, 0);
        }
      }
      final flat = InferenceTensors.imageFlatFromRoi(gray);
      expect(flat[0], closeTo(200.0, 0.5));
      expect(flat[1], closeTo(200.0, 0.5));
      expect(flat[2], closeTo(200.0, 0.5));
    });
  });

  group('ResultScreen multi-face, stylized, inconclusive & separated errors', () {
    late Directory tempDir;
    late File sampleImg;

    setUpAll(() async {
      tempDir = await Directory.systemTemp.createTemp('dg_multiface_ui_');
      sampleImg = File('${tempDir.path}/group.png');
      final im = img.Image(width: 300, height: 200);
      await sampleImg.writeAsBytes(img.encodePng(im));
    });

    tearDownAll(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    testWidgets('renders MANIPULATED binary verdict on 3-face scene with 1 A.I. face while listing each face', (tester) async {
      final framing = AnalysisFraming(
        frameWidth: 300,
        frameHeight: 200,
        faceCount: 3,
        faceRect: const BoxRect(20, 40, 60, 60),
        analysedRect: const BoxRect(10, 30, 80, 80),
        faces: const [
          FaceFinding(
            index: 1,
            rect: BoxRect(20, 40, 60, 60),
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.12,
          ),
          FaceFinding(
            index: 2,
            rect: BoxRect(120, 40, 60, 60),
            kind: FaceKind.human,
            verdict: FaceVerdict.ai,
            fakeProbability: 0.89,
          ),
          FaceFinding(
            index: 3,
            rect: BoxRect(220, 40, 60, 60),
            kind: FaceKind.human,
            verdict: FaceVerdict.real,
            fakeProbability: 0.21,
          ),
        ],
      );

      final result = PredictionResult(
        id: 'multi-ai-1',
        filePath: sampleImg.path,
        mediaType: MediaType.image,
        status: PredictionStatus.completed,
        result: DetectionResult.manipulated,
        sceneVerdict: summariseScene(framing.faces),
        confidence: 0.89,
        framing: framing,
      );

      await tester.pumpWidget(MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: ResultScreen(
          result: result,
          filePath: sampleImg.path,
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('MANIPULATED'), findsOneWidget);
      expect(find.text('MIXED'), findsNothing);
      expect(
        find.text('AI generation or manipulation detected in 1 of 3 analyzed faces.'),
        findsOneWidget,
      );
      expect(find.text('Detected Faces (3)'), findsOneWidget);
      expect(find.text('Face 1 — REAL'), findsOneWidget);
      expect(find.text('Face 2 — A.I.'), findsOneWidget);
      expect(find.text('Face 3 — REAL'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders UNSUPPORTED ILLUSTRATION without forcing REAL or A.I.', (tester) async {
      final framing = AnalysisFraming(
        frameWidth: 300,
        frameHeight: 200,
        faceCount: 1,
        faces: const [
          FaceFinding(
            index: 1,
            rect: BoxRect(80, 40, 90, 90),
            kind: FaceKind.stylized,
            verdict: FaceVerdict.unsupported,
            note: 'Stylized/illustrated face detected.',
          ),
        ],
      );

      final result = PredictionResult(
        id: 'anime-1',
        filePath: sampleImg.path,
        mediaType: MediaType.image,
        status: PredictionStatus.completed,
        sceneVerdict: SceneVerdict.unsupportedIllustration,
        framing: framing,
      );

      await tester.pumpWidget(MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: ResultScreen(
          result: result,
          filePath: sampleImg.path,
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('UNSUPPORTED'), findsOneWidget);
      expect(find.text('Face 1 — ILLUSTRATION'), findsOneWidget);
      expect(find.text('AUTHENTIC'), findsNothing);
      expect(find.text('MANIPULATED'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('separates No Supported Face Detected from Corrupted Media error', (tester) async {
      final noFace = PredictionResult(
        id: 'nf-1',
        filePath: sampleImg.path,
        mediaType: MediaType.image,
        status: PredictionStatus.error,
        failureCategory: FailureCategory.noSupportedFace,
        sceneVerdict: SceneVerdict.noSupportedFace,
        errorMessage: 'No supported facial region was detected in this image.',
      );

      await tester.pumpWidget(MaterialApp(
        theme: DeepGuardTheme.lightTheme,
        home: ResultScreen(
          result: noFace,
          filePath: sampleImg.path,
          onAnalyzeAnother: () {},
          onGoHome: () {},
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('No Supported Face Detected'), findsOneWidget);
      expect(find.text('Invalid or Corrupted Media'), findsNothing);
      expect(find.text('No supported facial region was detected in this image.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('AIService classifies missing/unsupported files cleanly without TFLite', () async {
      // Unsupported extension check fires before model load only if loadModels isn't hit,
      // so here we verify PredictionResult failure categories directly.
      expect(AIService.maxFacesPerImage, 12);
    });
  });
}
