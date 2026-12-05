import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:image/image.dart' as img;

import '../models/analysis_framing.dart';
import 'app_log.dart' as dev;

/// Stylized / Illustrated Face Detection Pathway
///
/// Separate from `assets/models/deepguard_image_model.tflite` and
/// `assets/models/deepguard_video_model.tflite`. Uses the MIT-licensed
/// `lbpcascade_animeface.xml` (nagadomi, 2011) executed in pure Dart via
/// integral-image LBP cascade evaluation so it works identically on Android,
/// iOS, and desktop/unit tests with zero native library dependencies.
class StylizedFaceDetector {
  static const String assetPath = 'assets/detectors/lbpcascade_animeface.xml';

  static LbpCascade? _cachedCascade;

  /// Loads and caches the LBP cascade once per process.
  static Future<LbpCascade?> loadCascade({String? xmlOverride}) async {
    if (xmlOverride != null) {
      return LbpCascade.fromXmlString(xmlOverride);
    }
    if (_cachedCascade != null) return _cachedCascade;
    try {
      final xml = await rootBundle.loadString(assetPath);
      _cachedCascade = LbpCascade.fromXmlString(xml);
      return _cachedCascade;
    } catch (_) {
      // Fallback for host unit tests where rootBundle may not be initialized.
      try {
        final f = File(assetPath);
        if (await f.exists()) {
          _cachedCascade = LbpCascade.fromXmlString(await f.readAsString());
          return _cachedCascade;
        }
      } catch (e) {
        dev.log('[DeepGuard][STYLIZED] cascade load failed: $e',
            name: 'DeepGuard');
      }
      return null;
    }
  }

  /// Detects stylized/anime/manga/cartoon faces in [decoded] and returns
  /// bounding boxes in [decoded]'s coordinate space.
  static Future<List<BoxRect>> detectFaces(
    img.Image decoded, {
    String? xmlOverride,
    double scaleFactor = 1.15,
    int minNeighbors = 3,
    int maxDetectionDim = 720,
  }) async {
    if (decoded.width < 24 || decoded.height < 24) return const [];
    final cascade = await loadCascade(xmlOverride: xmlOverride);
    if (cascade == null) return const [];

    // Downscale only when very large so mobile CPU latency stays bounded,
    // keeping scale >= 1/3 for small stylized faces and mapping boxes back.
    final maxDim = math.max(decoded.width, decoded.height);
    final double downscale =
        maxDim > maxDetectionDim ? maxDetectionDim / maxDim : 1.0;

    final img.Image work = downscale < 1.0
        ? img.copyResize(
            decoded,
            width: math.max(24, (decoded.width * downscale).round()),
            height: math.max(24, (decoded.height * downscale).round()),
            interpolation: img.Interpolation.linear,
          )
        : decoded;

    final eq = _toEqualizedGray(work);
    final rawBoxes = cascade.detectMultiScale(
      eq.pixels,
      eq.width,
      eq.height,
      scaleFactor: scaleFactor,
      minNeighbors: minNeighbors,
    );

    if (rawBoxes.isEmpty) return const [];

    final inv = 1.0 / downscale;
    return rawBoxes
        .map((r) {
          final left = (r.left * inv).round().clamp(0, decoded.width - 1);
          final top = (r.top * inv).round().clamp(0, decoded.height - 1);
          final width =
              (r.width * inv).round().clamp(1, decoded.width - left);
          final height =
              (r.height * inv).round().clamp(1, decoded.height - top);
          return BoxRect(left, top, width, height);
        })
        .where((b) => b.isValid)
        .toList(growable: false);
  }

  /// Heuristic check for whether [decoded] has strong cel-shaded / illustrated
  /// artwork characteristics (large flat-color regions combined with crisp
  /// ink-like edges), used to arbitrate when both human and stylized detectors
  /// fire on the same face region.
  static bool isLikelyIllustration(img.Image decoded) {
    final w = decoded.width;
    final h = decoded.height;
    if (w < 32 || h < 32) return false;

    final stepY = math.max(1, h ~/ 48);
    final stepX = math.max(1, w ~/ 48);
    var flatPairs = 0;
    var totalPairs = 0;
    var sharpInkEdges = 0;

    for (var y = 0; y < h; y += stepY) {
      img.Pixel? prev;
      for (var x = 0; x < w; x += stepX) {
        final cur = decoded.getPixel(x, y);
        if (prev != null) {
          totalPairs++;
          final diff = (cur.r - prev.r).abs() +
              (cur.g - prev.g).abs() +
              (cur.b - prev.b).abs();
          if (diff <= 4) {
            flatPairs++;
          } else if (diff >= 120) {
            sharpInkEdges++;
          }
        }
        prev = cur;
      }
    }
    if (totalPairs == 0) return false;
    final flatRatio = flatPairs / totalPairs;
    final edgeRatio = sharpInkEdges / totalPairs;
    // Cel-shaded anime/manhwa/cartoon art has high flat fill (> 42%) plus
    // crisp line-art transitions (> 3%).
    return flatRatio >= 0.42 && edgeRatio >= 0.03;
  }

  static ({Uint8List pixels, int width, int height}) _toEqualizedGray(
    img.Image image,
  ) {
    final w = image.width;
    final h = image.height;
    final n = w * h;
    final gray = Uint8List(n);
    final hist = Int32List(256);

    var idx = 0;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final p = image.getPixel(x, y);
        final l = ((p.r * 299 + p.g * 587 + p.b * 114) ~/ 1000).clamp(0, 255);
        gray[idx++] = l;
        hist[l]++;
      }
    }

    // Standard OpenCV equalizeHist LUT
    var firstNonZero = 0;
    while (firstNonZero < 256 && hist[firstNonZero] == 0) {
      firstNonZero++;
    }
    if (firstNonZero < 256 && hist[firstNonZero] < n) {
      final lut = Uint8List(256);
      final scale = 255.0 / (n - hist[firstNonZero]);
      var sum = 0;
      for (var i = firstNonZero; i < 256; i++) {
        sum += hist[i];
        final v = ((sum - hist[firstNonZero]) * scale).round().clamp(0, 255);
        lut[i] = v;
      }
      for (var i = 0; i < n; i++) {
        gray[i] = lut[gray[i]];
      }
    }

    return (pixels: gray, width: w, height: h);
  }
}

/// Pure-Dart OpenCV `BOOST` `LBP` cascade evaluator.
class LbpCascade {
  final int windowWidth;
  final int windowHeight;
  final List<LbpStage> stages;
  final Int32List features; // packed [x, y, w, h, ...]

  const LbpCascade({
    required this.windowWidth,
    required this.windowHeight,
    required this.stages,
    required this.features,
  });

  factory LbpCascade.fromXmlString(String xml) {
    int parseIntTag(String tag, int fallback) {
      final m = RegExp('<$tag>\\s*(-?\\d+)\\s*</$tag>').firstMatch(xml);
      return m == null ? fallback : int.parse(m.group(1)!);
    }

    final winW = parseIntTag('width', 24);
    final winH = parseIntTag('height', 24);

    // Parse <features> block
    final featStart = xml.indexOf('<features>');
    final featEnd = xml.indexOf('</features>');
    final featSection = (featStart >= 0 && featEnd > featStart)
        ? xml.substring(featStart, featEnd)
        : '';
    final rectMatches =
        RegExp(r'<rect>\s*([^<]+?)\s*</rect>').allMatches(featSection);
    final featList = <int>[];
    for (final m in rectMatches) {
      final parts = m.group(1)!.trim().split(RegExp(r'\s+'));
      if (parts.length >= 4) {
        featList.add(int.parse(parts[0]));
        featList.add(int.parse(parts[1]));
        featList.add(int.parse(parts[2]));
        featList.add(int.parse(parts[3]));
      }
    }

    // Parse <stages> block
    final stagesStart = xml.indexOf('<stages>');
    final stagesEnd = xml.indexOf('</stages>');
    final stagesSection = (stagesStart >= 0 && stagesEnd > stagesStart)
        ? xml.substring(stagesStart, stagesEnd)
        : '';

    final stages = <LbpStage>[];
    final stageMatches = RegExp(
      r'<stageThreshold>\s*([^<]+?)\s*</stageThreshold>\s*<weakClassifiers>(.*?)</weakClassifiers>',
      dotAll: true,
    ).allMatches(stagesSection);

    for (final sm in stageMatches) {
      final threshold = double.parse(sm.group(1)!.trim());
      final weakBlock = sm.group(2)!;
      final weakMatches = RegExp(
        r'<internalNodes>\s*([^<]+?)\s*</internalNodes>\s*<leafValues>\s*([^<]+?)\s*</leafValues>',
        dotAll: true,
      ).allMatches(weakBlock);

      final nodes = <LbpWeak>[];
      for (final wm in weakMatches) {
        final iParts = wm
            .group(1)!
            .trim()
            .split(RegExp(r'\s+'))
            .map(int.parse)
            .toList(growable: false);
        final lParts = wm
            .group(2)!
            .trim()
            .split(RegExp(r'\s+'))
            .map(double.parse)
            .toList(growable: false);
        if (iParts.length >= 11 && lParts.length >= 2) {
          final masks = Int32List(8);
          for (var k = 0; k < 8; k++) {
            masks[k] = iParts[3 + k];
          }
          nodes.add(LbpWeak(
            featureIndex: iParts[2],
            subsets: masks,
            leaf0: lParts[0],
            leaf1: lParts[1],
          ));
        }
      }
      stages.add(LbpStage(threshold: threshold, weakClassifiers: nodes));
    }

    return LbpCascade(
      windowWidth: winW,
      windowHeight: winH,
      stages: stages,
      features: Int32List.fromList(featList),
    );
  }

  /// Runs multi-scale detection on equalized grayscale [pixels].
  List<BoxRect> detectMultiScale(
    Uint8List pixels,
    int width,
    int height, {
    double scaleFactor = 1.15,
    int minNeighbors = 3,
    int? minSize,
  }) {
    final effectiveMin = math.max(windowWidth, minSize ?? windowWidth);
    final integral = _buildIntegral(pixels, width, height);
    final stride = width + 1;
    final candidates = <BoxRect>[];

    var scale = 1.0;
    while (true) {
      final winW = (windowWidth * scale).round();
      final winH = (windowHeight * scale).round();
      if (winW > width || winH > height) break;
      if (winW >= effectiveMin && winH >= effectiveMin) {
        final step = math.max(2, (scale * 2.0).round());
        // Precompute scaled feature offsets in integral coordinates once per scale
        final scaledFeat = _scaleFeatures(scale);
        final maxY = height - winH;
        final maxX = width - winW;
        for (var y = 0; y <= maxY; y += step) {
          for (var x = 0; x <= maxX; x += step) {
            if (_evalWindow(integral, stride, x, y, scaledFeat)) {
              candidates.add(BoxRect(x, y, winW, winH));
            }
          }
        }
      }
      scale *= scaleFactor;
    }

    return _groupRectangles(candidates, minNeighbors: minNeighbors);
  }

  Int32List _scaleFeatures(double scale) {
    final count = features.length ~/ 4;
    final out = Int32List(count * 4);
    for (var i = 0; i < count; i++) {
      final b = i * 4;
      out[b] = (features[b] * scale).round();
      out[b + 1] = (features[b + 1] * scale).round();
      out[b + 2] = math.max(1, (features[b + 2] * scale).round());
      out[b + 3] = math.max(1, (features[b + 3] * scale).round());
    }
    return out;
  }

  bool _evalWindow(
    Int32List ii,
    int stride,
    int wx,
    int wy,
    Int32List scaledFeat,
  ) {
    for (var s = 0; s < stages.length; s++) {
      final stage = stages[s];
      var sum = 0.0;
      final weaks = stage.weakClassifiers;
      for (var w = 0; w < weaks.length; w++) {
        final node = weaks[w];
        final fb = node.featureIndex * 4;
        final rx = wx + scaledFeat[fb];
        final ry = wy + scaledFeat[fb + 1];
        final cw = scaledFeat[fb + 2];
        final ch = scaledFeat[fb + 3];

        final c0 = _rectSum(ii, stride, rx + cw, ry + ch, cw, ch);
        final p0 = _rectSum(ii, stride, rx, ry, cw, ch);
        final p1 = _rectSum(ii, stride, rx + cw, ry, cw, ch);
        final p2 = _rectSum(ii, stride, rx + 2 * cw, ry, cw, ch);
        final p5 = _rectSum(ii, stride, rx + 2 * cw, ry + ch, cw, ch);
        final p8 = _rectSum(ii, stride, rx + 2 * cw, ry + 2 * ch, cw, ch);
        final p7 = _rectSum(ii, stride, rx + cw, ry + 2 * ch, cw, ch);
        final p6 = _rectSum(ii, stride, rx, ry + 2 * ch, cw, ch);
        final p3 = _rectSum(ii, stride, rx, ry + ch, cw, ch);

        var code = 0;
        if (p0 >= c0) code |= 0x80;
        if (p1 >= c0) code |= 0x40;
        if (p2 >= c0) code |= 0x20;
        if (p5 >= c0) code |= 0x10;
        if (p8 >= c0) code |= 0x08;
        if (p7 >= c0) code |= 0x04;
        if (p6 >= c0) code |= 0x02;
        if (p3 >= c0) code |= 0x01;

        final mask = node.subsets[code >> 5];
        final inSubset = ((mask >> (code & 31)) & 1) != 0;
        sum += inSubset ? node.leaf0 : node.leaf1;
      }
      if (sum < stage.threshold) return false;
    }
    return true;
  }

  static int _rectSum(Int32List ii, int stride, int x, int y, int w, int h) {
    final y0 = y * stride;
    final y1 = (y + h) * stride;
    return ii[y1 + x + w] - ii[y1 + x] - ii[y0 + x + w] + ii[y0 + x];
  }

  static Int32List _buildIntegral(Uint8List pixels, int w, int h) {
    final stride = w + 1;
    final ii = Int32List((h + 1) * stride);
    for (var y = 0; y < h; y++) {
      var rowSum = 0;
      final rowOff = y * w;
      final curRow = (y + 1) * stride;
      final prevRow = y * stride;
      for (var x = 0; x < w; x++) {
        rowSum += pixels[rowOff + x];
        ii[curRow + x + 1] = ii[prevRow + x + 1] + rowSum;
      }
    }
    return ii;
  }

  /// Groups overlapping candidate windows (OpenCV `groupRectangles` style).
  static List<BoxRect> _groupRectangles(
    List<BoxRect> rects, {
    int minNeighbors = 3,
    double eps = 0.25,
  }) {
    if (rects.isEmpty) return const [];
    final n = rects.length;
    final labels = List<int>.filled(n, -1);
    var clusterId = 0;

    bool similar(BoxRect a, BoxRect b) {
      final delta =
          eps * (math.min(a.width, b.width) + math.min(a.height, b.height)) / 2;
      return (a.left - b.left).abs() <= delta &&
          (a.top - b.top).abs() <= delta &&
          (a.right - b.right).abs() <= delta &&
          (a.bottom - b.bottom).abs() <= delta;
    }

    for (var i = 0; i < n; i++) {
      if (labels[i] != -1) continue;
      final queue = <int>[i];
      labels[i] = clusterId;
      for (var q = 0; q < queue.length; q++) {
        final cur = queue[q];
        for (var j = 0; j < n; j++) {
          if (labels[j] == -1 && similar(rects[cur], rects[j])) {
            labels[j] = clusterId;
            queue.add(j);
          }
        }
      }
      clusterId++;
    }

    final grouped = <({BoxRect rect, int count})>[];
    for (var c = 0; c < clusterId; c++) {
      var sumL = 0, sumT = 0, sumW = 0, sumH = 0, count = 0;
      for (var i = 0; i < n; i++) {
        if (labels[i] == c) {
          sumL += rects[i].left;
          sumT += rects[i].top;
          sumW += rects[i].width;
          sumH += rects[i].height;
          count++;
        }
      }
      if (count >= minNeighbors) {
        grouped.add((
          rect: BoxRect(
            (sumL / count).round(),
            (sumT / count).round(),
            (sumW / count).round(),
            (sumH / count).round(),
          ),
          count: count,
        ));
      }
    }

    // Suppress nested smaller duplicates inside larger clusters
    grouped.sort((a, b) => b.count.compareTo(a.count));
    final kept = <BoxRect>[];
    for (final g in grouped) {
      final dup = kept.any((k) => _iou(k, g.rect) >= 0.40);
      if (!dup) kept.add(g.rect);
    }
    return kept;
  }

  static double _iou(BoxRect a, BoxRect b) {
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
}

class LbpStage {
  final double threshold;
  final List<LbpWeak> weakClassifiers;

  const LbpStage({required this.threshold, required this.weakClassifiers});
}

class LbpWeak {
  final int featureIndex;
  final Int32List subsets;
  final double leaf0;
  final double leaf1;

  const LbpWeak({
    required this.featureIndex,
    required this.subsets,
    required this.leaf0,
    required this.leaf1,
  });
}
