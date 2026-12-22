import 'dart:math' as math;

import 'package:image/image.dart' as img;

import '../models/analysis_framing.dart';

/// Detects visual signatures of livestream screenshots and screen captures
/// (e.g. TikTok Live, IG Live, Twitch, or cropped mobile screen recordings)
/// when file metadata or original filenames have been stripped by gallery
/// pickers or messaging apps.
///
/// Only intended as a secondary safeguard when no AI-generator provenance
/// signature is present.
class LivestreamScreenshotDetector {
  const LivestreamScreenshotDetector._();

  /// Returns `true` when [image] exhibits strong screen-capture framing
  /// (uniform letterbox/pillarbox bars) or crisp digital HUD/UI overlays
  /// outside [faceRect].
  static bool hasScreenCaptureOrUiOverlay(
    img.Image image, {
    BoxRect? faceRect,
  }) {
    final w = image.width;
    final h = image.height;
    if (w < 64 || h < 64) return false;

    if (_hasUniformMarginBars(image)) {
      return true;
    }

    return _hasDigitalUiOverlay(image, faceRect: faceRect);
  }

  static int _luma(img.Pixel p) {
    return ((p.r * 299 + p.g * 587 + p.b * 114) / 1000).round();
  }

  static bool _hasUniformMarginBars(img.Image image) {
    final w = image.width;
    final h = image.height;
    final stripW = math.max(6, (w * 0.04).round());
    final stripH = math.max(6, (h * 0.04).round());

    // Confirm the interior actually contains non-blank visual content.
    if (!_interiorHasContent(image)) return false;

    final leftUniform = _isVerticalStripUniform(image, 0, stripW);
    final rightUniform = _isVerticalStripUniform(image, w - stripW, w);
    if (leftUniform && rightUniform) return true;

    final topUniform = _isHorizontalStripUniform(image, 0, stripH);
    final bottomUniform = _isHorizontalStripUniform(image, h - stripH, h);
    if (topUniform && bottomUniform) return true;

    return false;
  }

  static bool _interiorHasContent(img.Image image) {
    final w = image.width;
    final h = image.height;
    final xStart = (w * 0.25).round();
    final xEnd = (w * 0.75).round();
    final yStart = (h * 0.25).round();
    final yEnd = (h * 0.75).round();
    var minL = 255;
    var maxL = 0;
    final stepX = math.max(1, ((xEnd - xStart) / 12).round());
    final stepY = math.max(1, ((yEnd - yStart) / 12).round());
    for (var y = yStart; y < yEnd; y += stepY) {
      for (var x = xStart; x < xEnd; x += stepX) {
        final l = _luma(image.getPixel(x, y));
        if (l < minL) minL = l;
        if (l > maxL) maxL = l;
        if (maxL - minL >= 30) return true;
      }
    }
    return false;
  }

  static bool _isVerticalStripUniform(img.Image image, int x0, int x1) {
    final h = image.height;
    final stepY = math.max(1, (h / 32).round());
    var uniformRows = 0;
    var totalRows = 0;

    for (var y = 0; y < h; y += stepY) {
      totalRows++;
      var minR = 255, maxR = 0;
      var minG = 255, maxG = 0;
      var minB = 255, maxB = 0;
      for (var x = x0; x < x1; x++) {
        final p = image.getPixel(x, y);
        final r = p.r.toInt();
        final g = p.g.toInt();
        final b = p.b.toInt();
        if (r < minR) minR = r;
        if (r > maxR) maxR = r;
        if (g < minG) minG = g;
        if (g > maxG) maxG = g;
        if (b < minB) minB = b;
        if (b > maxB) maxB = b;
      }
      if ((maxR - minR) <= 10 &&
          (maxG - minG) <= 10 &&
          (maxB - minB) <= 10) {
        uniformRows++;
      }
    }
    return totalRows > 0 && (uniformRows / totalRows) >= 0.85;
  }

  static bool _isHorizontalStripUniform(img.Image image, int y0, int y1) {
    final w = image.width;
    final stepX = math.max(1, (w / 32).round());
    var uniformCols = 0;
    var totalCols = 0;

    for (var x = 0; x < w; x += stepX) {
      totalCols++;
      var minR = 255, maxR = 0;
      var minG = 255, maxG = 0;
      var minB = 255, maxB = 0;
      for (var y = y0; y < y1; y++) {
        final p = image.getPixel(x, y);
        final r = p.r.toInt();
        final g = p.g.toInt();
        final b = p.b.toInt();
        if (r < minR) minR = r;
        if (r > maxR) maxR = r;
        if (g < minG) minG = g;
        if (g > maxG) maxG = g;
        if (b < minB) minB = b;
        if (b > maxB) maxB = b;
      }
      if ((maxR - minR) <= 10 &&
          (maxG - minG) <= 10 &&
          (maxB - minB) <= 10) {
        uniformCols++;
      }
    }
    return totalCols > 0 && (uniformCols / totalCols) >= 0.85;
  }

  static bool _hasDigitalUiOverlay(
    img.Image image, {
    BoxRect? faceRect,
  }) {
    final w = image.width;
    final h = image.height;
    final minFlatRun = math.max(8, (w * 0.04).round());
    final stepY = math.max(1, (h / 80).round());

    // Region to exclude (the subject's face) so facial edges never count.
    final exLeft = faceRect != null
        ? math.max(0, faceRect.left - 4)
        : (w * 0.30).round();
    final exRight = faceRect != null
        ? math.min(w, faceRect.left + faceRect.width + 4)
        : (w * 0.70).round();
    final exTop = faceRect != null
        ? math.max(0, faceRect.top - 4)
        : (h * 0.30).round();
    final exBottom = faceRect != null
        ? math.min(h, faceRect.top + faceRect.height + 4)
        : (h * 0.70).round();

    var flatRunCount = 0;
    var crispEdgeCount = 0;

    for (var y = 0; y < h; y += stepY) {
      final inFaceY = y >= exTop && y < exBottom;
      var runLen = 0;
      img.Pixel? prev;

      for (var x = 0; x < w; x++) {
        if (inFaceY && x >= exLeft && x < exRight) {
          if (runLen >= minFlatRun) flatRunCount++;
          runLen = 0;
          prev = null;
          continue;
        }

        final cur = image.getPixel(x, y);
        if (prev != null) {
          final diff = (cur.r - prev.r).abs() +
              (cur.g - prev.g).abs() +
              (cur.b - prev.b).abs();
          if (diff <= 3) {
            runLen++;
          } else {
            if (runLen >= minFlatRun) flatRunCount++;
            runLen = 0;
          }

          final lumaDiff = (_luma(cur) - _luma(prev)).abs();
          if (lumaDiff >= 38) {
            crispEdgeCount++;
          }
        }
        prev = cur;
      }
      if (runLen >= minFlatRun) flatRunCount++;
    }

    return flatRunCount >= 5 && crispEdgeCount >= 12;
  }

  /// Returns `true` when a hardware-camera photo or video frame appears to be
  /// capturing **another phone, laptop, or desktop monitor screen** rather than
  /// a direct live face in the physical world.
  ///
  /// Detects four distinct screen-recapture signatures so close-up laptop
  /// browser shots (without visible outer dark bezels) are caught alongside
  /// full-device shots:
  ///   1. Opposite-edge dark device bezels framing a brighter display.
  ///   2. Single-edge full-width laptop bezel / Windows-macOS taskbar strip.
  ///   3. Long straight horizontal browser/window UI divider lines outside the
  ///      detected face.
  ///   4. Close-up LCD/OLED pixel-grid moiré & RGB subpixel chromatic
  ///      alternation inside macro-smooth patches.
  static bool hasPhotographedDeviceScreen(
    img.Image image, {
    BoxRect? faceRect,
  }) {
    final w = image.width;
    final h = image.height;
    if (w < 64 || h < 64) return false;

    final innerMean = _meanLumaRect(
      image,
      (w * 0.20).round(),
      (h * 0.20).round(),
      (w * 0.80).round(),
      (h * 0.80).round(),
    );

    final marginW = math.max(6, (w * 0.10).round());
    final marginH = math.max(6, (h * 0.10).round());

    final leftMean = _meanLumaRect(image, 0, marginH, marginW, h - marginH);
    final rightMean =
        _meanLumaRect(image, w - marginW, marginH, w, h - marginH);
    final topMean = _meanLumaRect(image, marginW, 0, w - marginW, marginH);
    final bottomMean =
        _meanLumaRect(image, marginW, h - marginH, w - marginW, h);

    bool isBezel(double bandMean) =>
        bandMean < 80.0 && (innerMean - bandMean) >= 35.0;

    // 1. Dual opposite dark bezels (phone or full monitor in frame)
    if ((isBezel(leftMean) && isBezel(rightMean)) ||
        (isBezel(topMean) && isBezel(bottomMean))) {
      return true;
    }

    // 2. Single-edge full-width laptop bezel / dark OS taskbar across all 3
    //    horizontal thirds (unlike a person's shoulders centered at the bottom).
    if (_hasFullWidthLaptopBezelOrTaskbar(image, innerMean)) {
      return true;
    }

    // 3. Straight horizontal browser / search-bar / window UI dividers outside
    //    the face bounding box.
    if (_hasStraightBrowserOrWindowDividers(image, faceRect: faceRect)) {
      return true;
    }

    // 4. Close-up LCD/OLED pixel-grid moiré & subpixel oscillation when zoomed
    //    in so closely that neither bezels nor browser toolbars are in view.
    if (_hasCloseUpLcdMoire(image)) {
      return true;
    }

    return false;
  }

  static bool _hasFullWidthLaptopBezelOrTaskbar(
    img.Image image,
    double innerMean,
  ) {
    final w = image.width;
    final h = image.height;
    final bandH = math.max(6, (h * 0.10).round());
    final t1 = w ~/ 3;
    final t2 = (w * 2) ~/ 3;

    bool isUniformDarkHorizontalBar(int y0, int y1) {
      final mLeft = _meanLumaRect(image, 0, y0, t1, y1);
      final mMid = _meanLumaRect(image, t1, y0, t2, y1);
      final mRight = _meanLumaRect(image, t2, y0, w, y1);
      final avg = (mLeft + mMid + mRight) / 3.0;
      final spread =
          math.max(mLeft, math.max(mMid, mRight)) -
          math.min(mLeft, math.min(mMid, mRight));
      return mLeft < 75.0 &&
          mMid < 75.0 &&
          mRight < 75.0 &&
          spread <= 24.0 &&
          (innerMean - avg) >= 42.0;
    }

    return isUniformDarkHorizontalBar(0, bandH) ||
        isUniformDarkHorizontalBar(h - bandH, h);
  }

  static bool _hasStraightBrowserOrWindowDividers(
    img.Image image, {
    BoxRect? faceRect,
  }) {
    final w = image.width;
    final h = image.height;
    if (w < 80 || h < 80) return false;

    final exLeft = faceRect != null
        ? math.max(0, faceRect.left - 6)
        : (w * 0.30).round();
    final exRight = faceRect != null
        ? math.min(w, faceRect.right + 6)
        : (w * 0.70).round();
    final exTop = faceRect != null
        ? math.max(0, faceRect.top - 6)
        : (h * 0.25).round();
    final exBottom = faceRect != null
        ? math.min(h, faceRect.bottom + 6)
        : (h * 0.75).round();

    final stepX = math.max(1, w ~/ 64);
    final stepY = math.max(2, h ~/ 96);
    final dividerRows = <int>[];

    for (var y = 3; y < h - 3; y += stepY) {
      final inFaceY = y >= exTop && y < exBottom;
      var tested = 0;
      var posJump = 0;
      var negJump = 0;

      for (var x = 0; x < w; x += stepX) {
        if (inFaceY && x >= exLeft && x < exRight) continue;
        tested++;
        final above = _luma(image.getPixel(x, y - 2));
        final below = _luma(image.getPixel(x, y + 2));
        final diff = below - above;
        if (diff >= 22) {
          posJump++;
        } else if (diff <= -22) {
          negJump++;
        }
      }

      if (tested < 16) continue;
      final dominant = math.max(posJump, negJump) / tested;
      if (dominant < 0.55) continue;

      // Confirm at least one side of the candidate divider is an actual flat
      // digital UI bar (constant gray/white strip) rather than a textured room
      // shelf, ceiling border, or wall trim behind a selfie.
      var flatAbove = 0;
      var flatBelow = 0;
      var prevA = -1;
      var prevB = -1;
      var rowPairs = 0;
      for (var x = 0; x < w; x += stepX) {
        if (inFaceY && x >= exLeft && x < exRight) {
          prevA = -1;
          prevB = -1;
          continue;
        }
        final lA = _luma(image.getPixel(x, y - 2));
        final lB = _luma(image.getPixel(x, y + 2));
        if (prevA >= 0) {
          rowPairs++;
          if ((lA - prevA).abs() <= 4) flatAbove++;
          if ((lB - prevB).abs() <= 4) flatBelow++;
        }
        prevA = lA;
        prevB = lB;
      }
      final maxFlatRatio = rowPairs == 0
          ? 0.0
          : math.max(flatAbove, flatBelow) / rowPairs;
      if (maxFlatRatio < 0.72) continue;

      if (dominant >= 0.80 && maxFlatRatio >= 0.82) {
        return true;
      }
      if (dividerRows.isEmpty || (y - dividerRows.last) >= 10) {
        dividerRows.add(y);
        if (dividerRows.length >= 2) return true;
      }
    }

    return false;
  }

  static bool _hasCloseUpLcdMoire(img.Image image) {
    final w = image.width;
    final h = image.height;
    if (w < 96 || h < 96) return false;

    const block = 16;
    final stepBlockX = math.max(block, w ~/ 10);
    final stepBlockY = math.max(block, h ~/ 10);

    var smoothBlocks = 0;
    var moireBlocks = 0;

    for (var by = 0; by + block <= h; by += stepBlockY) {
      for (var bx = 0; bx + block <= w; bx += stepBlockX) {
        // Check macro smoothness: compare quadrant means so real scene edges
        // (hair, glasses, wall borders) are skipped.
        final qTL = _meanLumaRect(image, bx, by, bx + 8, by + 8);
        final qTR = _meanLumaRect(image, bx + 8, by, bx + 16, by + 8);
        final qBL = _meanLumaRect(image, bx, by + 8, bx + 8, by + 16);
        final qBR = _meanLumaRect(image, bx + 8, by + 8, bx + 16, by + 16);
        final qMax = math.max(math.max(qTL, qTR), math.max(qBL, qBR));
        final qMin = math.min(math.min(qTL, qTR), math.min(qBL, qBR));
        final mean = (qTL + qTR + qBL + qBR) / 4.0;
        if ((qMax - qMin) > 14.0 || mean < 45.0 || mean > 240.0) {
          continue;
        }

        smoothBlocks++;
        var lumaReversals = 0;
        var chromaReversals = 0;
        var samples = 0;

        for (var y = by; y < by + block; y += 2) {
          for (var x = bx; x < bx + block - 2; x++) {
            final p0 = image.getPixel(x, y);
            final p1 = image.getPixel(x + 1, y);
            final p2 = image.getPixel(x + 2, y);

            final d1 = _luma(p1) - _luma(p0);
            final d2 = _luma(p2) - _luma(p1);
            if (d1 * d2 < 0 && d1.abs() >= 9 && d2.abs() >= 9) {
              lumaReversals++;
            }

            final rb0 = p0.r.toInt() - p0.b.toInt();
            final rb1 = p1.r.toInt() - p1.b.toInt();
            final rb2 = p2.r.toInt() - p2.b.toInt();
            final cd1 = rb1 - rb0;
            final cd2 = rb2 - rb1;
            if (cd1 * cd2 < 0 && cd1.abs() >= 10 && cd2.abs() >= 10) {
              chromaReversals++;
            }
            samples++;
          }
        }

        if (samples > 0 &&
            (lumaReversals / samples) >= 0.25 &&
            (chromaReversals / samples) >= 0.20) {
          moireBlocks++;
        }
      }
    }

    return smoothBlocks >= 4 && (moireBlocks / smoothBlocks) >= 0.35;
  }

  static double _meanLumaRect(
    img.Image image,
    int x0,
    int y0,
    int x1,
    int y1,
  ) {
    final stepX = math.max(1, ((x1 - x0) / 16).round());
    final stepY = math.max(1, ((y1 - y0) / 16).round());
    var sum = 0;
    var count = 0;
    for (var y = y0; y < y1; y += stepY) {
      for (var x = x0; x < x1; x += stepX) {
        sum += _luma(image.getPixel(x, y));
        count++;
      }
    }
    return count == 0 ? 0.0 : sum / count;
  }
}
