import 'app_log.dart' as dev;
import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
      final primaryBox = multi.faces.first.rect;
      final isCameraCapturingAnotherScreen = isLiveCamera &&
          LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
            decoded,
            faceRect: primaryBox,
          );
      final hasLivestreamOrScreenUi = !provenance.isAiGenerated &&
          LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
            decoded,
            faceRect: primaryBox,
          );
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

        if (humanClassified >= maxFacesPerImage || region.roiImage == null) {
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
            note: region.roiImage == null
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

          var verdict = effectiveThresholds.verdictFor(faceRes.fakeProbability);
          var note = '';
          final demoteToReal = !isCameraCapturingAnotherScreen &&
              (isLiveCamera ||
                  (!provenance.isAiGenerated &&
                      (provenance.isCameraOriginal ||
                          provenance.sourceApp.contains('TikTok') ||
                          provenance.sourceApp.contains('Device Screen Capture') ||
                          hasLivestreamOrScreenUi)));
          if (verdict == FaceVerdict.ai && demoteToReal) {
            verdict = FaceVerdict.real;
            note = isLiveCamera
                ? 'Direct hardware camera capture'
                : 'Livestream/screen-capture safeguard';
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
          sceneConfidence = humanClassifiedFindings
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
        '  framesRequired     : 10\n'
        '  expectedInputShape : [1, 10, 128, 128, 3]  float32\n'
        '  normalization      : raw [0,255]  (EfficientNetB0 rescales internally)\n'
        '  frameThumbSize     : 512px (Dart resizes to 128×128 via INTER_AREA)',
        name: 'DeepGuard',
      );

      // Stages 1, 2, 3: Decoding video, Extracting frames (1..10), Filtering unsuitable frames
      final frames = await _extractor.extractFrames(
        filePath,
        onDecodingStarted: () => _emit(onProgress, 1, videoStages),
        onFrameExtracted: (extracted, total) => _emit(
          onProgress,
          2,
          videoStages,
          customDetail: 'Extracted frame $extracted of $total…',
          completedUnits: extracted,
          totalUnits: total,
        ),
        onFilteringStarted: () => _emit(onProgress, 3, videoStages),
      );

      dev.log(
        '[AIService][VIDEO] extracted: ${frames.length} frames  '
        'source=$sourceLabel  '
        'dims=${frames.isNotEmpty ? "${frames[0].width}×${frames[0].height}" : "N/A"}',
        name: 'DeepGuard',
      );

      // Stage 4: Detecting human faces (observational check ONLY — video frames
      // are deliberately NOT cropped so the [1, 10, 128, 128, 3] tensor keeps
      // its validated whole-frame distribution).
      final repFrame = frames.first;
      await _emit(
        onProgress,
        4,
        videoStages,
        frameWidth: repFrame.width,
        frameHeight: repFrame.height,
      );
      final probe = await _probeVideoFaceAcrossFrames(frames);
      if ((Platform.isAndroid || Platform.isIOS) &&
          probe.ranDetector &&
          probe.faceRect == null) {
        return _errorResult(
          id,
          filePath,
          MediaType.video,
          'No human face or subject was detected in this video. DeepGuard requires a face-centric video clip to evaluate authenticity.',
        );
      }
      final detectedVideoFace = probe.faceRect;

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
      final isCameraCapturingAnotherScreen = isLiveCamera &&
          frames.isNotEmpty &&
          LivestreamScreenshotDetector.hasPhotographedDeviceScreen(
            frames.first,
          );
      final promotedByProvenance = !isLiveCamera &&
          !tfliteResult.isFake &&
          provenance.isAiGenerated;
      final hasLivestreamOrScreenUi = tfliteResult.isFake &&
          !provenance.isAiGenerated &&
          frames.isNotEmpty &&
          LivestreamScreenshotDetector.hasScreenCaptureOrUiOverlay(
            frames.first,
          );
      final demotedLivestreamOrFilter = tfliteResult.isFake &&
          !isCameraCapturingAnotherScreen &&
          (isLiveCamera ||
              (!provenance.isAiGenerated &&
                  (provenance.isCameraOriginal ||
                      provenance.sourceApp.contains('TikTok') ||
                      provenance.sourceApp.contains('Device Screen Capture') ||
                      hasLivestreamOrScreenUi)));
      final effectiveFake =
          (tfliteResult.isFake || promotedByProvenance) &&
              !demotedLivestreamOrFilter;
      final hasC2pa =
          provenance.forensicEvidence.any((e) => e.contains('C2PA'));

      // Build real Grad-CAM evidence for top 3 most influential frames
      GradCamEvidence? gradCam;
      final vMaps = tfliteResult.videoHeatmaps;
      final vScores = tfliteResult.videoFrameScores;
      if (vMaps != null &&
          vMaps.length == InferenceTensors.videoFrames &&
          vScores != null &&
          vScores.length == InferenceTensors.videoFrames) {
        // Ensure padded sequence matches the tensor fed to the model
        final padded = List<img.Image>.from(frames);
        while (padded.length < InferenceTensors.videoFrames) {
          padded.add(padded.last);
        }
        final sequence = padded.sublist(0, InferenceTensors.videoFrames);

        final rankedIndices = List<int>.generate(
          InferenceTensors.videoFrames,
          (i) => i,
        )..sort((a, b) => vScores[b].compareTo(vScores[a]));

        final topIndices = rankedIndices.take(3).toList(growable: false);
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

      return _toPredictionResult(
        id,
        filePath,
        MediaType.video,
        tfliteResult,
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

  /// Probes up to 3 evenly spaced frames in [frames] so Stage 5
  /// ("Detecting human faces") runs real face detection on Android without
  /// modifying the uncropped video frame sequence.
  Future<({bool ranDetector, BoxRect? faceRect})> _probeVideoFaceAcrossFrames(
    List<img.Image> frames,
  ) async {
    if ((!Platform.isAndroid && !Platform.isIOS) || frames.isEmpty) {
      return (ranDetector: false, faceRect: null);
    }
    final indices = <int>{
      0,
      frames.length ~/ 2,
      frames.length - 1,
    }.toList()
      ..sort();
    var anyDetectorRan = false;
    for (final idx in indices) {
      final result = await _probeVideoFaceRect(frames[idx]);
      if (result.ranDetector) anyDetectorRan = true;
      if (result.faceRect != null) {
        return (ranDetector: true, faceRect: result.faceRect);
      }
    }
    return (ranDetector: anyDetectorRan, faceRect: null);
  }

  Future<({bool ranDetector, BoxRect? faceRect})> _probeVideoFaceRect(
    img.Image frame,
  ) async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return (ranDetector: false, faceRect: null);
    }
    File? tmpFile;
    FaceDetector? detector;
    try {
      final dir = await getTemporaryDirectory();
      tmpFile = File(
        '${dir.path}/dg_vface_${DateTime.now().microsecondsSinceEpoch}.jpg',
      );
      await tmpFile.writeAsBytes(img.encodeJpg(frame, quality: 90));
      detector = FaceDetector(
        options: FaceDetectorOptions(
          performanceMode: FaceDetectorMode.fast,
          minFaceSize: 0.05,
        ),
      );
      final faces = await detector.processImage(
        InputImage.fromFilePath(tmpFile.path),
      );
      if (faces.isEmpty) return (ranDetector: true, faceRect: null);
      Face best = faces.first;
      double bestArea = best.boundingBox.width * best.boundingBox.height;
      for (final f in faces.skip(1)) {
        final area = f.boundingBox.width * f.boundingBox.height;
        if (area > bestArea) {
          best = f;
          bestArea = area;
        }
      }
      final b = best.boundingBox;
      return (
        ranDetector: true,
        faceRect: BoxRect(
          b.left.toInt(),
          b.top.toInt(),
          b.width.toInt(),
          b.height.toInt(),
        ),
      );
    } catch (_) {
      return (ranDetector: false, faceRect: null);
    } finally {
      try {
        await detector?.close();
      } catch (_) {}
      try {
        if (tmpFile != null && await tmpFile.exists()) {
          await tmpFile.delete();
        }
      } catch (_) {}
    }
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
