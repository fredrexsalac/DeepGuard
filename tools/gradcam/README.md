# DeepGuard Grad-CAM Explainability

Standalone TensorFlow `GradientTape` Grad-CAM implementation for DeepGuard's trained Keras models, paired with Keras-vs-TFLite consistency verification.

## Models & Responsibilities

| Artifact | Purpose | Input Shape |
|---|---|---|
| `assets/models/best_spatial_model.keras` | Image Grad-CAM (`top_activation`) | `(1, 224, 224, 3)` `float32` `[0, 255]` |
| `assets/models/best_video_model.keras` | Video Grad-CAM (`time_distributed_efficientnet/top_activation` wrt final `neuro_symbolic_reasoning` score) | `(1, 16, 224, 224, 3)` `float32` `[0, 255]` |
| `assets/models/deepguard_image_model.tflite` | On-device image inference & parity check | `(1, 224, 224, 3)` `float32` `[0, 255]` |
| `assets/models/deepguard_video_model.tflite` | On-device video inference & parity check | `(1, 16, 224, 224, 3)` `float32` `[0, 255]` |

## Usage

```bash
# Run full validation (loads both models, verifies gradients, checks TFLite parity)
python tools/gradcam/gradcam_service.py --validate

# Explain an image (supports --target-class auto | REAL | A.I.)
python tools/gradcam/gradcam_service.py --image path/to/face.jpg --target-class auto

# Explain a video (16 frames + 4x4 contact sheet)
python tools/gradcam/gradcam_service.py --video path/to/clip.mp4 --target-class auto
```

## Outputs

- `outputs/gradcam/image/`: `original.png`, `heatmap_raw.png`, `heatmap.npy`, `overlay.png`, `metadata.json`
- `outputs/gradcam/video/`: `frames/frame_01..16_{original,heatmap,overlay}.png`, `heatmaps.npy`, `contact_sheet.png`, `metadata.json`
