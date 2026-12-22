# DeepGuard

**Mobile Application for On-Device Image & Video Deepfake Detection**

DeepGuard (`v1.3.3`) is an offline-capable Flutter mobile application that evaluates the authenticity of face-centric images and videos directly on your device using TensorFlow Lite. All neural inference runs locally inside a dedicated background isolate—no media files are uploaded to external servers for classification.

---

## Key Features

- **On-Device Image & Video Detection** — Upload from gallery or capture directly with your device camera (`JPG`, `PNG`, `WEBP`, `BMP`, `GIF`, `HEIC`, `MP4`, `MOV`, `AVI` up to `100 MB`).
- **Multi-Face Detection & Binary Thesis Verdict** — Locates all visible human faces (using full-frame + overlapping multi-scale tiles and Non-Maximum Suppression), crops an aspect-preserving `1.6×` region of interest per face, and classifies each face independently at the `0.50` sigmoid threshold—reporting **`MANIPULATED`** if any face is `A.I.` and **`AUTHENTIC`** if all faces are `REAL` (while still showing every individual face below).
- **Stylized & Illustrated Face Pathway** — Separate pure-Dart LBP cascade detector (`lbpcascade_animeface.xml`, MIT License) identifies anime, manga, manhwa, and cartoon faces and reports them transparently as **Unsupported Illustration** rather than silently rejecting them or misapplying the human-face classifier.
- **224×224 Spatial & 16-Frame Video Pipeline** — Evaluates `224×224` RGB face crops for images and **16 uniformly sampled `224×224` RGB frames** across video clips.
- **On-Device Grad-CAM Visual Explainability** — Generates `64×64` spatial activation heatmaps (`efficientnetb0/top_activation`) for images and highlights the **Top 3 most influential frames** out of the 16 sampled video frames.
- **Origin & Digital Provenance Inspection** — Scans local EXIF, XMP, and C2PA Content Credentials headers for generative AI signatures (OpenAI DALL·E/GPT-4o, Google Gemini/Imagen/SynthID, xAI Grok/Aurora, Midjourney, Stable Diffusion, FLUX, Runway, Kling) and physical camera hardware tags, with optional online reverse-image lookup.
- **Local Profiles, Evidence Vault & ZIP Backup** — Multi-profile history with retained media evidence and one-tap `.zip` DeepGuard Evidence Archive export and restore.
- **WCAG 2.2 Level AA Accessibility** — Contrast-verified **Light**, **Dark**, and **System Default** themes, screen-reader semantics, minimum touch targets, landscape support, and up to `200%` text scaling.

---

## Detection Architecture & Model Specifications

```text
Media Input
  ├─ Image ──► Multi-Face + Tile Detection (ML Kit) & Stylized Cascade (LBP)
  │              └─ Per-Face 1.6× Square Crop ──► 224×224 RGB float32 [0, 255]
  │                   └─ EfficientNetB0 ──► Hybrid CNN–RNN ──► Parallel Fusion
  │                        ──► Neuro-Symbolic Reasoning ──► Per-Face & Scene Verdict
  │
  └─ Video ──► 16 Uniformly Sampled Frames ──► 16 × 224×224 RGB float32 [0, 255]
                 └─ EfficientNetB0 (Spatial) ──► LSTM / RNN (Temporal)
                      ──► Parallel Fusion ──► Neuro-Symbolic Reasoning ──► Verdict
```

### Bundled Models (`assets/models/` & `assets/detectors/`)

| Asset | Input Tensor | Output Tensor | Purpose |
|---|---|---|---|
| `deepguard_image_model.tflite` | `[1, 224, 224, 3]` `float32` | `[1, 1]` `float32` sigmoid | Spatial REAL (`0`) vs. A.I./Fake (`1`) per-face image classifier *(trained with batch size 64; 94% dataset benchmark accuracy)* |
| `deepguard_image_gradcam.tflite` | `[1, 224, 224, 3]` `float32` | `[64, 64]`, `[1, 1]` `float32` | On-device `64×64` spatial Grad-CAM heatmap |
| `deepguard_video_model.tflite` | `[1, 16, 224, 224, 3]` `float32` | `[1, 1]` `float32` sigmoid | 16-frame spatiotemporal video classifier *(84% dataset benchmark accuracy)* |
| `deepguard_video_gradcam.tflite` | `[1, 16, 224, 224, 3]` `float32` | `[16, 64, 64]`, `[1, 1]`, `[16]` | Per-frame `64×64` Grad-CAM heatmaps & frame-importance scores |
| `lbpcascade_animeface.xml` | Equalized grayscale integral image | Bounding boxes (`24×24` base) | Auxiliary stylized/anime face detector (MIT License, kept separate from classification) |

> **Preprocessing Contract:** Both classification models include `EfficientNetB0`'s internal `Rescaling(1/255)` layer and therefore require **raw `float32` RGB pixel values in `[0.0, 255.0]`** (no external `/ 255.0` division).

---

## Project Structure

```text
lib/
├── main.dart                     # App entry point, onboarding gate & 4-tab NavigationBar
├── models/                       # PredictionResult, AnalysisFraming, FaceFinding, GradCamEvidence, HistoryEntry
├── screens/                      # HomeScreen, UploadScreen, ProcessingScreen, ResultScreen, AboutScreen, ProfileScreen
├── services/                     # AIService, DeepGuardTFLiteService, InferenceIsolate, InferenceTensors,
│                                 # FaceCropService, StylizedFaceDetector, MediaProvenanceService, HistoryBackupService
├── theme/                        # WCAG 2.2 AA Light & Dark palettes (DeepGuardTheme)
└── widgets/                      # FramingEvidenceOverlay, GradCamHeatmapOverlay, ConfidenceGauge, UploadConfirmationSheet
```

---

## Getting Started

### Prerequisites

- **Flutter SDK** `3.35+` (Dart `^3.9.0`)
- **Android Studio / Android SDK** (`minSdk 26`, Android 8.0+) or **Xcode** (iOS)

### Installation & Run

```bash
git clone https://github.com/fredrexsalac/deepguard.git
cd deepguard
flutter pub get
flutter run
```

### Static Analysis & Tests

```bash
flutter analyze
flutter test
```

For end-user instructions on navigating the app, running image and video scans, interpreting multi-face and Grad-CAM results, and managing backups, see **[User Manual.md](User%20Manual.md)**.

---

## Responsible Use Disclaimer

DeepGuard provides AI-assisted media authenticity assessments and per-file **Model Confidence** based on its trained on-device detection models. Results should be interpreted alongside contextual evidence and should not be treated as sole legal or forensic proof, particularly on heavily compressed streams, stylized illustrations outside the human-face training domain, or novel generative architectures.
