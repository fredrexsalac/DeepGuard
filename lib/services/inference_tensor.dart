import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// InferenceTensors
///
/// The exact input buffers fed to the two DeepGuard TFLite models, isolated in
/// a file that imports nothing from `tflite_flutter`. That is deliberate: the
/// native TFLite library cannot be loaded by `flutter test` on the host, so
/// keeping the tensor construction here is what makes the byte layout testable
/// at all. Everything that touches an `Interpreter` lives in
/// [InferenceIsolate](inference_isolate.dart) instead.
///
/// ─── LAYOUT CONTRACT ───────────────────────────────────────────────────────
///
/// Both models take NHWC float32, row-major, raw pixel values in [0.0, 255.0]:
///
///   image  [1, 224, 224, 3]   150,528 floats   602,112 bytes
///   video  [1, 16, 224, 224, 3]  2,408,448 floats  9,633,792 bytes
///
/// (Verified by loading the shipped .tflite files read-only: image input
/// `[1,224,224,3]` float32, video input `[1,16,224,224,3]` float32, both with a
/// single `[1,1]` sigmoid output. Older comments and `model_metadata.txt` still
/// say 128x128 / 10 frames; those are stale.)
///
/// Element (0, y, x, c) sits at flat index `3 * (size * y + x) + c`, so pixel
/// (0,0) contributes R,G,B at indices 0,1,2 and pixel (1,0) at 3,4,5.
///
/// ⚠  NO /255 NORMALISATION. EfficientNetB0 carries its own internal
///    Rescaling(1/255). Dividing here collapses every prediction to ~0.0
///    (Authentic). See DeepGuardTFLiteService's class comment for the
///    Colab-verified evidence.
class InferenceTensors {
  const InferenceTensors._();

  // ── Model dimensions ───────────────────────────────────────────────────────
  static const int imgSize = 224;
  static const int videoFrames = 16;

  static const int imageElementCount = imgSize * imgSize * 3;
  static const int videoElementCount = videoFrames * imgSize * imgSize * 3;

  /// Number of bytes the interpreter's input tensor must be.
  static const int imageByteLength = imageElementCount * 4;
  static const int videoByteLength = videoElementCount * 4;

  // ── Flat buffers (the path actually used at runtime) ───────────────────────

  /// Builds the [1, 224, 224, 3] input as a flat float32 buffer.
  ///
  /// [frame] must ALREADY be resized to [imgSize] x [imgSize]; see
  /// [resizeForImage].
  static Float32List imageFlat(img.Image frame) {
    _expectSquare(frame);
    final out = Float32List(imageElementCount);
    var idx = 0;
    for (var y = 0; y < imgSize; y++) {
      for (var x = 0; x < imgSize; x++) {
        final p = frame.getPixel(x, y);
        out[idx++] = _channel(p.r);
        out[idx++] = _channel(p.g);
        out[idx++] = _channel(p.b);
      }
    }
    return out;
  }

  /// Builds the [1, 16, 224, 224, 3] input as a flat float32 buffer.
  ///
  /// Resizes each frame internally, matching the historical behaviour of
  /// `_buildVideoTensor`. [frames] must already be padded/trimmed to exactly
  /// [videoFrames].
  static Float32List videoFlat(List<img.Image> frames) {
    if (frames.length != videoFrames) {
      throw ArgumentError(
          'videoFlat: expected exactly $videoFrames frames, got '
          '${frames.length}. Pad before calling.');
    }
    final out = Float32List(videoElementCount);
    var idx = 0;
    for (var f = 0; f < videoFrames; f++) {
      final resized = resizeForImage(frames[f]);
      for (var y = 0; y < imgSize; y++) {
        for (var x = 0; x < imgSize; x++) {
          final p = resized.getPixel(x, y);
          out[idx++] = _channel(p.r);
          out[idx++] = _channel(p.g);
          out[idx++] = _channel(p.b);
        }
      }
    }
    return out;
  }

  /// The resize the VIDEO branch applies: 224x224 with average interpolation,
  /// the Dart equivalent of the `cv2.INTER_AREA` used for video frames in
  /// training (notebook Cell 20). The IMAGE branch uses [imageFlatFromRoi]
  /// instead, because its training resize was `tf.image.resize` (bilinear).
  static img.Image resizeForImage(img.Image source) => img.copyResize(
        source,
        width: imgSize,
        height: imgSize,
        interpolation: img.Interpolation.average,
      );

  // ── Face-region input (image branch, multi-face pipeline) ──────────────────

  /// Side length of the training images. Verified against the dataset archive:
  /// every training image is a 256x256 square face crop, which the notebook
  /// (Cell 18) then passed through `tf.image.resize(image, [224, 224])`.
  static const int trainingSide = 256;

  /// Guarantees an 8-bit, 3-channel RGB image with no palette.
  ///
  /// The image package reports channels beyond `numChannels` as 0, so a
  /// grayscale decode would otherwise feed (L, 0, 0) — a red-only picture — to
  /// the model. `tf.io.decode_image(channels=3)` replicates gray into R,G,B and
  /// drops alpha, which is what `convert(numChannels: 3)` does here.
  static img.Image ensureRgb8(img.Image source) {
    final needsConvert = source.numChannels != 3 ||
        source.hasPalette ||
        source.format != img.Format.uint8;
    if (!needsConvert) return source;
    return source.convert(format: img.Format.uint8, numChannels: 3);
  }

  /// Builds the [1, 224, 224, 3] float32 input for ONE face region of interest,
  /// reproducing the training resize as closely as a region of arbitrary size
  /// allows:
  ///
  ///   training :  256x256 face crop  →  tf.image.resize bilinear  →  224x224
  ///   here     :  ROI (square)       →  [area to 256 if larger]   →  the same
  ///                                      bilinear (half-pixel, no antialias)
  ///
  /// The old image path used a single average-interpolation resize straight to
  /// the model size, which differs from training in the final step. On sample
  /// crops that changed P(A.I.) by 0.05 on average (see the audit notes), so it
  /// is a real — if modest — train/inference mismatch. Values stay fractional
  /// float32 exactly as `tf.image.resize` returns them (no rounding to uint8).
  ///
  /// Aspect ratio: the ROI is square by construction ([FaceCropService]); a
  /// non-square input is centre-cropped to a square, never stretched.
  static Float32List imageFlatFromRoi(img.Image roi) {
    var src = ensureRgb8(roi);
    if (src.width != src.height) {
      final side = src.width < src.height ? src.width : src.height;
      src = img.copyCrop(
        src,
        x: (src.width - side) ~/ 2,
        y: (src.height - side) ~/ 2,
        width: side,
        height: side,
      );
    }
    if (src.width > trainingSide) {
      src = img.copyResize(
        src,
        width: trainingSide,
        height: trainingSide,
        interpolation: img.Interpolation.average,
      );
    }
    return bilinearToModelInput(src);
  }

  /// `tf.image.resize(method='bilinear', antialias=False)` to [imgSize] square:
  /// half-pixel centres, edge-clamped, fractional float32 output, RGB order.
  static Float32List bilinearToModelInput(img.Image src) {
    final sw = src.width;
    final sh = src.height;
    final out = Float32List(imageElementCount);
    final xScale = sw / imgSize;
    final yScale = sh / imgSize;

    // Horizontal taps are identical for every row; compute them once.
    final x0s = List<int>.filled(imgSize, 0);
    final x1s = List<int>.filled(imgSize, 0);
    final wxs = Float64List(imgSize);
    for (var ox = 0; ox < imgSize; ox++) {
      var fx = (ox + 0.5) * xScale - 0.5;
      if (fx < 0) fx = 0;
      var x0 = fx.floor();
      if (x0 > sw - 1) x0 = sw - 1;
      x0s[ox] = x0;
      x1s[ox] = x0 + 1 > sw - 1 ? sw - 1 : x0 + 1;
      wxs[ox] = fx - x0;
    }

    var idx = 0;
    for (var oy = 0; oy < imgSize; oy++) {
      var fy = (oy + 0.5) * yScale - 0.5;
      if (fy < 0) fy = 0;
      var y0 = fy.floor();
      if (y0 > sh - 1) y0 = sh - 1;
      final y1 = y0 + 1 > sh - 1 ? sh - 1 : y0 + 1;
      final wy = fy - y0;
      for (var ox = 0; ox < imgSize; ox++) {
        final p00 = src.getPixel(x0s[ox], y0);
        final p10 = src.getPixel(x1s[ox], y0);
        final p01 = src.getPixel(x0s[ox], y1);
        final p11 = src.getPixel(x1s[ox], y1);
        final wx = wxs[ox];
        out[idx++] = _lerp2(p00.r, p10.r, p01.r, p11.r, wx, wy);
        out[idx++] = _lerp2(p00.g, p10.g, p01.g, p11.g, wx, wy);
        out[idx++] = _lerp2(p00.b, p10.b, p01.b, p11.b, wx, wy);
      }
    }
    return out;
  }

  static double _lerp2(num a, num b, num c, num d, double wx, double wy) {
    final top = a + (b - a) * wx;
    final bottom = c + (d - c) * wx;
    return top + (bottom - top) * wy;
  }

  // ── Reference nested builder ───────────────────────────────────────────────

  /// Reconstructs the nested form from a flat buffer.
  ///
  /// The app used to hand `Interpreter.run` a nested list of exactly this
  /// shape. It is retained so a test can assert that the flat buffer the
  /// worker now passes is element-for-element the same data, i.e. that moving
  /// to a raw byte transfer changed nothing about what the model sees.
  static List<List<List<List<double>>>> nestedFromImageFlat(Float32List flat) {
    _expectLength(flat, imageElementCount, 'image');
    return [
      List.generate(imgSize, (y) => List.generate(imgSize, (x) {
            final o = 3 * (imgSize * y + x);
            return [flat[o], flat[o + 1], flat[o + 2]];
          })),
    ];
  }

  // ── Internals ──────────────────────────────────────────────────────────────

  static double _channel(num v) => v.toInt().clamp(0, 255).toDouble();

  static void _expectSquare(img.Image frame) {
    if (frame.width != imgSize || frame.height != imgSize) {
      throw ArgumentError(
          'imageFlat: expected a $imgSize x $imgSize frame, got '
          '${frame.width} x ${frame.height}. Call resizeForImage() first.');
    }
  }

  static void _expectLength(Float32List flat, int expected, String label) {
    if (flat.length != expected) {
      throw ArgumentError(
          '$label flat buffer must hold $expected float32 values, got '
          '${flat.length}.');
    }
  }
}
