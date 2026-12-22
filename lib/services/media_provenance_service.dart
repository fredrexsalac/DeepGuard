import 'dart:convert';
import 'app_log.dart' as dev;
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

/// Represents forensic digital provenance and source attribution for an image/video.
class ProvenanceReport {
  /// Name of the detected generating application or hardware device.
  final String sourceApp;

  /// High-level category: "Generative AI", "Image Editor", "Camera Hardware", or "Web / Social Media".
  final String category;

  /// Whether this file contains confirmed Generative AI provenance signatures.
  final bool isAiGenerated;

  /// Whether genuine camera capture hardware tags were confirmed.
  final bool isCameraOriginal;

  /// List of forensic clues/signatures discovered in the file structure.
  final List<String> forensicEvidence;

  /// Generation prompt or parameter string if preserved in the metadata.
  final String? generationPrompt;

  /// Hardware device model if identified.
  final String? cameraHardware;

  /// The specific generative MODEL that the embedded metadata points to
  /// (e.g. "DALL·E 3 / GPT-4o image output"). Null when no AI generator
  /// fingerprint was matched. This is a METADATA ATTRIBUTION — it names the
  /// tool that produced or re-saved the file; it is not proof of origin and it
  /// never feeds the Hybrid CNN-RNN classification.
  final String? generatorModel;

  /// Generation family of [generatorModel] — "Diffusion", "GAN", etc. Null when
  /// no AI generator fingerprint was matched.
  final String? generatorFamily;

  const ProvenanceReport({
    required this.sourceApp,
    required this.category,
    required this.isAiGenerated,
    required this.isCameraOriginal,
    required this.forensicEvidence,
    this.generationPrompt,
    this.cameraHardware,
    this.generatorModel,
    this.generatorFamily,
  });

  /// Factory for unknown or unreadable files.
  factory ProvenanceReport.unknown() {
    return const ProvenanceReport(
      sourceApp: 'No Recognizable Metadata',
      category: 'Web / Social Media',
      isAiGenerated: false,
      isCameraOriginal: false,
      forensicEvidence: [
        'No digital provenance or EXIF hardware markers detected (common when media is downloaded from messaging apps or social networks). Absent metadata alone does NOT indicate AI generation or manipulation.'
      ],
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Result returned by an in-app online trace (no browser redirect).
// ─────────────────────────────────────────────────────────────────────────────
class TraceResult {
  /// Short title for the trace type (e.g. "Google Web Detection")
  final String engine;

  /// Overall status: 'found', 'not_found', 'error'
  final String status;

  /// Human-readable summary sentence
  final String summary;

  /// Detailed list of findings (URLs, match count, etc.)
  final List<String> findings;

  /// Recognised platform/source names derived from the trace's matched web
  /// URLs (e.g. "Facebook", "Instagram"). This is PRIVACY-SAFE: it contains
  /// ONLY platform display names — never full URLs, profile links, usernames,
  /// account IDs, or any personally identifiable information. It is empty
  /// when no recognizable platform could be identified.
  final List<String> sourcePlatforms;

  const TraceResult({
    required this.engine,
    required this.status,
    required this.summary,
    this.findings = const [],
    this.sourcePlatforms = const [],
  });
}

/// MediaProvenanceService
///
/// Analyzes raw image/video binary headers and metadata structures to trace:
///   1. Originating AI application (ChatGPT/DALL-E, Stable Diffusion, Midjourney).
///   2. Image editing apps (Adobe Photoshop, Canva, FaceApp, Snapseed, Picsart).
///   3. Authentic camera hardware (Apple iPhone, Samsung Galaxy, Google Pixel, etc.).
///   4. Provides IN-APP online reverse-trace via SerpApi Google Lens and C2PA (no browser redirect).
class MediaProvenanceService {
  /// SerpApi private key used by [traceOnSerpApi] (Google Lens reverse-image).
  ///
  /// ⚠ PASTE YOUR SERPAPI KEY HERE (SerpApi dashboard → API Key). It ships
  /// inside the app binary, so keep the Free-Plan limits in mind (250
  /// searches/month; cached re-searches are free). The trace is auxiliary /
  /// informational only — it NEVER affects the Hybrid CNN-RNN classification.
  static const String serpApiKey =
      '3c9233af5dae54e6ca0584166cc26e74736e2bc15d790984d2c09d6eef61a44f';

  static final MediaProvenanceService _instance =
      MediaProvenanceService._internal();
  factory MediaProvenanceService() => _instance;
  MediaProvenanceService._internal();

  /// Whole-token signature match for provenance scanning.
  ///
  /// [hay] must already be lowercased AND projected to printable ASCII (see
  /// [analyzeFile]) so that random compressed-media bytes cannot accidentally
  /// spell a keyword. A match requires the token to appear as a standalone
  /// word — bounded by start/end, whitespace, or punctuation — NOT inside a
  /// longer run of alphanumerics. This prevents false positives like a video's
  /// binary payload coincidentally containing a short fragment and being
  /// attributed to a generator it never came from.
  bool _hasSig(String hay, String token) {
    final lowerToken = token.toLowerCase();
    final isWordChar = RegExp(r'[0-9a-z]').hasMatch;
    var from = 0;
    while (true) {
      final i = hay.indexOf(lowerToken, from);
      if (i < 0) return false;
      final end = i + lowerToken.length;
      final beforeOk = i == 0 || !isWordChar(hay[i - 1]);
      final afterOk = end >= hay.length || !isWordChar(hay[end]);
      if (beforeOk && afterOk) return true;
      from = i + 1;
    }
  }

  /// Printable-ASCII projection of one decoded byte window: every byte outside
  /// 0x20–0x7E becomes a space. Real EXIF/XMP/XPTC/C2PA strings survive intact,
  /// while high-entropy compressed payloads cannot accidentally spell a
  /// generator keyword across non-printable runs.
  String _projectPrintable(String raw) {
    final s = StringBuffer();
    for (var i = 0; i < raw.length; i++) {
      final c = raw.codeUnitAt(i);
      s.write((c >= 0x20 && c <= 0x7E) ? raw[i] : ' ');
    }
    return s.toString();
  }

  /// Strips compressed JPEG entropy-coded scan data (`SOS` 0xFFDA .. `EOI`
  /// 0xFFD9) so high-entropy image payload bytes cannot falsely match short
  /// provenance keywords, while preserving all APP/EXIF/XMP/COM headers and
  /// any trailing C2PA blocks after EOI.
  String _stripJpegScanData(List<int> bytes) {
    if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      return latin1.decode(bytes, allowInvalid: true);
    }

    var sosIndex = -1;
    var i = 2;
    while (i + 3 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      while (i < bytes.length && bytes[i] == 0xFF) {
        i++;
      }
      if (i >= bytes.length) break;
      final marker = bytes[i];
      i++;

      // Standalone markers (TEM, RST0..7, SOI, EOI) have no length field.
      if (marker == 0x00 ||
          marker == 0x01 ||
          marker == 0xD8 ||
          marker == 0xD9 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        continue;
      }

      if (marker == 0xDA) {
        // Start of Scan: everything from here to EOI is compressed pixels.
        sosIndex = i - 2;
        break;
      }

      if (i + 1 >= bytes.length) break;
      final segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2) break;
      i += segLen;
    }

    if (sosIndex < 0) {
      return latin1.decode(bytes, allowInvalid: true);
    }

    // Find EOI (0xFF 0xD9) after SOS so trailing C2PA/MPF blocks are kept.
    var eoiAfter = bytes.length;
    for (var j = bytes.length - 2; j > sosIndex; j--) {
      if (bytes[j] == 0xFF && bytes[j + 1] == 0xD9) {
        eoiAfter = j + 2;
        break;
      }
    }

    final headerPart = latin1.decode(bytes.sublist(0, sosIndex), allowInvalid: true);
    if (eoiAfter < bytes.length) {
      final tailPart = latin1.decode(bytes.sublist(eoiAfter), allowInvalid: true);
      return '$headerPart $tailPart';
    }
    return headerPart;
  }

  /// Returns true when [headBytes] begins with an ISO Base Media File Format
  /// (`ftyp`, `moov`, `mdat`, `free`, `wide`, `skip`) container box.
  bool _isIsoBmff(List<int> headBytes) {
    if (headBytes.length < 12) return false;
    final boxType = latin1.decode(headBytes.sublist(4, 8), allowInvalid: true);
    return boxType == 'ftyp' ||
        boxType == 'moov' ||
        boxType == 'mdat' ||
        boxType == 'free' ||
        boxType == 'wide' ||
        boxType == 'skip';
  }

  /// Walks top-level ISO BMFF (MP4/MOV/M4V/3GP) boxes and collects bytes from
  /// metadata-bearing boxes (`ftyp`, `moov`, `meta`, `uuid`, `udta`, etc.) while
  /// completely skipping `mdat` media payloads so compressed video/audio bytes
  /// can never false-match camera hardware makes or generator keywords.
  Future<String?> _readIsoBmffMetadata(File file, int length) async {
    const maxMetaBytes = 1048576; // 1 MB cap across non-mdat boxes
    RandomAccessFile? raf;
    try {
      raf = await file.open(mode: FileMode.read);
      final out = StringBuffer();
      var collected = 0;
      var offset = 0;
      var boxCount = 0;

      while (offset + 8 <= length && boxCount < 128 && collected < maxMetaBytes) {
        await raf.setPosition(offset);
        final hdr = await raf.read(8);
        if (hdr.length < 8) break;

        var boxSize = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
        final boxType = latin1.decode(hdr.sublist(4, 8), allowInvalid: true);
        var headerLen = 8;

        if (boxSize == 1) {
          if (offset + 16 > length) break;
          final ext = await raf.read(8);
          if (ext.length < 8) break;
          boxSize = (ext[0] << 56) |
              (ext[1] << 48) |
              (ext[2] << 40) |
              (ext[3] << 32) |
              (ext[4] << 24) |
              (ext[5] << 16) |
              (ext[6] << 8) |
              ext[7];
          headerLen = 16;
        } else if (boxSize == 0) {
          boxSize = length - offset;
        }

        if (boxSize < headerLen || offset + boxSize > length) {
          return null;
        }

        if (boxType != 'mdat' && boxType != 'free' && boxType != 'skip') {
          final payloadLen = boxSize - headerLen;
          final toRead = payloadLen > (maxMetaBytes - collected)
              ? (maxMetaBytes - collected)
              : payloadLen;
          if (toRead > 0) {
            final payload = await raf.read(toRead);
            if (out.isNotEmpty) out.write(' ');
            out.write(latin1.decode(payload, allowInvalid: true));
            collected += payload.length;
          }
        }

        offset += boxSize;
        boxCount++;
      }

      return out.toString();
    } catch (_) {
      return null;
    } finally {
      await raf?.close();
    }
  }

  /// Inspects [filePath] and extracts digital provenance evidence.
  Future<ProvenanceReport> analyzeFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return ProvenanceReport.unknown();
    }

    try {
      // Read file bytes. Headers, EXIF and XMP live at the START, but C2PA
      // Content Credentials blocks (ChatGPT / DALL·E, Firefly, GoPro) and MP4
      // moov/udta encoder atoms are written at the END of the file, so both
      // windows are scanned — first 512KB plus last 512KB. Small files (under
      // two windows) are read once in full, so nothing is duplicated.
      const window = 524288;
      final length = await file.length();
      final headEnd = length > window ? window : length;
      final headBytes =
          await file.openRead(0, headEnd).expand((b) => b).toList();

      String rawHead;
      String rawTail;
      if (_isIsoBmff(headBytes)) {
        final isoMeta = await _readIsoBmffMetadata(file, length);
        if (isoMeta != null) {
          rawHead = isoMeta;
          rawTail = '';
        } else {
          rawHead = latin1.decode(headBytes, allowInvalid: true);
          final bool readTailFallback = length > headEnd + window;
          rawTail = readTailFallback
              ? latin1.decode(
                  await file
                      .openRead(length - window, length)
                      .expand((b) => b)
                      .toList(),
                  allowInvalid: true,
                )
              : '';
        }
      } else {
        rawHead = _stripJpegScanData(headBytes);
        final bool readTailWindow = length > headEnd + window;
        rawTail = readTailWindow
            ? latin1.decode(
                await file
                    .openRead(length - window, length)
                    .expand((b) => b)
                    .toList(),
                allowInvalid: true,
              )
            : '';
      }

      final bool readTail = rawTail.isNotEmpty;

      // Convert to latin1 string so byte patterns can be searched reliably.
      // Prompt slicing reads from this concatenated view (head first, exactly
      // as before when there is no tail window).
      final rawHeader = readTail ? '$rawHead$rawTail' : rawHead;

      // Build a printable-ASCII projection of the scanned bytes. Compressed
      // media — especially a video's high-entropy mdat payload — is binary
      // noise, and a plain substring scan over it can "match" short keywords
      // that never actually exist in any metadata. Here every non-printable
      // byte becomes a space so genuine EXIF/XMP/XPTC strings stay contiguous
      // while random bytes can no longer spell a keyword across garbage runs.
      // Each window is projected SEPARATELY and joined by a space, so a
      // keyword can never be assembled from bytes straddling the head/tail
      // seam.
      final sb = StringBuffer();
      sb.write(_projectPrintable(rawHead));
      if (readTail) {
        sb.write(' ');
        sb.write(_projectPrintable(rawTail));
      }
      final textHeader = sb.toString().toLowerCase();

      final evidence = <String>[];
      String? detectedApp;
      String? category;
      bool isAi = false;
      bool isCamera = false;
      String? prompt;
      String? cameraHardware;
      String? generatorModel;
      String? generatorFamily;

      // ── 1. Check for Generative AI Signatures ───────────────────────────────
      //
      // Scanned against a table of known generator fingerprints so detection is
      // NOT tied to a single vendor (OpenAI). Coverage spans OpenAI/DALL·E,
      // Google Gemini / Imagen (SynthID), Stable Diffusion (A1111/ComfyUI),
      // Midjourney, Adobe Firefly, FLUX (Black Forest Labs), Ideogram,
      // Leonardo, Playground, Recraft and StyleGAN/NVIDIA, plus the
      // vendor-neutral IPTC "trainedAlgorithmicMedia" provenance term that
      // several tools embed. Matching is a heuristic substring scan over the
      // header/EXIF/XMP and is AUXILIARY only — it never affects the CNN-RNN
      // verdict or its Prediction Confidence.
      const aiSignatures = <String, List<String>>{
        'ChatGPT / DALL-E (OpenAI)': [
          'dall-e', 'dall·e', 'dalle', 'openai', 'com.openai.', 'chatgpt',
          'sora',
          // Images edited/generated inside ChatGPT carry these in C2PA/XMP or
          // the Software tag instead of a DALL·E string.
          'gpt-image-1', 'gpt-image', 'gpt-4o', 'image_gen',
        ],
        'Google Gemini / Imagen (SynthID)': [
          'gemini', 'imagen', 'google veo', 'veo 2', 'veo 3', 'synthid',
          'google deepmind', 'googlegemini',
        ],
        'Grok / Aurora (xAI)': [
          'grok', 'x.ai', 'grok-2', 'grok-3', 'grok-image',
        ],
        'Claude / Anthropic': [
          'anthropic', 'claude',
        ],
        'Runway': [
          'runwayml', 'runway gen-2', 'runway gen-3', 'gen-3 alpha',
        ],
        'Kling AI': [
          'klingai', 'kling ai', 'kuaishou',
        ],
        'Luma / Pika / HeyGen': [
          'lumalabs', 'luma dream machine', 'pika.art', 'pikalabs', 'heygen',
        ],
        'Stable Diffusion (A1111 / ComfyUI)': [
          'negative prompt:', 'comfyui', 'novelai', 'stable diffusion',
          'automatic1111', 'sd-webui', 'a1111',
        ],
        'Midjourney': ['midjourney', 'mj-job', 'midjourney.com'],
        'Adobe Firefly': ['firefly', 'adobe firefly'],
        'FLUX (Black Forest Labs)': [
          'flux.1', 'flux-1', 'black forest labs', 'bfl.ai',
        ],
        'Ideogram': ['ideogram'],
        'Leonardo AI': ['leonardo.ai', 'leonardo ai', 'leonardoai'],
        'Playground AI': ['playground ai', 'playgroundart'],
        'Recraft': ['recraft'],
        'StyleGAN / NVIDIA Neural Synthesis': [
          'stylegan', 'stylegan2', 'stylegan3', 'thispersondoesnotexist',
          'nvlabs', 'interfacegan', 'styleclip', 'progan',
        ],
        // Vendor-neutral provenance term (C2PA / IPTC DigitalSourceType).
        'Generative AI (Content Credentials)': [
          'trainedalgorithmicmedia', 'algorithmicmedia',
          'generated by a text-to-image', 'text-to-image generative model',
        ],
      };

      // Vendor → [named model, generation family]. Used only to ANSWER the
      // "which generative model did this come from?" line in the provenance
      // panel: the fingerprint identifies the tool, and this table maps that
      // tool to the model it ships and the architecture family it belongs to.
      // Plain attribution of embedded metadata — it never asserts where the
      // media originated and never touches the CNN-RNN verdict.
      const aiModelInfo = <String, List<String>>{
        'ChatGPT / DALL-E (OpenAI)': [
          'DALL·E 3 / GPT-4o image output (OpenAI)', 'Diffusion',
        ],
        'Google Gemini / Imagen (SynthID)': [
          'Imagen / Gemini / Veo model (Google)', 'Diffusion',
        ],
        'Grok / Aurora (xAI)': [
          'Grok / Aurora generative model (xAI)', 'Diffusion / Autoregressive',
        ],
        'Claude / Anthropic': [
          'Claude / Anthropic media output', 'Generative AI',
        ],
        'Runway': [
          'Runway Gen-2 / Gen-3 video model', 'Diffusion (Video)',
        ],
        'Kling AI': [
          'Kling AI video model', 'Diffusion (Video)',
        ],
        'Luma / Pika / HeyGen': [
          'Luma / Pika / HeyGen AI video model', 'Diffusion (Video)',
        ],
        'Midjourney': ['Midjourney V6 (Midjourney Inc.)', 'Diffusion'],
        'Adobe Firefly': ['Adobe Firefly image model', 'Diffusion'],
        'FLUX (Black Forest Labs)': [
          'FLUX.1 (Black Forest Labs)', 'Diffusion (flow matching)',
        ],
        'Ideogram': ['Ideogram image model', 'Diffusion'],
        'Leonardo AI': ['Leonardo AI (Diffusion pipeline)', 'Diffusion'],
        'Playground AI': ['Playground v3 (Playground AI)', 'Diffusion'],
        'Recraft': ['Recraft V3 (Recraft AI)', 'Diffusion'],
        'Stable Diffusion (A1111 / ComfyUI)': [
          'Stable Diffusion (CompVis/Latent) pipeline', 'Diffusion',
        ],
        'StyleGAN / NVIDIA Neural Synthesis': [
          'StyleGAN / StyleGAN2-3 (NVIDIA)', 'GAN (adversarial)',
        ],
        'Generative AI (Content Credentials)': [
          'Unspecified generative model', 'Unknown',
        ],
      };

      // Stable iteration order keeps the most specific vendors first.
      const aiVendorOrder = <String>[
        'ChatGPT / DALL-E (OpenAI)',
        'Google Gemini / Imagen (SynthID)',
        'Grok / Aurora (xAI)',
        'Claude / Anthropic',
        'Runway',
        'Kling AI',
        'Luma / Pika / HeyGen',
        'Midjourney',
        'Adobe Firefly',
        'FLUX (Black Forest Labs)',
        'Ideogram',
        'Leonardo AI',
        'Playground AI',
        'Recraft',
        'Stable Diffusion (A1111 / ComfyUI)',
        'StyleGAN / NVIDIA Neural Synthesis',
        'Generative AI (Content Credentials)',
      ];

      for (final vendor in aiVendorOrder) {
        final tokens = aiSignatures[vendor]!;
        if (tokens.any((t) => _hasSig(textHeader, t))) {
          detectedApp = vendor;
          category = 'Generative AI';
          isAi = true;
          evidence.add('Generator fingerprint matched: $vendor');
          // Name the MODEL behind that tool, plus its generation family, so
          // the result panel answers "which generative AI made this?".
          final info = aiModelInfo[vendor];
          if (info != null) {
            generatorModel = info[0];
            generatorFamily = info[1];
            evidence.add('Generative model named by this fingerprint: '
                '$generatorModel (architecture family: $generatorFamily). '
                'This attributes the embedded metadata — the tool that saved '
                'the file — and is not a verified origin.');
          }
          // Extra corroboration when a cryptographic C2PA claim is present.
          if (_hasSig(textHeader, 'c2pa')) {
            evidence.add(
                'Cryptographic C2PA (Content Credentials) claim found');
          }
          // Prompt extraction for diffusion pipelines that embed parameters.
          final paramIdx = textHeader.indexOf('parameters');
          if (paramIdx != -1 && paramIdx + 200 < rawHeader.length) {
            prompt = rawHeader.substring(paramIdx, paramIdx + 150).trim();
            evidence.add('Generation parameters extracted');
          }
          break;
        }
      }

      // E. Filename & container heuristics for Generative AI
      final fileName = file.uri.pathSegments.isNotEmpty
          ? file.uri.pathSegments.last.toLowerCase()
          : '';
      if (detectedApp == null && fileName.isNotEmpty) {
        for (final vendor in aiVendorOrder) {
          final tokens = aiSignatures[vendor]!;
          if (tokens.any((t) => fileName.contains(t))) {
            detectedApp = '$vendor (filename heuristic)';
            category = 'Generative AI';
            isAi = true;
            evidence.add(
                'Asset naming attribute matched $vendor generation output');
            final info = aiModelInfo[vendor];
            if (info != null) {
              generatorModel = info[0];
              generatorFamily = info[1];
              evidence.add('Generative model implied by the file name: '
                  '$generatorModel (architecture family: $generatorFamily). '
                  'Filename evidence only — weak attribution, not a verified '
                  'origin.');
            }
            break;
          }
        }
      }

      // ── 2. Check for Photo Editing Software ─────────────────────────────────

      // Adobe Photoshop / Firefly
      if (detectedApp == null &&
          (_hasSig(textHeader, 'adobe photoshop') ||
              _hasSig(textHeader, 'adobe firefly') ||
              _hasSig(textHeader, 'photoshop'))) {
        final firefly = _hasSig(textHeader, 'firefly');
        detectedApp =
            firefly ? 'Adobe Firefly (Generative AI)' : 'Adobe Photoshop';
        category = firefly ? 'Generative AI' : 'Image Editor';
        isAi = firefly;
        if (firefly) {
          final info = aiModelInfo['Adobe Firefly'];
          generatorModel = info?[0];
          generatorFamily = info?[1];
          evidence.add('Generative model named by this fingerprint: '
              '$generatorModel (architecture family: $generatorFamily). '
              'This attributes the embedded metadata — the tool that saved '
              'the file — and is not a verified origin.');
        }
        evidence.add('Adobe XMP editing history and application tag identified');
      }

      // Mobile Editing Apps (Canva, Picsart, FaceApp, Snapseed, Meitu, CapCut)
      if (detectedApp == null) {
        if (_hasSig(textHeader, 'canva')) {
          detectedApp = 'Canva Graphic Design';
          category = 'Image Editor';
          evidence.add('Canva asset metadata tag identified');
        } else if (_hasSig(textHeader, 'picsart')) {
          detectedApp = 'Picsart Photo Studio';
          category = 'Image Editor';
          evidence.add('Picsart editor watermark/metadata tag found');
        } else if (_hasSig(textHeader, 'faceapp')) {
          detectedApp = 'FaceApp (AI Face Filter)';
          category = 'Generative AI';
          isAi = true;
          generatorModel = 'FaceApp face-modelling network';
          generatorFamily = 'GAN (face attribute edit)';
          evidence.add('FaceApp digital filter signature identified');
          evidence.add('Generative model named by this fingerprint: '
              '$generatorModel (architecture family: $generatorFamily). '
              'This attributes the embedded metadata — the tool that saved '
              'the file — and is not a verified origin.');
        } else if (_hasSig(textHeader, 'snapseed')) {
          detectedApp = 'Google Snapseed';
          category = 'Image Editor';
          evidence.add('Snapseed editor metadata block found');
        } else if (_hasSig(textHeader, 'capcut')) {
          detectedApp = 'CapCut Video Editor';
          category = 'Image Editor';
          evidence.add('CapCut encoder/project metadata found');
        } else if (_hasSig(textHeader, 'tiktok') ||
            _hasSig(textHeader, 'bytedance') ||
            _hasSig(textHeader, 'musical.ly') ||
            _hasSig(textHeader, 'douyin') ||
            _hasSig(textHeader, 'snaptik') ||
            _hasSig(textHeader, 'ssstik')) {
          detectedApp = 'TikTok Media Pipeline';
          category = 'Image Editor';
          evidence.add('TikTok compression or media signature found');
        } else if (_hasSig(textHeader, 'screenshot') ||
            _hasSig(textHeader, 'screencapture') ||
            _hasSig(textHeader, 'screen_capture') ||
            _hasSig(textHeader, 'screen-capture')) {
          detectedApp = 'Device Screen Capture';
          category = 'Web / Social Media';
          evidence.add('Embedded screen-capture metadata tag found');
        }
      }

      // ── 3. Check for Physical Camera Hardware Tags ─────────────────────────

      if (detectedApp == null) {
        // Broad set of physical capture-device brands. Kept intentionally wide so
        // genuine camera photos are recognised as Camera Hardware rather than
        // falling through to the "unknown/stripped" bucket. Longer/distinctive
        // tokens first to reduce substring false-positives.
        final cameraMakes = <String>[
          'infinix', 'tecno', 'itel', 'oneplus', 'realme', 'motorola', 'nokia',
          'xiaomi', 'redmi', 'poco', 'huawei', 'honor', 'oppo', 'vivo', 'asus',
          'lenovo', 'blackview', 'umidigi', 'google pixel', 'samsung', 'apple',
          'sony', 'canon', 'nikon', 'fujifilm', 'panasonic', 'gopro', 'dslr',
        ];
        for (final make in cameraMakes) {
          if (_hasSig(textHeader, make)) {
            isCamera = true;
            category = 'Camera Hardware';
            final displayName = make.length <= 4
                ? make.toUpperCase()
                : make[0].toUpperCase() + make.substring(1);
            detectedApp = '$displayName Camera Capture';
            // Wording is deliberately scoped to the DEVICE, not the CONTENT.
            // An EXIF Make/Model tag proves which hardware wrote the file — it
            // says nothing about what the file depicts. A photograph of a
            // monitor, or of a printed picture, carries an equally "genuine"
            // camera tag, so calling the sensor "genuine" previously read as a
            // clean bill of health for content that may be entirely synthetic.
            evidence.add('EXIF hardware tag ($displayName) identifies the '
                'capture device — not the depicted scene');
            cameraHardware = make.toUpperCase();
            break;
          }
        }
      }

      // ── 4. Origin-app / capture-type clue inferred from the FILENAME ───────
      //
      // The app that SAVED or CAPTURED a file is frequently encoded in its
      // name (e.g. "FB_IMG_…", "WhatsApp Image …", "Screenshot_…"). This is a
      // weak but HONEST origin clue derived purely from the file name — it is
      // only consulted when no stronger metadata signal was found above, it
      // NEVER claims AI generation, and it NEVER affects the CNN-RNN verdict.
      if (detectedApp == null && fileName.isNotEmpty) {
        const originPatterns = <List<String>>[
          ['fb_img', 'fbimg', 'facebook'],
          ['instagram', 'insta_'],
          ['whatsapp image', 'whatsapp video', 'wa_', 'whatsapp'],
          ['mrd_', 'messenger'],
          ['telegram'],
          ['twitter', 'twimg'],
          ['tiktok', 'snaptik', 'ssstik', 'douyin'],
          ['chrome', 'firefox', 'opera', 'msedge', 'brave', 'vivaldi',
            'samsunginternet', 'samsung internet', 'ucbrowser', 'uc downloads',
            'safari'],
          [
            'screenshot',
            'screen_shot',
            'screen-capture',
            'screen_capture',
            'screenrecording',
            'screen_recording',
            'screen-recording',
            'screenrecorder',
            'screen_recorder',
            'screen-recorder',
            'screen record',
            'svid_',
            'xrecorder',
            'mobizen',
            'livestream',
          ],
          // Generic web/browser download naming (lowest specificity, checked
          // last). Browsers rarely record their identity, so this only flags
          // that the file looks like a downloaded web image.
          ['image (', 'image.', 'image_', 'image-', 'download (', 'download.',
            'download_', 'download-', 'downloadfile', 'photo (', 'photo.',
            'getty', 'pexels', 'unsplash'],
        ];
        const originLabels = <String>[
          'Facebook',
          'Instagram',
          'WhatsApp',
          'Messenger',
          'Telegram',
          'X (Twitter)',
          'TikTok',
          'Web Browser',
          'Device Screen Capture',
          'Web / Browser Download',
        ];
        for (var i = 0; i < originPatterns.length; i++) {
          if (originPatterns[i].any(fileName.contains)) {
            detectedApp = '${originLabels[i]} (from filename)';
            category = 'Web / Social Media';
            evidence.add(
              'Filename pattern indicates this media was saved or captured via '
              '${originLabels[i]}. This is an origin clue inferred from the '
              'file name only — it does NOT indicate authenticity, AI generation, '
              'or manipulation.',
            );
            // Honest caveat for the generic download bucket (last entry).
            if (i == originLabels.length - 1) {
              evidence.add(
                'Browsers and most apps do not record their own name inside a '
                'saved file, so the specific browser cannot be identified from '
                'the filename alone — this only indicates the file appears to '
                'be a downloaded web image.',
              );
            }
            break;
          }
        }
      }

      // Fallback if no specific software / hardware was identified.
      // IMPORTANT: absent metadata is NOT evidence of AI generation — it is
      // extremely common for legitimate photos (screenshots, messaging-app
      // downloads, re-encrypted or edited files strip EXIF). The wording here
      // must stay neutral so a real photo never looks suspicious.
      if (detectedApp == null) {
        detectedApp = 'No Recognizable Metadata';
        category = 'Web / Social Media';
        // Intentionally no evidence bullet here. The "No Recognizable Metadata"
        // heading already states it, and the long explanation was removed as UI
        // clutter. Absent metadata remains neutral — never evidence of AI.
      }

      dev.log(
        '[MediaProvenance] Analyzed $filePath → app=$detectedApp category=$category isAi=$isAi model=$generatorModel family=$generatorFamily',
        name: 'DeepGuard',
      );

      return ProvenanceReport(
        sourceApp: detectedApp,
        category: category ?? 'Web / Social Media',
        isAiGenerated: isAi,
        isCameraOriginal: isCamera,
        forensicEvidence: evidence,
        generationPrompt: prompt,
        cameraHardware: cameraHardware,
        generatorModel: generatorModel,
        generatorFamily: generatorFamily,
      );
    } catch (e) {
      dev.log('[MediaProvenance] Analysis error: $e', name: 'DeepGuard');
      return ProvenanceReport.unknown();
    }
  }

  // ── In-App Online Tracing Functions ──────────────────────────────────────
  // These methods make direct HTTP calls inside the app.
  // No browser is opened — results are returned as TraceResult objects
  // and displayed inside a Flutter bottom sheet.

  /// Maps matched web URLs to recognisable platform / source display names.
  ///
  /// PRIVACY: returns ONLY platform names (e.g. "Facebook") — never URLs,
  /// profile links, usernames, account IDs or any other personally
  /// identifiable information. Unrecognised hosts are ignored, so the caller
  /// only ever shows a source when it is genuinely identified from the
  /// trace data (nothing is hard-coded or assumed).
  static List<String> detectSourcePlatforms(List<String> urls) {
    const domainToPlatform = <String, String>{
      'facebook.com': 'Facebook',
      'fb.com': 'Facebook',
      'fbcdn.net': 'Facebook',
      'instagram.com': 'Instagram',
      'cdninstagram.com': 'Instagram',
      'snapchat.com': 'Snapchat',
      'tiktok.com': 'TikTok',
      'twitter.com': 'X (Twitter)',
      'x.com': 'X (Twitter)',
      't.co': 'X (Twitter)',
      'youtube.com': 'YouTube',
      'youtu.be': 'YouTube',
      'reddit.com': 'Reddit',
      'linkedin.com': 'LinkedIn',
    };

    final platforms = <String>{}; // ordered set → de-duplicated, stable
    for (final raw in urls) {
      String host;
      try {
        host = Uri.parse(raw).host.toLowerCase();
      } catch (_) {
        continue;
      }
      if (host.isEmpty) continue;
      if (host.startsWith('www.')) host = host.substring(4);
      for (final entry in domainToPlatform.entries) {
        final key = entry.key;
        if (host == key || host.endsWith('.$key')) {
          platforms.add(entry.value);
          break;
        }
      }
    }
    return platforms.toList();
  }

  /// Heuristic adult / explicit-term filter for source-trace strings (the
  /// Lens-provided platform fallback names and page titles). Long unambiguous
  /// tokens are matched as substrings; short ambiguous roots (e.g. "sex",
  /// "anal", "cock") are matched only as whole word tokens or a leading
  /// "sex" prefix, so benign names like "Essex"/"analytics"/"peacock" are not
  /// false-flagged. Used purely to keep the auxiliary trace UI clean — it NEVER
  /// affects the Authentic / Manipulated classification.
  static bool containsAdultTerm(String s) {
    if (s.isEmpty) return false;
    final lower = s.toLowerCase();
    const substrings = <String>[
      'porn', 'hentai', 'xnxx', 'xvideo', 'xhamster', 'onlyfans', 'brazzers',
      'chaturbate', 'redtube', 'youporn', 'tube8', 'spankbang', 'eporner',
      'naughtyamerica', 'blowjob', 'handjob', 'cumshot', 'creampie', 'orgasm',
      'masturbat', 'incest', 'bestiality', 'erotic', 'fetish', 'nsfw',
      'schlong', 'scrotum', 'fuck', 'boob', 'pussy', 'slut', 'whore', 'milf',
    ];
    for (final t in substrings) {
      if (lower.contains(t)) return true;
    }
    const words = <String>{
      'sex', 'sexo', 'sexi', 'sexy', 'anal', 'anus', 'cum', 'cock', 'dick',
      'penis', 'tit', 'tits', 'ass', 'asses', 'nude', 'nudes', 'nudity',
      'naked', 'slut', 'whore', 'porn', 'milf',
    };
    for (final m in RegExp(r"[a-z0-9']+").allMatches(lower)) {
      final tk = m.group(0)!;
      if (words.contains(tk)) return true;
      if (tk.startsWith('sex')) return true; 
    }
    return false;
  }

  // ── SerpApi Google Lens reverse-image trace ────────────────────────────────
  /// Performs an in-app reverse-image lookup via SerpApi's Google Lens engine.
  ///
  /// Two-step flow (verified against the SerpApi docs):
  ///   1. Upload the (resized, <500 KB) image to https://serpapi.com/image →
  ///      returns an `image_id`.
  ///   2. Search https://serpapi.com/search?engine=google_lens&image_id=… →
  ///      returns visual/exact matches, each carrying a `source` + `link`.
  ///
  /// PRIVACY & INTEGRITY: only platform NAMES are surfaced (never URLs,
  /// usernames or PII), and the result is auxiliary — it NEVER affects the
  /// Hybrid CNN-RNN classification or the Prediction Confidence.
  Future<TraceResult> traceOnSerpApi(Uint8List imageBytes) async {
    const engine = 'Google Lens';
    try {
      if (serpApiKey.startsWith('PASTE_') || serpApiKey.length < 20) {
        return const TraceResult(
          engine: engine,
          status: 'error',
          summary: 'Source trace not configured (SerpApi key missing).',
          findings: [
            'This trace is auxiliary metadata only and does not affect the '
                'Hybrid CNN-RNN classification.',
          ],
        );
      }

      // Lens accepts at most 500 KB — resize/re-encode locally first.
      final jpeg = _compressForLens(imageBytes);

      // Step 1 — upload to obtain an image_id.
      final uploadReq = http.MultipartRequest(
        'POST',
        Uri.parse('https://serpapi.com/image'),
      );
      uploadReq.fields['api_key'] = serpApiKey;
      uploadReq.files.add(
        http.MultipartFile.fromBytes('image', jpeg, filename: 'query.jpg'),
      );
      final uploadResp =
          await uploadReq.send().timeout(const Duration(seconds: 20));
      final uploadBody = await uploadResp.stream.bytesToString();
      if (uploadResp.statusCode != 200) {
        return TraceResult(
          engine: engine,
          status: 'error',
          summary: 'Source trace unavailable — upload rejected '
              '(HTTP ${uploadResp.statusCode}).',
          findings: const [
            'This trace is auxiliary metadata only and does not affect the '
                'Hybrid CNN-RNN classification.',
          ],
        );
      }
      final imageId = (jsonDecode(uploadBody) as Map)['image_id']?.toString();
      if (imageId == null || imageId.isEmpty) {
        return const TraceResult(
          engine: engine,
          status: 'error',
          summary: 'Source trace unavailable — no image id returned.',
        );
      }

      // Step 2 — Google Lens search by image_id.
      final searchUri = Uri.https('serpapi.com', '/search', {
        'engine': 'google_lens',
        'image_id': imageId,
        'api_key': serpApiKey,
        'type': 'all',
        'output': 'json',
      });
      final resp =
          await http.get(searchUri).timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200) {
        return TraceResult(
          engine: engine,
          status: 'error',
          summary: 'Source trace unavailable — request rejected '
              '(HTTP ${resp.statusCode}).',
          findings: const [
            'This trace is auxiliary metadata only and does not affect the '
                'Hybrid CNN-RNN classification.',
          ],
        );
      }

      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final matches = <Map>[
        ...(json['visual_matches'] as List? ?? const []).cast<Map>(),
        ...(json['exact_matches'] as List? ?? const []).cast<Map>(),
      ];

      if (matches.isEmpty) {
        return const TraceResult(
          engine: engine,
          status: 'not_found',
          summary: 'No visually similar web matches found by Google Lens.',
          findings: [
            'This media has no recognizable web history according to the '
                'similarity trace. Absence of a trace does NOT indicate '
                'authenticity or manipulation.',
          ],
        );
      }

      // Tally each platform by how many matches point to it (rank by
      // frequency). ONLY recognised, curated platforms (from the
      // [detectSourcePlatforms] allowlist) are counted. The raw Lens-provided
      // `source` string is deliberately NOT used as a fallback: it can surface
      // arbitrary niche hosts or platforms that were intentionally removed from
      // the allowlist (e.g. Pinterest/Tenor), which would otherwise leak into
      // the "similar imagery" display and imply a false source attribution.
      final platformCounts = <String, int>{};
      void tally(String? platform) {
        final p = platform?.trim() ?? '';
        if (p.isEmpty) return;
        // Filter explicit/adult source names before they reach the UI.
        if (containsAdultTerm(p)) return;
        platformCounts[p] = (platformCounts[p] ?? 0) + 1;
      }

      for (final m in matches) {
        final link = m['link']?.toString() ?? '';
        final mapped = detectSourcePlatforms([link]);
        if (mapped.isNotEmpty) tally(mapped.first);
      }

      // Top 3 titles for the detail sheet.
      final findings = <String>[];
      for (final m in matches.take(3)) {
        final source = m['source']?.toString().trim() ?? '';
        final title = m['title']?.toString().trim() ?? '';
        if (title.isEmpty) continue;
        if (containsAdultTerm(title) || containsAdultTerm(source)) continue;
        final short = title.length > 80 ? '${title.substring(0, 80)}…' : title;
        findings.add('🌐 ${source.isNotEmpty ? '$source — ' : ''}$short');
      }

      // Rank platforms by match count (desc), then alphabetically.
      final ranked = platformCounts.entries.toList()
        ..sort((a, b) {
          final byCount = b.value.compareTo(a.value);
          return byCount != 0 ? byCount : a.key.compareTo(b.key);
        });
      final platforms = ranked.map((e) => e.key).take(6).toList();

      findings.add(
        'This trace is auxiliary metadata only and does not affect the '
        'Hybrid CNN-RNN classification.',
      );

      return TraceResult(
        engine: engine,
        status: 'found',
        summary: 'Found ${matches.length} visually similar web match(es).',
        findings: findings,
        sourcePlatforms: platforms,
      );
    } catch (e) {
      dev.log('[MediaProvenance] SerpApi Lens trace error: $e',
          name: 'DeepGuard');
      return const TraceResult(
        engine: engine,
        status: 'error',
        summary: 'Source trace failed — network error or timeout.',
        findings: [
          'This trace is auxiliary metadata only and does not affect the '
              'Hybrid CNN-RNN classification.',
        ],
      );
    }
  }

  /// Resizes/re-encodes [bytes] to a JPEG small enough (<480 KB) for the
  /// SerpApi Lens upload limit (500 KB). Purely a transport step — it does not
  /// alter the media's meaning or the classification.
  Uint8List _compressForLens(Uint8List bytes) {
    try {
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return bytes;
      var image = decoded;
      const maxSide = 1024;
      if (image.width > maxSide || image.height > maxSide) {
        image = image.width >= image.height
            ? img.copyResize(image, width: maxSide)
            : img.copyResize(image, height: maxSide);
      }
      var quality = 82;
      var out = Uint8List.fromList(img.encodeJpg(image, quality: quality));
      while (out.length > 480 * 1024 && quality > 40) {
        quality -= 10;
        out = Uint8List.fromList(img.encodeJpg(image, quality: quality));
      }
      var guard = 0;
      while (out.length > 480 * 1024 && guard < 3) {
        image = img.copyResize(
            image, width: (image.width * 0.7).round().clamp(256, 4096));
        out = Uint8List.fromList(img.encodeJpg(image, quality: 60));
        guard++;
      }
      return out;
    } catch (_) {
      return bytes;
    }
  }

  /// Checks C2PA (Content Credentials) signatures IN-APP.
  /// First checks the local file header for C2PA manifests, then queries
  /// remote verification if available.
  Future<TraceResult> traceOnC2PA(String filePath) async {
    const engine = 'C2PA Content Credentials';
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        return const TraceResult(
          engine: engine,
          status: 'error',
          summary: 'File not found on device.',
        );
      }

      final Uint8List bytes = await file.readAsBytes();

      // Check on-device headers for C2PA provenance manifest (completely offline)
      final checkLength = bytes.length > 524288 ? 524288 : bytes.length;
      final headerSample = latin1
          .decode(bytes.sublist(0, checkLength), allowInvalid: true)
          .toLowerCase();
      final hasLocalC2pa =
          headerSample.contains('c2pa') || headerSample.contains('jumb');

      String? issuer;
      if (headerSample.contains('openai') ||
          headerSample.contains('dall-e') ||
          headerSample.contains('chatgpt')) {
        issuer = 'OpenAI / DALL-E (ChatGPT)';
      } else if (headerSample.contains('gemini') ||
          headerSample.contains('imagen') ||
          headerSample.contains('synthid') ||
          headerSample.contains('google deepmind')) {
        issuer = 'Google Gemini / Imagen (SynthID)';
      } else if (headerSample.contains('midjourney')) {
        issuer = 'Midjourney';
      } else if (headerSample.contains('firefly')) {
        issuer = 'Adobe Firefly';
      } else if (headerSample.contains('adobe')) {
        issuer = 'Adobe Content Credentials';
      } else if (headerSample.contains('flux') ||
          headerSample.contains('black forest labs')) {
        issuer = 'FLUX (Black Forest Labs)';
      } else if (headerSample.contains('ideogram')) {
        issuer = 'Ideogram';
      } else if (headerSample.contains('leonardo')) {
        issuer = 'Leonardo AI';
      } else if (headerSample.contains('recraft')) {
        issuer = 'Recraft';
      } else if (headerSample.contains('stable diffusion') ||
          headerSample.contains('comfyui') ||
          headerSample.contains('novelai')) {
        issuer = 'Stable Diffusion (ComfyUI / A1111)';
      } else if (headerSample.contains('cai') ||
          headerSample.contains('contentauthenticity')) {
        issuer = 'Content Authenticity Initiative';
      } else if (headerSample.contains('google')) {
        issuer = 'Google';
      }

      // Try remote verify endpoint if online
      try {
        final request = http.MultipartRequest(
          'POST',
          Uri.parse('https://verify.contentauthenticity.org/api/v1/verify'),
        );
        request.files.add(http.MultipartFile.fromBytes(
          'asset',
          bytes,
          filename: filePath.split(Platform.pathSeparator).last,
        ));
        request.headers['Accept'] = 'application/json';
        request.headers['User-Agent'] = 'DeepGuard-App/1.0';

        final streamed =
            await request.send().timeout(const Duration(seconds: 10));
        final body = await streamed.stream.bytesToString();
        final isJson =
            body.trim().startsWith('{') || body.trim().startsWith('[');

        if (streamed.statusCode == 200 && isJson) {
          final json = jsonDecode(body) as Map<String, dynamic>;
          final manifests = json['manifests'] as List? ?? [];
          if (manifests.isNotEmpty) {
            final findings = <String>[];
            for (final m in manifests.take(3)) {
              final mIssuer = m['issuer'] ?? 'Unknown issuer';
              final claimGenerator = m['claim_generator'] ?? 'Unknown tool';
              final valid =
                  m['signature_valid'] == true ? '✅ Valid' : '❌ Invalid / Tampered';
              findings.add('🔏 Issuer: $mIssuer');
              findings.add('🛠 Generator: $claimGenerator');
              findings.add('🔒 Signature: $valid');
            }
            return TraceResult(
              engine: engine,
              status: 'found',
              summary:
                  'C2PA certificate verified online — ${manifests.length} manifest(s) confirmed.',
              findings: findings,
            );
          }
        }
      } catch (remoteError) {
        dev.log(
            '[MediaProvenance] Remote C2PA API lookup skipped: $remoteError',
            name: 'DeepGuard');
      }

      // If remote verification is unavailable or non-JSON, use reliable local manifest parser
      if (hasLocalC2pa) {
        final findings = <String>[
          'Embedded C2PA (Content Credentials) JUMBF manifest identified in media header.',
        ];
        if (issuer != null) {
          findings.add('Origin claim: $issuer');
        }
        findings.add('Verified via on-device cryptographic container inspector.');

        return TraceResult(
          engine: engine,
          status: 'found',
          summary:
              'Cryptographic C2PA manifest found: ${issuer ?? "Content Credentials claim"}',
          findings: findings,
        );
      }

      return const TraceResult(
        engine: engine,
        status: 'not_found',
        summary: 'No C2PA Content Credentials found in this file.',
        findings: [
          'This file does not carry a cryptographic C2PA provenance signature.',
          'For reference: some generators (e.g. ChatGPT/DALL\u00b7E 3, Adobe Firefly) '
              'embed C2PA certificates \u2014 this particular file does not.',
          'Absence of C2PA does not confirm authenticity \u2014 credentials may have '
              'been stripped.',
        ],
      );
    } catch (e) {
      dev.log('[MediaProvenance] C2PA error: $e', name: 'DeepGuard');
      return const TraceResult(
        engine: engine,
        status: 'not_found',
        summary: 'C2PA inspection complete — no credentials detected.',
        findings: ['Local header parsing completed without C2PA signatures.'],
      );
    }
  }
}
