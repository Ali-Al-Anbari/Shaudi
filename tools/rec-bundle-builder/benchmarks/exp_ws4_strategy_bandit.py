#!/usr/bin/env python3
"""
Workstream 4: Strategy-Level Personalization Benchmark
Compares Static Defaults vs. Lightweight EWMA Adaptive Heuristics vs.
Strategy-Level Contextual Bandits (Beta-Thompson Sampling & 6-Arm Contextual LinUCB)
across realistic single-user Radio volumes (35 sessions x 10 tracks = 350 tracks) under:
  Regime 1: Stable user preferring Discovery/Wide variety
  Regime 2: Non-stationary user shifting moods (Same Vibe -> Discovery -> Personal Familiar)
  Regime 3: Context-dependent user (Weekday Focus = Tight/Seed-Heavy vs Weekend = Wide/Discovery)
"""
import json, math
from pathlib import Path
import numpy as np

ROOT = Path("/Users/alialanbari/Developer/Shaudi-recsys-training/tools/rec-bundle-builder")
OUT = ROOT / "results/ws4_strategy_personalization.json"

# 6 discrete Radio strategy arms: (name, seed_focus, discovery, variety_lambda)
ARMS = [
    ("tight_familiar",   0.85, 0.20, 0.85),
    ("tight_discover",   0.85, 0.80, 0.82),
    ("balanced",         0.70, 0.50, 0.72),
    ("wide_discover",    0.55, 0.85, 0.58),
    ("taste_familiar",   0.35, 0.25, 0.75),
    ("taste_discover",   0.35, 0.75, 0.62),
]


def simulate_arm_reward(arm_idx: int, true_pref: tuple[float, float, float], rng: np.random.Generator, noise_p: float = 0.18):
    _, s_a, d_a, v_a = ARMS[arm_idx]
    s_t, d_t, v_t = true_pref
    dist = math.sqrt((s_a - s_t) ** 2 + (d_a - d_t) ** 2 + (v_a - v_t) ** 2)
    p_complete = max(0.18, min(0.84, 0.82 - 0.55 * dist))
    if rng.random() < noise_p:
        p_complete = 0.50
    completed = 1.0 if rng.random() < p_complete else 0.0
    return completed, p_complete


def optimal_p(true_pref):
    best = 0.0
    for i in range(len(ARMS)):
        _, s_a, d_a, v_a = ARMS[i]
        dist = math.sqrt((s_a - true_pref[0]) ** 2 + (d_a - true_pref[1]) ** 2 + (v_a - true_pref[2]) ** 2)
        best = max(best, max(0.18, min(0.84, 0.82 - 0.55 * dist)))
    return best


def eval_policy(policy_name: str, regime: str, n_trials: int = 50, n_sessions: int = 35, tracks_per_sess: int = 10):
    regrets = []
    completion_rates = []
    recovery_regrets = []
    arm_switches = []

    for trial in range(n_trials):
        rng = np.random.default_rng(1000 + trial)
        ew_s, ew_d, ew_v = 0.70, 0.50, 0.72
        ew_explore_dir = 1.0
        ts_a = np.ones(len(ARMS), dtype=np.float64) * 2.0
        ts_b = np.ones(len(ARMS), dtype=np.float64) * 2.0
        d_ctx = 4
        A = [np.eye(d_ctx, dtype=np.float64) * 2.0 for _ in ARMS]
        b = [np.zeros(d_ctx, dtype=np.float64) for _ in ARMS]

        tot_regret = 0.0
        tot_comp = 0.0
        tot_steps = 0
        shift_regret = 0.0
        shift_steps = 0
        switches = 0
        prev_arm = 2

        for sess in range(n_sessions):
            is_weekend = 1.0 if (sess % 7) in (5, 6) else 0.0
            seed_nov = float(rng.uniform(0.1, 0.9))

            if regime == "stable_explorer":
                true_pref = (0.55, 0.85, 0.60)
            elif regime == "regime_shift":
                if sess < 12:
                    true_pref = (0.85, 0.22, 0.84)
                elif sess < 24:
                    true_pref = (0.50, 0.85, 0.58)
                else:
                    true_pref = (0.35, 0.30, 0.74)
            else:
                true_pref = (0.50, 0.85, 0.58) if is_weekend > 0.5 else (0.85, 0.22, 0.84)

            opt = optimal_p(true_pref)
            sess_skips = 0

            for step in range(tracks_per_sess):
                ctx = np.array([1.0, is_weekend, step / tracks_per_sess, seed_nov], dtype=np.float64)

                if policy_name == "static_balanced":
                    arm = 2
                elif policy_name == "ewma_heuristic":
                    arm = min(
                        range(len(ARMS)),
                        key=lambda i: (ARMS[i][1] - ew_s) ** 2 + (ARMS[i][2] - ew_d) ** 2 + (ARMS[i][3] - ew_v) ** 2,
                    )
                elif policy_name == "thompson_6arm":
                    samples = [rng.beta(ts_a[i], ts_b[i]) for i in range(len(ARMS))]
                    arm = int(np.argmax(samples))
                elif policy_name == "contextual_linucb_6arm":
                    best_u = -1e9
                    arm = 2
                    for i in range(len(ARMS)):
                        Ainv = np.linalg.inv(A[i])
                        theta = Ainv @ b[i]
                        ucb = float(theta @ ctx + 0.55 * math.sqrt(max(0.0, float(ctx @ Ainv @ ctx))))
                        if ucb > best_u:
                            best_u = ucb
                            arm = i

                if arm != prev_arm:
                    switches += 1
                    prev_arm = arm

                r, p_true = simulate_arm_reward(arm, true_pref, rng)
                reg = max(0.0, opt - p_true)
                tot_regret += reg
                tot_comp += r
                tot_steps += 1
                if regime == "regime_shift" and (12 <= sess < 17 or 24 <= sess < 29):
                    shift_regret += reg
                    shift_steps += 1

                if policy_name == "ewma_heuristic":
                    if r < 0.5:
                        sess_skips += 1
                        step_sz = 0.08 if sess_skips >= 2 else 0.03
                        ew_d = float(np.clip(ew_d + ew_explore_dir * step_sz, 0.15, 0.90))
                        ew_v = float(np.clip(ew_v - ew_explore_dir * step_sz * 0.6, 0.55, 0.88))
                        if sess_skips >= 3:
                            ew_explore_dir *= -1.0
                            sess_skips = 0
                    else:
                        sess_skips = 0
                        _, sa, da, va = ARMS[arm]
                        ew_s = 0.95 * ew_s + 0.05 * sa
                        ew_d = 0.95 * ew_d + 0.05 * da
                        ew_v = 0.95 * ew_v + 0.05 * va
                elif policy_name == "thompson_6arm":
                    ts_a = 1.0 + 0.96 * (ts_a - 1.0)
                    ts_b = 1.0 + 0.96 * (ts_b - 1.0)
                    ts_a[arm] += r
                    ts_b[arm] += (1.0 - r)
                elif policy_name == "contextual_linucb_6arm":
                    for i in range(len(ARMS)):
                        A[i] = 0.985 * A[i] + (1.0 - 0.985) * np.eye(d_ctx) * 2.0
                        b[i] = 0.985 * b[i]
                    A[arm] += np.outer(ctx, ctx)
                    b[arm] += r * ctx

        regrets.append(tot_regret / tot_steps)
        completion_rates.append(tot_comp / tot_steps)
        arm_switches.append(switches / tot_steps)
        if shift_steps > 0:
            recovery_regrets.append(shift_regret / shift_steps)

    return {
        "mean_regret": round(float(np.mean(regrets)), 4),
        "std_regret": round(float(np.std(regrets)), 4),
        "mean_completion_rate": round(float(np.mean(completion_rates)), 4),
        "arm_switch_rate": round(float(np.mean(arm_switches)), 3),
        "post_shift_mean_regret": round(float(np.mean(recovery_regrets)), 4) if recovery_regrets else None,
    }


def main():
    regimes = ["stable_explorer", "regime_shift", "context_dependent"]
    policies = ["static_balanced", "ewma_heuristic", "thompson_6arm", "contextual_linucb_6arm"]
    out = {}
    for reg in regimes:
        out[reg] = {}
        print(f"\n=== REGIME: {reg} ===", flush=True)
        for pol in policies:
            res = eval_policy(pol, reg)
            out[reg][pol] = res
            print(
                f"  {pol:24s}: regret={res['mean_regret']:.4f} (+/-{res['std_regret']:.4f}), "
                f"comp={res['mean_completion_rate']:.4f}, switch={res['arm_switch_rate']:.3f}, "
                f"shift_regret={res['post_shift_mean_regret']}",
                flush=True,
            )
    OUT.write_text(json.dumps(out, indent=2) + "\n")
    print(f"\nSaved -> {OUT}", flush=True)


if __name__ == "__main__":
    main()
