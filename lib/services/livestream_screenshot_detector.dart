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

  /// Returns `true` when a hardware-camera photo appears to be capturing
  /// **another phone or monitor screen** (a glowing inner display framed by
  /// dark device bezels on opposite edges) rather than a direct live face.
  ///
  /// When true, the caller should NOT blindly override a `MANIPULATED` verdict
  /// to `AUTHENTIC` just because `MediaSource.camera` was used, since the
  /// screen being photographed may be playing AI-generated or manipulated
  /// content.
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

    final leftRightBezel = isBezel(leftMean) && isBezel(rightMean);
    final topBottomBezel = isBezel(topMean) && isBezel(bottomMean);

    return leftRightBezel || topBottomBezel;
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
