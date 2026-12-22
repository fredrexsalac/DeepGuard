import 'app_log.dart' as dev;
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:video_player/video_player.dart';
import 'package:video_thumbnail/video_thumbnail.dart';

import 'deepguard_tflite_service.dart';

/// VideoFrameExtractorService
///
/// Extracts [requiredFrames] (16) uniformly-spaced content frames from a video
/// file, filters out blank / solid-color / social-media outro end-cards (such
/// as TikTok's trailing black logo card), and returns decoded [img.Image]
/// frames ready for face framing and the `[1, 16, 224, 224, 3]` video model.
class VideoFrameExtractorService {
  static const int requiredFrames = DeepGuardTFLiteService.videoFrames; // 16
  static const int _inferenceThumbSize = 512;

  static const List<int> _durationProbes = [
    500, 1000, 2000, 3000, 5000,
    8000, 12000, 16000, 22000, 30000, 45000, 60000,
    90000, 120000, 180000, 240000, 300000,
  ];

  /// Computes [count] uniformly spaced timestamps (in ms) within the active
  /// content window of a clip of length [durationMs], avoiding the very last
  /// tail where social-media apps append 2–3 second logo outro cards.
  static List<int> computeSampleTimestamps(int durationMs, int count) {
    if (count <= 1) return [0];
    if (durationMs <= 1200) {
      final step = durationMs / (count - 1);
      return List<int>.generate(count, (i) => (i * step).round());
    }

    // Skip tiny leading fade-in (2%) and trailing social-media outro tail
    // (up to 14% of clip, capped at 3000ms so long videos keep full coverage).
    final startMs = math.min(250, (durationMs * 0.02).round());
    final tailTrimMs = durationMs >= 3000
        ? math.min(3000, (durationMs * 0.14).round())
        : (durationMs * 0.05).round();
    final endMs = math.max(startMs + 200, durationMs - tailTrimMs);

    final span = endMs - startMs;
    final step = span / (count - 1);
    return List<int>.generate(count, (i) => (startMs + i * step).round());
  }

  /// Pure-Dart detector for blank frames, fade-to-black transitions, and
  /// social-media graphic end-cards (e.g., TikTok's black outro card with a
  /// centered neon logo or small circular profile avatar).
  static bool isOutroOrBlankFrame(img.Image frame) {
    final w = frame.width;
    final h = frame.height;
    if (w < 16 || h < 16) return true;

    final stepX = math.max(1, w ~/ 24);
    final stepY = math.max(1, h ~/ 24);

    final corner = frame.getPixel(stepX ~/ 2, stepY ~/ 2);
    final cr = corner.r.toInt();
    final cg = corner.g.toInt();
    final cb = corner.b.toInt();

    var total = 0;
    var darkCount = 0;
    var solidMatchCount = 0;

    // Outer 18% perimeter (top, bottom, left, right). On a TikTok outro card
    // (even one with a centered logo or circular avatar), all 4 outer margins
    // — including the bottom edge where a real person's shoulders/torso would
    // normally appear — remain uniform black/solid background.
    final marginX = math.max(2, (w * 0.18).round());
    final marginY = math.max(2, (h * 0.18).round());
    var perimTotal = 0;
    var perimDark = 0;
    var perimSolid = 0;
    var bottomTotal = 0;
    var bottomDarkOrSolid = 0;

    for (var y = 0; y < h; y += stepY) {
      for (var x = 0; x < w; x += stepX) {
        final p = frame.getPixel(x, y);
        final r = p.r.toInt();
        final g = p.g.toInt();
        final b = p.b.toInt();
        final luma = (r * 299 + g * 587 + b * 114) ~/ 1000;

        total++;
        final isDark = luma <= 26;
        final isSolid =
            (r - cr).abs() + (g - cg).abs() + (b - cb).abs() <= 18;
        if (isDark) darkCount++;
        if (isSolid) solidMatchCount++;

        final inPerim =
            x < marginX || x >= w - marginX || y < marginY || y >= h - marginY;
        if (inPerim) {
          perimTotal++;
          if (isDark) perimDark++;
          if (isSolid) perimSolid++;
        }
        if (y >= h - marginY) {
          bottomTotal++;
          if (isDark || isSolid) bottomDarkOrSolid++;
        }
      }
    }

    if (total == 0) return true;
    if (darkCount / total >= 0.72) return true;
    if (solidMatchCount / total >= 0.84) return true;

    if (perimTotal > 0 && bottomTotal > 0) {
      final perimUniform =
          (perimDark / perimTotal >= 0.84) || (perimSolid / perimTotal >= 0.86);
      final bottomUniform = (bottomDarkOrSolid / bottomTotal) >= 0.85;
      if (perimUniform && bottomUniform) return true;
    }

    return false;
  }

  /// Filters out outro/blank frames while preserving temporal order. If every
  /// frame in the clip looks dark/uniform (e.g. a very dark night video), falls
  /// back to the original list so analysis never crashes on low-light footage.
  static List<img.Image> filterContentFrames(List<img.Image> frames) {
    if (frames.isEmpty) return const [];
    final kept =
        frames.where((f) => !isOutroOrBlankFrame(f)).toList(growable: false);
    return kept.isNotEmpty ? kept : frames;
  }

  /// Extracts [requiredFrames] decoded images from [videoPath].
  Future<List<img.Image>> extractFrames(
    String videoPath, {
    FutureOr<void> Function()? onDecodingStarted,
    FutureOr<void> Function(int extractedCount, int totalFrames)?
        onFrameExtracted,
    FutureOr<void> Function(
      int index,
      int totalFrames,
      Uint8List? rawBytes,
      img.Image? decodedFrame,
    )? onFrameDecoded,
    FutureOr<void> Function()? onFilteringStarted,
  }) async {
    dev.log('[VideoFrameExtractor] Starting extraction: $videoPath',
        name: 'DeepGuard');

    await onDecodingStarted?.call();

    // Step 1 – estimate true video duration without overshooting into EOF
    final durationMs = await _estimateDurationMs(videoPath);
    dev.log('[VideoFrameExtractor] Estimated duration: ${durationMs}ms',
        name: 'DeepGuard');

    // Step 2 – compute 16 evenly-spaced timestamps inside the content window
    final timestamps = computeSampleTimestamps(durationMs, requiredFrames);
    dev.log('[VideoFrameExtractor] Timestamps: $timestamps', name: 'DeepGuard');

    // Step 3 & 4 – extract raw JPEG bytes and decode each frame immediately
    // so live face-bounding-box tracking can capture faces during extraction.
    final decoded = <img.Image?>[];
    final total = timestamps.length;
    for (int i = 0; i < total; i++) {
      Uint8List? bytes;
      img.Image? frame;
      try {
        bytes = await VideoThumbnail.thumbnailData(
          video: videoPath,
          imageFormat: ImageFormat.JPEG,
          maxWidth: _inferenceThumbSize,
          maxHeight: _inferenceThumbSize,
          timeMs: timestamps[i],
          quality: 100,
        );
      } catch (e) {
        dev.log('[VideoFrameExtractor] Frame $i at ${timestamps[i]}ms FAILED: $e',
            name: 'DeepGuard');
      }

      if (bytes != null && bytes.isNotEmpty) {
        try {
          frame = img.decodeImage(bytes);
        } catch (e) {
          dev.log('[VideoFrameExtractor] Decode FAILED for frame $i: $e',
              name: 'DeepGuard');
        }
      }

      decoded.add(frame);
      if (onFrameDecoded != null) {
        await onFrameDecoded(i, total, bytes, frame);
      }
      await onFrameExtracted?.call(i + 1, total);
    }

    await onFilteringStarted?.call();

    final validDecoded = decoded.whereType<img.Image>().toList(growable: false);

    if (validDecoded.isEmpty) {
      throw VideoFrameExtractionException(
        'Could not decode any frames from: $videoPath',
      );
    }

    final contentFrames = filterContentFrames(validDecoded);
    if (contentFrames.length < validDecoded.length) {
      dev.log(
        '[VideoFrameExtractor] Filtered ${validDecoded.length - contentFrames.length} '
        'blank/outro frame(s); keeping ${contentFrames.length} content frame(s).',
        name: 'DeepGuard',
      );
    }

    // Step 5 – resample/pad cleanly to exactly requiredFrames
    final sequence = resampleToCount(contentFrames, requiredFrames);
    if (sequence.isEmpty) {
      throw VideoFrameExtractionException(
        'Insufficient readable frames in video: $videoPath',
      );
    }

    dev.log(
      '[VideoFrameExtractor] Done | '
      'decoded=${validDecoded.length}  content=${contentFrames.length}  out=${sequence.length}',
      name: 'DeepGuard',
    );

    return sequence;
  }

  /// Uniformly resamples or pads [source] across its temporal span to produce
  /// [targetCount] frames without bunching duplicates at the very end.
  static List<img.Image> resampleToCount(
    List<img.Image> source,
    int targetCount,
  ) {
    if (source.isEmpty || targetCount <= 0) return const [];
    if (source.length == targetCount) return List<img.Image>.from(source);
    if (source.length == 1) {
      return List<img.Image>.filled(targetCount, source.first);
    }
    return List<img.Image>.generate(targetCount, (i) {
      final pos = (i * (source.length - 1)) / (targetCount - 1);
      return source[pos.round().clamp(0, source.length - 1)];
    }, growable: false);
  }

  Future<int> _estimateDurationMs(String videoPath) async {
    // Prefer exact container duration from VideoPlayerController so Android's
    // MediaMetadataRetriever past-EOF clamping cannot make a short clip look
    // like a 5-minute video with 15 duplicate final frames.
    VideoPlayerController? ctrl;
    try {
      ctrl = VideoPlayerController.file(File(videoPath));
      await ctrl.initialize().timeout(const Duration(seconds: 3));
      final containerMs = ctrl.value.duration.inMilliseconds;
      if (containerMs > 0) {
        dev.log(
          '[VideoFrameExtractor] Container duration: ${containerMs}ms',
          name: 'DeepGuard',
        );
        return containerMs.clamp(100, 600000);
      }
    } catch (_) {
      // Fallback to frame probing when VideoPlayer platform channel is
      // unavailable (e.g. unit tests) or fails on an unusual codec.
    } finally {
      try {
        await ctrl?.dispose();
      } catch (_) {}
    }

    final eofBytes = await _readProbeBytes(videoPath, 600000);
    int lowMs = 0;
    int? highMs;

    for (final probeMs in _durationProbes) {
      final bytes = await _readProbeBytes(videoPath, probeMs);
      final ok = bytes != null &&
          bytes.isNotEmpty &&
          (eofBytes == null || !_bytesEqual(bytes, eofBytes));
      if (ok) {
        lowMs = probeMs;
      } else {
        highMs = probeMs;
        break;
      }
    }

    // Refine between lowMs and highMs with binary search so we never overshoot
    // past the real end of the clip into trailing outro keyframes.
    if (highMs != null && highMs - lowMs > 400) {
      var lo = lowMs;
      var hi = highMs;
      for (var step = 0; step < 4; step++) {
        final mid = (lo + hi) ~/ 2;
        final bytes = await _readProbeBytes(videoPath, mid);
        final ok = bytes != null &&
            bytes.isNotEmpty &&
            (eofBytes == null || !_bytesEqual(bytes, eofBytes));
        if (ok) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      lowMs = lo;
    }

    if (lowMs == 0) {
      if (await _canReadAt(videoPath, 0)) {
        lowMs = 400;
      }
    }

    return lowMs.clamp(100, 600000);
  }

  Future<Uint8List?> _readProbeBytes(String videoPath, int timeMs) async {
    try {
      return await VideoThumbnail.thumbnailData(
        video: videoPath,
        imageFormat: ImageFormat.JPEG,
        maxWidth: 64,
        timeMs: timeMs,
        quality: 10,
      );
    } catch (_) {
      return null;
    }
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<bool> _canReadAt(String videoPath, int timeMs) async {
    try {
      final bytes = await VideoThumbnail.thumbnailData(
        video: videoPath,
        imageFormat: ImageFormat.JPEG,
        maxWidth: 64,
        timeMs: timeMs,
        quality: 10,
      );
      return bytes != null && bytes.isNotEmpty;
    } catch (_) {
      return false;
    }
  }
}

/// Thrown when [VideoFrameExtractorService] cannot produce any usable frames.
class VideoFrameExtractionException implements Exception {
  final String message;
  const VideoFrameExtractionException(this.message);
  @override
  String toString() => 'VideoFrameExtractionException: $message';
}
