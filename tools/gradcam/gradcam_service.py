"""DeepGuard genuine GradientTape Grad-CAM explainability & TFLite parity tool.

Uses the original trained Keras models (`best_spatial_model.keras` and
`best_video_model.keras`) for gradient-based Grad-CAM explanations while
preserving the existing TFLite models (`deepguard_image_model.tflite` and
`deepguard_video_model.tflite`) strictly for inference and parity verification.
"""

from __future__ import annotations

import argparse
import json
import os
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import cv2
import keras
import numpy as np
import tensorflow as tf
from PIL import Image, ImageDraw, ImageFont

# ---------------------------------------------------------------------------
# Constants & Paths
# ---------------------------------------------------------------------------

REPO_ROOT = Path(__file__).resolve().parents[2]
MODELS_DIR = REPO_ROOT / "assets" / "models"

SPATIAL_KERAS_PATH = MODELS_DIR / "best_spatial_model.keras"
VIDEO_KERAS_PATH = MODELS_DIR / "best_video_model.keras"
IMAGE_TFLITE_PATH = MODELS_DIR / "deepguard_image_model.tflite"
VIDEO_TFLITE_PATH = MODELS_DIR / "deepguard_video_model.tflite"

DEFAULT_IMAGE_OUT_DIR = REPO_ROOT / "outputs" / "gradcam" / "image"
DEFAULT_VIDEO_OUT_DIR = REPO_ROOT / "outputs" / "gradcam" / "video"

IMAGE_SIZE = (224, 224)
VIDEO_NUM_FRAMES = 16
CLASS_REAL = "REAL"
CLASS_AI = "A.I."
PARITY_TOLERANCE = 1e-2


class GradCamError(RuntimeError):
    """Raised when model loading, layer discovery, or Grad-CAM fails."""


# ---------------------------------------------------------------------------
# Custom Keras Layer for Video Model
# ---------------------------------------------------------------------------


@keras.saving.register_keras_serializable(package="DeepGuard")
class NeuroSymbolicFusion(keras.layers.Layer):
    """Neuro-symbolic reasoning layer from deepfake.ipynb Cell 19.

    Preserves the four trained weights (`spatial_threshold`,
    `temporal_threshold`, `neural_threshold`, `symbolic_weight`) from
    `best_video_model.keras`.
    """

    def __init__(self, steepness: float = 6.0, **kwargs: Any) -> None:
        super().__init__(**kwargs)
        self.steepness = float(steepness)

    def build(self, input_shape: Any) -> None:
        self.spatial_threshold = self.add_weight(
            name="spatial_threshold",
            shape=(1,),
            initializer=keras.initializers.Constant(0.5),
            trainable=True,
        )
        self.temporal_threshold = self.add_weight(
            name="temporal_threshold",
            shape=(1,),
            initializer=keras.initializers.Constant(0.5),
            trainable=True,
        )
        self.neural_threshold = self.add_weight(
            name="neural_threshold",
            shape=(1,),
            initializer=keras.initializers.Constant(0.5),
            trainable=True,
        )
        self.symbolic_weight = self.add_weight(
            name="symbolic_weight",
            shape=(1,),
            initializer=keras.initializers.Constant(0.5),
            trainable=True,
        )
        super().build(input_shape)

    def call(self, inputs: List[tf.Tensor]) -> tf.Tensor:
        spatial_prob, temporal_prob, neural_prob = inputs
        high_spatial = tf.nn.sigmoid(
            self.steepness * (spatial_prob - self.spatial_threshold)
        )
        high_temporal = tf.nn.sigmoid(
            self.steepness * (temporal_prob - self.temporal_threshold)
        )
        high_neural = tf.nn.sigmoid(
            self.steepness * (neural_prob - self.neural_threshold)
        )

        r1_ai = high_spatial * high_temporal
        r2_ai = high_spatial * (1.0 - high_temporal) * high_neural
        r3_ai = (1.0 - high_spatial) * high_temporal * high_neural
        r4_real = (1.0 - high_spatial) * (1.0 - high_temporal)
        r_residual = tf.maximum(0.0, 1.0 - (r1_ai + r2_ai + r3_ai + r4_real))

        symbolic_ai_prob = r1_ai + r2_ai + r3_ai + (r_residual * neural_prob)
        alpha = tf.nn.sigmoid(self.symbolic_weight)
        final_prob = alpha * symbolic_ai_prob + (1.0 - alpha) * neural_prob
        return tf.clip_by_value(final_prob, 1e-6, 1.0 - 1e-6)

    def get_config(self) -> Dict[str, Any]:
        cfg = super().get_config()
        cfg.update({"steepness": self.steepness})
        return cfg


# ---------------------------------------------------------------------------
# Data Classes
# ---------------------------------------------------------------------------


@dataclass
class ParityReport:
    model_type: str
    keras_path: str
    tflite_path: str
    keras_probability: Optional[float]
    tflite_probability: Optional[float]
    keras_class: Optional[str]
    tflite_class: Optional[str]
    probability_difference: Optional[float]
    classification_agreement: Optional[bool]
    tolerance: float
    within_tolerance: bool
    explains_tflite: bool
    error: Optional[str] = None


# ---------------------------------------------------------------------------
# Model Loading & Layer Discovery
# ---------------------------------------------------------------------------


def _ensure_file(path: Path, label: str) -> None:
    if not path.exists():
        raise FileNotFoundError(f"{label} not found at: {path}")


def load_spatial_keras_model(path: Path = SPATIAL_KERAS_PATH) -> keras.Model:
    _ensure_file(path, "Spatial Keras model")
    try:
        return tf.keras.models.load_model(str(path), compile=False)
    except Exception as exc:
        raise GradCamError(
            f"Failed to load spatial Keras model '{path}': {exc}"
        ) from exc


def load_video_keras_model(path: Path = VIDEO_KERAS_PATH) -> keras.Model:
    _ensure_file(path, "Video Keras model")
    try:
        return tf.keras.models.load_model(
            str(path),
            custom_objects={"NeuroSymbolicFusion": NeuroSymbolicFusion},
            compile=False,
        )
    except Exception as exc:
        raise GradCamError(
            f"Failed to load video Keras model '{path}': {exc}"
        ) from exc


def find_final_spatial_conv_layer(model: keras.Model) -> keras.layers.Layer:
    """Automatically identify the final 4D spatial feature-map layer."""
    for preferred in ("top_activation", "top_conv"):
        try:
            layer = model.get_layer(preferred)
            out_shape = getattr(layer.output, "shape", None)
            if out_shape is not None and len(out_shape) == 4:
                return layer
        except ValueError:
            pass

    for layer in reversed(model.layers):
        if isinstance(layer, (keras.layers.InputLayer, keras.layers.Dropout)):
            continue
        out_shape = getattr(getattr(layer, "output", None), "shape", None)
        if out_shape is not None and len(out_shape) == 4:
            h, w = out_shape[1], out_shape[2]
            if h is not None and w is not None and h > 1 and w > 1:
                return layer

    raise GradCamError(
        f"No 4D spatial convolutional/activation layer found in '{model.name}'."
    )


def find_video_cnn_branch(
    video_model: keras.Model,
) -> Tuple[keras.layers.TimeDistributed, keras.Model, keras.layers.Layer]:
    """Locate TimeDistributed CNN branch and its final spatial conv layer."""
    td_layer: Optional[keras.layers.TimeDistributed] = None
    for layer in video_model.layers:
        if isinstance(layer, keras.layers.TimeDistributed):
            td_layer = layer
            break
    if td_layer is None:
        raise GradCamError(
            "No TimeDistributed layer found in video Keras model."
        )
    inner_cnn = td_layer.layer
    if not isinstance(inner_cnn, keras.Model):
        raise GradCamError(
            f"TimeDistributed inner layer is {type(inner_cnn).__name__}, expected keras.Model."
        )
    conv_layer = find_final_spatial_conv_layer(inner_cnn)
    return td_layer, inner_cnn, conv_layer


# ---------------------------------------------------------------------------
# Preprocessing (RGB, 224x224, float32 in [0, 255] — NO /255)
# ---------------------------------------------------------------------------


def preprocess_image_file(image_path: Path) -> Tuple[np.ndarray, np.ndarray]:
    """Return `(uint8_rgb_224, float32_batch_1_224_224_3)` in `[0, 255]`."""
    _ensure_file(image_path, "Input image")
    try:
        with Image.open(image_path) as im:
            rgb = im.convert("RGB").resize(IMAGE_SIZE, Image.Resampling.BILINEAR)
            rgb_u8 = np.asarray(rgb, dtype=np.uint8)
    except Exception as exc:
        raise GradCamError(f"Invalid image '{image_path}': {exc}") from exc

    batch = rgb_u8.astype(np.float32)[np.newaxis, ...]
    return rgb_u8, batch


def preprocess_video_file(
    video_path: Path, num_frames: int = VIDEO_NUM_FRAMES
) -> Tuple[List[np.ndarray], np.ndarray]:
    """Uniformly sample `num_frames` RGB 224x224 frames in float32 `[0, 255]`."""
    _ensure_file(video_path, "Input video")
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise GradCamError(f"Could not open video '{video_path}'.")

    try:
        total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0)
        if total > 0:
            indices = np.linspace(0, total - 1, num_frames, dtype=int)
            frames_u8: List[np.ndarray] = []
            for idx in indices:
                cap.set(cv2.CAP_PROP_POS_FRAMES, int(idx))
                ok, bgr = cap.read()
                if not ok or bgr is None:
                    if frames_u8:
                        frames_u8.append(frames_u8[-1].copy())
                    continue
                rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
                rgb = cv2.resize(rgb, IMAGE_SIZE, interpolation=cv2.INTER_AREA)
                frames_u8.append(rgb.astype(np.uint8))
        else:
            raw: List[np.ndarray] = []
            while True:
                ok, bgr = cap.read()
                if not ok or bgr is None:
                    break
                rgb = cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)
                rgb = cv2.resize(rgb, IMAGE_SIZE, interpolation=cv2.INTER_AREA)
                raw.append(rgb.astype(np.uint8))
            if not raw:
                raise GradCamError(f"No readable frames in '{video_path}'.")
            sel = np.linspace(0, len(raw) - 1, num_frames, dtype=int)
            frames_u8 = [raw[i] for i in sel]
    finally:
        cap.release()

    if not frames_u8:
        raise GradCamError(f"Failed to decode any frames from '{video_path}'.")
    while len(frames_u8) < num_frames:
        frames_u8.append(frames_u8[-1].copy())
    frames_u8 = frames_u8[:num_frames]

    seq = np.stack(frames_u8, axis=0).astype(np.float32)[np.newaxis, ...]
    return frames_u8, seq


# ---------------------------------------------------------------------------
# Visualization Helpers
# ---------------------------------------------------------------------------


def _colorize_heatmap(heatmap_01: np.ndarray) -> np.ndarray:
    """Map `[0, 1]` 2D heatmap to RGB uint8 using JET colormap."""
    h_u8 = np.clip(heatmap_01 * 255.0, 0, 255).astype(np.uint8)
    bgr = cv2.applyColorMap(h_u8, cv2.COLORMAP_JET)
    return cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)


def create_overlay(
    rgb_u8: np.ndarray, heatmap_01: np.ndarray, alpha: float = 0.45
) -> Tuple[np.ndarray, np.ndarray]:
    """Return `(heatmap_rgb_u8, overlay_rgb_u8)` resized to `rgb_u8`."""
    h, w = rgb_u8.shape[:2]
    hm_resized = cv2.resize(
        heatmap_01.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR
    )
    hm_resized = np.clip(hm_resized, 0.0, 1.0)
    hm_rgb = _colorize_heatmap(hm_resized)
    overlay = (
        rgb_u8.astype(np.float32) * (1.0 - alpha)
        + hm_rgb.astype(np.float32) * alpha
    )
    return hm_rgb, np.clip(overlay, 0, 255).astype(np.uint8)


def _annotate_image(rgb_u8: np.ndarray, lines: List[str]) -> np.ndarray:
    im = Image.fromarray(rgb_u8)
    draw = ImageDraw.Draw(im)
    font = ImageFont.load_default()
    banner_h = 14 * len(lines) + 8
    draw.rectangle([(0, 0), (im.width, banner_h)], fill=(12, 18, 30))
    for i, line in enumerate(lines):
        draw.text((6, 4 + i * 14), line, fill=(240, 246, 255), font=font)
    return np.asarray(im, dtype=np.uint8)


def _select_target_score(p_ai: tf.Tensor, target_class: str) -> Tuple[tf.Tensor, str]:
    """Compute target score from sigmoid output (`REAL = 0`, `A.I. = 1`)."""
    prob_val = float(tf.reshape(p_ai, [-1])[0].numpy())
    predicted = CLASS_AI if prob_val >= 0.5 else CLASS_REAL

    norm = target_class.strip().upper()
    if norm in ("AUTO", "PREDICTED", ""):
        chosen = predicted
    elif norm in ("A.I.", "AI", "FAKE", "MANIPULATED", "1"):
        chosen = CLASS_AI
    elif norm in ("REAL", "AUTHENTIC", "0"):
        chosen = CLASS_REAL
    else:
        raise ValueError(
            f"Invalid target_class '{target_class}'. Use 'auto', 'REAL', or 'A.I.'."
        )

    score = p_ai[:, 0] if chosen == CLASS_AI else (1.0 - p_ai[:, 0])
    return score, chosen


# ---------------------------------------------------------------------------
# Image Grad-CAM
# ---------------------------------------------------------------------------


def compute_image_gradcam(
    model: keras.Model,
    image_batch: np.ndarray,
    target_class: str = "auto",
) -> Dict[str, Any]:
    """Compute genuine GradientTape Grad-CAM for `best_spatial_model.keras`."""
    if image_batch.shape != (1, 224, 224, 3) or image_batch.dtype != np.float32:
        raise ValueError(
            f"Expected float32 input shape (1, 224, 224, 3), got {image_batch.shape} ({image_batch.dtype})."
        )

    conv_layer = find_final_spatial_conv_layer(model)
    grad_model = keras.Model(
        inputs=model.inputs,
        outputs=[conv_layer.output, model.output],
    )

    x_tensor = tf.convert_to_tensor(image_batch, dtype=tf.float32)
    with tf.GradientTape() as tape:
        conv_out, preds = grad_model(x_tensor, training=False)
        tape.watch(conv_out)
        p_ai = float(preds[0, 0].numpy())
        predicted_class = CLASS_AI if p_ai >= 0.5 else CLASS_REAL

        norm = target_class.strip().upper()
        if norm in ("AUTO", "PREDICTED", ""):
            chosen = predicted_class
        elif norm in ("A.I.", "AI", "FAKE", "MANIPULATED", "1"):
            chosen = CLASS_AI
        elif norm in ("REAL", "AUTHENTIC", "0"):
            chosen = CLASS_REAL
        else:
            raise ValueError(f"Unsupported target_class '{target_class}'.")

        target_score = preds[:, 0] if chosen == CLASS_AI else (1.0 - preds[:, 0])

    grads = tape.gradient(target_score, conv_out)
    if grads is None:
        raise GradCamError("Gradients wrt spatial conv layer are None.")

    grads_np = grads.numpy()
    if not np.all(np.isfinite(grads_np)):
        raise GradCamError("Non-finite gradients encountered in image Grad-CAM.")

    weights = tf.reduce_mean(grads, axis=(1, 2))[0]
    cam = tf.reduce_sum(conv_out[0] * weights, axis=-1)
    cam = tf.nn.relu(cam).numpy().astype(np.float32)

    if not np.all(np.isfinite(cam)):
        raise GradCamError("Non-finite values in image Grad-CAM heatmap.")

    max_val = float(cam.max())
    if max_val > 0.0:
        cam = cam / max_val

    upsampled = cv2.resize(cam, IMAGE_SIZE, interpolation=cv2.INTER_LINEAR)
    upsampled = np.clip(upsampled, 0.0, 1.0).astype(np.float32)

    return {
        "conv_layer": conv_layer.name,
        "conv_shape": list(conv_out.shape),
        "predicted_class": predicted_class,
        "target_class": chosen,
        "probability_ai": p_ai,
        "probability_target": p_ai if chosen == CLASS_AI else (1.0 - p_ai),
        "heatmap_raw": cam,
        "heatmap": upsampled,
        "grad_max": float(np.max(np.abs(grads_np))),
    }


def save_image_gradcam_outputs(
    rgb_u8: np.ndarray,
    result: Dict[str, Any],
    out_dir: Path = DEFAULT_IMAGE_OUT_DIR,
    parity: Optional[ParityReport] = None,
) -> Dict[str, str]:
    out_dir.mkdir(parents=True, exist_ok=True)
    hm_rgb, overlay = create_overlay(rgb_u8, result["heatmap"])
    annotated_overlay = _annotate_image(
        overlay,
        [
            f"Pred: {result['predicted_class']} (P(AI)={result['probability_ai']:.4f})",
            f"Target: {result['target_class']} | Layer: {result['conv_layer']}",
        ],
    )

    orig_path = out_dir / "original.png"
    raw_hm_path = out_dir / "heatmap_raw.png"
    npy_path = out_dir / "heatmap.npy"
    overlay_path = out_dir / "overlay.png"
    meta_path = out_dir / "metadata.json"

    Image.fromarray(rgb_u8).save(orig_path)
    Image.fromarray(hm_rgb).save(raw_hm_path)
    np.save(npy_path, result["heatmap"])
    Image.fromarray(annotated_overlay).save(overlay_path)

    meta = {
        "predicted_class": result["predicted_class"],
        "target_class": result["target_class"],
        "probability_ai": result["probability_ai"],
        "probability_target": result["probability_target"],
        "conv_layer": result["conv_layer"],
        "conv_shape": result["conv_shape"],
        "heatmap_min": float(result["heatmap"].min()),
        "heatmap_max": float(result["heatmap"].max()),
        "grad_max": result["grad_max"],
        "parity": asdict(parity) if parity is not None else None,
    }
    meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")

    return {
        "original": str(orig_path),
        "heatmap_raw": str(raw_hm_path),
        "heatmap_npy": str(npy_path),
        "overlay": str(overlay_path),
        "metadata": str(meta_path),
    }


# ---------------------------------------------------------------------------
# Video Grad-CAM (Temporal CNN-RNN + NeuroSymbolicFusion)
# ---------------------------------------------------------------------------


def _build_video_gradcam_parts(video_model: keras.Model) -> Tuple[
    keras.Model,
    keras.Model,
    keras.Model,
    str,
]:
    """Split `best_video_model` at the inner TimeDistributed conv feature map.

    Returns `(conv_extractor, avg_pool_head, temporal_tail, conv_layer_name)` so
    `GradientTape` differentiates the final `neuro_symbolic_reasoning` output
    wrt the `(16, 7, 7, 1280)` spatial feature maps across all 16 frames.
    """
    _, inner_cnn, conv_layer = find_video_cnn_branch(video_model)
    conv_extractor = keras.Model(
        inputs=inner_cnn.inputs,
        outputs=conv_layer.output,
        name="video_frame_conv_extractor",
    )

    conv_in = keras.Input(shape=conv_layer.output.shape[1:], dtype=tf.float32)
    avg_pool_layer = inner_cnn.get_layer("avg_pool")
    avg_pool_head = keras.Model(
        inputs=conv_in,
        outputs=avg_pool_layer(conv_in),
        name="video_frame_avg_pool",
    )

    seq_in = keras.Input(shape=(VIDEO_NUM_FRAMES, 1280), dtype=tf.float32)
    p_pool = video_model.get_layer("parallel_spatial_pool")(seq_in)
    p_spatial = video_model.get_layer("parallel_spatial_branch")(p_pool)
    lstm_out = video_model.get_layer("lstm_temporal_modeling")(seq_in)
    concat = video_model.get_layer("parallel_feature_fusion")(
        [p_spatial, lstm_out]
    )
    proj = video_model.get_layer("parallel_fusion_projection")(concat)
    drop = video_model.get_layer("spatial_temporal_dropout")(
        proj, training=False
    )

    s_score = video_model.get_layer("spatial_artifact_score")(p_spatial)
    t_score = video_model.get_layer("temporal_anomaly_score")(lstm_out)
    f_score = video_model.get_layer("fused_neural_score")(drop)
    final_out = video_model.get_layer("neuro_symbolic_reasoning")(
        [s_score, t_score, f_score]
    )
    temporal_tail = keras.Model(
        inputs=seq_in, outputs=final_out, name="video_temporal_tail"
    )
    return conv_extractor, avg_pool_head, temporal_tail, conv_layer.name


def compute_video_gradcam(
    video_model: keras.Model,
    video_batch: np.ndarray,
    target_class: str = "auto",
) -> Dict[str, Any]:
    """Compute genuine per-frame Grad-CAM wrt final video classification score."""
    if (
        video_batch.shape != (1, VIDEO_NUM_FRAMES, 224, 224, 3)
        or video_batch.dtype != np.float32
    ):
        raise ValueError(
            f"Expected float32 input shape (1, {VIDEO_NUM_FRAMES}, 224, 224, 3), "
            f"got {video_batch.shape} ({video_batch.dtype})."
        )

    conv_extractor, avg_pool_head, temporal_tail, conv_name = (
        _build_video_gradcam_parts(video_model)
    )

    frames_tensor = tf.convert_to_tensor(video_batch[0], dtype=tf.float32)
    with tf.GradientTape() as tape:
        spatial_maps = conv_extractor(frames_tensor, training=False)  # (16,7,7,1280)
        tape.watch(spatial_maps)
        frame_embeddings = avg_pool_head(spatial_maps, training=False)  # (16,1280)
        preds = temporal_tail(
            tf.expand_dims(frame_embeddings, axis=0), training=False
        )
        p_ai = float(preds[0, 0].numpy())
        predicted_class = CLASS_AI if p_ai >= 0.5 else CLASS_REAL

        norm = target_class.strip().upper()
        if norm in ("AUTO", "PREDICTED", ""):
            chosen = predicted_class
        elif norm in ("A.I.", "AI", "FAKE", "MANIPULATED", "1"):
            chosen = CLASS_AI
        elif norm in ("REAL", "AUTHENTIC", "0"):
            chosen = CLASS_REAL
        else:
            raise ValueError(f"Unsupported target_class '{target_class}'.")

        target_score = preds[:, 0] if chosen == CLASS_AI else (1.0 - preds[:, 0])

    grads = tape.gradient(target_score, spatial_maps)
    if grads is None:
        raise GradCamError("Gradients wrt TimeDistributed spatial maps are None.")

    grads_np = grads.numpy()
    if not np.all(np.isfinite(grads_np)):
        raise GradCamError("Non-finite gradients encountered in video Grad-CAM.")

    weights = tf.reduce_mean(grads, axis=(1, 2))  # (16, 1280)
    cams = tf.reduce_sum(
        spatial_maps * tf.expand_dims(tf.expand_dims(weights, 1), 1), axis=-1
    )
    cams = tf.nn.relu(cams).numpy().astype(np.float32)  # (16, 7, 7)

    if not np.all(np.isfinite(cams)):
        raise GradCamError("Non-finite values in video Grad-CAM heatmaps.")

    upsampled_frames: List[np.ndarray] = []
    frame_importances: List[float] = []
    for f_idx in range(VIDEO_NUM_FRAMES):
        f_cam = cams[f_idx]
        frame_importances.append(float(np.mean(np.abs(grads_np[f_idx]))))
        f_max = float(f_cam.max())
        if f_max > 0.0:
            f_cam = f_cam / f_max
        up = cv2.resize(f_cam, IMAGE_SIZE, interpolation=cv2.INTER_LINEAR)
        upsampled_frames.append(np.clip(up, 0.0, 1.0).astype(np.float32))

    heatmaps = np.stack(upsampled_frames, axis=0)  # (16, 224, 224)
    return {
        "conv_layer": f"time_distributed_efficientnet/{conv_name}",
        "conv_shape": list(spatial_maps.shape),
        "predicted_class": predicted_class,
        "target_class": chosen,
        "probability_ai": p_ai,
        "probability_target": p_ai if chosen == CLASS_AI else (1.0 - p_ai),
        "heatmaps_raw": cams,
        "heatmaps": heatmaps,
        "frame_importances": frame_importances,
        "grad_max": float(np.max(np.abs(grads_np))),
    }


def save_video_gradcam_outputs(
    frames_u8: List[np.ndarray],
    result: Dict[str, Any],
    out_dir: Path = DEFAULT_VIDEO_OUT_DIR,
    parity: Optional[ParityReport] = None,
) -> Dict[str, Any]:
    out_dir.mkdir(parents=True, exist_ok=True)
    frames_dir = out_dir / "frames"
    frames_dir.mkdir(parents=True, exist_ok=True)

    overlay_tiles: List[np.ndarray] = []
    for idx, rgb_u8 in enumerate(frames_u8):
        hm_rgb, overlay = create_overlay(rgb_u8, result["heatmaps"][idx])
        annotated = _annotate_image(
            overlay,
            [
                f"F{idx+1:02d} {result['predicted_class']} ({result['probability_ai']:.3f})",
            ],
        )
        overlay_tiles.append(annotated)
        Image.fromarray(rgb_u8).save(frames_dir / f"frame_{idx+1:02d}_original.png")
        Image.fromarray(hm_rgb).save(frames_dir / f"frame_{idx+1:02d}_heatmap.png")
        Image.fromarray(annotated).save(frames_dir / f"frame_{idx+1:02d}_overlay.png")

    # Build 4x4 contact sheet
    cols, rows = 4, 4
    tile_h, tile_w = IMAGE_SIZE[1], IMAGE_SIZE[0]
    header_h = 36
    sheet = Image.new("RGB", (cols * tile_w, rows * tile_h + header_h), (12, 18, 30))
    draw = ImageDraw.Draw(sheet)
    draw.text(
        (10, 10),
        f"DeepGuard Video Grad-CAM | Pred: {result['predicted_class']} "
        f"(P(AI)={result['probability_ai']:.4f}) | Target: {result['target_class']} | {result['conv_layer']}",
        fill=(240, 246, 255),
        font=ImageFont.load_default(),
    )
    for idx, tile in enumerate(overlay_tiles):
        r, c = divmod(idx, cols)
        sheet.paste(Image.fromarray(tile), (c * tile_w, header_h + r * tile_h))

    sheet_path = out_dir / "contact_sheet.png"
    sheet.save(sheet_path)
    npy_path = out_dir / "heatmaps.npy"
    np.save(npy_path, result["heatmaps"])

    meta_path = out_dir / "metadata.json"
    meta = {
        "predicted_class": result["predicted_class"],
        "target_class": result["target_class"],
        "probability_ai": result["probability_ai"],
        "probability_target": result["probability_target"],
        "conv_layer": result["conv_layer"],
        "conv_shape": result["conv_shape"],
        "frame_importances": result["frame_importances"],
        "heatmap_min": float(result["heatmaps"].min()),
        "heatmap_max": float(result["heatmaps"].max()),
        "grad_max": result["grad_max"],
        "parity": asdict(parity) if parity is not None else None,
    }
    meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")

    return {
        "frames_dir": str(frames_dir),
        "contact_sheet": str(sheet_path),
        "heatmaps_npy": str(npy_path),
        "metadata": str(meta_path),
    }


# ---------------------------------------------------------------------------
# Keras vs TFLite Consistency Verification
# ---------------------------------------------------------------------------


def _run_tflite(tflite_path: Path, batch: np.ndarray) -> float:
    _ensure_file(tflite_path, "TFLite model")
    interpreter = tf.lite.Interpreter(model_path=str(tflite_path))
    interpreter.allocate_tensors()
    in_det = interpreter.get_input_details()[0]
    out_det = interpreter.get_output_details()[0]
    interpreter.set_tensor(in_det["index"], batch.astype(np.float32))
    interpreter.invoke()
    return float(interpreter.get_tensor(out_det["index"])[0, 0])


def compare_keras_and_tflite(
    model_type: str,
    keras_model: keras.Model,
    keras_path: Path,
    tflite_path: Path,
    batch: np.ndarray,
    tolerance: float = PARITY_TOLERANCE,
) -> ParityReport:
    try:
        k_prob = float(keras_model.predict(batch, verbose=0)[0, 0])
        t_prob = _run_tflite(tflite_path, batch)
        k_cls = CLASS_AI if k_prob >= 0.5 else CLASS_REAL
        t_cls = CLASS_AI if t_prob >= 0.5 else CLASS_REAL
        diff = abs(k_prob - t_prob)
        agree = k_cls == t_cls
        within = diff <= tolerance
        return ParityReport(
            model_type=model_type,
            keras_path=str(keras_path),
            tflite_path=str(tflite_path),
            keras_probability=k_prob,
            tflite_probability=t_prob,
            keras_class=k_cls,
            tflite_class=t_cls,
            probability_difference=diff,
            classification_agreement=agree,
            tolerance=tolerance,
            within_tolerance=within,
            explains_tflite=bool(agree and within),
        )
    except Exception as exc:
        return ParityReport(
            model_type=model_type,
            keras_path=str(keras_path),
            tflite_path=str(tflite_path),
            keras_probability=None,
            tflite_probability=None,
            keras_class=None,
            tflite_class=None,
            probability_difference=None,
            classification_agreement=None,
            tolerance=tolerance,
            within_tolerance=False,
            explains_tflite=False,
            error=f"{type(exc).__name__}: {exc}",
        )


# ---------------------------------------------------------------------------
# End-to-End Validation
# ---------------------------------------------------------------------------


def run_validation(
    image_path: Optional[Path] = None,
    video_path: Optional[Path] = None,
) -> Dict[str, Any]:
    """Validate model loading, Grad-CAM gradients, shapes, and TFLite parity."""
    rng = np.random.default_rng(42)

    spatial_model = load_spatial_keras_model()
    if image_path is not None:
        rgb_u8, img_batch = preprocess_image_file(image_path)
    else:
        rgb_u8 = rng.integers(0, 256, (224, 224, 3), dtype=np.uint8)
        img_batch = rgb_u8.astype(np.float32)[np.newaxis, ...]

    img_gc_ai = compute_image_gradcam(spatial_model, img_batch, target_class="A.I.")
    img_gc_real = compute_image_gradcam(spatial_model, img_batch, target_class="REAL")
    img_parity = compare_keras_and_tflite(
        "image",
        spatial_model,
        SPATIAL_KERAS_PATH,
        IMAGE_TFLITE_PATH,
        img_batch,
    )
    img_files = save_image_gradcam_outputs(
        rgb_u8, img_gc_ai, DEFAULT_IMAGE_OUT_DIR, parity=img_parity
    )

    video_model = load_video_keras_model()
    if video_path is not None:
        frames_u8, vid_batch = preprocess_video_file(video_path)
    else:
        frames_u8 = [
            rng.integers(0, 256, (224, 224, 3), dtype=np.uint8)
            for _ in range(VIDEO_NUM_FRAMES)
        ]
        vid_batch = np.stack(frames_u8, axis=0).astype(np.float32)[np.newaxis, ...]

    vid_gc = compute_video_gradcam(video_model, vid_batch, target_class="auto")
    vid_parity = compare_keras_and_tflite(
        "video",
        video_model,
        VIDEO_KERAS_PATH,
        VIDEO_TFLITE_PATH,
        vid_batch,
    )
    vid_files = save_video_gradcam_outputs(
        frames_u8, vid_gc, DEFAULT_VIDEO_OUT_DIR, parity=vid_parity
    )

    return {
        "image": {
            "conv_layer": img_gc_ai["conv_layer"],
            "predicted_class": img_gc_ai["predicted_class"],
            "probability_ai": img_gc_ai["probability_ai"],
            "ai_heatmap_max": float(img_gc_ai["heatmap"].max()),
            "real_heatmap_max": float(img_gc_real["heatmap"].max()),
            "grad_max": img_gc_ai["grad_max"],
            "parity": asdict(img_parity),
            "outputs": img_files,
        },
        "video": {
            "conv_layer": vid_gc["conv_layer"],
            "predicted_class": vid_gc["predicted_class"],
            "probability_ai": vid_gc["probability_ai"],
            "heatmaps_shape": list(vid_gc["heatmaps"].shape),
            "heatmap_max": float(vid_gc["heatmaps"].max()),
            "grad_max": vid_gc["grad_max"],
            "parity": asdict(vid_parity),
            "outputs": vid_files,
        },
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="DeepGuard Grad-CAM Service")
    parser.add_argument("--image", type=Path, help="Path to input image file")
    parser.add_argument("--video", type=Path, help="Path to input video file")
    parser.add_argument(
        "--target-class",
        default="auto",
        help="Target class to explain: auto, REAL, or A.I.",
    )
    parser.add_argument(
        "--validate",
        action="store_true",
        help="Run full Grad-CAM & Keras/TFLite parity validation.",
    )
    args = parser.parse_args()

    if args.validate or (args.image is None and args.video is None):
        report = run_validation(image_path=args.image, video_path=args.video)
        print(json.dumps(report, indent=2))
        return

    if args.image is not None:
        model = load_spatial_keras_model()
        rgb_u8, batch = preprocess_image_file(args.image)
        res = compute_image_gradcam(model, batch, target_class=args.target_class)
        parity = compare_keras_and_tflite(
            "image", model, SPATIAL_KERAS_PATH, IMAGE_TFLITE_PATH, batch
        )
        paths = save_image_gradcam_outputs(rgb_u8, res, parity=parity)
        print(json.dumps({"image_outputs": paths, "parity": asdict(parity)}, indent=2))

    if args.video is not None:
        model = load_video_keras_model()
        frames_u8, batch = preprocess_video_file(args.video)
        res = compute_video_gradcam(model, batch, target_class=args.target_class)
        parity = compare_keras_and_tflite(
            "video", model, VIDEO_KERAS_PATH, VIDEO_TFLITE_PATH, batch
        )
        paths = save_video_gradcam_outputs(frames_u8, res, parity=parity)
        print(json.dumps({"video_outputs": paths, "parity": asdict(parity)}, indent=2))


if __name__ == "__main__":
    main()
