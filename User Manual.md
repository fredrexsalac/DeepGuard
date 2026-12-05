# DeepGuard User Manual

**Version:** 1.3.0  
**Supported Platforms:** Android (8.0+) & iOS

---

## 1. Purpose of DeepGuard

**DeepGuard** helps everyday users, researchers, and reviewers check whether face-centric **images** and **videos** are **AUTHENTIC (Real)** or **MANIPULATED (A.I.)** directly on their mobile device. All deepfake detection runs **offline on-device** so your personal photos and videos stay private on your phone.

---

## 2. First Launch & Navigation Overview

When you open DeepGuard for the first time, a brief **3-slide Walkthrough** introduces media authenticity checks, framing & Grad-CAM explanations, and local privacy. You can replay this walkthrough anytime from the **About** tab.

DeepGuard uses a 4-tab bottom navigation bar:

1. **Home** — Quick shortcuts to upload an image or video, active profile summary, and your most recent saved analyses.
2. **Analyze** — Select media from your gallery or capture live photos/videos with your hardware camera, run pre-flight verification, and start analysis.
3. **About** — Overview of DeepGuard's on-device detection pipeline (`224×224` spatial input, `16`-frame video sampling), provenance notes, and responsible-use guidance.
4. **Settings** — Switch between **Light**, **Dark**, and **System Default** themes, edit your profile name/photo, review full analysis history, and export or restore `.zip` Evidence Archives.

---

## 3. Step-by-Step: Analyzing an Image or Video

### Step 1 — Choose or Capture Media
Open the **Analyze** tab (or tap **Upload Image** / **Upload Video** on **Home**) and choose one of four options:
- **Upload Image** — Pick an existing photo from your gallery (`JPG`, `JPEG`, `PNG`, `WEBP`, `BMP`, `GIF`, `HEIC`).
- **Upload Video** — Pick a video clip from your gallery (`MP4`, `MOV`, `AVI`).
- **Take Photo** — Capture a live photo using your device's hardware camera.
- **Record Video** — Record a video clip (up to 60 seconds) with your hardware camera.

### Step 2 — Pre-Analysis Verification Sheet
Before inference begins, DeepGuard runs **5 automatic checks**:
1. **File Exists** — Confirms the file is readable on your device.
2. **File Format** — Verifies a supported image or video extension.
3. **File Size** — Ensures the file does not exceed the **100 MB** limit.
4. **Quality Advisory** — Warns if an image (`< 20 KB`) or video (`< 500 KB`) is heavily compressed.
5. **Content Verification** — Checks file header magic bytes against the extension so renamed or corrupted files are caught early.

Check the authorization box and tap **Proceed to Analyze**, then confirm **Yes, Analyze**.

### Step 3 — Live Processing Checklist
DeepGuard displays real-time progress stages while running on a background worker:
- **Images (6 Stages):** Preparing image → Checking image quality → Detecting human & stylized faces → Extracting `224×224` RGB visual features → Evaluating authenticity → Preparing results.
- **Videos (9 Stages):** Preparing video → Decoding video → Extracting **16 uniformly spaced frames** (with live frame counter) → Filtering unsuitable frames → Detecting human faces → Extracting `224×224` spatial features → Analyzing temporal features (LSTM) → Evaluating authenticity → Preparing results.

You can tap the **Close (`×`)** button at any time to safely cancel an in-progress scan.

---

## 4. Understanding Your Analysis Result

### 4.1 Overall Verdicts & Scene Summaries

| Verdict / Badge | Meaning |
|---|---|
| **AUTHENTIC** (`All REAL`) | No AI manipulation patterns were detected across the evaluated human face(s). |
| **MANIPULATED** (`All A.I.`) | Patterns consistent with AI generation or facial manipulation were detected. |
| **MIXED** | Multiple human faces were detected in the same image and received **different** classifications (e.g., *Face 1 — REAL*, *Face 2 — A.I.*). |
| **INCONCLUSIVE** | The model score fell inside the undecided borderline band (`40%–60%`), so DeepGuard avoids forcing an unreliable REAL or A.I. label. Try a clearer, higher-resolution sample. |
| **UNSUPPORTED** (*Unsupported illustration*) | Anime, manga, manhwa, or cartoon facial artwork was detected. Because the neural classifier is trained and validated on photographic human faces, DeepGuard does not claim whether hand-drawn or stylized art is REAL or A.I. |
| **NO FACE DETECTED** | The image or video is valid, but no supported facial region was visible. |

### 4.2 Model Confidence vs. Benchmark Accuracy
- **Model Confidence** (the circular gauge) reflects the model's certainty **for this individual file only**.
- Scores below **70%** display a **Low Model Confidence** advisory recommending a clearer sample.
- Model Confidence is **not** overall dataset test accuracy.

### 4.3 Multi-Face Breakdown & Framing Overlay (Images)
- **Analyzed Media Preview:** Draws color-coded bounding boxes directly on your image (`F1 · REAL` in green, `F2 · A.I.` in red, `F3 · INCONCLUSIVE` in amber, `F4 · ILLUSTRATION` in purple).
- **Detected Faces Card:** Lists the total face count alongside each face's individual verdict and confidence percentage (up to 12 classified faces per image).
- *Note:* Framing boxes show **which facial regions were analyzed**—they do not pinpoint specific manipulated pixels.

### 4.4 Grad-CAM Visual Evidence
- **Images:** Shows a `64×64` thermal heatmap over the `224×224` analyzed face crop indicating which facial regions most influenced the model (`Low` blue → `High Focus` red). Use the **Heatmap On/Off** toggle or tap **View Grad-CAM Evidence** for a closer view.
- **Videos:** Displays the **Top 3 most influential frames** out of the **16 sampled frames** (`224×224`) along with each frame's importance score and heatmap overlay.

### 4.5 Origin & Digital Provenance
- Located below the visual evidence for valid results (automatically hidden when no face is detected).
- Reports embedded metadata tags when present:
  - **Generative AI signatures:** ChatGPT / DALL·E, Google Gemini / Imagen (SynthID), Grok / Aurora, Claude, Midjourney, Stable Diffusion, Adobe Firefly, FLUX, Runway, Kling AI, and C2PA `trainedAlgorithmicMedia`.
  - **Camera Hardware & Social Media:** Physical camera EXIF tags (Samsung, Apple, Google Pixel, Xiaomi, Infinix, Sony, Canon, etc.), screen captures, and social/editing pipelines.
- When connected to the internet, you can optionally run an in-app reverse trace to inspect external provenance.

---

## 5. Managing Profiles, History & Evidence Backups

Open the **Settings** tab to:

1. **Change Appearance:** Choose **System**, **Light**, or **Dark** mode. Your choice applies immediately and is saved across restarts.
2. **Customize Profile:** Tap your avatar to pick a profile photo or tap the edit icon next to your name to rename your profile.
3. **Review Saved History:**
   - Tap any history item to open an action sheet (**View Saved Result**, **Re-analyze Media**, or **Delete Record**), or swipe left to delete.
   - View your **Provenance Cross-Check Tally** when embedded metadata agrees or disagrees with a saved model verdict.
4. **Export & Restore Evidence Archives (`.zip`):**
   - Tap **Export Backup (.zip)** to bundle your profile history, metadata snapshots, and retained image/video evidence files into a portable DeepGuard archive.
   - Tap **Restore Backup** and select a previously exported `.zip` file to restore records and media previews without creating duplicates.

---

## 6. Troubleshooting & Error Messages

DeepGuard separates error types so valid files are never mislabeled as corrupted:

| Message | Cause & Recommended Action |
|---|---|
| **No Supported Face Detected** | The file is valid, but no visible face was found. Upload a clearer shot where the subject's face is unobstructed. |
| **Unsupported Illustration** | Stylized anime, manhwa, manga, or cartoon art was detected. Use a photographic human face for REAL/A.I. evaluation. |
| **Invalid or Corrupted Media** | The file is empty, truncated, or unreadable. Re-download or export the original file and try again. |
| **Unsupported File Type** | The file extension is not supported. Convert to `JPG`, `PNG`, `WEBP`, `MP4`, `MOV`, or `AVI`. |
| **File Size Exceeds 100 MB** | Trim the video clip to a shorter segment under `100 MB` before uploading. |
| **Hardware Camera Capturing Another Screen** | Direct camera selfies/portraits apply camera-capture safeguards, whereas pointing your camera at *another phone or monitor* playing AI media evaluates the displayed face directly so manipulated content on screens can still be flagged. |
