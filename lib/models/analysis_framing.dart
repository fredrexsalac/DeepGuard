/// AnalysisFraming
///
/// Records WHAT the image classifier was actually shown: the decoded frame
/// size, the face ML Kit located, and the square that was cropped and resized
/// to the model's 128x128 input.
///
/// WHY THIS EXISTS
/// The deployed model is a whole-square classifier — it receives one 128x128
/// crop and emits one probability, and has no localization of any kind. Two
/// results that look identical in the UI ("AUTHENTIC 99.4%") can arrive from a
/// tight face crop or from an entire 2160x3840 frame in which the subject was a
/// few pixels wide, and those have very different reliability. Observed on a
/// real Infinix X6885 on 2026-10-24: three consecutive camera captures scored
/// 0.7326, 0.0231 and 0.0058, and the difference between them is visible in
/// this record — FACE CROP with 1 face, FACE CROP with 2 faces, and WHOLE FRAME
/// with 0 faces. Until this class existed that distinction was readable only
/// from `adb logcat`.
///
/// WHAT THIS IS NOT
/// Not evidence of manipulation and not a region of interest. The face box is a
/// FRAMING locator: it records where a face was found so the analysed square
/// could be centred on it. Nothing in the pipeline scores a sub-region, so no
/// consumer may render any part of this as "where the manipulation was
/// detected". That constraint is restated in the widget that paints it.
class BoxRect {
  final int left;
  final int top;
  final int width;
  final int height;

  const BoxRect(this.left, this.top, this.width, this.height);

  int get right => left + width;
  int get bottom => top + height;

  bool get isValid => width > 0 && height > 0;

  @override
  String toString() => '[$left,$top ${width}x$height]';

  Map<String, dynamic> toJson() => {
        'l': left,
        't': top,
        'w': width,
        'h': height,
      };

  factory BoxRect.fromJson(Map<dynamic, dynamic> json) => BoxRect(
        (json['l'] as num?)?.toInt() ?? 0,
        (json['t'] as num?)?.toInt() ?? 0,
        (json['w'] as num?)?.toInt() ?? 0,
        (json['h'] as num?)?.toInt() ?? 0,
      );
}

/// Which detector produced a face region. The two pathways are deliberately
/// separate: only [human] regions are inside the classifier's validated domain.
enum FaceKind {
  /// A conventional photographic face found by the on-device human-face detector.
  human,

  /// A stylised face (anime / manga / cartoon / illustration) found by the
  /// separate stylised-face detector. Never sent to the REAL/A.I. classifier.
  stylized,
}

/// The outcome for ONE detected face. These are per-face model decisions; they
/// are never merged into a single hidden label.
enum FaceVerdict {
  /// P(A.I.) below the REAL threshold → class 0 (Real).
  real,

  /// P(A.I.) at/above the A.I. threshold → class 1 (Fake / A.I.).
  ai,

  /// The model score fell inside the undecided band; no forced label.
  inconclusive,

  /// A stylised/illustrated face. Detected, but the classifier has not been
  /// validated for this media type, so no REAL/A.I. label is given.
  unsupported,

  /// Detected but not classified (too small to be reliable, or over the
  /// per-image face limit). [FaceFinding.note] says which.
  notClassified,

  /// Classification was attempted and the model run failed for this face.
  failed,
}

/// The overall scene summary derived from the individual faces.
enum SceneVerdict {
  /// Every classified supported face was REAL.
  allReal,

  /// Every classified supported face was A.I.
  allAi,

  /// Supported faces received different outcomes.
  mixed,

  /// Supported faces were found but the model was not decisive.
  inconclusive,

  /// Only stylised artwork was found; the classifier cannot evaluate it.
  unsupportedIllustration,

  /// No supported facial region was found at all.
  noSupportedFace,
}

/// One detected face region and what happened to it.
class FaceFinding {
  /// 1-based position in reading order, stable for display ("Face 2").
  final int index;

  /// The detector's box in decoded-frame coordinates.
  final BoxRect rect;

  /// The square region of interest cropped for the model, or null when the face
  /// was not classified.
  final BoxRect? roi;

  final FaceKind kind;
  final FaceVerdict verdict;

  /// P(A.I.) straight from the sigmoid output, when the model ran.
  final double? fakeProbability;

  /// Plain technical reason for non-classified / failed faces.
  final String note;

  const FaceFinding({
    required this.index,
    required this.rect,
    required this.kind,
    required this.verdict,
    this.roi,
    this.fakeProbability,
    this.note = '',
  });

  bool get isHuman => kind == FaceKind.human;

  /// Probability of the assigned class (with safeguard caps when provenance or
  /// direct-camera rules override the raw sigmoid score).
  double? get confidence {
    final p = fakeProbability;
    if (p == null) return null;
    if (verdict == FaceVerdict.ai) {
      return p >= 0.5 ? p : 0.90;
    }
    if (verdict == FaceVerdict.real) {
      return p < 0.5 ? (1.0 - p) : 0.85;
    }
    return p >= 0.5 ? p : 1.0 - p;
  }

  /// Short user-facing tag: REAL, A.I., INCONCLUSIVE, ILLUSTRATION, SKIPPED, ERROR.
  String get label => switch (verdict) {
        FaceVerdict.real => 'REAL',
        FaceVerdict.ai => 'A.I.',
        FaceVerdict.inconclusive => 'INCONCLUSIVE',
        FaceVerdict.unsupported => 'ILLUSTRATION',
        FaceVerdict.notClassified => 'NOT CLASSIFIED',
        FaceVerdict.failed => 'ERROR',
      };

  Map<String, dynamic> toJson() => {
        'i': index,
        'r': rect.toJson(),
        if (roi != null) 'roi': roi!.toJson(),
        'k': kind.name,
        'v': verdict.name,
        if (fakeProbability != null) 'p': fakeProbability,
        if (note.isNotEmpty) 'n': note,
      };

  factory FaceFinding.fromJson(Map<dynamic, dynamic> json) => FaceFinding(
        index: (json['i'] as num?)?.toInt() ?? 0,
        rect: json['r'] is Map
            ? BoxRect.fromJson(json['r'] as Map)
            : const BoxRect(0, 0, 0, 0),
        roi: json['roi'] is Map ? BoxRect.fromJson(json['roi'] as Map) : null,
        kind: FaceKind.values.firstWhere(
          (k) => k.name == json['k'],
          orElse: () => FaceKind.human,
        ),
        verdict: FaceVerdict.values.firstWhere(
          (v) => v.name == json['v'],
          orElse: () => FaceVerdict.failed,
        ),
        fakeProbability: (json['p'] as num?)?.toDouble(),
        note: json['n'] as String? ?? '',
      );
}

/// Pure aggregation of per-face outcomes into the overall binary thesis verdict.
///
/// Rules (only supported/human faces that were actually classified count):
///  - no faces at all              → [SceneVerdict.noSupportedFace]
///  - only stylised faces          → [SceneVerdict.unsupportedIllustration]
///  - ANY human face is [FaceVerdict.ai] → [SceneVerdict.allAi] (MANIPULATED:
///    if even one face in a scene is AI-manipulated, the image is manipulated,
///    while each face's individual REAL/A.I. label remains visible below)
///  - ALL classified human faces are [FaceVerdict.real] → [SceneVerdict.allReal]
SceneVerdict summariseScene(List<FaceFinding> faces) {
  if (faces.isEmpty) return SceneVerdict.noSupportedFace;
  final human = faces.where((f) => f.isHuman).toList();
  if (human.isEmpty) return SceneVerdict.unsupportedIllustration;

  final classified = human
      .where((f) =>
          f.verdict == FaceVerdict.real ||
          f.verdict == FaceVerdict.ai ||
          f.verdict == FaceVerdict.inconclusive)
      .toList();
  if (classified.isEmpty) return SceneVerdict.noSupportedFace;

  if (classified.any((f) => f.verdict == FaceVerdict.ai)) {
    return SceneVerdict.allAi;
  }
  if (classified.every((f) => f.verdict == FaceVerdict.real)) {
    return SceneVerdict.allReal;
  }
  // Fallback if custom non-binary thresholds were explicitly injected in tests:
  return classified.any((f) =>
          (f.fakeProbability ?? 0.0) >= 0.5)
      ? SceneVerdict.allAi
      : SceneVerdict.allReal;
}

/// The framing a single image analysis actually ran on.
class AnalysisFraming {
  /// Decoded frame size, AFTER EXIF rotation, i.e. the coordinate space every
  /// rect in this record is expressed in.
  final int frameWidth;
  final int frameHeight;

  /// How many faces the detectors reported (human + stylised), including the
  /// zero case — the difference between "1 face" and "0 faces" is the whole
  /// diagnostic.
  final int faceCount;

  /// The largest detected face, or null when none was usable.
  final BoxRect? faceRect;

  /// The square that was fed to the model, or null when the whole frame was.
  final BoxRect? analysedRect;

  /// Why the crop was or was not applied. Shown verbatim when no crop happened,
  /// so it must stay a plain technical phrase and never a verdict.
  final String note;

  /// Every detected face with its own region and outcome. Empty for video and
  /// for legacy records saved before multi-face analysis existed.
  final List<FaceFinding> faces;

  const AnalysisFraming({
    required this.frameWidth,
    required this.frameHeight,
    required this.faceCount,
    this.faceRect,
    this.analysedRect,
    this.note = '',
    this.faces = const [],
  });

  bool get hasFaceFindings => faces.isNotEmpty;

  bool get cropApplied => analysedRect != null && analysedRect!.isValid;
  bool get faceFound => faceRect != null && faceRect!.isValid;

  /// The region the model saw — the crop when there was one, otherwise the
  /// entire frame. There is always an answer; that is the point of the record.
  BoxRect get analysedBox =>
      cropApplied ? analysedRect! : BoxRect(0, 0, frameWidth, frameHeight);

  /// Fraction of the frame that reached the model. Low coverage with no crop is
  /// the signature of a wide shot in which the subject is a few pixels across.
  double get coveragePercent {
    final area = frameWidth * frameHeight;
    if (area <= 0) return 0;
    final b = analysedBox;
    return (b.width * b.height) / area * 100.0;
  }

  /// One-line technical summary, matching the format already written to logcat
  /// so a screenshot and a log line can be compared directly.
  String get summary {
    final crop = cropApplied ? 'FACE CROP $analysedRect' : 'WHOLE FRAME';
    return '$crop of ${frameWidth}x$frameHeight  faces=$faceCount';
  }

  Map<String, dynamic> toJson() => {
        'fw': frameWidth,
        'fh': frameHeight,
        'fc': faceCount,
        'face': faceRect?.toJson(),
        'crop': analysedRect?.toJson(),
        'note': note,
        if (faces.isNotEmpty) 'faces': faces.map((f) => f.toJson()).toList(),
      };

  /// Legacy history records were saved before this existed and carry no
  /// framing at all, so a missing key yields null rather than a guess. The
  /// caller must not draw a box it has no data for.
  factory AnalysisFraming.fromJson(Map<dynamic, dynamic> json) =>
      AnalysisFraming(
        frameWidth: (json['fw'] as num?)?.toInt() ?? 0,
        frameHeight: (json['fh'] as num?)?.toInt() ?? 0,
        faceCount: (json['fc'] as num?)?.toInt() ?? 0,
        faceRect: json['face'] is Map
            ? BoxRect.fromJson(json['face'] as Map)
            : null,
        analysedRect: json['crop'] is Map
            ? BoxRect.fromJson(json['crop'] as Map)
            : null,
        note: json['note'] as String? ?? '',
        faces: json['faces'] is List
            ? [
                for (final f in json['faces'] as List)
                  if (f is Map) FaceFinding.fromJson(f),
              ]
            : const [],
      );
}
