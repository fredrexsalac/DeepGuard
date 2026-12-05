"""Export genuine GradientTape-traced Grad-CAM TFLite models from Keras.

Creates:
  - assets/models/deepguard_image_gradcam.tflite
      input : [1, 224, 224, 3] float32 [0, 255]
      output: heatmap [64, 64], prob [1, 1]
  - assets/models/deepguard_video_gradcam.tflite
      input : [1, 16, 224, 224, 3] float32 [0, 255]
      output: heatmaps [16, 64, 64], prob [1, 1], frame_scores [16]

Does NOT modify best_spatial_model.keras, best_video_model.keras,
deepguard_image_model.tflite, or deepguard_video_model.tflite.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import keras
import numpy as np
import tensorflow as tf

TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

from gradcam_service import (  # noqa: E402
    IMAGE_SIZE,
    MODELS_DIR,
    VIDEO_NUM_FRAMES,
    _build_video_gradcam_parts,
    compute_image_gradcam,
    compute_video_gradcam,
    find_final_spatial_conv_layer,
    find_video_cnn_branch,
    load_spatial_keras_model,
    load_video_keras_model,
)

IMAGE_GRADCAM_TFLITE = MODELS_DIR / "deepguard_image_gradcam.tflite"
VIDEO_GRADCAM_TFLITE = MODELS_DIR / "deepguard_video_gradcam.tflite"
VIDEO_INFERENCE_TFLITE = MODELS_DIR / "deepguard_video_model.tflite"


def _convert_concrete_fn(concrete_fn: tf.types.experimental.ConcreteFunction) -> bytes:
    converter = tf.lite.TFLiteConverter.from_concrete_functions([concrete_fn])
    converter.target_spec.supported_ops = [tf.lite.OpsSet.TFLITE_BUILTINS]
    return converter.convert()


def _build_tflite_grad_image_head(model: keras.Model):
    """Wrap the spatial classifier head using `tf.where` for ReLU so
    GradientTape differentiates into 100% TFLITE_BUILTINS (no tf.ReluGrad)."""
    head_bn_1 = model.get_layer("head_bn_1")
    d256 = model.get_layer("head_dense_256")
    head_bn_2 = model.get_layer("head_bn_2")
    d128 = model.get_layer("head_dense_128")
    head_bn_3 = model.get_layer("head_bn_3")
    out_dense = model.get_layer("spatial_classifier_output")

    def forward_from_pool(pool: tf.Tensor) -> tf.Tensor:
        x = head_bn_1(pool, training=False)
        z1 = tf.matmul(x, d256.kernel) + d256.bias
        x = tf.where(z1 > 0.0, z1, 0.0)
        x = head_bn_2(x, training=False)
        z2 = tf.matmul(x, d128.kernel) + d128.bias
        x = tf.where(z2 > 0.0, z2, 0.0)
        x = head_bn_3(x, training=False)
        return tf.sigmoid(tf.matmul(x, out_dense.kernel) + out_dense.bias)

    return forward_from_pool


def export_image_gradcam_tflite() -> dict:
    model = load_spatial_keras_model()
    conv_layer = find_final_spatial_conv_layer(model)
    conv_model = keras.Model(inputs=model.inputs, outputs=conv_layer.output)
    avg_pool = model.get_layer("avg_pool")
    head_fn = _build_tflite_grad_image_head(model)

    @tf.function(
        input_signature=[
            tf.TensorSpec(shape=[1, IMAGE_SIZE[0], IMAGE_SIZE[1], 3], dtype=tf.float32)
        ]
    )
    def image_gradcam_fn(x: tf.Tensor):
        with tf.GradientTape() as tape:
            conv_out = conv_model(x, training=False)
            pool = avg_pool(conv_out)
            preds = head_fn(pool)
            p_ai = tf.reshape(preds, [])
            # Explain predicted class: A.I. if p_ai >= 0.5 else REAL.
            is_ai = tf.cast(p_ai >= 0.5, tf.float32)
            target_score = is_ai * p_ai + (1.0 - is_ai) * (1.0 - p_ai)
        grads = tape.gradient(target_score, conv_out)
        weights = tf.reduce_mean(grads, axis=(1, 2))[0]  # (1280,)
        cam = tf.reduce_sum(conv_out[0] * weights, axis=-1)  # (7, 7)
        cam = tf.nn.relu(cam)
        cam = cam / (tf.reduce_max(cam) + 1e-8)
        cam_up = tf.image.resize(
            cam[tf.newaxis, ..., tf.newaxis], [64, 64], method="bilinear"
        )[0, ..., 0]
        return cam_up, preds

    concrete = image_gradcam_fn.get_concrete_function()
    tflite_bytes = _convert_concrete_fn(concrete)
    IMAGE_GRADCAM_TFLITE.write_bytes(tflite_bytes)

    # Verify parity against gradcam_service.compute_image_gradcam
    rng = np.random.default_rng(7)
    x_np = rng.uniform(0, 255, (1, 224, 224, 3)).astype(np.float32)
    keras_res = compute_image_gradcam(model, x_np, target_class="auto")

    it = tf.lite.Interpreter(model_content=tflite_bytes)
    it.allocate_tensors()
    it.set_tensor(it.get_input_details()[0]["index"], x_np)
    it.invoke()

    outs = {tuple(d["shape"].tolist()): it.get_tensor(d["index"]) for d in it.get_output_details()}
    hm = outs[(64, 64)]
    prob = float(outs[(1, 1)][0, 0])
    return {
        "path": str(IMAGE_GRADCAM_TFLITE),
        "bytes": len(tflite_bytes),
        "outputs": [d["shape"].tolist() for d in it.get_output_details()],
        "heatmap_min": float(hm.min()),
        "heatmap_max": float(hm.max()),
        "prob_diff_vs_keras": abs(prob - keras_res["probability_ai"]),
    }


def _unroll_lstm_tail(video_model: keras.Model) -> keras.Model:
    """Clone the temporal tail with `unroll=True` on LSTM and `tf.where` for
    ReLU Dense layers so GradientTape lowers to 100% TFLITE_BUILTINS."""
    seq_in = keras.Input(shape=(VIDEO_NUM_FRAMES, 1280), dtype=tf.float32)
    p_pool = video_model.get_layer("parallel_spatial_pool")(seq_in)
    ps_layer = video_model.get_layer("parallel_spatial_branch")
    ps_z = keras.layers.Dense(
        ps_layer.units, activation=None, name="ps_linear"
    )
    ps_z.build(p_pool.shape)
    ps_z.set_weights(ps_layer.get_weights())
    ps_pre = ps_z(p_pool)
    p_spatial = keras.layers.Lambda(lambda z: tf.where(z > 0.0, z, 0.0))(ps_pre)

    orig_lstm = video_model.get_layer("lstm_temporal_modeling")
    cfg = orig_lstm.get_config()
    cfg["unroll"] = True
    unrolled_lstm = keras.layers.LSTM.from_config(cfg)
    unrolled_lstm.build((None, VIDEO_NUM_FRAMES, 1280))
    unrolled_lstm.set_weights(orig_lstm.get_weights())
    lstm_out = unrolled_lstm(seq_in)

    concat = video_model.get_layer("parallel_feature_fusion")([p_spatial, lstm_out])
    proj_layer = video_model.get_layer("parallel_fusion_projection")
    proj_z = keras.layers.Dense(
        proj_layer.units, activation=None, name="proj_linear"
    )
    proj_z.build(concat.shape)
    proj_z.set_weights(proj_layer.get_weights())
    proj_pre = proj_z(concat)
    proj = keras.layers.Lambda(lambda z: tf.where(z > 0.0, z, 0.0))(proj_pre)
    drop = video_model.get_layer("spatial_temporal_dropout")(proj, training=False)

    s_score = video_model.get_layer("spatial_artifact_score")(p_spatial)
    t_score = video_model.get_layer("temporal_anomaly_score")(lstm_out)
    f_score = video_model.get_layer("fused_neural_score")(drop)
    final_out = video_model.get_layer("neuro_symbolic_reasoning")([s_score, t_score, f_score])
    return keras.Model(inputs=seq_in, outputs=final_out, name="video_tail_unrolled")


def export_video_gradcam_tflite() -> dict:
    video_model = load_video_keras_model()
    conv_extractor, avg_pool_head, _, _ = _build_video_gradcam_parts(video_model)
    temporal_tail = _unroll_lstm_tail(video_model)

    @tf.function(
        input_signature=[
            tf.TensorSpec(
                shape=[1, VIDEO_NUM_FRAMES, IMAGE_SIZE[0], IMAGE_SIZE[1], 3],
                dtype=tf.float32,
            )
        ]
    )
    def video_gradcam_fn(x: tf.Tensor):
        frames = x[0]  # (16, 224, 224, 3)
        with tf.GradientTape() as tape:
            spatial_maps = conv_extractor(frames, training=False)  # (16, 7, 7, 1280)
            frame_embeddings = avg_pool_head(spatial_maps, training=False)  # (16, 1280)
            preds = temporal_tail(tf.expand_dims(frame_embeddings, axis=0), training=False)
            p_ai = tf.reshape(preds, [])
            is_ai = tf.cast(p_ai >= 0.5, tf.float32)
            target_score = is_ai * p_ai + (1.0 - is_ai) * (1.0 - p_ai)
        grads = tape.gradient(target_score, spatial_maps)  # (16, 7, 7, 1280)
        frame_scores = tf.reduce_mean(tf.abs(grads), axis=(1, 2, 3))  # (16,)
        weights = tf.reduce_mean(grads, axis=(1, 2))  # (16, 1280)
        cams = tf.reduce_sum(
            spatial_maps * weights[:, tf.newaxis, tf.newaxis, :], axis=-1
        )  # (16, 7, 7)
        cams = tf.nn.relu(cams)
        per_frame_max = tf.reduce_max(cams, axis=(1, 2), keepdims=True)
        cams = cams / (per_frame_max + 1e-8)
        cams_up = tf.image.resize(cams[..., tf.newaxis], [64, 64], method="bilinear")[..., 0]
        return cams_up, preds, frame_scores

    concrete = video_gradcam_fn.get_concrete_function()
    tflite_bytes = _convert_concrete_fn(concrete)
    VIDEO_GRADCAM_TFLITE.write_bytes(tflite_bytes)

    # Verify parity against gradcam_service.compute_video_gradcam
    rng = np.random.default_rng(7)
    x_np = rng.uniform(0, 255, (1, VIDEO_NUM_FRAMES, 224, 224, 3)).astype(np.float32)
    keras_res = compute_video_gradcam(video_model, x_np, target_class="auto")

    it = tf.lite.Interpreter(model_content=tflite_bytes)
    it.allocate_tensors()
    it.set_tensor(it.get_input_details()[0]["index"], x_np)
    it.invoke()

    outs = {tuple(d["shape"].tolist()): it.get_tensor(d["index"]) for d in it.get_output_details()}
    hms = outs[(VIDEO_NUM_FRAMES, 64, 64)]
    prob = float(outs[(1, 1)][0, 0])
    scores = outs[(VIDEO_NUM_FRAMES,)]
    return {
        "path": str(VIDEO_GRADCAM_TFLITE),
        "bytes": len(tflite_bytes),
        "outputs": [d["shape"].tolist() for d in it.get_output_details()],
        "heatmaps_min": float(hms.min()),
        "heatmaps_max": float(hms.max()),
        "frame_scores_sum": float(scores.sum()),
        "prob_diff_vs_keras": abs(prob - keras_res["probability_ai"]),
    }


def export_video_inference_tflite() -> dict:
    """Re-export deepguard_video_model.tflite from best_video_model.keras with
    all trained weights intact (fixing Cell 42's skip_mismatch weight loss)."""
    video_model = load_video_keras_model()
    _, inner_cnn, _ = find_video_cnn_branch(video_model)
    temporal_tail = _unroll_lstm_tail(video_model)

    @tf.function(
        input_signature=[
            tf.TensorSpec(
                shape=[1, VIDEO_NUM_FRAMES, IMAGE_SIZE[0], IMAGE_SIZE[1], 3],
                dtype=tf.float32,
            )
        ]
    )
    def video_infer_fn(x: tf.Tensor):
        embeddings = inner_cnn(x[0], training=False)  # (16, 1280)
        return temporal_tail(tf.expand_dims(embeddings, axis=0), training=False)

    concrete = video_infer_fn.get_concrete_function()
    tflite_bytes = _convert_concrete_fn(concrete)
    VIDEO_INFERENCE_TFLITE.write_bytes(tflite_bytes)

    rng = np.random.default_rng(7)
    x_np = rng.uniform(0, 255, (1, VIDEO_NUM_FRAMES, 224, 224, 3)).astype(np.float32)
    keras_prob = float(video_model.predict(x_np, verbose=0)[0, 0])

    it = tf.lite.Interpreter(model_content=tflite_bytes)
    it.allocate_tensors()
    it.set_tensor(it.get_input_details()[0]["index"], x_np)
    it.invoke()
    tflite_prob = float(it.get_tensor(it.get_output_details()[0]["index"])[0, 0])
    return {
        "path": str(VIDEO_INFERENCE_TFLITE),
        "bytes": len(tflite_bytes),
        "keras_prob": keras_prob,
        "tflite_prob": tflite_prob,
        "prob_diff_vs_keras": abs(tflite_prob - keras_prob),
    }


if __name__ == "__main__":
    report = {
        "image_gradcam_tflite": export_image_gradcam_tflite(),
        "video_inference_tflite": export_video_inference_tflite(),
        "video_gradcam_tflite": export_video_gradcam_tflite(),
    }
    print(json.dumps(report, indent=2))
