import 'app_log.dart' as dev;
import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:path_provider/path_provider.dart';

import '../models/analysis_framing.dart';
import 'stylized_face_detector.dart';

/// FaceCropService
///
/// Frames the IMAGE branch of the classifier on the detected face, using the
/// already-deployed deepguard_image.tflite UNCHANGED.
///
/// WHY THIS EXISTS
/// Every training image in the dataset is a 256x256 square in which the face
/// fills the frame (verified against the archive: 20,000 real + 20,000 fake,
/// all 256x256). The model therefore never learned to look at a wide photograph
/// — it learned to look at a face that occupies the image. DeepGuard's own
/// preprocessing then resizes WHOLE frames to 128x128, so an ordinary camera
/// photo in which the face is 10% of the frame reaches the model as a face of
/// roughly 13 pixels and its artifacts are gone before inference begins.
/// Cropping first puts the input back into the shape the weights expect.
///
/// WHAT DOES NOT CHANGE
///   - The model, its tensors, the [0,255] raw-float rule and the 0.5 threshold.
///   - The video branch: DFD clip framing was not verified, so video keeps its
///     existing whole-frame path rather than inheriting an unproven assumption.
///   - The media shown to the user: the preview stays the original file. Only
///     the bytes fed to the interpreter are the crop.
///
/// SAFETY RULES
/// Nothing here may invent a verdict. If no face is found, if detection fails,
/// or if the platform has no ML Kit (desktop, tests), the original whole-frame
/// image is returned untouched and the reason is logged. Behaviour in those
/// cases is exactly what it was before this file existed.

/// A square region inside a decoded image, in pixel coordinates.
class SquareCrop {
  final int left;
  final int top;

  /// Side length in pixels — width and height are always equal, because every
  /// training image is square.
  final int side;

  const SquareCrop(this.left, this.top, this.side);

  int get right => left + side;
  int get bottom => top + side;

  /// True when the crop is the entire image, i.e. cropping would change nothing.
  bool isIdentity(int imageWidth, int imageHeight) =>
      left == 0 && top == 0 && side == imageWidth && side == imageHeight;

  @override
  String toString() => '[$left,$top ${side}x$side]';
}

/// Result of framing one image for analysis.
class FaceCropOutcome {
  /// The image to hand to the classifier — the crop, or the original.
  final img.Image image;

  /// Faces ML Kit reported, so a log can distinguish "one big face" from
  /// "twelve strangers in a crowd shot".
  final int faceCount;

  /// The region actually used, or null when the whole frame was kept.
  final SquareCrop? crop;

  /// Human-readable reason the crop was or was not applied (diagnostics only).
  final String note;

  /// The largest detected face, in decoded-frame coordinates. Recorded even
  /// when no crop followed from it, because "a face was found and already
  /// filled the frame" and "no face was found at all" produce identical
  /// verdicts whose reliability differs completely.
  final BoxRect? faceRect;

  /// Size of the decoded frame those coordinates belong to, EXIF already
  /// applied — the same space `img.decodeImage` produced.
  final int frameWidth;
  final int frameHeight;

  const FaceCropOutcome({
    required this.image,
    required this.faceCount,
    required this.crop,
    required this.note,
    required this.frameWidth,
    required this.frameHeight,
    this.faceRect,
  });

  bool get applied => crop != null;

  factory FaceCropOutcome.wholeFrame(img.Image image, String why,
          {int faceCount = 0, BoxRect? faceRect}) =>
      FaceCropOutcome(
          image: image,
          faceCount: faceCount,
          crop: null,
          note: why,
          faceRect: faceRect,
          frameWidth: image.width,
          frameHeight: image.height);

  /// The framing record handed to the UI and persisted with the history entry.
  /// Centralised here so no call site can quietly drop the geometry again.
  AnalysisFraming toFraming() => AnalysisFraming(
        frameWidth: frameWidth,
        frameHeight: frameHeight,
        faceCount: faceCount,
        faceRect: faceRect,
        analysedRect: crop == null
            ? null
            : BoxRect(crop!.left, crop!.top, crop!.side, crop!.side),
        note: note,
      );
}

class FaceCropService {
  static final FaceCropService _instance = FaceCropService._internal();
  factory FaceCropService() => _instance;
  FaceCropService._internal();

  /// Extra room around the detected box, as a multiple of its largest edge.
  /// 1.6 keeps hair, chin and a band of background — the framing a 256x256
  /// face crop has — without pulling in so much surroundings that the face
  /// stops dominating the square.
  static const double defaultMargin = 1.6;

  /// Pure geometry, no plugin: the square crop that [faceWidth]x[faceHeight]
  /// at (faceLeft, faceTop) implies inside an imageWidth x imageHeight frame.
  ///
  /// Returns null only when the inputs are not usable. The box is clamped so
  /// the crop always stays inside the image: the square is grown first, then
  /// slid back into bounds, which keeps the face centred whenever the frame
  /// allows it and simply touches an edge when it does not.
  static SquareCrop? cropForFace({
    required int faceLeft,
    required int faceTop,
    required int faceWidth,
    required int faceHeight,
    required int imageWidth,
    required int imageHeight,
    double margin = defaultMargin,
  }) {
    if (imageWidth <= 0 || imageHeight <= 0) return null;
    if (faceWidth <= 0 || faceHeight <= 0) return null;

    var side = (faceWidth > faceHeight ? faceWidth : faceHeight) * margin;
    final shortest = imageWidth < imageHeight ? imageWidth : imageHeight;
    if (side > shortest) side = shortest.toDouble();
    final s = side.round();
    if (s <= 0) return null;

    final cx = faceLeft + faceWidth / 2;
    final cy = faceTop + faceHeight / 2;

    var left = (cx - s / 2).round();
    var top = (cy - s / 2).round();
    if (left < 0) left = 0;
    if (top < 0) top = 0;
    if (left > imageWidth - s) left = imageWidth - s;
    if (top > imageHeight - s) top = imageHeight - s;

    return SquareCrop(left, top, s);
  }

  /// Detects the largest face in [filePath] and returns the cropped image to
  /// analyse. Never throws: every failure path falls back to the whole frame.
  Future<FaceCropOutcome> frameForAnalysis({
    required String filePath,
    required img.Image decoded,
  }) async {
    // ML Kit is Android/iOS only. On desktop and in unit tests the plugin has
    // no implementation, so the whole-frame path is kept deliberately.
    if (!Platform.isAndroid) {
      return FaceCropOutcome.wholeFrame(
          decoded, 'face framing skipped (non-Android target)');
    }

    FaceDetector? detector;
    try {
      detector = FaceDetector(
        options: FaceDetectorOptions(
          // Accurate over fast: this runs once per file on a still image, and
          // the faces worth finding are the small ones in a wide photo.
          performanceMode: FaceDetectorMode.accurate,
          // ML Kit ignores faces below 10% of image width by default — the
          // exact faces this crop exists to rescue. Lower the floor so a face
          // in a crowd or a distant subject is still found and framed.
          minFaceSize: 0.02,
          enableTracking: false,
        ),
      );
      final faces = await detector.processImage(
        InputImage.fromFilePath(filePath),
      );
      await detector.close();
      detector = null;

      if (faces.isEmpty) {
        return FaceCropOutcome.wholeFrame(
            decoded, 'no face detected; whole frame analysed',
            faceCount: 0);
      }

      // Largest box by area: one clear subject beats a crowd of small ones,
      // and depth is unknowable from a bounding box alone.
      Face? best;
      var bestArea = 0;
      for (final f in faces) {
        final area = (f.boundingBox.width * f.boundingBox.height).toInt();
        if (area > bestArea) {
          bestArea = area;
          best = f;
        }
      }
      if (best == null || bestArea <= 0) {
        return FaceCropOutcome.wholeFrame(
            decoded, 'detected face had no usable bounds',
            faceCount: faces.length);
      }

      final box = best.boundingBox;
      // Kept for the UI regardless of what the crop decision turns out to be.
      final faceRect = BoxRect(
        box.left.toInt(),
        box.top.toInt(),
        box.width.toInt(),
        box.height.toInt(),
      );
      final crop = cropForFace(
        faceLeft: box.left.toInt(),
        faceTop: box.top.toInt(),
        faceWidth: box.width.toInt(),
        faceHeight: box.height.toInt(),
        imageWidth: decoded.width,
        imageHeight: decoded.height,
      );

      if (crop == null) {
        return FaceCropOutcome.wholeFrame(
            decoded, 'crop geometry rejected the detection',
            faceCount: faces.length, faceRect: faceRect);
      }
      if (crop.isIdentity(decoded.width, decoded.height)) {
        // The face already fills the frame — the in-distribution case, and the
        // one where crop and whole frame are provably the same bytes.
        return FaceCropOutcome.wholeFrame(
            decoded, 'face already fills the frame; nothing to crop',
            faceCount: faces.length, faceRect: faceRect);
      }

      final cropped = img.copyCrop(
        decoded,
        x: crop.left,
        y: crop.top,
        width: crop.side,
        height: crop.side,
      );

      dev.log(
        '[DeepGuard][FACE-CROP] faces=${faces.length}  '
        'faceBox=[${box.left.toInt()},${box.top.toInt()} '
        '${box.width.toInt()}x${box.height.toInt()}]  '
        'frame=${decoded.width}x${decoded.height} -> crop=$crop  '
        'coverage=${(crop.side * crop.side / (decoded.width * decoded.height) * 100).toStringAsFixed(1)}%',
        name: 'DeepGuard',
      );

      return FaceCropOutcome(
        image: cropped,
        faceCount: faces.length,
        crop: crop,
        note: 'face region analysed',
        faceRect: faceRect,
        // The crop replaced `image`, so the frame size has to be carried
        // separately — the overlay maps these back onto the ORIGINAL file the
        // user is shown, never onto the cropped bytes.
        frameWidth: decoded.width,
        frameHeight: decoded.height,
      );
    } catch (e) {
      // MissingPluginException, unreadable path, model unavailable, OOM on a
      // huge photo: all of them mean "analyse the frame as before".
      final pending = detector;
      if (pending != null) {
        try {
          await pending.close();
        } catch (_) {
          // Releasing the detector is best-effort; the fallback stands either way.
        }
      }
      dev.log('[DeepGuard][FACE-CROP] fallback to whole frame: $e',
          name: 'DeepGuard');
      return FaceCropOutcome.wholeFrame(
          decoded, 'face detection unavailable ($e); whole frame analysed');
    }
  }

  // ── Multi-face & Stylized detection ────────────────────────────────────────

  /// Pure-Dart overlapping tile generator for multi-scale/tiled detection of
  /// small, edge-positioned, or distant faces.
  static List<BoxRect> computeOverlappingTiles(
    int imageWidth,
    int imageHeight, {
    int grid = 2,
    double overlap = 0.25,
  }) {
    if (imageWidth <= 0 || imageHeight <= 0 || grid <= 1) {
      return [BoxRect(0, 0, math.max(0, imageWidth), math.max(0, imageHeight))];
    }
    final tileW = (imageWidth / (grid - (grid - 1) * overlap)).ceil();
    final tileH = (imageHeight / (grid - (grid - 1) * overlap)).ceil();
    final stepX =
        grid > 1 ? ((imageWidth - tileW) / (grid - 1)).round() : 0;
    final stepY =
        grid > 1 ? ((imageHeight - tileH) / (grid - 1)).round() : 0;

    final tiles = <BoxRect>[];
    for (var r = 0; r < grid; r++) {
      final int y = (r == grid - 1)
          ? math.max(0, imageHeight - tileH)
          : (r * stepY).clamp(0, math.max(0, imageHeight - tileH)).toInt();
      final int h = math.min(tileH, imageHeight - y);
      for (var c = 0; c < grid; c++) {
        final int x = (c == grid - 1)
            ? math.max(0, imageWidth - tileW)
            : (c * stepX).clamp(0, math.max(0, imageWidth - tileW)).toInt();
        final int w = math.min(tileW, imageWidth - x);
        if (w > 0 && h > 0) {
          tiles.add(BoxRect(x, y, w, h));
        }
      }
    }
    return tiles;
  }

  /// Non-maximum suppression across full-frame and tiled detections.
  ///
  /// Uses a moderate IoU threshold (0.45) and high containment threshold (0.78)
  /// so duplicate detections of the *same* face are merged while adjacent,
  /// overlapping, or kissing faces remain distinct detections.
  static List<BoxRect> nonMaxSuppression(
    List<BoxRect> boxes, {
    double iouThreshold = 0.45,
    double containmentThreshold = 0.78,
  }) {
    final valid = boxes.where((b) => b.isValid).toList();
    if (valid.length <= 1) return valid;

    // Prefer larger detections when merging duplicates across scales/tiles.
    valid.sort((a, b) => (b.width * b.height).compareTo(a.width * a.height));
    final kept = <BoxRect>[];

    for (final candidate in valid) {
      var suppressed = false;
      for (final existing in kept) {
        final ix0 = math.max(candidate.left, existing.left);
        final iy0 = math.max(candidate.top, existing.top);
        final ix1 = math.min(candidate.right, existing.right);
        final iy1 = math.min(candidate.bottom, existing.bottom);
        final iw = math.max(0, ix1 - ix0);
        final ih = math.max(0, iy1 - iy0);
        final inter = iw * ih;
        if (inter == 0) continue;

        final aArea = candidate.width * candidate.height;
        final bArea = existing.width * existing.height;
        final union = aArea + bArea - inter;
        final iou = union > 0 ? inter / union : 0.0;
        final minArea = math.min(aArea, bArea);
        final containment = minArea > 0 ? inter / minArea : 0.0;

        if (iou >= iouThreshold || containment >= containmentThreshold) {
          suppressed = true;
          break;
        }
      }
      if (!suppressed) kept.add(candidate);
    }
    return kept;
  }

  /// Sorts boxes in natural reading order (top-to-bottom bands, left-to-right).
  static List<BoxRect> sortReadingOrder(List<BoxRect> boxes) {
    if (boxes.length <= 1) return List<BoxRect>.from(boxes);
    final sorted = List<BoxRect>.from(boxes);
    final heights = sorted.map((b) => b.height).toList()..sort();
    final bandTol = math.max(12.0, heights[heights.length ~/ 2] * 0.5);
    sorted.sort((a, b) {
      final dy = (a.top - b.top).abs();
      if (dy > bandTol) return a.top.compareTo(b.top);
      return a.left.compareTo(b.left);
    });
    return sorted;
  }

  /// Combines human-face detections and stylized-face detections without
  /// silently dropping either, keeping human vs. stylized cleanly separated.
  static List<({BoxRect rect, FaceKind kind})> mergeHumanAndStylized({
    required List<BoxRect> humanBoxes,
    required List<BoxRect> stylizedBoxes,
    required bool isIllustration,
  }) {
    final result = <({BoxRect rect, FaceKind kind})>[];
    if (isIllustration && stylizedBoxes.isNotEmpty) {
      for (final s in stylizedBoxes) {
        result.add((rect: s, kind: FaceKind.stylized));
      }
      for (final h in humanBoxes) {
        final overlaps = stylizedBoxes.any((s) => _boxIou(h, s) >= 0.25);
        if (!overlaps) {
          result.add((rect: h, kind: FaceKind.human));
        }
      }
    } else {
      for (final h in humanBoxes) {
        result.add((rect: h, kind: FaceKind.human));
      }
      for (final s in stylizedBoxes) {
        final overlaps = humanBoxes.any((h) => _boxIou(h, s) >= 0.25);
        if (!overlaps) {
          result.add((rect: s, kind: FaceKind.stylized));
        }
      }
    }

    // Sort combined list in reading order
    final ordered = sortReadingOrder(result.map((e) => e.rect).toList());
    final out = <({BoxRect rect, FaceKind kind})>[];
    final used = List<bool>.filled(result.length, false);
    for (final box in ordered) {
      for (var i = 0; i < result.length; i++) {
        if (!used[i] && result[i].rect == box) {
          used[i] = true;
          out.add(result[i]);
          break;
        }
      }
    }
    return out;
  }

  static double _boxIou(BoxRect a, BoxRect b) {
    final ix0 = math.max(a.left, b.left);
    final iy0 = math.max(a.top, b.top);
    final ix1 = math.min(a.right, b.right);
    final iy1 = math.min(a.bottom, b.bottom);
    final iw = math.max(0, ix1 - ix0);
    final ih = math.max(0, iy1 - iy0);
    final inter = iw * ih;
    if (inter == 0) return 0.0;
    final union = a.width * a.height + b.width * b.height - inter;
    return union <= 0 ? 0.0 : inter / union;
  }

  /// Detects ALL human and stylized faces in [decoded] using multi-scale /
  /// overlapping-tile human detection + separate stylized-face cascade.
  Future<MultiFaceOutcome> detectAllFaces({
    required String filePath,
    required img.Image decoded,
    bool runStylized = true,
  }) async {
    final w = decoded.width;
    final h = decoded.height;
    final rawHuman = <BoxRect>[];
    var humanRan = false;
    var detectorFailed = false;
    String? failureNote;

    if (Platform.isAndroid || Platform.isIOS) {
      FaceDetector? detector;
      try {
        detector = FaceDetector(
          options: FaceDetectorOptions(
            performanceMode: FaceDetectorMode.accurate,
            minFaceSize: 0.02,
            enableTracking: false,
          ),
        );
        humanRan = true;

        // 1) Full-frame pass on the original image
        final fullFaces = await detector.processImage(
          InputImage.fromFilePath(filePath),
        );
        for (final f in fullFaces) {
          final b = f.boundingBox;
          final rect = BoxRect(
            b.left.round().clamp(0, w - 1),
            b.top.round().clamp(0, h - 1),
            b.width.round().clamp(1, w),
            b.height.round().clamp(1, h),
          );
          if (rect.isValid) rawHuman.add(rect);
        }

        // 2) Overlapping tile pass for small, edge, profile, or kissing faces
        final maxDim = math.max(w, h);
        if (maxDim >= 640 || (fullFaces.isEmpty && maxDim >= 320)) {
          final grid = maxDim >= 1800 ? 3 : 2;
          final tiles = computeOverlappingTiles(w, h, grid: grid, overlap: 0.25);
          final dir = await getTemporaryDirectory();
          for (var i = 0; i < tiles.length; i++) {
            final t = tiles[i];
            if (t.width < 48 || t.height < 48) continue;
            File? tileFile;
            try {
              final tileImg = img.copyCrop(
                decoded,
                x: t.left,
                y: t.top,
                width: t.width,
                height: t.height,
              );
              tileFile = File(
                '${dir.path}/dg_tile_${DateTime.now().microsecondsSinceEpoch}_$i.jpg',
              );
              await tileFile.writeAsBytes(img.encodeJpg(tileImg, quality: 92));
              final tileFaces = await detector.processImage(
                InputImage.fromFilePath(tileFile.path),
              );
              for (final f in tileFaces) {
                final b = f.boundingBox;
                final gx = (t.left + b.left.round()).clamp(0, w - 1);
                final gy = (t.top + b.top.round()).clamp(0, h - 1);
                final gw = b.width.round().clamp(1, w - gx);
                final gh = b.height.round().clamp(1, h - gy);
                final rect = BoxRect(gx, gy, gw, gh);
                if (rect.isValid) rawHuman.add(rect);
              }
            } catch (_) {
              // Best-effort per tile
            } finally {
              try {
                if (tileFile != null && await tileFile.exists()) {
                  await tileFile.delete();
                }
              } catch (_) {}
            }
          }
        }
      } catch (e) {
        detectorFailed = true;
        failureNote = 'Face detector error: $e';
        dev.log('[DeepGuard][MULTI-FACE] detector error: $e',
            name: 'DeepGuard');
      } finally {
        try {
          await detector?.close();
        } catch (_) {}
      }
    }

    final dedupedHuman = nonMaxSuppression(rawHuman);

    // 3) Separate stylized/illustrated face pathway
    var stylizedRan = false;
    var stylizedBoxes = <BoxRect>[];
    if (runStylized) {
      try {
        stylizedBoxes = await StylizedFaceDetector.detectFaces(decoded);
        stylizedRan = true;
      } catch (e) {
        dev.log('[DeepGuard][STYLIZED] error: $e', name: 'DeepGuard');
      }
    }

    final isIllustration = StylizedFaceDetector.isLikelyIllustration(decoded);
    final merged = mergeHumanAndStylized(
      humanBoxes: dedupedHuman,
      stylizedBoxes: stylizedBoxes,
      isIllustration: isIllustration,
    );

    final regions = <DetectedFaceRegion>[];
    for (final item in merged) {
      if (item.kind == FaceKind.human) {
        final crop = cropForFace(
          faceLeft: item.rect.left,
          faceTop: item.rect.top,
          faceWidth: item.rect.width,
          faceHeight: item.rect.height,
          imageWidth: w,
          imageHeight: h,
        );
        final roiImg = crop == null
            ? null
            : img.copyCrop(
                decoded,
                x: crop.left,
                y: crop.top,
                width: crop.side,
                height: crop.side,
              );
        regions.add(DetectedFaceRegion(
          rect: item.rect,
          roi: crop,
          roiImage: roiImg,
          kind: FaceKind.human,
        ));
      } else {
        regions.add(DetectedFaceRegion(
          rect: item.rect,
          kind: FaceKind.stylized,
        ));
      }
    }

    return MultiFaceOutcome(
      faces: regions,
      frameWidth: w,
      frameHeight: h,
      humanDetectorRan: humanRan,
      stylizedDetectorRan: stylizedRan,
      detectorFailed: detectorFailed && !humanRan,
      note: failureNote ??
          '${dedupedHuman.length} human, ${stylizedBoxes.length} stylized detected',
    );
  }
}

/// One detected face region prior to per-face classification.
class DetectedFaceRegion {
  final BoxRect rect;
  final SquareCrop? roi;
  final img.Image? roiImage;
  final FaceKind kind;

  const DetectedFaceRegion({
    required this.rect,
    required this.kind,
    this.roi,
    this.roiImage,
  });
}

/// Output of [FaceCropService.detectAllFaces].
class MultiFaceOutcome {
  final List<DetectedFaceRegion> faces;
  final int frameWidth;
  final int frameHeight;
  final bool humanDetectorRan;
  final bool stylizedDetectorRan;
  final bool detectorFailed;
  final String note;

  const MultiFaceOutcome({
    required this.faces,
    required this.frameWidth,
    required this.frameHeight,
    required this.humanDetectorRan,
    required this.stylizedDetectorRan,
    this.detectorFailed = false,
    this.note = '',
  });
}
