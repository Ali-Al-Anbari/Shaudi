"""Unit tests verifying pipeline math, normalization, quantization, fold-in, and binary formats."""

from __future__ import annotations

import tempfile
from pathlib import Path

import numpy as np
from implicit.als import AlternatingLeastSquares
from implicit.nearest_neighbours import bm25_weight
from scipy import sparse

from rec_builder.normalize import normalize_tag, normalize_text
from rec_builder.package import read_tag_projector_bin, write_tag_projector_bin
from rec_builder.train_eval import exact_als_foldin, quantize_l2_int8


def test_unicode_normalization() -> None:
    assert normalize_text("Altın Gün") == normalize_text("Altin Gün")
    assert normalize_text("فيروز") == "فيروز"
    assert normalize_text("فَيْرُوز") == "فيروز"
    assert normalize_text("أحمد") == normalize_text("احمد")
    assert normalize_text("أم كلثوم") == normalize_text("ام كلثوم")
    assert normalize_text("Café Tacvba") == "cafe tacvba"
    assert normalize_text("宇多田ヒカル") == "宇多田ヒカル"
    assert normalize_tag("Dream-Pop") == "dream pop"
    assert normalize_tag("a") == ""


def test_exact_ondevice_bm25_parity() -> None:
    rng = np.random.default_rng(7)
    raw = sparse.random(120, 80, density=0.15, format="csr", random_state=7, dtype=np.float32)
    raw.data = 1.0 + np.log1p(rng.integers(1, 20, size=raw.nnz)).astype(np.float32)

    k1, b = 1.2, 0.75
    X_bm25 = bm25_weight(raw, K1=k1, B=b).tocsr().astype(np.float32)

    # Recompute strictly from per-artist df and two bundle scalars (N_users, avg_user_weight)
    n_users = float(raw.shape[0])
    item_df = np.diff(raw.tocsc().indptr).astype(np.float64)
    avg_len = float(np.ravel(raw.sum(axis=1)).mean())
    idf = (np.log(n_users) - np.log1p(item_df)).astype(np.float32)

    max_err = 0.0
    for u in range(raw.shape[0]):
        row_r = raw[u]
        if row_r.nnz == 0:
            continue
        r_vals = row_r.data
        len_norm = (1.0 - b) + b * (float(np.sum(r_vals)) / avg_len)
        c_local = r_vals * (k1 + 1.0) / (k1 * len_norm + r_vals) * idf[row_r.indices]
        c_ref = X_bm25[u].data
        max_err = max(max_err, float(np.max(np.abs(c_local - c_ref))))
    assert max_err < 1e-5, f"On-device BM25 mismatch: max_err={max_err}"


def test_exact_als_foldin_and_quantization_parity() -> None:
    rng = np.random.default_rng(13)
    raw = sparse.random(300, 150, density=0.12, format="csr", random_state=13, dtype=np.float32)
    raw.data = 1.0 + np.log1p(rng.integers(1, 30, size=raw.nnz)).astype(np.float32)
    X_bm25 = bm25_weight(raw, K1=1.2, B=0.75).tocsr().astype(np.float32)

    reg = 0.05
    als = AlternatingLeastSquares(factors=32, regularization=reg, iterations=15, random_state=42)
    als.fit(X_bm25, show_progress=False)
    Y_f32 = als.item_factors.astype(np.float32)
    YtY = Y_f32.astype(np.float64).T @ Y_f32.astype(np.float64)

    # Compare folded-in user vector against server als.user_factors
    cos_sims = []
    for u in range(50):
        row = X_bm25[u]
        if row.nnz == 0:
            continue
        u_fold = exact_als_foldin(Y_f32, YtY, row.indices, row.data, reg)
        u_srv = als.user_factors[u].astype(np.float32)
        c = float(np.dot(u_fold, u_srv) / (np.linalg.norm(u_fold) * np.linalg.norm(u_srv) + 1e-8))
        cos_sims.append(c)
    assert float(np.mean(cos_sims)) > 0.999, f"Fold-in cosine too low: {np.mean(cos_sims)}"

    # Quantization round-trip fidelity
    Y_i8, norms_f16, Y_deq = quantize_l2_int8(Y_f32)
    assert Y_i8.dtype == np.int8 and norms_f16.dtype == np.float16
    u_orig = Y_f32 / np.maximum(np.linalg.norm(Y_f32, axis=1, keepdims=True), 1e-8)
    u_deq = Y_deq / np.maximum(np.linalg.norm(Y_deq, axis=1, keepdims=True), 1e-8)
    mean_q_cos = float(np.mean(np.sum(u_orig * u_deq, axis=1)))
    assert mean_q_cos > 0.995, f"Quantized cosine too low: {mean_q_cos}"


def test_tag_projector_binary_roundtrip() -> None:
    rng = np.random.default_rng(99)
    idf = rng.uniform(1.0, 8.0, size=256).astype(np.float32)
    W = rng.normal(0.0, 0.1, size=(256, 64)).astype(np.float32)
    b = rng.normal(0.0, 0.05, size=64).astype(np.float32)
    tail_norm = 0.4321

    with tempfile.TemporaryDirectory() as tmp:
        p = Path(tmp) / "tag_projector.f32"
        write_tag_projector_bin(p, idf, W, b, tail_norm)
        idf2, W2, b2, tn2 = read_tag_projector_bin(p)
        assert np.allclose(idf, idf2, atol=0)
        assert np.allclose(W, W2, atol=0)
        assert np.allclose(b, b2, atol=0)
        assert abs(tail_norm - tn2) < 1e-6


if __name__ == "__main__":
    test_unicode_normalization()
    test_exact_ondevice_bm25_parity()
    test_exact_als_foldin_and_quantization_parity()
    test_tag_projector_binary_roundtrip()
    print("All pipeline math & format unit tests PASSED.")
