import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import 'analysis_framing.dart';
import 'gradcam_evidence.dart';

enum MediaType { image, video }
enum PredictionStatus { pending, processing, completed, error }
enum DetectionResult { authentic, manipulated }

/// Distinct failure / non-evaluative outcome categories so a valid image with
/// no supported face is never presented as corrupted media.
enum FailureCategory {
  corruptedMedia,
  unsupportedFileType,
  noSupportedFace,
  detectionFailed,
  inferenceFailed,
}

class PredictionResult {
  final String id;
  final String? filePath;
  final MediaType mediaType;
  final PredictionStatus status;
  final DetectionResult? result;
  final double confidence;
  final String? errorMessage;
  final FailureCategory? failureCategory;
  final SceneVerdict? sceneVerdict;
  final DateTime timestamp;

  /// What the classifier was actually shown — the detected face and the square
  /// cropped and resized to 128x128. Null for video (the temporal branch runs
  /// on whole frames by design) and for legacy replays saved before framing was
  /// recorded. See [AnalysisFraming] for why the distinction matters.
  final AnalysisFraming? framing;

  /// Real model-prescribed Grad-CAM spatial attribution computed on-device.
  final GradCamEvidence? gradCam;

  PredictionResult({
    required this.id,
    this.filePath,
    required this.mediaType,
    this.status = PredictionStatus.pending,
    this.result,
    this.confidence = 0.0,
    this.errorMessage,
    this.failureCategory,
    this.sceneVerdict,
    this.framing,
    this.gradCam,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  double get confidencePercentage => confidence * 100;

  /// Effective scene verdict derived from explicit [sceneVerdict] or [framing].
  SceneVerdict? get effectiveSceneVerdict {
    if (sceneVerdict != null) return sceneVerdict;
    if (framing != null && framing!.faces.isNotEmpty) {
      return summariseScene(framing!.faces);
    }
    return null;
  }

  /// User-facing classification label: strictly AUTHENTIC or MANIPULATED for
  /// all evaluated human-face media (matching the thesis confusion matrix).
  String get resultLabel {
    final sv = effectiveSceneVerdict;
    if (sv == SceneVerdict.noSupportedFace) return 'NO FACE DETECTED';
    if (sv == SceneVerdict.unsupportedIllustration) return 'UNSUPPORTED';
    if (sv == SceneVerdict.allAi || sv == SceneVerdict.mixed) {
      return 'MANIPULATED';
    }
    if (sv == SceneVerdict.allReal) return 'AUTHENTIC';
    if (status == PredictionStatus.error) return 'FAILED';
    if (result == null) return 'Pending';
    return result == DetectionResult.authentic ? 'AUTHENTIC' : 'MANIPULATED';
  }

  /// Human-readable overall scene summary aligned with binary thesis verdicts.
  String get sceneSummaryLabel {
    final sv = effectiveSceneVerdict;
    if (sv != null) {
      return switch (sv) {
        SceneVerdict.allReal => 'AUTHENTIC (Real)',
        SceneVerdict.allAi || SceneVerdict.mixed => 'MANIPULATED (Fake)',
        SceneVerdict.inconclusive =>
          result == DetectionResult.manipulated
              ? 'MANIPULATED (Fake)'
              : 'AUTHENTIC (Real)',
        SceneVerdict.unsupportedIllustration => 'Unsupported illustration',
        SceneVerdict.noSupportedFace => 'No supported face detected',
      };
    }
    if (status == PredictionStatus.error) return 'Analysis error';
    return result == DetectionResult.authentic
        ? 'AUTHENTIC (Real)'
        : 'MANIPULATED (Fake)';
  }

  DetectionResult? get _effectiveBinaryResult {
    if (result != null) return result;
    final sv = effectiveSceneVerdict;
    if (sv == SceneVerdict.allAi || sv == SceneVerdict.mixed) {
      return DetectionResult.manipulated;
    }
    if (sv == SceneVerdict.allReal) {
      return DetectionResult.authentic;
    }
    return null;
  }

  /// Internal model/dataset class label (Real / Fake) preserved unchanged.
  String get internalClassLabel {
    final eff = _effectiveBinaryResult;
    if (eff == null) return 'Unknown';
    return eff == DetectionResult.authentic ? 'Real' : 'Fake';
  }

  bool get isHighConfidence => confidencePercentage >= 70;
  bool get isMediumConfidence =>
      confidencePercentage >= 40 && confidencePercentage < 70;

  Color get resultColor {
    final eff = _effectiveBinaryResult;
    if (eff == null) return DeepGuardColors.textMuted;
    return eff == DetectionResult.authentic
        ? DeepGuardColors.authentic
        : DeepGuardColors.fake;
  }

  Color get resultTextColor {
    final eff = _effectiveBinaryResult;
    if (eff == null) return DeepGuardColors.textMuted;
    return eff == DetectionResult.authentic
        ? DeepGuardColors.authenticText
        : DeepGuardColors.fakeText;
  }

  /// Theme-aware graphic/badge color for Light and Dark modes.
  Color resultColorFor(DeepGuardPalette palette) {
    final eff = _effectiveBinaryResult;
    if (eff == null) return palette.textMuted;
    return eff == DetectionResult.authentic
        ? palette.realClassification
        : palette.aiClassification;
  }

  /// Theme-aware normal-text color guaranteed >= 4.5:1 in Light and Dark modes.
  Color resultTextColorFor(DeepGuardPalette palette) {
    final eff = _effectiveBinaryResult;
    if (eff == null) return palette.textMuted;
    return eff == DetectionResult.authentic ? palette.realText : palette.aiText;
  }

  /// Theme-aware soft container background color for verdict cards/chips.
  Color resultContainerFor(DeepGuardPalette palette) {
    final eff = _effectiveBinaryResult;
    if (eff == null) return palette.surfaceElevated;
    return eff == DetectionResult.authentic
        ? palette.realContainer
        : palette.aiContainer;
  }

  IconData get resultIcon {
    if (status == PredictionStatus.processing) return Icons.hourglass_top_rounded;
    if (status == PredictionStatus.error) return Icons.error_outline_rounded;
    final eff = _effectiveBinaryResult;
    if (eff == null) return Icons.help_outline_rounded;
    return eff == DetectionResult.authentic
        ? Icons.verified_rounded
        : Icons.warning_amber_rounded;
  }

  PredictionResult copyWith({
    String? id,
    String? filePath,
    MediaType? mediaType,
    PredictionStatus? status,
    DetectionResult? result,
    double? confidence,
    String? errorMessage,
    FailureCategory? failureCategory,
    SceneVerdict? sceneVerdict,
    AnalysisFraming? framing,
    GradCamEvidence? gradCam,
    DateTime? timestamp,
  }) {
    return PredictionResult(
      id: id ?? this.id,
      filePath: filePath ?? this.filePath,
      mediaType: mediaType ?? this.mediaType,
      status: status ?? this.status,
      result: result ?? this.result,
      confidence: confidence ?? this.confidence,
      errorMessage: errorMessage ?? this.errorMessage,
      failureCategory: failureCategory ?? this.failureCategory,
      sceneVerdict: sceneVerdict ?? this.sceneVerdict,
      framing: framing ?? this.framing,
      gradCam: gradCam ?? this.gradCam,
      timestamp: timestamp ?? this.timestamp,
    );
  }
}
