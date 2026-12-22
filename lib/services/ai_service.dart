import 'app_log.dart' as dev;
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../models/prediction_result.dart';
import '../models/deepguard_detection_result.dart';
import '../models/analysis_framing.dart';
import '../models/gradcam_evidence.dart';
import '../screens/upload_screen.dart' show MediaSource;
import 'deepguard_tflite_service.dart';
import 'face_crop_service.dart';
import 'inference_tensor.dart';
import 'livestream_screenshot_detector.dart';
import 'media_provenance_service.dart';
import 'video_frame_extractor_service.dart';

/// Live progress snapshot emitted at real inference pipeline boundaries.
class AnalysisProgressUpdate {
  final int stageIndex;
  final String stageTitle;
  final String stageDetail;
  final int? completedUnits;
  final int? totalUnits;
  final BoxRect? detectedFaceRect;
  final int? frameWidth;
  final int? frameHeight;

  const AnalysisProgressUpdate({
    required this.stageIndex,
    required this.stageTitle,
    required this.stageDetail,
    this.completedUnits,
    this.totalUnits,
    this.detectedFaceRect,
    this.frameWidth,
    this.frameHeight,
  });

  /// True only when measurable progress units exist (e.g. extracted frames).
  bool get hasMeasurableProgress =>
      completedUnits != null && totalUnits != null && totalUnits! > 0;

  double? get progressFraction => hasMeasurableProgress
      ? (completedUnits! / totalUnits!).clamp(0.0, 1.0)
      : null;
}

typedef AnalysisProgressCallback = FutureOr<void> Function(
  AnalysisProgressUpdate update,
);

/// AIService
///
/// High-level facade used by ProcessingScreen to run deepfake detection.
/// Preserves the exact thesis-approved preprocessing and TFLite models:
///   - EfficientNetB0 + Hybrid CNN-RNN (LSTM) + Parallel Fusion +
///     Neuro-Symbolic Reasoning
///   - Raw [0.0, 255.0] float32 input tensors (no /255 division)
///   - Face cropping on IMAGE branch only; whole-frame sequence on VIDEO branch
///   - Sigmoid 0.5 classification threshold
class AIService {
  static final AIService _instance = AIService._internal();
  factory AIService() => _instance;
  AIService._internal();

  final _tflite = DeepGuardTFLiteService();
  final _extractor = VideoFrameExtractorService();

  /// Maximum individual faces classified per image to bound mobile latency.
  static const int maxFacesPerImage = 12;

  /// Configurable decision thresholds (never modifies trained model weights).
  DecisionThresholds thresholds = DecisionThresholds.defaults;

  static const Set<String> _supportedImageExts = {
    'jpg', 'jpeg', 'png', 'webp', 'bmp', 'gif', 'heic', 'heif', 'avif',
  };

  void dispose() {}

  /// Canonical 6-stage checklist for Image analysis (Phase 7.1).
  static const List<(String, String)> imageStages = [
    ('Preparing image', 'Loading on-device model and reading image file…'),
    ('Checking image quality', 'Decoding image and verifying dimensions…'),
    ('Detecting human faces', 'Locating subject face region for analysis…'),
    (
      'Extracting visual features',
      'Preparing 224×224 RGB spatial input for EfficientNetB0…'
    ),
    (
      'Evaluating authenticity',
      'Running Hybrid CNN–RNN, Parallel Fusion, and Neuro-Symbolic Reasoning…'
    ),
    ('Preparing results', 'Finalizing classification and framing report…'),
  ];

  /// Canonical 9-stage checklist for Video analysis (Phase 7.2).
  static const List<(String, String)> videoStages = [
    ('Preparing video', 'Loading on-device model and verifying video file…'),
    ('Decoding video', 'Inspecting video stream duration and timestamps…'),
    ('Extracting frames', 'Sampling 16 uniformly spaced video frames…'),
    (
      'Filtering unsuitable frames',
      'Validating decoded frames and sequence integrity…'
    ),
    ('Detecting human faces', 'Checking subject presence in sampled frames…'),
    (
      'Extracting spatial features',
      'Preparing per-frame spatial inputs for EfficientNetB0…'
    ),
    (
      'Analyzing temporal features',
      'Running LSTM sequence, Parallel Fusion, and Neuro-Symbolic Reasoning…'
    ),
    ('Evaluating authenticity', 'Computing authenticity classification…'),
    ('Preparing results', 'Finalizing video analysis report…'),
  ];

  Future<void> _emit(
    AnalysisProgressCallback? cb,
    int index,
    List<(String, String)> table, {
    String? customDetail,
    int? completedUnits,
    int? totalUnits,
    BoxRect? detectedFaceRect,
    int? frameWidth,
    int? frameHeight,
  }) async {
    if (cb == null) return;
    final (title, defaultDetail) = table[index];
    await cb(
      AnalysisProgressUpdate(
        stageIndex: index,
        stageTitle: title,
        stageDetail: customDetail ?? defaultDetail,
        completedUnits: completedUnits,
        totalUnits: totalUnits,
        detectedFaceRect: detectedFaceRect,
        frameWidth: frameWidth,
        frameHeight: frameHeight,
      ),
    );
  }

  /// Analyses an image file using `deepguard_image_model.tflite`, classifying
  /// each detected human face individually and isolating stylized faces.
  Future<PredictionResult> predictImage({
    required String id,
    required String filePath,
    MediaSource source = MediaSource.gallery,
    AnalysisProgressCallback? onProgress,
    DecisionThresholds? thresholdsOverride,
  }) async {
    final sourceLabel = source == MediaSource.camera ? 'CAMERA' : 'GALLERY';
    final effectiveThresholds = thresholdsOverride ?? thresholds;
    try {
      // Stage 0: Preparing image
      await _emit(onProgress, 0, imageStages);
      await _tflite.loadModels();

      final file = File(filePath);
      if (!await file.exists()) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'The selected image file could not be found on your device.',
          failureCategory: FailureCategory.corruptedMedia,
        );
      }

      final ext = filePath.split('.').last.toLowerCase();
      if (ext.isNotEmpty &&
          ext != filePath.toLowerCase() &&
          !_supportedImageExts.contains(ext)) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'Unsupported image file format (.$ext). Please select a JPEG, PNG, or WebP image.',
          failureCategory: FailureCategory.unsupportedFileType,
        );
      }

      final fileSizeBytes = await file.length();
      if (fileSizeBytes == 0) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'The selected image file is empty or unreadable.',
          failureCategory: FailureCategory.corruptedMedia,
        );
      }

      dev.log(
        '[AIService][IMAGE] ── INPUT ──────────────────────────────────\n'
        '  mediaType   : image\n'
        '  source      : $sourceLabel\n'
        '  filePath    : $filePath\n'
        '  fileSizeB   : $fileSizeBytes\n'
        '  expectedInputShape : [1, 224, 224, 3]  float32\n'
        '  normalization      : raw [0,255]  (EfficientNetB0 rescales internally)\n'
        '  exifRotation       : auto-applied by img.decodeImage()',
        name: 'DeepGuard',
      );

      final bytes = await file.readAsBytes();

      // Stage 1: Checking image quality
      await _emit(onProgress, 1, imageStages);
      final decoded = img.decodeImage(bytes);
      if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'This image could not be decoded. It may be corrupted or damaged.',
          failureCategory: FailureCategory.corruptedMedia,
        );
      }

      dev.log(
        '[AIService][IMAGE] decoded: ${decoded.width}×${decoded.height}  '
        'channels=${decoded.numChannels}  '
        'hasExif=${decoded.exif.hasTag(274)}  '
        'source=$sourceLabel',
        name: 'DeepGuard',
      );

      // Stage 2: Detecting human & stylized faces (multi-face + overlapping tiles)
      await _emit(
        onProgress,
        2,
        imageStages,
        frameWidth: decoded.width,
        frameHeight: decoded.height,
      );
      final multi = await FaceCropService().detectAllFaces(
        filePath: filePath,
        decoded: decoded,
      );

      if (multi.detectorFailed) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'Face detection failed to run on this image. Please try again.',
          failureCategory: FailureCategory.detectionFailed,
        );
      }

      if (multi.humanDetectorRan && multi.faces.isEmpty) {
        return PredictionResult(
          id: id,
          filePath: filePath,
          mediaType: MediaType.image,
          status: PredictionStatus.error,
          failureCategory: FailureCategory.noSupportedFace,
          sceneVerdict: SceneVerdict.noSupportedFace,
          errorMessage:
              'No supported facial region was detected in this image. DeepGuard requires at least one visible face.',
          framing: AnalysisFraming(
            frameWidth: decoded.width,
            frameHeight: decoded.height,
            faceCount: 0,
            note: 'no supported face detected',
          ),
        );
      }

      // Desktop/test fallback when ML Kit is unavailable and no stylized face matched:
      // evaluate the whole frame once so non-Android tests remain functional.
      if (!multi.humanDetectorRan && multi.faces.isEmpty) {
        final tfliteResult = await _tflite.analyzeImage(
          decoded,
          source: source,
          onVisualFeaturesStarted: () => _emit(
            onProgress,
            3,
            imageStages,
            frameWidth: decoded.width,
            frameHeight: decoded.height,
          ),
          onInferenceStarted: () => _emit(
            onProgress,
            4,
            imageStages,
            frameWidth: decoded.width,
            frameHeight: decoded.height,
          ),
        );
        await _emit(
          onProgress,
          5,
          imageStages,
          frameWidth: decoded.width,
          frameHeight: decoded.height,
        );
        final verdict = effectiveThresholds.verdictFor(tfliteResult.fakeProbability);
        final findings = [
          FaceFinding(
            index: 1,
            rect: BoxRect(0, 0, decoded.width, decoded.height),
            kind: FaceKind.human,
            verdict: verdict,
            fakeProbability: tfliteResult.fakeProbability,
            note: 'whole-frame fallback (desktop/test target)',
          ),
        ];
        final sv = summariseScene(findings);
        return PredictionResult(
          id: id,
          filePath: filePath,
          mediaType: MediaType.image,
          status: PredictionStatus.completed,
          result: sv == SceneVerdict.allAi
              ? DetectionResult.manipulated
              : sv == SceneVerdict.allReal
                  ? DetectionResult.authentic
                  : null,
          sceneVerdict: sv,
          confidence: tfliteResult.confidence,
          framing: AnalysisFraming(
            frameWidth: decoded.width,
            frameHeight: decoded.height,
            faceCount: 0,
            note: 'face framing skipped (non-mobile target)',
            faces: findings,
          ),
        );
      }

      final provenance = await MediaProvenanceService().analyzeFile(filePath);
      final isLiveCamera = source == MediaSource.camera;
      final isPhysicalCameraCapture =
          isLiveCamera || provenance.isCameraOriginal;

      // Locate the dominant human face so screen/UI checks exclude the main
      // subject rather than a tiny top-left browser avatar.
      var maxHumanFaceArea = 0;
      BoxRect primaryBox = multi.faces.first.rect;
      for (final r in multi.faces) {
        if (r.kind == FaceKind.human) {
          final area = r.rect.width * r.rect.height;
          if (area > maxHumanFaceArea) {
            maxHumanFaceArea = area;
            primaryBox = r.rect;
          }
        }
      }

      final hasScreenUiOverlay =
          LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
            decoded,
            faceRect: primaryBox,
          );
      final isCapturingAnotherScreen = isPhysicalCameraCapture &&
          (LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
                decoded,
                faceRect: primaryBox,
              ) ||
              hasScreenUiOverlay);
      final hasLivestreamOrScreenUi = !isPhysicalCameraCapture &&
          !provenance.isAiGenerated &&
          hasScreenUiOverlay;
      final activeThresholds = (isCapturingAnotherScreen &&
              thresholdsOverride == null)
          ? const DecisionThresholds(realBelow: 0.45, aiAtOrAbove: 0.45)
          : effectiveThresholds;
      final hasC2pa =
          provenance.forensicEvidence.any((e) => e.contains('C2PA'));
      final provenanceConfidence = hasC2pa ? 0.95 : 0.90;

      // Stages 3 & 4: Per-face feature extraction & classification
      final findings = <FaceFinding>[];
      var humanClassified = 0;
      GradCamEvidence? primaryGradCam;
      var bestHeatmapScore = -1.0;

      for (var i = 0; i < multi.faces.length; i++) {
        final region = multi.faces[i];
        final faceIndex = i + 1;

        if (region.kind == FaceKind.stylized) {
          findings.add(FaceFinding(
            index: faceIndex,
            rect: region.rect,
            kind: FaceKind.stylized,
            verdict: FaceVerdict.unsupported,
            note:
                'Stylized or illustrated face detected. Human-face classifier is not validated for illustration artwork.',
          ));
          continue;
        }

        final faceArea = region.rect.width * region.rect.height;
        final isTinyScreenThumbnail = isCapturingAnotherScreen &&
            maxHumanFaceArea > 0 &&
            faceArea < (maxHumanFaceArea * 0.20);

        if (isTinyScreenThumbnail ||
            humanClassified >= maxFacesPerImage ||
            region.roiImage == null) {
          findings.add(FaceFinding(
            index: faceIndex,
            rect: region.rect,
            roi: region.roi == null
                ? null
                : BoxRect(
                    region.roi!.left,
                    region.roi!.top,
                    region.roi!.side,
                    region.roi!.side,
                  ),
            kind: FaceKind.human,
            verdict: FaceVerdict.notClassified,
            note: isTinyScreenThumbnail
                ? 'Small peripheral screen thumbnail excluded from primary verdict.'
                : region.roiImage == null
                    ? 'Face crop could not be extracted.'
                    : 'Skipped beyond $maxFacesPerImage-face per-image cap.',
          ));
          continue;
        }

        humanClassified++;
        try {
          final faceRes = await _tflite.analyzeImage(
            region.roiImage!,
            source: source,
            onVisualFeaturesStarted: humanClassified == 1
                ? () => _emit(
                      onProgress,
                      3,
                      imageStages,
                      detectedFaceRect: region.rect,
                      frameWidth: decoded.width,
                      frameHeight: decoded.height,
                    )
                : null,
            onInferenceStarted: humanClassified == 1
                ? () => _emit(
                      onProgress,
                      4,
                      imageStages,
                      detectedFaceRect: region.rect,
                      frameWidth: decoded.width,
                      frameHeight: decoded.height,
                    )
                : null,
          );

          var verdict = activeThresholds.verdictFor(faceRes.fakeProbability);
          var note = '';
          final isSocialOrScreenCapture =
              provenance.sourceApp.contains('TikTok') ||
                  provenance.sourceApp.contains('Device Screen Capture') ||
                  hasLivestreamOrScreenUi;
          final demoteToReal = shouldDemoteAiToReal(
            fakeProbability: faceRes.fakeProbability,
            isLiveCamera: isLiveCamera,
            isCameraOriginal: provenance.isCameraOriginal,
            isCapturingAnotherScreen: isCapturingAnotherScreen,
            hasAiGeneratorProvenance: provenance.isAiGenerated,
            isSocialOrScreenCapture: isSocialOrScreenCapture,
          );
          if (verdict == FaceVerdict.ai && demoteToReal) {
            verdict = FaceVerdict.real;
            note = isLiveCamera
                ? 'Direct hardware camera capture'
                : 'Livestream/screen-capture safeguard';
          } else if (verdict == FaceVerdict.ai &&
              isSocialOrScreenCapture &&
              !isLiveCamera &&
              faceRes.fakeProbability >= strongAiOverrideThreshold) {
            note = 'Strong A.I. face signal — screen-capture safeguard not applied';
          } else if (!isLiveCamera &&
              verdict == FaceVerdict.real &&
              provenance.isAiGenerated) {
            verdict = FaceVerdict.ai;
            note = 'AI generator provenance detected';
          }

          findings.add(FaceFinding(
            index: faceIndex,
            rect: region.rect,
            roi: region.roi == null
                ? null
                : BoxRect(
                    region.roi!.left,
                    region.roi!.top,
                    region.roi!.side,
                    region.roi!.side,
                  ),
            kind: FaceKind.human,
            verdict: verdict,
            fakeProbability: faceRes.fakeProbability,
            note: note,
          ));

          if (faceRes.imageHeatmap != null &&
              faceRes.imageHeatmap!.length == 64 * 64 &&
              faceRes.fakeProbability >= bestHeatmapScore) {
            bestHeatmapScore = faceRes.fakeProbability;
            final cropThumb = InferenceTensors.resizeForImage(region.roiImage!);
            primaryGradCam = GradCamEvidence(
              width: 64,
              height: 64,
              targetLabel: verdict == FaceVerdict.ai ? 'MANIPULATED' : 'AUTHENTIC',
              heatmap: faceRes.imageHeatmap!
                  .map((v) => v.clamp(0.0, 1.0))
                  .toList(growable: false),
              analyzedCropPngBase64: base64Encode(img.encodePng(cropThumb)),
            );
          }
        } catch (e) {
          dev.log('[AIService] per-face inference failed (#$faceIndex): $e',
              name: 'DeepGuard');
          findings.add(FaceFinding(
            index: faceIndex,
            rect: region.rect,
            kind: FaceKind.human,
            verdict: FaceVerdict.failed,
            note: 'Inference failed for this face region.',
          ));
        }
      }

      // Stage 5: Preparing results
      await _emit(
        onProgress,
        5,
        imageStages,
        detectedFaceRect: primaryBox,
        frameWidth: decoded.width,
        frameHeight: decoded.height,
      );

      final sceneVerdict = summariseScene(findings);
      final humanClassifiedFindings = findings
          .where((f) => f.isHuman && f.fakeProbability != null)
          .toList();

      if (humanClassifiedFindings.isEmpty &&
          findings.any((f) => f.verdict == FaceVerdict.failed)) {
        return _errorResult(
          id,
          filePath,
          MediaType.image,
          'Model inference failed for the detected facial regions.',
          failureCategory: FailureCategory.inferenceFailed,
        );
      }

      double sceneConfidence = 0.0;
      if (humanClassifiedFindings.isNotEmpty) {
        if (sceneVerdict == SceneVerdict.allAi) {
          final aiFindings = humanClassifiedFindings
              .where((f) => f.verdict == FaceVerdict.ai)
              .toList();
          final sourcePool =
              aiFindings.isNotEmpty ? aiFindings : humanClassifiedFindings;
          sceneConfidence = sourcePool
              .map((f) => f.confidence ?? 0.5)
              .reduce((a, b) => a > b ? a : b);
          if (!isLiveCamera && provenance.isAiGenerated) {
            sceneConfidence = sceneConfidence > provenanceConfidence
                ? sceneConfidence
                : provenanceConfidence;
          }
        } else {
          final sum = humanClassifiedFindings
              .map((f) => f.confidence ?? 0.5)
              .fold<double>(0.0, (a, b) => a + b);
          sceneConfidence = sum / humanClassifiedFindings.length;
        }
      }

      final firstHuman = multi.faces.firstWhere(
        (f) => f.kind == FaceKind.human,
        orElse: () => multi.faces.first,
      );
      final framing = AnalysisFraming(
        frameWidth: decoded.width,
        frameHeight: decoded.height,
        faceCount: findings.length,
        faceRect: firstHuman.rect,
        analysedRect: firstHuman.roi == null
            ? null
            : BoxRect(
                firstHuman.roi!.left,
                firstHuman.roi!.top,
                firstHuman.roi!.side,
                firstHuman.roi!.side,
              ),
        note: multi.note,
        faces: findings,
      );

      return PredictionResult(
        id: id,
        filePath: filePath,
        mediaType: MediaType.image,
        status: PredictionStatus.completed,
        result: sceneVerdict == SceneVerdict.allAi
            ? DetectionResult.manipulated
            : sceneVerdict == SceneVerdict.allReal
                ? DetectionResult.authentic
                : null,
        sceneVerdict: sceneVerdict,
        confidence: sceneConfidence.clamp(0.0, 1.0),
        framing: framing,
        gradCam: primaryGradCam,
      );
    } catch (e, st) {
      dev.log('[AIService] predictImage ERROR: $e\n$st', name: 'DeepGuard');
      return _errorResult(
        id,
        filePath,
        MediaType.image,
        'Image analysis could not be completed due to an unexpected processing error.',
        failureCategory: FailureCategory.inferenceFailed,
      );
    }
  }

  /// Analyses a video file using `deepguard_video.tflite`.
  Future<PredictionResult> predictVideo({
    required String id,
    required String filePath,
    MediaSource source = MediaSource.gallery,
    AnalysisProgressCallback? onProgress,
  }) async {
    final sourceLabel = source == MediaSource.camera ? 'CAMERA' : 'GALLERY';
    try {
      // Stage 0: Preparing video
      await _emit(onProgress, 0, videoStages);
      await _tflite.loadModels();

      final file = File(filePath);
      if (!await file.exists()) {
        return _errorResult(
          id,
          filePath,
          MediaType.video,
          'The selected video file could not be found on your device.',
        );
      }

      final fileSizeBytes = await file.length();
      if (fileSizeBytes == 0) {
        return _errorResult(
          id,
          filePath,
          MediaType.video,
          'The selected video file is empty or unreadable.',
        );
      }

      dev.log(
        '[AIService][VIDEO] ── INPUT ──────────────────────────────────\n'
        '  mediaType   : video\n'
        '  source      : $sourceLabel\n'
        '  filePath    : $filePath\n'
        '  fileSizeB   : $fileSizeBytes\n'
        '  framesRequired     : ${InferenceTensors.videoFrames}\n'
        '  expectedInputShape : [1, ${InferenceTensors.videoFrames}, ${InferenceTensors.imgSize}, ${InferenceTensors.imgSize}, 3]  float32\n'
        '  normalization      : raw [0,255]  (EfficientNetB0 rescales internally)\n'
        '  frameThumbSize     : 512px (face-focused ROI resized to ${InferenceTensors.imgSize}×${InferenceTensors.imgSize})',
        name: 'DeepGuard',
      );

      // Stages 1, 2, 3: Decoding video, Extracting frames (1..16) with live
      // face bounding-box capture, Filtering unsuitable frames
      final streamingFaceByFrame = Map<img.Image, BoxRect>.identity();
      BoxRect? streamingFirstFace;
      BoxRect? streamingLatestFace;
      int? streamingLatestW;
      int? streamingLatestH;
      FaceDetector? liveDetector;
      Directory? liveTmpDir;
      var liveDetectorRan = false;
      if (Platform.isAndroid || Platform.isIOS) {
        try {
          liveTmpDir = await getTemporaryDirectory();
          liveDetector = FaceDetector(
            options: FaceDetectorOptions(
              performanceMode: FaceDetectorMode.accurate,
              minFaceSize: 0.03,
              enableTracking: false,
            ),
          );
          liveDetectorRan = true;
        } catch (_) {
          liveDetector = null;
        }
      }

      late final List<img.Image> rawFrames;
      try {
        rawFrames = await _extractor.extractFrames(
          filePath,
          onDecodingStarted: () => _emit(onProgress, 1, videoStages),
          onFrameDecoded: (idx, total, jpegBytes, frame) async {
            if (liveDetector == null ||
                liveTmpDir == null ||
                frame == null ||
                VideoFrameExtractorService.isOutroOrBlankFrame(frame)) {
              return;
            }
            final box = await _detectLargestFaceOnFrame(
              liveDetector,
              liveTmpDir,
              frame,
              jpegBytes: jpegBytes,
              tag: 'stream_$idx',
            );
            if (box != null && box.isValid) {
              streamingFaceByFrame[frame] = box;
              streamingFirstFace ??= box;
              streamingLatestFace = box;
              streamingLatestW = frame.width;
              streamingLatestH = frame.height;
              await _emit(
                onProgress,
                2,
                videoStages,
                customDetail:
                    'Extracted frame ${idx + 1} of $total (face spotted)…',
                completedUnits: idx + 1,
                totalUnits: total,
                detectedFaceRect: box,
                frameWidth: frame.width,
                frameHeight: frame.height,
              );
            }
          },
          onFrameExtracted: (extracted, total) async {
            await _emit(
              onProgress,
              2,
              videoStages,
              customDetail: 'Extracted frame $extracted of $total…',
              completedUnits: extracted,
              totalUnits: total,
              detectedFaceRect: streamingLatestFace,
              frameWidth: streamingLatestW,
              frameHeight: streamingLatestH,
            );
          },
          onFilteringStarted: () => _emit(
            onProgress,
            3,
            videoStages,
            detectedFaceRect: streamingLatestFace ?? streamingFirstFace,
            frameWidth: streamingLatestW,
            frameHeight: streamingLatestH,
          ),
        );
      } finally {
        try {
          await liveDetector?.close();
        } catch (_) {}
      }

      dev.log(
        '[AIService][VIDEO] extracted: ${rawFrames.length} frames  '
        'source=$sourceLabel  '
        'dims=${rawFrames.isNotEmpty ? "${rawFrames[0].width}×${rawFrames[0].height}" : "N/A"}',
        name: 'DeepGuard',
      );

      // Stage 4: Detecting human faces across extracted frames (reusing any
      // live face boxes already captured during Stage 2 extraction), dropping
      // non-face / social-media outro cards, and focusing frames on the face.
      final repFrame = rawFrames.first;
      await _emit(
        onProgress,
        4,
        videoStages,
        detectedFaceRect: streamingFirstFace ?? streamingLatestFace,
        frameWidth: streamingLatestW ?? repFrame.width,
        frameHeight: streamingLatestH ?? repFrame.height,
      );
      final probe = liveDetectorRan
          ? (
              ranDetector: true,
              firstFace: streamingFirstFace ??
                  streamingFaceByFrame[rawFrames.firstWhere(
                    (f) => streamingFaceByFrame.containsKey(f),
                    orElse: () => repFrame,
                  )],
              faceRects: rawFrames
                  .map((f) => streamingFaceByFrame[f])
                  .toList(growable: false),
            )
          : await _detectFacesAcrossVideoFrames(rawFrames);
      if ((Platform.isAndroid || Platform.isIOS) &&
          probe.ranDetector &&
          probe.firstFace == null) {
        return _errorResult(
          id,
          filePath,
          MediaType.video,
          'No human face or subject was detected in this video. DeepGuard requires a face-centric video clip to evaluate authenticity.',
          failureCategory: FailureCategory.noSupportedFace,
        );
      }
      final detectedVideoFace = probe.firstFace;
      if (detectedVideoFace != null) {
        await _emit(
          onProgress,
          4,
          videoStages,
          detectedFaceRect: detectedVideoFace,
          frameWidth: repFrame.width,
          frameHeight: repFrame.height,
        );
      }
      final prepared = prepareFaceFocusedVideoSequence(
        rawFrames,
        probe.faceRects,
        targetFrames: InferenceTensors.videoFrames,
      );
      final frames = prepared.frames;
      final fullScreenProbeFrame = prepared.firstContentRawFrame ?? repFrame;

      // Stages 5, 6, 7: Spatial features, Temporal features, Evaluating authenticity
      final tfliteResult = await _tflite.analyzeVideo(
        frames,
        source: source,
        onSpatialFeaturesStarted: () => _emit(
          onProgress,
          5,
          videoStages,
          detectedFaceRect: detectedVideoFace,
          frameWidth: repFrame.width,
          frameHeight: repFrame.height,
        ),
        onTemporalFeaturesStarted: () => _emit(
          onProgress,
          6,
          videoStages,
          detectedFaceRect: detectedVideoFace,
          frameWidth: repFrame.width,
          frameHeight: repFrame.height,
        ),
        onEvaluatingStarted: () => _emit(
          onProgress,
          7,
          videoStages,
          detectedFaceRect: detectedVideoFace,
          frameWidth: repFrame.width,
          frameHeight: repFrame.height,
        ),
      );

      // Stage 8: Preparing results
      await _emit(
        onProgress,
        8,
        videoStages,
        detectedFaceRect: detectedVideoFace,
        frameWidth: repFrame.width,
        frameHeight: repFrame.height,
      );

      dev.log(
        '[AIService][VIDEO] ── OUTPUT ─────────────────────────────────\n'
        '  source            : $sourceLabel\n'
        '  framesUsed        : ${frames.length}\n'
        '  rawTFLiteOutput   : ${tfliteResult.fakeProbability.toStringAsFixed(6)}\n'
        '  threshold         : 0.5\n'
        '  predictedClass    : ${tfliteResult.internalClassName}\n'
        '  confidence        : ${tfliteResult.confidencePercent}\n'
        '  displayLabel      : ${tfliteResult.displayLabel}',
        name: 'DeepGuard',
      );

      final provenance = await MediaProvenanceService().analyzeFile(filePath);
      final isLiveCamera = source == MediaSource.camera;
      final isPhysicalCameraCapture =
          isLiveCamera || provenance.isCameraOriginal;
      final screenProbeFrames = <img.Image>[
        fullScreenProbeFrame,
        if (rawFrames.length > 2) rawFrames[rawFrames.length ~/ 2],
        if (rawFrames.length > 1) rawFrames.last,
      ];
      final hasVideoScreenUiOverlay = screenProbeFrames.any(
        (f) => LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
          f,
          faceRect: detectedVideoFace,
        ),
      );
      final isCapturingAnotherScreen = isPhysicalCameraCapture &&
          (screenProbeFrames.any(
                (f) => LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
                  f,
                  faceRect: detectedVideoFace,
                ),
              ) ||
              hasVideoScreenUiOverlay);

      // Select top 3 distinct face-focused keyframes for Grad-CAM AND spatial
      // StyleGAN/deepfake cross-verification using the stronger image model.
      final vMaps = tfliteResult.videoHeatmaps;
      final vScores = tfliteResult.videoFrameScores;
      final topIndices = (vScores != null &&
              vScores.length == InferenceTensors.videoFrames)
          ? selectTopKeyVideoFrameIndices(
              scores: vScores,
              hasFace: prepared.hasFace,
              isOutro: prepared.isOutro,
              sourceKeys: prepared.sourceKeys,
              topK: 3,
            )
          : List<int>.generate(
              frames.length >= 3 ? 3 : frames.length,
              (i) => frames.length <= 1
                  ? 0
                  : ((i * (frames.length - 1)) / 2).round(),
            );

      final spatialCheckIndices = <int>[...topIndices];
      final seenSpatialKeys = <int>{
        for (final idx in topIndices)
          (idx < prepared.sourceKeys.length) ? prepared.sourceKeys[idx] : idx,
      };
      for (var slot = 0; slot < frames.length && spatialCheckIndices.length < 5; slot++) {
        final hasFaceSlot =
            slot < prepared.hasFace.length && prepared.hasFace[slot];
        final isOutroSlot =
            slot < prepared.isOutro.length && prepared.isOutro[slot];
        if (!hasFaceSlot || isOutroSlot) continue;
        final key =
            slot < prepared.sourceKeys.length ? prepared.sourceKeys[slot] : slot;
        if (seenSpatialKeys.add(key)) {
          spatialCheckIndices.add(slot);
        }
      }

      final spatialFaceProbs = <double>[];
      if (!isLiveCamera || isCapturingAnotherScreen) {
        for (final idx in spatialCheckIndices) {
          if (idx < 0 || idx >= frames.length) continue;
          try {
            final spatialRes = await _tflite.analyzeImage(
              frames[idx],
              source: source,
            );
            spatialFaceProbs.add(spatialRes.fakeProbability);
          } catch (e) {
            dev.log(
              '[AIService][VIDEO] spatial keyframe check skipped (#$idx): $e',
              name: 'DeepGuard',
            );
          }
        }
      }

      final faceAreaFraction = (detectedVideoFace != null &&
              repFrame.width > 0 &&
              repFrame.height > 0)
          ? (detectedVideoFace.width * detectedVideoFace.height) /
              (repFrame.width * repFrame.height)
          : 0.0;
      // Only exempt genuine small-PiP livestream webcam overlays (< 5% face
      // area inside split-screen HUD/chat UI) where heavy upscaling & stream
      // compression trick the 2D classifier. Main-subject videos (>= 5% face
      // area) — including screen-recorded or TikTok A.I. Ads, A.I. Drama,
      // and A.I. Politics — always run at full AI detection sensitivity.
      final isSmallPipLivestream = hasVideoScreenUiOverlay &&
          faceAreaFraction > 0 &&
          faceAreaFraction < 0.05;
      final isSocialOrLivestreamVideo = !isPhysicalCameraCapture &&
          !provenance.isAiGenerated &&
          isSmallPipLivestream;

      final spatialCheck = evaluateVideoWithSpatialFaceCheck(
        videoFakeProbability: tfliteResult.fakeProbability,
        spatialKeyframeFakeProbs: spatialFaceProbs,
        suppressWeakVideoSpatialOverride: isSocialOrLivestreamVideo,
      );

      final promotedByProvenance = !isLiveCamera &&
          !spatialCheck.isFake &&
          provenance.isAiGenerated;
      final hasSpatialAgreement =
          tfliteResult.fakeProbability >= 0.50 &&
          spatialFaceProbs.any((p) => p >= 0.50);
      final demotedLivestreamOrFilter = spatialCheck.isFake &&
          !spatialCheck.strongSpatialFake &&
          (!hasSpatialAgreement || isSmallPipLivestream) &&
          shouldDemoteAiToReal(
            fakeProbability: tfliteResult.fakeProbability,
            isLiveCamera: isLiveCamera,
            isCameraOriginal: provenance.isCameraOriginal,
            isCapturingAnotherScreen: isCapturingAnotherScreen,
            hasAiGeneratorProvenance: provenance.isAiGenerated,
            isSocialOrScreenCapture: isSocialOrLivestreamVideo,
          );
      final effectiveFake =
          (spatialCheck.isFake || promotedByProvenance) &&
              !demotedLivestreamOrFilter;
      final hasC2pa =
          provenance.forensicEvidence.any((e) => e.contains('C2PA'));

      dev.log(
        '[AIService][VIDEO][SPATIAL-CHECK] '
        'videoP=${tfliteResult.fakeProbability.toStringAsFixed(4)} '
        'spatialProbs=${spatialFaceProbs.map((p) => p.toStringAsFixed(4)).toList()} '
        'strongSpatialFake=${spatialCheck.strongSpatialFake} '
        'effectiveFake=$effectiveFake',
        name: 'DeepGuard',
      );

      // Build real Grad-CAM evidence for top 3 most influential FACE frames
      // (excluding any outro/blank or non-face frames and avoiding duplicates).
      GradCamEvidence? gradCam;
      if (vMaps != null &&
          vMaps.length == InferenceTensors.videoFrames &&
          vScores != null &&
          vScores.length == InferenceTensors.videoFrames) {
        final sequence = frames;

        final topFrames = topIndices.map((idx) {
          final thumb = InferenceTensors.resizeForImage(sequence[idx]);
          return VideoFrameGradCam(
            frameIndex: idx,
            totalFrames: InferenceTensors.videoFrames,
            importanceScore: vScores[idx],
            heatmap: vMaps[idx]
                .map((v) => v.clamp(0.0, 1.0))
                .toList(growable: false),
            thumbnailPngBase64: base64Encode(img.encodePng(thumb)),
          );
        }).toList(growable: false);

        gradCam = GradCamEvidence(
          width: 64,
          height: 64,
          targetLabel: effectiveFake ? 'MANIPULATED' : 'AUTHENTIC',
          heatmap: topFrames.first.heatmap,
          topVideoFrames: topFrames,
        );
      }

      final combinedResult = DeepGuardDetectionResult.fromFakeProbability(
        fakeProbability: spatialCheck.effectiveFakeProbability,
        latencyMs: tfliteResult.latencyMs,
        imageHeatmap: tfliteResult.imageHeatmap,
        videoHeatmaps: tfliteResult.videoHeatmaps,
        videoFrameScores: tfliteResult.videoFrameScores,
      );

      return _toPredictionResult(
        id,
        filePath,
        MediaType.video,
        combinedResult,
        gradCam: gradCam,
        promotedByProvenance: promotedByProvenance,
        demotedToAuthentic: demotedLivestreamOrFilter,
        provenanceConfidence: hasC2pa ? 0.95 : 0.90,
      );
    } on VideoFrameExtractionException catch (e) {
      dev.log('[AIService] predictVideo frame extraction failed: $e',
          name: 'DeepGuard');
      return _errorResult(
        id,
        filePath,
        MediaType.video,
        'Insufficient readable video frames. Please select a clear, non-corrupted MP4, MOV, or AVI video clip.',
      );
    } catch (e, st) {
      dev.log('[AIService] predictVideo ERROR: $e\n$st', name: 'DeepGuard');
      return _errorResult(
        id,
        filePath,
        MediaType.video,
        'Video analysis could not be completed. Please verify the video format and try again.',
      );
    }
  }

  Future<BoxRect?> _detectLargestFaceOnFrame(
    FaceDetector detector,
    Directory dir,
    img.Image frame, {
    Uint8List? jpegBytes,
    required String tag,
  }) async {
    File? tmpFile;
    try {
      tmpFile = File(
        '${dir.path}/dg_vface_${DateTime.now().microsecondsSinceEpoch}_$tag.jpg',
      );
      await tmpFile.writeAsBytes(
        jpegBytes ?? img.encodeJpg(frame, quality: 90),
      );
      final faces = await detector.processImage(
        InputImage.fromFilePath(tmpFile.path),
      );
      if (faces.isEmpty) return null;
      Face best = faces.first;
      var bestArea = best.boundingBox.width * best.boundingBox.height;
      for (final f in faces.skip(1)) {
        final area = f.boundingBox.width * f.boundingBox.height;
        if (area > bestArea) {
          best = f;
          bestArea = area;
        }
      }
      final b = best.boundingBox;
      final box = BoxRect(
        b.left.round().clamp(0, frame.width - 1),
        b.top.round().clamp(0, frame.height - 1),
        b.width.round().clamp(1, frame.width),
        b.height.round().clamp(1, frame.height),
      );
      return box.isValid ? box : null;
    } catch (_) {
      return null;
    } finally {
      try {
        if (tmpFile != null && await tmpFile.exists()) {
          await tmpFile.delete();
        }
      } catch (_) {}
    }
  }

  /// Runs a single reused ML Kit [FaceDetector] across extracted video [frames]
  /// so we know which frames actually contain a human face (versus TikTok/CapCut
  /// graphic outros or cutaways) and can crop each kept frame onto the face.
  Future<({bool ranDetector, BoxRect? firstFace, List<BoxRect?> faceRects})>
      _detectFacesAcrossVideoFrames(List<img.Image> frames) async {
    if ((!Platform.isAndroid && !Platform.isIOS) || frames.isEmpty) {
      return (
        ranDetector: false,
        firstFace: null,
        faceRects: List<BoxRect?>.filled(frames.length, null),
      );
    }

    FaceDetector? detector;
    final rects = List<BoxRect?>.filled(frames.length, null);
    BoxRect? firstFace;
    var ran = false;

    try {
      final dir = await getTemporaryDirectory();
      detector = FaceDetector(
        options: FaceDetectorOptions(
          performanceMode: FaceDetectorMode.accurate,
          minFaceSize: 0.03,
          enableTracking: false,
        ),
      );
      ran = true;

      for (var i = 0; i < frames.length; i++) {
        final frame = frames[i];
        if (VideoFrameExtractorService.isOutroOrBlankFrame(frame)) {
          continue;
        }
        final box = await _detectLargestFaceOnFrame(
          detector,
          dir,
          frame,
          tag: '$i',
        );
        if (box != null && box.isValid) {
          rects[i] = box;
          firstFace ??= box;
        }
      }
    } catch (_) {
      return (
        ranDetector: false,
        firstFace: null,
        faceRects: List<BoxRect?>.filled(frames.length, null),
      );
    } finally {
      try {
        await detector?.close();
      } catch (_) {}
    }

    return (ranDetector: ran, firstFace: firstFace, faceRects: rects);
  }

  /// Drops non-face / social-media outro frames, crops kept frames around their
  /// detected face (`1.75x` square ROI) so both inference and Key Video Frames
  /// focus directly on the subject's face, and resamples cleanly to
  /// [targetFrames].
  static PreparedVideoSequence prepareFaceFocusedVideoSequence(
    List<img.Image> rawFrames,
    List<BoxRect?> faceRects, {
    int targetFrames = 16,
  }) {
    if (rawFrames.isEmpty) {
      return const PreparedVideoSequence(
        frames: [],
        hasFace: [],
        isOutro: [],
        sourceKeys: [],
        firstContentRawFrame: null,
      );
    }

    final outroFlags = List<bool>.generate(
      rawFrames.length,
      (i) => VideoFrameExtractorService.isOutroOrBlankFrame(rawFrames[i]),
      growable: false,
    );

    img.Image? firstContentRaw;
    for (var i = 0; i < rawFrames.length; i++) {
      if (!outroFlags[i]) {
        firstContentRaw = rawFrames[i];
        break;
      }
    }

    // Collect frames with a confirmed face that are NOT outro/blank end-cards.
    final faceEntries = <({img.Image cropped, int sourceIdx})>[];
    for (var i = 0; i < rawFrames.length; i++) {
      final face = i < faceRects.length ? faceRects[i] : null;
      if (outroFlags[i] || face == null || !face.isValid) continue;

      final frame = rawFrames[i];
      final crop = FaceCropService.cropForFace(
        faceLeft: face.left,
        faceTop: face.top,
        faceWidth: face.width,
        faceHeight: face.height,
        imageWidth: frame.width,
        imageHeight: frame.height,
        margin: FaceCropService.defaultMargin,
      );
      final focused =
          (crop != null && !crop.isIdentity(frame.width, frame.height))
              ? img.copyCrop(
                  frame,
                  x: crop.left,
                  y: crop.top,
                  width: crop.side,
                  height: crop.side,
                )
              : frame;
      faceEntries.add((cropped: focused, sourceIdx: i));
    }

    if (faceEntries.isNotEmpty) {
      final outFrames = <img.Image>[];
      final outHasFace = <bool>[];
      final outIsOutro = <bool>[];
      final outKeys = <int>[];

      for (var slot = 0; slot < targetFrames; slot++) {
        final pos = faceEntries.length == 1
            ? 0
            : ((slot * (faceEntries.length - 1)) / (targetFrames - 1))
                .round()
                .clamp(0, faceEntries.length - 1);
        final entry = faceEntries[pos];
        outFrames.add(entry.cropped);
        outHasFace.add(true);
        outIsOutro.add(false);
        outKeys.add(entry.sourceIdx);
      }

      return PreparedVideoSequence(
        frames: outFrames,
        hasFace: outHasFace,
        isOutro: outIsOutro,
        sourceKeys: outKeys,
        firstContentRawFrame: firstContentRaw ?? rawFrames.first,
      );
    }

    // Fallback when face detector did not run (e.g. desktop test environment):
    // still drop outro/blank end-cards whenever real content frames exist.
    final contentEntries = <({img.Image frame, int sourceIdx, bool outro})>[];
    for (var i = 0; i < rawFrames.length; i++) {
      if (!outroFlags[i]) {
        contentEntries.add((frame: rawFrames[i], sourceIdx: i, outro: false));
      }
    }
    final pool = contentEntries.isNotEmpty
        ? contentEntries
        : List.generate(
            rawFrames.length,
            (i) => (frame: rawFrames[i], sourceIdx: i, outro: outroFlags[i]),
          );

    final outFrames = <img.Image>[];
    final outHasFace = <bool>[];
    final outIsOutro = <bool>[];
    final outKeys = <int>[];
    for (var slot = 0; slot < targetFrames; slot++) {
      final pos = pool.length == 1
          ? 0
          : ((slot * (pool.length - 1)) / (targetFrames - 1))
              .round()
              .clamp(0, pool.length - 1);
      final entry = pool[pos];
      outFrames.add(entry.frame);
      outHasFace.add(false);
      outIsOutro.add(entry.outro);
      outKeys.add(entry.sourceIdx);
    }

    return PreparedVideoSequence(
      frames: outFrames,
      hasFace: outHasFace,
      isOutro: outIsOutro,
      sourceKeys: outKeys,
      firstContentRawFrame: firstContentRaw ?? rawFrames.first,
    );
  }

  /// Face-model probability at or above which a face is treated as a strong
  /// A.I. / StyleGAN / deepfake signal. Social-app and screen-capture
  /// safeguards (TikTok tag, screenshot, screen recording, livestream HUD) never
  /// flip such a face back to AUTHENTIC. Only a genuine direct hardware-camera
  /// capture (or a camera-original file) still keeps the camera safeguard.
  static const double strongAiOverrideThreshold = 0.75;

  /// Decides whether a face the model scored as A.I. should be demoted to REAL
  /// by the camera / social-app / screen-capture safeguards.
  static bool shouldDemoteAiToReal({
    required double fakeProbability,
    required bool isLiveCamera,
    required bool isCameraOriginal,
    required bool isCapturingAnotherScreen,
    required bool hasAiGeneratorProvenance,
    required bool isSocialOrScreenCapture,
  }) {
    // Camera pointed at another phone/laptop: trust the model verdict.
    if (isCapturingAnotherScreen) return false;
    // Direct hardware camera capture (user rule: real faces stay AUTHENTIC).
    if (isLiveCamera) return true;
    // Embedded A.I. generator metadata is never demoted.
    if (hasAiGeneratorProvenance) return false;
    if (isCameraOriginal) return true;
    // Social-app / screenshot / screen-recording safeguard, but a strong A.I.
    // face signal must stay MANIPULATED.
    if (isSocialOrScreenCapture) {
      return fakeProbability < strongAiOverrideThreshold;
    }
    return false;
  }

  /// Combines the 16-frame video model probability with per-keyframe spatial
  /// face-model probabilities (`deepguard_image_model.tflite`) so StyleGAN /
  /// synthetic-face videos are not missed by the weaker temporal branch.
  ///
  /// Rule (strict binary 0.50 threshold):
  /// - Promotes to `MANIPULATED` if the video model already reports `>= 0.50`,
  ///   OR if a majority of checked face keyframes report `>= 0.50`,
  ///   OR if any single face keyframe reports strong synthetic probability
  ///   `>= 0.78`.
  static ({
    bool isFake,
    bool strongSpatialFake,
    double effectiveFakeProbability,
  }) evaluateVideoWithSpatialFaceCheck({
    required double videoFakeProbability,
    required List<double> spatialKeyframeFakeProbs,
    double threshold = 0.50,
    double strongSingleFrameThreshold = strongAiOverrideThreshold,
    bool suppressWeakVideoSpatialOverride = false,
  }) {
    final vProb = videoFakeProbability.clamp(0.0, 1.0);
    if (spatialKeyframeFakeProbs.isEmpty) {
      return (
        isFake: vProb >= threshold,
        strongSpatialFake: false,
        effectiveFakeProbability: vProb,
      );
    }

    // On screen-recorded TikTok / livestream videos where beauty filters and
    // H.264 PiP compression trigger high false positives in the 2D image model,
    // do not let spatial keyframes override a clearly AUTHENTIC video model.
    if (suppressWeakVideoSpatialOverride && vProb < threshold) {
      return (
        isFake: false,
        strongSpatialFake: false,
        effectiveFakeProbability: vProb,
      );
    }

    final clampedProbs = spatialKeyframeFakeProbs
        .map((p) => p.clamp(0.0, 1.0))
        .toList(growable: false);
    final fakeVotes = clampedProbs.where((p) => p >= threshold).length;
    final maxSpatial = clampedProbs.reduce((a, b) => a > b ? a : b);
    final meanSpatial =
        clampedProbs.reduce((a, b) => a + b) / clampedProbs.length;
    final majorityFake = fakeVotes * 2 > clampedProbs.length;
    final strongSingleFake = maxSpatial >= strongSingleFrameThreshold;
    final strongSpatialFake =
        majorityFake || meanSpatial >= threshold || strongSingleFake;

    final isFake = vProb >= threshold || strongSpatialFake;
    final effectiveProb = strongSpatialFake
        ? (maxSpatial > vProb ? maxSpatial : vProb)
        : vProb;

    return (
      isFake: isFake,
      strongSpatialFake: strongSpatialFake,
      effectiveFakeProbability: effectiveProb.clamp(0.0, 1.0),
    );
  }

  /// Selects the top [topK] most influential video frame indices for Grad-CAM
  /// display while:
  ///   1. Rejecting outro/blank frames whenever non-outro frames exist.
  ///   2. Restricting strictly to confirmed face frames whenever faces exist.
  ///   3. Avoiding duplicate resampled copies so all 3 tiles show distinct
  ///      moments of the subject's face.
  static List<int> selectTopKeyVideoFrameIndices({
    required List<double> scores,
    required List<bool> hasFace,
    required List<bool> isOutro,
    List<int>? sourceKeys,
    int topK = 3,
  }) {
    final n = scores.length;
    if (n == 0 || topK <= 0) return const [];

    final anyValidFace = List.generate(n, (i) => i).any(
      (i) =>
          (i < hasFace.length && hasFace[i]) &&
          !(i < isOutro.length && isOutro[i]),
    );
    final anyNonOutro = List.generate(n, (i) => i).any(
      (i) => !(i < isOutro.length && isOutro[i]),
    );

    final eligible = <int>[];
    for (var i = 0; i < n; i++) {
      final faceOk = i < hasFace.length && hasFace[i];
      final outro = i < isOutro.length && isOutro[i];
      if (anyValidFace) {
        if (faceOk && !outro) eligible.add(i);
      } else if (anyNonOutro) {
        if (!outro) eligible.add(i);
      } else {
        eligible.add(i);
      }
    }

    eligible.sort((a, b) => scores[b].compareTo(scores[a]));

    final chosen = <int>[];
    final usedSourceKeys = <int>{};

    // Pass 1: distinct source frames with temporal spread (>= 2 slots apart).
    for (final idx in eligible) {
      if (chosen.length >= topK) break;
      final key = (sourceKeys != null && idx < sourceKeys.length)
          ? sourceKeys[idx]
          : idx;
      if (usedSourceKeys.contains(key)) continue;
      if (chosen.any((c) => (c - idx).abs() < 2)) continue;
      chosen.add(idx);
      usedSourceKeys.add(key);
    }

    // Pass 2: distinct source frames even if adjacent in time.
    for (final idx in eligible) {
      if (chosen.length >= topK) break;
      if (chosen.contains(idx)) continue;
      final key = (sourceKeys != null && idx < sourceKeys.length)
          ? sourceKeys[idx]
          : idx;
      if (usedSourceKeys.contains(key)) continue;
      chosen.add(idx);
      usedSourceKeys.add(key);
    }

    // Pass 3: fill up to topK from remaining eligible slots if clip had < topK
    // unique source frames.
    for (final idx in eligible) {
      if (chosen.length >= topK) break;
      if (!chosen.contains(idx)) {
        chosen.add(idx);
      }
    }

    return chosen;
  }

  PredictionResult _toPredictionResult(
    String id,
    String filePath,
    MediaType type,
    DeepGuardDetectionResult r, {
    AnalysisFraming? framing,
    GradCamEvidence? gradCam,
    bool promotedByProvenance = false,
    bool demotedToAuthentic = false,
    double provenanceConfidence = 0.90,
  }) {
    final isFake = (r.isFake || promotedByProvenance) && !demotedToAuthentic;
    final effectiveConfidence = promotedByProvenance
        ? provenanceConfidence
        : (demotedToAuthentic ? 0.85 : r.confidence);
    return PredictionResult(
      id: id,
      filePath: filePath,
      mediaType: type,
      status: PredictionStatus.completed,
      result: isFake
          ? DetectionResult.manipulated
          : DetectionResult.authentic,
      confidence: effectiveConfidence,
      framing: framing,
      gradCam: gradCam,
    );
  }

  PredictionResult _errorResult(
    String id,
    String filePath,
    MediaType type,
    String message, {
    FailureCategory? failureCategory,
    SceneVerdict? sceneVerdict,
  }) {
    dev.log('[AIService] error: $message', name: 'DeepGuard');
    return PredictionResult(
      id: id,
      filePath: filePath,
      mediaType: type,
      status: PredictionStatus.error,
      errorMessage: message,
      failureCategory: failureCategory,
      sceneVerdict: sceneVerdict,
    );
  }
}

/// Prepared 16-frame video sequence with outro cards stripped and face-focused
/// square ROIs extracted per frame.
class PreparedVideoSequence {
  final List<img.Image> frames;
  final List<bool> hasFace;
  final List<bool> isOutro;
  final List<int> sourceKeys;
  final img.Image? firstContentRawFrame;

  const PreparedVideoSequence({
    required this.frames,
    required this.hasFace,
    required this.isOutro,
    required this.sourceKeys,
    this.firstContentRawFrame,
  });
}
