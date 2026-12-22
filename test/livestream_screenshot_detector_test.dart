import 'dart:io';
import 'dart:typed_data';

import 'package:deepfake_flutter_app/models/analysis_framing.dart';
import 'package:deepfake_flutter_app/models/deepguard_detection_result.dart';
import 'package:deepfake_flutter_app/services/ai_service.dart';
import 'package:deepfake_flutter_app/services/livestream_screenshot_detector.dart';
import 'package:deepfake_flutter_app/services/media_provenance_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  group('LivestreamScreenshotDetector', () {
    test('detects cropped livestream screenshot with pillarbox margin bars', () {
      final image = img.Image(width: 240, height: 240);
      // Left and right dark pillarbox bars (16px each, >4% width)
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          if (x < 16 || x >= 224) {
            image.setPixelRgb(x, y, 8, 8, 10);
          } else {
            // Varied interior scene
            final v = ((x * 7 + y * 5) % 180) + 30;
            image.setPixelRgb(x, y, v, (v * 0.8).round(), (v * 0.6).round());
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
          image,
          faceRect: const BoxRect(60, 40, 120, 140),
        ),
        isTrue,
      );
    });

    test('detects livestream HUD overlay with flat panel and crisp text strokes', () {
      final image = img.Image(width: 240, height: 320);
      // Natural-ish textured background across the whole frame
      for (var y = 0; y < 320; y++) {
        for (var x = 0; x < 240; x++) {
          final v = 90 + ((x * 13 + y * 17) % 40);
          image.setPixelRgb(x, y, v, v - 10, v - 20);
        }
      }
      // Draw a flat green HUD scoreboard card on the left with crisp white text ticks
      for (var y = 180; y < 280; y++) {
        for (var x = 8; x < 90; x++) {
          image.setPixelRgb(x, y, 22, 130, 52);
        }
      }
      for (var y = 195; y < 265; y += 12) {
        for (var dy = 0; dy < 3; dy++) {
          for (var x = 16; x < 72; x += 6) {
            image.setPixelRgb(x, y + dy, 245, 245, 245);
            image.setPixelRgb(x + 1, y + dy, 245, 245, 245);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
          image,
          faceRect: const BoxRect(80, 60, 100, 120),
        ),
        isTrue,
      );
    });

    test('does not flag clean portrait with continuous textured background', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          final r = 70 + ((x * 3 + y * 5) % 60);
          final g = 60 + ((x * 5 + y * 7) % 55);
          final b = 80 + ((x * 7 + y * 3) % 50);
          image.setPixelRgb(x, y, r, g, b);
        }
      }

      expect(
        LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
          image,
          faceRect: const BoxRect(70, 50, 100, 120),
        ),
        isFalse,
      );
    });

    test('detects photographed phone/monitor screen framed by dark bezels', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          if (x < 30 || x >= 210) {
            // Dark phone bezel on left and right
            image.setPixelRgb(x, y, 25, 25, 28);
          } else {
            // Bright inner display playing content
            image.setPixelRgb(x, y, 175, 165, 155);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(70, 50, 100, 120),
        ),
        isTrue,
      );
    });

    test('does not flag direct camera selfie in lit room as another screen', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          image.setPixelRgb(x, y, 145, 140, 135);
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(70, 50, 100, 120),
        ),
        isFalse,
      );
    });

    test('detects laptop screen with single bottom taskbar/bezel strip', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          if (y >= 216) {
            // Full-width dark Windows/macOS taskbar or bottom laptop bezel
            image.setPixelRgb(x, y, 22, 24, 28);
          } else {
            // Bright browser content filling top, left, and right edges
            image.setPixelRgb(x, y, 185, 182, 178);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(70, 50, 100, 120),
        ),
        isTrue,
      );
    });

    test('detects close-up laptop browser UI with straight horizontal toolbar dividers', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          if (y < 28) {
            // Medium-gray browser tab bar (not dark enough to be a black bezel)
            image.setPixelRgb(x, y, 130, 134, 140);
          } else if (y < 52) {
            // Bright address bar
            image.setPixelRgb(x, y, 225, 226, 230);
          } else {
            // Web page body
            image.setPixelRgb(x, y, 180, 178, 175);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(70, 70, 100, 120),
        ),
        isTrue,
      );
    });

    test('detects zoomed-in close-up LCD pixel-grid moire with zero bezels or toolbars', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          // Alternating RGB subpixel/moire interference around macro-smooth ~150 mean
          final sign = ((x + y) % 2 == 0) ? 1 : -1;
          final r = (150 + sign * 12).clamp(0, 255);
          final g = (150 + sign * 8).clamp(0, 255);
          final b = (150 - sign * 10).clamp(0, 255);
          image.setPixelRgb(x, y, r, g, b);
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(60, 50, 120, 140),
        ),
        isTrue,
      );
    });

    test('does not flag natural selfie with dark shirt centered only in middle-bottom', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          if (y >= 205 && x >= 60 && x < 180) {
            // Person's dark shirt in center-bottom, room wall still visible at corners
            image.setPixelRgb(x, y, 28, 32, 40);
          } else {
            // Soft lit room wall with gentle natural gradient
            final v = 148 + ((x ~/ 8 + y ~/ 8) % 10);
            image.setPixelRgb(x, y, v, v - 4, v - 8);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(70, 50, 100, 120),
        ),
        isFalse,
      );
    });

    test('does not flag indoor selfie with textured wall/ceiling trim and camera ISO grain as another screen', () {
      final image = img.Image(width: 240, height: 240);
      for (var y = 0; y < 240; y++) {
        for (var x = 0; x < 240; x++) {
          final grain = ((x + y) % 2 == 0) ? 4 : -4;
          if (y < 70) {
            // Textured bedroom wall above a horizontal shelf/trim
            final base = 175 + ((x * 3 + y) % 14) + grain;
            image.setPixelRgb(x, y, base, base - 5, base - 10);
          } else {
            // Darker textured wall / sofa behind selfie with natural sensor noise
            final base = 110 + ((x * 5 + y * 3) % 18) + grain;
            image.setPixelRgb(x, y, base, base - 6, base - 12);
          }
        }
      }

      expect(
        LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
          image,
          faceRect: const BoxRect(75, 55, 90, 110),
        ),
        isFalse,
      );
    });
  });

  group('MediaProvenanceService in-file livestream/screenshot markers', () {
    test('detects embedded screenshot tag even when filename is generic', () async {
      final dir = await Directory.systemTemp.createTemp('dg_prov_screen_');
      try {
        final file = File('${dir.path}/1000012345.png');
        final bytes = Uint8List.fromList(
          '\x89PNG\r\n\x1a\ntEXtSoftware\x00Android Screenshot\x00'.codeUnits,
        );
        await file.writeAsBytes(bytes);

        final report = await MediaProvenanceService().analyzeFile(file.path);
        expect(report.sourceApp, contains('Device Screen Capture'));
        expect(report.isAiGenerated, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('detects ByteDance/TikTok header tag even when filename is generic', () async {
      final dir = await Directory.systemTemp.createTemp('dg_prov_tt_');
      try {
        final file = File('${dir.path}/1000099999.jpg');
        final bytes = Uint8List.fromList(
          '\xFF\xD8\xFF\xE0JFIF\x00ByteDance Live Stream Encoder\x00'.codeUnits,
        );
        await file.writeAsBytes(bytes);

        final report = await MediaProvenanceService().analyzeFile(file.path);
        expect(report.sourceApp, contains('TikTok'));
        expect(report.isAiGenerated, isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('ignores random AI keywords inside JPEG SOS scan payload', () async {
      final dir = await Directory.systemTemp.createTemp('dg_prov_jpeg_sos_');
      try {
        final file = File('${dir.path}/IMG_camera_capture.jpg');
        // Valid SOI + APP1 (Samsung camera) + SOS containing accidental 'grok'/'xai' + EOI
        final bytes = <int>[
          0xFF, 0xD8, // SOI
          0xFF, 0xE1, 0x00, 0x0A, ...'Samsung'.codeUnits, 0x00, // APP1 (len 10)
          0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, // SOS header
          ...' xai grok veo '.codeUnits, // compressed pixel payload noise
          0xFF, 0xD9, // EOI
        ];
        await file.writeAsBytes(Uint8List.fromList(bytes));

        final report = await MediaProvenanceService().analyzeFile(file.path);
        expect(report.isAiGenerated, isFalse);
        expect(report.isCameraOriginal, isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('Capture-method & social-media decision matrix', () {
    test('separates direct camera selfie, camera-captured phone/laptop, and social posts cleanly', () {
      // 1. Direct live camera selfie / filming another real person indoors -> AUTHENTIC
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.91,
          isLiveCamera: true,
          isCameraOriginal: false,
          isCapturingAnotherScreen: false,
          hasAiGeneratorProvenance: false,
          isSocialOrScreenCapture: false,
        ),
        isTrue,
      );

      // 2. Gallery photo taken by physical camera (EXIF Samsung/Infinix) of real person -> AUTHENTIC
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.88,
          isLiveCamera: false,
          isCameraOriginal: true,
          isCapturingAnotherScreen: false,
          hasAiGeneratorProvenance: false,
          isSocialOrScreenCapture: false,
        ),
        isTrue,
      );

      // 3. Hardware camera pointed at another phone/laptop playing A.I. content -> MANIPULATED
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.68,
          isLiveCamera: true,
          isCameraOriginal: false,
          isCapturingAnotherScreen: true,
          hasAiGeneratorProvenance: false,
          isSocialOrScreenCapture: true,
        ),
        isFalse,
      );

      // 4. Hardware camera pointed at another phone showing a REAL social-media photo ->
      // model runs unfiltered (0.28 < 0.45 -> AUTHENTIC)
      const screenThresholds = DecisionThresholds(realBelow: 0.45, aiAtOrAbove: 0.45);
      expect(screenThresholds.verdictFor(0.28), FaceVerdict.real);
      expect(screenThresholds.verdictFor(0.68), FaceVerdict.ai);

      // 5. Social media post / TikTok livestream screenshot of real streamer (0.62 filter noise)
      // vs strong A.I. social media post / A.I. Ad (0.91)
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.62,
          isLiveCamera: false,
          isCameraOriginal: false,
          isCapturingAnotherScreen: false,
          hasAiGeneratorProvenance: false,
          isSocialOrScreenCapture: true,
        ),
        isTrue, // stays AUTHENTIC
      );
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.91,
          isLiveCamera: false,
          isCameraOriginal: false,
          isCapturingAnotherScreen: false,
          hasAiGeneratorProvenance: false,
          isSocialOrScreenCapture: true,
        ),
        isFalse, // strong A.I. social post stays MANIPULATED
      );

      // 6. Clean downloaded/social photo with embedded A.I. metadata -> never demoted
      expect(
        AIService.shouldDemoteAiToReal(
          fakeProbability: 0.55,
          isLiveCamera: false,
          isCameraOriginal: false,
          isCapturingAnotherScreen: false,
          hasAiGeneratorProvenance: true,
          isSocialOrScreenCapture: true,
        ),
        isFalse,
      );
    });
  });
}
