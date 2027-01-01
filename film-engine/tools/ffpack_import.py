#!/usr/bin/env python3
"""
Offline AssetPack importer (`ffpack-import`) for the Modular Film Simulation Engine.

Imports open published JSON film stock profiles (all spectral kinds: separatedBase,
samples, measured, color, monochrome; sampled + analytic + secondary H&D curves; all
push/pull development conditions; negative, reversal slide, instant reflection, and
monochrome B&W stocks) plus published cinema release transmission print stocks and
measured RA-4 / positive Cibachrome reflection papers (or self-contained synthetic
fallback profiles when invoked with --synthetic), emits a canonical FlatBuffers JSON
matching `schemas/film_assets.fbs`, and compiles it via `flatc --binary` into a
zero-copy mmap-ready `.ffpack` binary (`file_identifier "FFPK"`).
"""

# Keeps annotations such as `Path | None` unevaluated, so the importer also runs on the
# Python 3.9 that Xcode's command line tools provide.
from __future__ import annotations

import argparse
import json
import math
import re
import subprocess
import tempfile
from pathlib import Path

kSpectralBands = 81
kWavelengths = [380.0 + 5.0 * i for i in range(kSpectralBands)]
kLn10 = math.log(10.0)
kLayerNames = ["Red", "Green", "Blue"]

# Exact CIE 1931 2-deg yBar on 380..780 nm (5 nm) for self-contained illuminant Y-normalization
kCieY = [
    3.90000000e-05, 6.40000000e-05, 1.20000000e-04, 2.17000000e-04, 3.96000000e-04, 6.40000000e-04,
    1.21000000e-03, 2.18000000e-03, 4.00000000e-03, 7.30000000e-03, 1.16000000e-02, 1.68400000e-02,
    2.30000000e-02, 2.98000000e-02, 3.80000000e-02, 4.80000000e-02, 6.00000000e-02, 7.39000000e-02,
    9.09800000e-02, 1.12600000e-01, 1.39020000e-01, 1.69300000e-01, 2.08020000e-01, 2.58600000e-01,
    3.23000000e-01, 4.07300000e-01, 5.03000000e-01, 6.08200000e-01, 7.10000000e-01, 7.93200000e-01,
    8.62000000e-01, 9.14850100e-01, 9.54000000e-01, 9.80300000e-01, 9.94950100e-01, 1.00000000e+00,
    9.95000000e-01, 9.78600000e-01, 9.52000000e-01, 9.15400000e-01, 8.70000000e-01, 8.16300000e-01,
    7.57000000e-01, 6.94900000e-01, 6.31000000e-01, 5.66800000e-01, 5.03000000e-01, 4.41200000e-01,
    3.81000000e-01, 3.21000000e-01, 2.65000000e-01, 2.17000000e-01, 1.75000000e-01, 1.38200000e-01,
    1.07000000e-01, 8.16000000e-02, 6.10000000e-02, 4.45800000e-02, 3.20000000e-02, 2.32000000e-02,
    1.70000000e-02, 1.19200000e-02, 8.21000000e-03, 5.72300000e-03, 4.10200000e-03, 2.92900000e-03,
    2.09100000e-03, 1.48400000e-03, 1.04700000e-03, 7.40000000e-04, 5.20000000e-04, 3.61100000e-04,
    2.49200000e-04, 1.71900000e-04, 1.20000000e-04, 8.48000000e-05, 6.00000000e-05, 4.24000000e-05,
    3.00000000e-05, 2.12000000e-05, 1.49900000e-05,
]

# Standard CIE D65 on 380..780 nm (5 nm) for sensitivity normalization
kD65 = [
    49.9755, 52.3118, 54.6482, 68.7015, 82.7549, 87.1204, 91.486, 92.4589,
    93.4318, 90.057, 86.6823, 95.7736, 104.865, 110.936, 117.008, 117.41,
    117.812, 116.336, 114.861, 115.392, 115.923, 112.367, 108.811, 109.082,
    109.354, 108.578, 107.802, 106.296, 104.79, 106.239, 107.689, 106.047,
    104.405, 104.225, 104.046, 102.023, 100.0, 98.1671, 96.3342, 96.0611,
    95.788, 92.2368, 88.6856, 89.3459, 90.0062, 89.8026, 89.5991, 88.6489,
    87.6987, 85.4936, 83.2886, 83.4939, 83.6992, 81.863, 80.0268, 80.1207,
    80.2146, 81.2462, 82.2778, 80.281, 78.2842, 74.0027, 69.7213, 70.6652,
    71.6091, 72.979, 74.349, 67.9765, 61.604, 65.7448, 69.8856, 72.4863,
    75.087, 69.3398, 63.5927, 55.0054, 46.4182, 56.6118, 66.8054, 65.0941,
    63.3828,
]

# Standard film gauge dimensions (width_mm, height_mm, base_thickness_um, refractive_index)
kGaugePresets = {
    "8mm":          (4.88,  3.68,  135.0, 1.49),
    "super8":       (5.79,  4.01,  135.0, 1.49),
    "16mm":         (12.50, 7.40,  135.0, 1.49),
    "standard16":   (10.26, 7.49,  135.0, 1.49),
    "academy35":    (21.95, 16.00, 127.0, 1.50),
    "super35":      (24.89, 18.66, 127.0, 1.50),
    "65mm":         (52.48, 23.01, 127.0, 1.50),
    "35mm":         (36.00, 24.00, 125.0, 1.50),
    "120":          (56.00, 56.00, 100.0, 1.49),
    "4x5":          (120.0, 95.0,  190.0, 1.65),
    "instaxmini":   (62.00, 46.00, 100.0, 1.65),
    "instaxsquare": (62.00, 62.00, 100.0, 1.65),
    "instaxwide":   (99.00, 62.00, 100.0, 1.65),
}

# Explicit ISO lookup for stocks whose id does not contain a plain ISO number
kKnownStockISO = {
    "aerocolor2460": 125.0,
    "aerochrome1443": 400.0,
    "doublex5222": 250.0,
    "hie": 80.0,
    "infraredcolor": 400.0,
    "instaxmini": 800.0,
    "instaxwide": 800.0,
    "lomochromemetropolis": 200.0,
    "lomochromepurple": 400.0,
    "lomochrometurquoise": 200.0,
}

# Family-matched two-scale fine emulsion MTF fallbacks (primary sigma mm, secondary sigma mm, primary share)
# for catalog stocks whose JSON still carries legacy placeholder emulsionDiffusionMM and no fitted secondary scale.
# Only applied when emulsionDiffusionSecondaryMM is absent/empty so explicit datasheet fits always win.
kUnfittedCatalogMtf = {
    "gold200":              ([0.0098, 0.0072, 0.0086],   [0.0036, 0.0025, 0.0027],   [0.60, 0.62, 0.45]),
    "fuji200":              ([0.0098, 0.0072, 0.0086],   [0.0036, 0.0025, 0.0027],   [0.60, 0.62, 0.45]),
    "ultramax400":          ([0.0110, 0.0082, 0.0095],   [0.0040, 0.0028, 0.0030],   [0.62, 0.64, 0.48]),
    "fuji400":              ([0.0110, 0.0082, 0.0095],   [0.0040, 0.0028, 0.0030],   [0.62, 0.64, 0.48]),
    "kodacolor100":         ([0.0084, 0.0064, 0.0076],   [0.0030, 0.0022, 0.0024],   [0.55, 0.58, 0.42]),
    "lomocolor100":         ([0.0084, 0.0064, 0.0076],   [0.0030, 0.0022, 0.0024],   [0.55, 0.58, 0.42]),
    "cinestill400d":        ([0.010079, 0.008876, 0.011221], [0.003239, 0.002223, 0.002854], [0.637524, 0.540802, 0.340064]),
    "phoenix200":           ([0.0135, 0.0110, 0.0115],   [0.0048, 0.0038, 0.0040],   [0.65, 0.65, 0.55]),
    "lomochromemetropolis": ([0.0095, 0.0075, 0.0085],   [0.0034, 0.0025, 0.0027],   [0.58, 0.60, 0.46]),
    "lomochromepurple":     ([0.0095, 0.0075, 0.0085],   [0.0034, 0.0025, 0.0027],   [0.58, 0.60, 0.46]),
    "lomochrometurquoise":  ([0.0095, 0.0075, 0.0085],   [0.0034, 0.0025, 0.0027],   [0.58, 0.60, 0.46]),
    "aerocolor2460":        ([0.0070, 0.0055, 0.0065],   [0.0022, 0.0018, 0.0020],   [0.55, 0.45, 0.40]),
    "hp5plus400":           ([0.0076, 0.0076, 0.0076],   [0.0028, 0.0028, 0.0028],   [0.52, 0.52, 0.52]),
    "delta3200":            ([0.0125, 0.0125, 0.0125],   [0.0045, 0.0045, 0.0045],   [0.62, 0.62, 0.62]),
    "fp4plus125":           ([0.0052, 0.0052, 0.0052],   [0.0020, 0.0020, 0.0020],   [0.48, 0.48, 0.48]),
    "delta400":             ([0.0062, 0.0062, 0.0062],   [0.0024, 0.0024, 0.0024],   [0.45, 0.45, 0.45]),
    "panfplus50":           ([0.0042, 0.0042, 0.0042],   [0.0017, 0.0017, 0.0017],   [0.40, 0.40, 0.40]),
    "sfx200":               ([0.0076, 0.0076, 0.0076],   [0.0028, 0.0028, 0.0028],   [0.52, 0.52, 0.52]),
    "acros100":             ([0.0042, 0.0042, 0.0042],   [0.0016, 0.0016, 0.0016],   [0.35, 0.35, 0.35]),
    "agfachrome50":         ([0.0105, 0.0105, 0.0105],   [0.0030, 0.0030, 0.0030],   [0.38, 0.38, 0.38]),
    "agfachrome200":        ([0.0145, 0.0145, 0.0145],   [0.0043, 0.0043, 0.0043],   [0.44, 0.44, 0.44]),
    "kodachrome25":         ([0.0065, 0.0055, 0.0048],   [0.0020, 0.0017, 0.0015],   [0.42, 0.42, 0.42]),
    "kodachrome64":         ([0.0078, 0.0066, 0.0056],   [0.0024, 0.0020, 0.0018],   [0.46, 0.46, 0.46]),
    "kodachrome200":        ([0.0110, 0.0092, 0.0078],   [0.0034, 0.0028, 0.0025],   [0.52, 0.52, 0.52]),
}


def derive_emulsion_turbidity(stock_json: dict, iso: float, is_mono: bool, is_rev: bool, is_refl: bool) -> dict:
    """Derive 2-tier Frieser emulsion turbidity irradiation skirt (near + wide Gaussian mixture)."""
    layers = 1 if is_mono else 3
    hp = stock_json.get("halationProfile")
    if isinstance(hp, dict):
        dshare = [float(x) for x in (hp.get("diffuseShare") or [])]
        dsigma = [float(x) for x in (hp.get("diffuseSigmaMM") or [])]
        if dshare and dsigma and max(dshare) > 0.0 and max(dsigma) > 0.0:
            sn = [min(max(dsigma[i] if i < len(dsigma) else dsigma[-1], 0.0), 2.5) for i in range(layers)]
            sw = [min(max(v * 2.75, 0.0), 5.0) for v in sn]
            sh = [0.65] * layers
            wt = [min(max(dshare[i] if i < len(dshare) else dshare[-1], 0.0), 0.45) for i in range(layers)]
            return {
                "turb_near_sigma_mm": [round(v, 6) for v in sn],
                "turb_wide_sigma_mm": [round(v, 6) for v in sw],
                "turb_near_share": [round(v, 6) for v in sh],
                "turb_strength_rgb": [round(v, 6) for v in wt],
            }

    # Grain morphology (tabular vs cubic angular exponent q) and physical coating thickness/depths
    q0 = 2.0
    em_um = 10.0 if is_mono else 18.0
    rec_depths_um = None
    lt = stock_json.get("layeredTransport")
    if isinstance(lt, dict):
        ang = lt.get("angularExponent")
        if isinstance(ang, list) and len(ang) > 0:
            a0 = ang[0]
            if isinstance(a0, (int, float)):
                q0 = max(0.0, float(a0))
            elif isinstance(a0, list) and len(a0) > 0:
                q0 = max(0.0, float(a0[54] if 54 < len(a0) else a0[-1]))
        lyrs = lt.get("layers")
        if isinstance(lyrs, list) and len(lyrs) > 0 and isinstance(lyrs[0], dict):
            t0 = float(lyrs[0].get("thicknessMM", 0.0))
            if t0 > 0.0 and t0 < 0.06:
                em_um = min(max(t0 * 1000.0, 4.0), 60.0)
        rd = lt.get("recordDepthMM")
        if isinstance(rd, list) and len(rd) >= 3:
            d0 = float(rd[0]) * 1000.0
            if d0 > 1e-3:
                rec_depths_um = [max(0.5, float(rd[c]) * 1000.0) for c in range(3)]

    morph = min(max(1.0 - 0.14 * min(max((q0 - 2.0) / 2.0, -0.35), 1.0), 0.84), 1.05)
    thick_scale = min(max(em_um / (10.0 if is_mono else 18.0), 0.75), 1.25)

    speed_t = min(max(math.log2(max(iso, 25.0) / 100.0), -1.5), 5.0)
    speed_norm = min(max((speed_t + 1.0) / 4.0, 0.0), 1.35)
    if is_refl:
        sn = [0.032, 0.026, 0.022]
        sw = [0.085, 0.070, 0.058]
        sh = [0.62, 0.62, 0.62]
        wt = [0.22, 0.17, 0.12]
    elif is_mono:
        w = min(max((0.11 + 0.09 * speed_norm) * morph, 0.0), 0.45)
        sn = [(0.016 + 0.008 * speed_norm) * thick_scale]
        sw = [(0.044 + 0.024 * speed_norm) * thick_scale]
        sh = [0.62]
        wt = [w]
    else:
        rev_w = 0.72 if is_rev else 1.0
        rev_sn = 0.90 if is_rev else 1.0
        rev_sw = 0.88 if is_rev else 1.0
        w_r = (0.14 + 0.11 * speed_norm) * rev_w * morph
        sn_r = (0.017 + 0.007 * speed_norm) * rev_sn * thick_scale
        sw_r = (0.048 + 0.020 * speed_norm) * rev_sw * thick_scale
        w_ratios = [1.0, 0.70, 0.48]
        s_ratios = [1.0, 0.78, 0.58]
        if rec_depths_um is not None:
            for c in (1, 2):
                dr = min(max(rec_depths_um[c] / rec_depths_um[0], 0.15), 1.0)
                s_ratios[c] = 0.5 * s_ratios[c] + 0.5 * (dr ** 0.45)
                w_ratios[c] = 0.5 * w_ratios[c] + 0.5 * (dr ** 0.55)
        sn = [sn_r * s_ratios[c] for c in range(3)]
        sw = [sw_r * s_ratios[c] for c in range(3)]
        sh = [0.62, 0.62, 0.62]
        wt = [min(max(w_r * w_ratios[c], 0.0), 0.45) for c in range(3)]

    return {
        "turb_near_sigma_mm": [round(v, 6) for v in sn],
        "turb_wide_sigma_mm": [round(v, 6) for v in sw],
        "turb_near_share": [round(v, 6) for v in sh],
        "turb_strength_rgb": [round(v, 6) for v in wt],
    }


def extract_halo_stack_meta(stock_json: dict, is_mono: bool, is_rev: bool, is_refl: bool,
                            base_spec: list, hal_strength: list,
                            default_thickness_um: float, default_n: float,
                            default_depths_um: list) -> dict:
    """Extract physical backing architecture, 81-band absorber OD, support thickness/index, and 14-float stack spec."""
    def sample_band(c, band: int, default: float) -> float:
        if isinstance(c, (int, float)):
            return float(c)
        if isinstance(c, list) and len(c) > 0:
            return float(c[band] if band < len(c) else c[-1])
        return default

    thickness_um = float(default_thickness_um)
    refractive_index = float(default_n)
    em_um = 10.0 if is_mono else 18.0
    depths_um = [8.0, 8.0, 8.0] if is_mono else [float(default_depths_um[0]), float(default_depths_um[1]), float(default_depths_um[2])]
    q = [2.01, 2.01, 2.01]
    cap_p = 0.5
    ah_od_81 = [0.0] * kSpectralBands
    base_bulk_od = 0.005
    has_fixed_rear = False
    fixed_rear_refl = 0.0
    has_lt = False
    has_pre_abs = False
    has_post_abs = False
    max_bulk_od = 0.0

    lt = stock_json.get("layeredTransport")
    if isinstance(lt, dict) and isinstance(lt.get("layers"), list) and len(lt["layers"]) > 0:
        has_lt = True
        layers_raw = lt["layers"]
        rd = lt.get("recordDepthMM")
        if isinstance(rd, list) and len(rd) > 0:
            if is_mono:
                d0 = max(1.0, float(rd[0]) * 1000.0)
                depths_um = [d0, d0, d0]
            elif len(rd) >= 3:
                depths_um = [max(1.0, float(rd[c]) * 1000.0) for c in range(3)]
        ang = lt.get("angularExponent")
        if isinstance(ang, list) and len(ang) > 0:
            for c in range(3):
                src = ang[c] if c < len(ang) else ang[0]
                q[c] = min(max(sample_band(src, 54, 2.01), 0.5), 6.0)
        cap = lt.get("captureProbability")
        if isinstance(cap, list) and len(cap) > 0:
            cap_p = min(max(sample_band(cap[0], 54, 0.5), 0.05), 1.0)
        rr = lt.get("rearReflectance")
        if rr is not None:
            has_fixed_rear = True
            fixed_rear_refl = min(max(sample_band(rr, 54, 0.0), 0.0), 1.0)

        support_idx = -1
        for idx, ly in enumerate(layers_raw):
            if isinstance(ly, dict) and ly.get("id") == "support":
                support_idx = idx
                break
        if support_idx < 0:
            best_t = 0.05
            for idx, ly in enumerate(layers_raw):
                if isinstance(ly, dict):
                    t_mm = float(ly.get("thicknessMM", 0.0))
                    if t_mm >= best_t:
                        best_t = t_mm
                        support_idx = idx

        if isinstance(layers_raw[0], dict) and support_idx != 0:
            t0 = float(layers_raw[0].get("thicknessMM", 0.0))
            if t0 > 0.0:
                em_um = min(max(t0 * 1000.0, 4.0), 60.0)

        if support_idx >= 0 and isinstance(layers_raw[support_idx], dict):
            sup = layers_raw[support_idx]
            st_mm = max(0.02, float(sup.get("thicknessMM", thickness_um * 1e-3)))
            thickness_um = round(st_mm * 1000.0, 4)
            refractive_index = round(min(max(sample_band(sup.get("refractiveIndex"), 42, default_n), 1.35), 1.85), 5)
            sup_od = min(max(sample_band(sup.get("absorptionPerMM"), 54, 0.0) * st_mm / kLn10, 0.0), 2.0)
            max_bulk_od = max(max_bulk_od, sup_od)
            if sup_od > 0.005:
                base_bulk_od = sup_od

        for idx, ly in enumerate(layers_raw):
            if idx == support_idx or not isinstance(ly, dict):
                continue
            t_mm = max(0.0, float(ly.get("thicknessMM", 0.0)))
            if t_mm <= 0.0:
                continue
            ab = ly.get("absorptionPerMM")
            l_max = 0.0
            l_od = [0.0] * kSpectralBands
            for w in range(kSpectralBands):
                v = max(0.0, sample_band(ab, w, 0.0)) * t_mm / kLn10
                l_od[w] = v
                if v > l_max:
                    l_max = v
            if l_max > 1e-5:
                for w in range(kSpectralBands):
                    ah_od_81[w] += l_od[w]
                if support_idx >= 0 and idx < support_idx:
                    has_pre_abs = True
                elif support_idx >= 0 and idx > support_idx:
                    has_post_abs = True

    max_ah_od = max(ah_od_81)
    od_450 = ah_od_81[14]
    od_650 = ah_od_81[54]
    is_flat_carbon = (od_650 >= 0.85) and (abs(od_450 - od_650) <= 0.02 * max(od_450, 1e-6))

    if is_refl:
        backing_kind = 1
    elif has_lt and max_ah_od <= 1e-5 and max_bulk_od <= 0.02 and (not has_fixed_rear):
        backing_kind = 4
    elif is_mono:
        backing_kind = 3
        if max_bulk_od <= 0.02:
            base_bulk_od = min(max(0.50 * od_650, 0.24), 0.38) if od_650 > 0.05 else 0.28
        ah_od_81 = [0.0] * kSpectralBands
        max_ah_od = 0.0
    elif has_pre_abs and has_post_abs:
        backing_kind = 5
    elif has_post_abs or (is_flat_carbon and hal_strength[0] <= 0.0015):
        backing_kind = 2
    elif has_lt:
        backing_kind = 1
    else:
        if hal_strength[0] >= 0.12:
            backing_kind = 4
        elif hal_strength[0] > 0.0 and hal_strength[0] <= 0.0015:
            backing_kind = 2
        else:
            backing_kind = 1

    has_backing_absorber = max_ah_od > 1e-5
    if has_backing_absorber:
        ah_od_81 = [round(min(max(v, 0.0), 5.95), 6) for v in ah_od_81]

    for c in range(3):
        depths_um[c] = round(min(max(depths_um[c], 1.0), em_um * 0.95), 4)

    flags = 0
    if (not is_mono) and (not is_rev) and (base_spec[14] - base_spec[54] > 0.15):
        flags |= 1
    if (not is_mono) and (not is_refl):
        flags |= 2
    if q[0] >= 3.0:
        flags |= 4
    if is_refl:
        flags |= 8
    if has_fixed_rear:
        flags |= 16

    stack_params = [
        round(em_um, 6),
        round(depths_um[0], 6), round(depths_um[1], 6), round(depths_um[2], 6),
        round(q[0], 6), round(q[1], 6), round(q[2], 6),
        round(cap_p, 6),
        round(ah_od_81[54], 6), round(ah_od_81[34], 6), round(ah_od_81[14], 6),
        round(base_bulk_od, 6),
        float(flags),
        round(fixed_rear_refl, 6),
    ]
    return {
        "thickness_um": thickness_um,
        "refractive_index": refractive_index,
        "emulsion_depths_um": [depths_um[0]] if is_mono else depths_um,
        "backing_kind": backing_kind,
        "halo_stack_params": stack_params,
        "has_backing_absorber": has_backing_absorber,
        "backing_absorber": ah_od_81,
    }


def extract_halo_return_matrix(stock_json: dict, is_mono: bool) -> dict:
    """Row-normalize a 3x3 halationReturnMatrix to unit row sum so base-return chromaticity mixes energy-conservingly."""
    if is_mono:
        return {}
    mat = stock_json.get("halationReturnMatrix")
    if not isinstance(mat, list) or len(mat) != 3:
        return {}
    flat = []
    for r in range(3):
        row = mat[r]
        if not isinstance(row, list) or len(row) != 3:
            return {}
        vals = [max(0.0, float(v)) for v in row]
        s = sum(vals)
        if s > 1e-12:
            flat.extend([round(v / s, 6) for v in vals])
        else:
            flat.extend([1.0 if c == r else 0.0 for c in range(3)])
    return {"halo_return_matrix_3x3": flat}


def derive_base_halation(stock_json: dict, is_mono: bool, hal_look_scale: float, hal_strength: list):
    """Derive base-reflection halation lobe widths, weights, and unbacked return strength from layeredTransport.

    Runs a deterministic 650 nm multi-bounce Fresnel+TIR+Beer-Lambert slab solve over the stock's
    physical layers and fits a 1-Gaussian or (for unbacked multi-bounce supports like CineStill)
    2-Gaussian mixture to the exact 1D edge-spread tail across 0.04..2.00 mm. Returns None when the
    stock carries no layeredTransport construction (caller keeps legacy fallback geometry).
    """
    lt = stock_json.get("layeredTransport")
    if not isinstance(lt, dict):
        return None
    layers_raw = lt.get("layers")
    if not isinstance(layers_raw, list) or len(layers_raw) == 0:
        return None

    k_band = 54  # 650 nm (380 + 54 * 5 nm), red halation peak

    def sample_curve(c, default: float) -> float:
        if isinstance(c, (int, float)):
            return float(c)
        if isinstance(c, list) and len(c) > 0:
            return float(c[k_band] if k_band < len(c) else c[-1])
        return default

    rec_depths = lt.get("recordDepthMM")
    depth_em = max(0.0, float(rec_depths[0])) if isinstance(rec_depths, list) and len(rec_depths) > 0 else 0.015
    ang_arr = lt.get("angularExponent")
    cap_arr = lt.get("captureProbability")
    q = max(0.0, sample_curve(ang_arr[0], 1.0)) if isinstance(ang_arr, list) and len(ang_arr) > 0 else 1.0
    cap_p = min(max(sample_curve(cap_arr[0], 0.5), 0.01), 1.0) if isinstance(cap_arr, list) and len(cap_arr) > 0 else 0.5
    n_front = max(1.0, sample_curve(lt.get("frontIndex"), 1.0))
    n_rear = max(1.0, sample_curve(lt.get("rearIndex"), 1.0))
    rear_refl = lt.get("rearReflectance")
    has_rear_refl = rear_refl is not None
    r_rear_fixed = min(max(sample_curve(rear_refl, 0.0), 0.0), 1.0) if has_rear_refl else 0.0

    layers = []
    max_abs = 0.0
    total_t = 0.0
    for ly in layers_raw:
        if not isinstance(ly, dict):
            continue
        t = max(0.0, float(ly.get("thicknessMM", 0.0)))
        ni = max(1.0, sample_curve(ly.get("refractiveIndex"), 1.5))
        ab_raw = ly.get("absorptionPerMM")
        ai = max(0.0, sample_curve(ab_raw, 0.0))
        if isinstance(ab_raw, list) and len(ab_raw) > 0:
            for v in ab_raw:
                fv = float(v)
                if fv > max_abs:
                    max_abs = fv
        elif ai > max_abs:
            max_abs = ai
        total_t += t
        layers.append((t, ni, ai))

    if not layers or total_t <= 1e-6:
        return None

    # Unbacked clear supports (zero absorber in every layer and no opaque rear backing, e.g. CineStill)
    # carry their physical multi-bounce returned-to-direct ratio in layeredTransport.returnedToDirect.
    eff_strength = [float(hal_strength[0]), float(hal_strength[1]), float(hal_strength[2])]
    unbacked = (max_abs <= 0.0) and (not has_rear_refl)
    if unbacked and eff_strength[0] > 0.0:
        rtd = lt.get("returnedToDirect")
        if isinstance(rtd, list) and len(rtd) >= 3:
            rtd_means = []
            valid_rtd = True
            for c in range(3):
                ch = rtd[c]
                if isinstance(ch, list) and len(ch) > 0:
                    rtd_means.append(max(0.0, (sum(float(v) for v in ch) / float(len(ch))) * hal_look_scale))
                elif isinstance(ch, (int, float)):
                    rtd_means.append(max(0.0, float(ch) * hal_look_scale))
                else:
                    valid_rtd = False
                    break
            if valid_rtd and rtd_means[0] > eff_strength[0]:
                eff_strength = rtd_means

    n_rec = layers[0][1]
    acc_t = 0.0
    for t, ni, _ in layers:
        if depth_em <= acc_t + t:
            n_rec = ni
            break
        acc_t += t

    def fresnel_sp(n1: float, n2: float, p: float):
        if p >= n1 or p >= n2:
            return 1.0, 1.0
        c1 = math.sqrt(max(0.0, 1.0 - (p / n1) ** 2))
        c2 = math.sqrt(max(0.0, 1.0 - (p / n2) ** 2))
        ds = n1 * c1 + n2 * c2
        dp = n2 * c1 + n1 * c2
        rs = ((n1 * c1 - n2 * c2) / ds) ** 2 if ds > 0.0 else 1.0
        rp = ((n2 * c1 - n1 * c2) / dp) ** 2 if dp > 0.0 else 1.0
        return rs, rp

    n_angles = 96
    max_bounces = 10
    samples = []
    n_top = layers[0][1]
    n_bot = layers[-1][1]
    for i in range(n_angles):
        u = ((float(i) + 0.5) / float(n_angles)) ** (1.0 / (q + 1.0))
        p = n_rec * math.sqrt(max(0.0, 1.0 - u * u))
        w0 = 0.5 / float(n_angles)

        dr_down = 0.0
        dr_up = 0.0
        att_down = 1.0
        att_up = 1.0
        acc = 0.0
        blocked = False
        for t, ni, ai in layers:
            if p >= ni * (1.0 - 1e-9):
                blocked = True
                break
            sin_j = p / ni
            cos_j = math.sqrt(max(1e-12, 1.0 - sin_j * sin_j))
            tan_j = sin_j / cos_j
            z0 = acc
            z1 = acc + t
            if z1 > depth_em:
                tb = min(t, z1 - depth_em)
                dr_down += tb * tan_j
                if ai > 0.0:
                    att_down *= math.exp(-ai * tb / cos_j)
            if z0 < depth_em:
                ta = min(t, depth_em - z0)
                dr_up += ta * tan_j
                if ai > 0.0:
                    att_up *= math.exp(-ai * ta / cos_j)
            acc = z1
        if blocked:
            continue

        if has_rear_refl:
            rr_s, rr_p = r_rear_fixed, r_rear_fixed
        else:
            rr_s, rr_p = fresnel_sp(n_bot, n_rear, p)
        rf_s, rf_p = fresnel_sp(n_top, n_front, p)
        if rr_s + rr_p <= 1e-12:
            continue

        s_pow = w0 * att_down * rr_s * att_down
        p_pow = w0 * att_down * rr_p * att_down
        r_cur = 2.0 * dr_down
        for _ in range(max_bounces):
            tot = s_pow + p_pow
            if tot <= 1e-12:
                break
            samples.append((r_cur, tot * cap_p))
            s_pow *= (1.0 - cap_p)
            p_pow *= (1.0 - cap_p)
            s_pow *= att_up * rf_s * att_up
            p_pow *= att_up * rf_p * att_up
            r_cur += 2.0 * dr_up
            tot = s_pow + p_pow
            if tot <= 1e-12:
                break
            samples.append((r_cur, tot * cap_p))
            s_pow *= (1.0 - cap_p)
            p_pow *= (1.0 - cap_p)
            s_pow *= att_down * rr_s * att_down
            p_pow *= att_down * rr_p * att_down
            r_cur += 2.0 * dr_down

    tot_w = sum(w for _, w in samples)
    if tot_w <= 1e-12:
        return None
    norm_samples = [(r, w / tot_w) for r, w in samples]

    xs = [0.04 * (50.0 ** (float(i) / 23.0)) for i in range(24)]
    inv_sqrt2 = 1.0 / math.sqrt(2.0)
    two_over_pi = 2.0 / math.pi
    eps = 5e-4
    y_true = []
    for x in xs:
        esf = 0.0
        for r, w in norm_samples:
            if r > x:
                esf += w * two_over_pi * math.acos(x / r)
        y_true.append(math.log10(esf + eps))

    best1_rmse = 1e9
    best1_s = 0.14
    for i in range(146):
        s1 = round(0.05 + 0.01 * float(i), 4)
        inv = inv_sqrt2 / s1
        err = 0.0
        for k in range(24):
            d = math.log10(math.erfc(xs[k] * inv) + eps) - y_true[k]
            err += d * d
        rmse = math.sqrt(err / 24.0)
        if rmse < best1_rmse:
            best1_rmse = rmse
            best1_s = s1

    use_two = False
    best2_s1 = best1_s
    best2_s2 = best1_s
    best2_w1 = 1.0
    if (not is_mono) and best1_rmse > 0.12:
        s1_grid = [round(0.08 + 0.02 * float(i), 4) for i in range(27)]
        s2_grid = [round(0.25 + 0.05 * float(i), 4) for i in range(26)]
        w1_grid = [round(0.10 + 0.05 * float(i), 4) for i in range(18)]
        t_s1 = [[math.erfc(xs[k] * (inv_sqrt2 / s)) for k in range(24)] for s in s1_grid]
        t_s2 = [[math.erfc(xs[k] * (inv_sqrt2 / s)) for k in range(24)] for s in s2_grid]
        best2_rmse = 1e9
        for i1, s1 in enumerate(s1_grid):
            e1 = t_s1[i1]
            for i2, s2 in enumerate(s2_grid):
                if s2 < s1 * 1.6:
                    continue
                e2 = t_s2[i2]
                for w1 in w1_grid:
                    w2 = 1.0 - w1
                    err = 0.0
                    for k in range(24):
                        d = math.log10(w1 * e1[k] + w2 * e2[k] + eps) - y_true[k]
                        err += d * d
                    rmse = math.sqrt(err / 24.0)
                    if rmse < best2_rmse:
                        best2_rmse = rmse
                        best2_s1 = s1
                        best2_s2 = s2
                        best2_w1 = w1
        if (best1_rmse - best2_rmse) > 0.04 and (1.0 - best2_w1) >= 0.05:
            use_two = True

    hw = min(eff_strength[0], 1.0)
    if use_two:
        comps = [round(best2_s1, 4), round(best2_s2, 4)]
        weights = [round(hw * best2_w1, 6), round(hw * (1.0 - best2_w1), 6)]
    else:
        comps = [round(best1_s, 4)]
        weights = [round(hw, 6)]
    return comps, weights, eff_strength


def sampled_curve(values, start_nm=380.0, step_nm=5.0):
    return {
        "source_type": "SampledSpec",
        "source": {
            "start_nm": float(start_nm),
            "step_nm": float(step_nm),
            "values": [float(v) for v in values],
        },
    }


def eval_gaussian_81(center_nm, fwhm_nm, peak=1.0):
    sigma = max(fwhm_nm / 2.3548200450309493, 1e-6)
    return [peak * math.exp(-0.5 * ((wl - center_nm) / sigma) ** 2) for wl in kWavelengths]


def asymmetric_gaussian_81(peak, left_sigma, right_sigma):
    out = []
    for wl in kWavelengths:
        sig = left_sigma if wl < peak else right_sigma
        x = (wl - peak) / max(sig, 1.0)
        out.append(math.exp(-0.5 * x * x))
    return out


def continued_tails_81(layer):
    """Continue a measured sensitivity trace past its printed wavelength bounds (3 decades, >=0.05/nm)."""
    peak = max(layer) if layer else 0.0
    if peak <= 0.0:
        return list(layer)
    support = [i for i, v in enumerate(layer) if v > 0.0]
    if len(support) < 2:
        return list(layer)
    low, high = support[0], support[-1]
    step = 5.0
    min_decay = 0.05
    cutoff = math.log10(peak) - 3.0
    res = list(layer)

    def decay(edge, inward):
        reach = 6  # 30 nm / 5 nm
        anchor = min(high, edge + reach) if inward > 0 else max(low, edge - reach)
        if anchor == edge or layer[anchor] <= 0.0 or layer[edge] <= 0.0:
            return min_decay
        rise = math.log10(layer[edge]) - math.log10(layer[anchor])
        span = abs(edge - anchor) * step
        return max(-rise / span, min_decay)

    if high < kSpectralBands - 1:
        rate = decay(high, -1)
        val = math.log10(layer[high])
        for i in range(high + 1, kSpectralBands):
            val -= rate * step
            res[i] = (10.0 ** val) if val > cutoff else 0.0
    if low > 0:
        rate = decay(low, 1)
        val = math.log10(layer[low])
        for i in range(low - 1, -1, -1):
            val -= rate * step
            res[i] = (10.0 ** val) if val > cutoff else 0.0
    return res


def normalize_sensitivities_d65(layers):
    out = []
    for layer in layers:
        integral = sum(a * b for a, b in zip(layer, kD65))
        denom = max(integral, 1e-12)
        out.append([v / denom for v in layer])
    return out


def partition_dyes_81(densities):
    out = [list(ch) for ch in densities]
    for i in range(kSpectralBands):
        s = max(out[0][i] + out[1][i] + out[2][i], 1e-12)
        for c in range(3):
            out[c][i] /= s
    return out


def family_dyes_81(family):
    if family == "monochrome":
        return [[1.0 / 3.0] * kSpectralBands for _ in range(3)]
    table = {
        "kodakNegative":  ([665.0, 548.0, 445.0], [64.0, 50.0, 45.0], 0.035),
        "fujiNegative":   ([675.0, 545.0, 445.0], [58.0, 46.0, 42.0], 0.025),
        "motionNegative": ([670.0, 550.0, 445.0], [56.0, 45.0, 40.0], 0.018),
        "kodachrome":     ([650.0, 535.0, 440.0], [50.0, 42.0, 38.0], 0.012),
    }
    centers, widths, floor = table.get(family, table["kodakNegative"])
    raw = []
    for c in range(3):
        g = asymmetric_gaussian_81(centers[c], widths[c], widths[c])
        raw.append([(v + floor) ** 6.0 for v in g])
    return partition_dyes_81(raw)


def planckian_norm_81(kelvin):
    c2 = 14387769.0
    raw = [
        ((560.0 / wl) ** 5)
        * (math.exp(c2 / (560.0 * kelvin)) - 1.0)
        / (math.exp(c2 / (wl * kelvin)) - 1.0)
        for wl in kWavelengths
    ]
    sy = sum(raw[i] * kCieY[i] for i in range(kSpectralBands))
    return [v / sy for v in raw]


def build_log10_band_81(pts):
    """Interpolate 10 nm Hunt Table 14.1 log10 spectral product tables (peak = 5.000) linearly in transmittance onto 5 nm."""
    out = [0.0] * kSpectralBands
    for i, wl in enumerate(kWavelengths):
        if wl < pts[0][0] or wl > pts[-1][0]:
            continue
        for k in range(len(pts) - 1):
            if wl <= pts[k + 1][0]:
                t = (wl - pts[k][0]) / (pts[k + 1][0] - pts[k][0])
                lo = 10.0 ** (pts[k][1] - 5.0)
                hi = 10.0 ** (pts[k + 1][1] - 5.0)
                out[i] = lo + t * (hi - lo)
                break
    s = sum(out)
    return [v / s for v in out]


def status_a_weights_81():
    """Exact Hunt 6th ed. Table 14.1 ISO 5-3 Status A spectral products (P_AR, P_AG, P_AB)."""
    return [
        build_log10_band_81([(600,2.568),(610,4.638),(620,5.000),(630,4.871),(640,4.604),
                             (650,4.286),(660,3.900),(670,3.551),(680,3.165),(690,2.776),
                             (700,2.383),(710,1.970),(720,1.551),(730,1.141),(740,0.741),(750,0.341)]),
        build_log10_band_81([(500,1.650),(510,3.822),(520,4.782),(530,5.000),(540,4.906),
                             (550,4.644),(560,4.221),(570,3.609),(580,2.766),(590,1.579)]),
        build_log10_band_81([(420,3.602),(430,4.819),(440,5.000),(450,4.912),(460,4.620),
                             (470,4.040),(480,2.989),(490,1.566),(500,0.165)]),
    ]


def status_m_weights_81():
    """Exact Hunt 6th ed. Table 14.1 ISO 5-3 Status M spectral products (P_MR, P_MG, P_MB)."""
    return [
        build_log10_band_81([(620,2.109),(630,4.479),(640,5.000),(650,4.899),(660,4.578),
                             (670,4.252),(680,3.875),(690,3.491),(700,3.099),(710,2.687),
                             (720,2.269),(730,1.859),(740,1.449),(750,1.054),(760,0.654),(770,0.254)]),
        build_log10_band_81([(470,1.152),(480,2.207),(490,3.156),(500,3.804),(510,4.272),
                             (520,4.626),(530,4.872),(540,5.000),(550,4.995),(560,4.818),
                             (570,4.458),(580,3.915),(590,3.172),(600,2.239),(610,1.070)]),
        build_log10_band_81([(410,2.103),(420,4.111),(430,4.632),(440,4.871),(450,5.000),
                             (460,4.955),(470,4.743),(480,4.343),(490,3.743),(500,2.990),(510,1.852)]),
    ]


def forward_integral_net(net_d, unit_dyes, base_mask, weights):
    base_g = []
    for c in range(3):
        s = sum(weights[c][i] * math.exp(-base_mask[i] * kLn10) for i in range(kSpectralBands))
        base_g.append(-math.log10(max(s, 1e-30)))
    out = []
    for c in range(3):
        s = 0.0
        for i in range(kSpectralBands):
            tot = base_mask[i] + sum(net_d[k] * unit_dyes[k][i] for k in range(3))
            s += weights[c][i] * math.exp(-tot * kLn10)
        out.append(-math.log10(max(s, 1e-30)) - base_g[c])
    return out


def solve_3x3(A, b):
    a00, a01, a02 = A[0]
    a10, a11, a12 = A[1]
    a20, a21, a22 = A[2]
    det = (a00 * (a11 * a22 - a12 * a21)
           - a01 * (a10 * a22 - a12 * a20)
           + a02 * (a10 * a21 - a11 * a20))
    return [
        (b[0] * (a11 * a22 - a12 * a21) - a01 * (b[1] * a22 - a12 * b[2]) + a02 * (b[1] * a21 - a11 * b[2])) / det,
        (a00 * (b[1] * a22 - a12 * b[2]) - b[0] * (a10 * a22 - a12 * a20) + a02 * (a10 * b[2] - b[1] * a20)) / det,
        (a00 * (a11 * b[2] - b[1] * a21) - a01 * (a10 * b[2] - b[1] * a20) + b[0] * (a10 * a21 - a11 * a20)) / det,
    ]


def solve_nxn(A, b):
    """Gaussian elimination with partial pivoting for small linear systems."""
    n = len(b)
    M = [list(A[i]) + [b[i]] for i in range(n)]
    for col in range(n):
        piv = max(range(col, n), key=lambda r: abs(M[r][col]))
        if abs(M[piv][col]) < 1e-12:
            return None
        if piv != col:
            M[col], M[piv] = M[piv], M[col]
        for r in range(col + 1, n):
            f = M[r][col] / M[col][col]
            for k in range(col, n + 1):
                M[r][k] -= f * M[col][k]
    x = [0.0] * n
    for r in range(n - 1, -1, -1):
        s = M[r][n] - sum(M[r][k] * x[k] for k in range(r + 1, n))
        x[r] = s / M[r][r]
    return x


def unmix_status_a_nonneg(target_net, unit_dyes, base_mask, sa_weights):
    """Active-set nonnegative Status A unmixer matching BaseAwareDyeUnmixer::unmixNetDensity(..., false)."""
    base_g = [
        -math.log10(max(sum(sa_weights[c][i] * math.exp(-base_mask[i] * kLn10) for i in range(kSpectralBands)), 1e-30))
        for c in range(3)
    ]
    target_g = [base_g[c] + target_net[c] for c in range(3)]
    d = [0.0, 0.0, 0.0]

    def eval_g_jac(x):
        s = [0.0, 0.0, 0.0]
        num = [[0.0] * 3 for _ in range(3)]
        for i in range(kSpectralBands):
            tot = base_mask[i] + x[0] * unit_dyes[0][i] + x[1] * unit_dyes[1][i] + x[2] * unit_dyes[2][i]
            T = math.exp(-tot * kLn10)
            for c in range(3):
                wt = sa_weights[c][i] * T
                s[c] += wt
                num[c][0] += wt * unit_dyes[0][i]
                num[c][1] += wt * unit_dyes[1][i]
                num[c][2] += wt * unit_dyes[2][i]
        g = [-math.log10(max(s[c], 1e-30)) for c in range(3)]
        J = [[num[c][k] / max(s[c], 1e-30) for k in range(3)] for c in range(3)]
        return g, J

    reg = 1e-10
    for _ in range(35):
        cur_g, J = eval_g_jac(d)
        res = [cur_g[c] - target_g[c] for c in range(3)]
        if max(abs(r) for r in res) < 1e-10:
            break
        rhs = [sum(J[c][k] * d[k] for k in range(3)) - res[c] for c in range(3)]
        N = [[sum(J[k][r] * J[k][c] for k in range(3)) + (reg if r == c else 0.0) for c in range(3)] for r in range(3)]
        g_vec = [sum(J[k][r] * rhs[k] for k in range(3)) + reg * d[r] for r in range(3)]

        def obj(x):
            e = sum((sum(J[k][c] * x[c] for c in range(3)) - rhs[k]) ** 2 for k in range(3))
            return e + reg * sum((x[c] - d[c]) ** 2 for c in range(3))

        cand = solve_nxn(N, g_vec)
        if cand is None or any(v < 0.0 for v in cand):
            best = [0.0, 0.0, 0.0]
            best_o = obj(best)
            for mask in range(1, 7):
                idx = [i for i in range(3) if (mask & (1 << i))]
                subN = [[N[r][c] for c in idx] for r in idx]
                subG = [g_vec[r] for r in idx]
                subX = solve_nxn(subN, subG)
                if subX is not None and all(v >= 0.0 for v in subX):
                    x_try = [0.0, 0.0, 0.0]
                    for j_i, r in enumerate(idx):
                        x_try[r] = subX[j_i]
                    o = obj(x_try)
                    if o < best_o:
                        best_o = o
                        best = x_try
            cand = best

        step = [cand[c] - d[c] for c in range(3)]
        if max(abs(v) for v in step) < 1e-11:
            break
        cur_err2 = sum(r * r for r in res)
        alpha = 1.0
        accepted = False
        for _ in range(16):
            trial = [max(0.0, d[c] + alpha * step[c]) for c in range(3)]
            tg, _ = eval_g_jac(trial)
            err2 = sum((tg[c] - target_g[c]) ** 2 for c in range(3))
            if err2 < cur_err2:
                d = trial
                accepted = True
                break
            alpha *= 0.5
        if not accepted:
            break
    final_g, _ = eval_g_jac(d)
    max_err = max(abs(final_g[c] - target_g[c]) for c in range(3))
    return d, max_err


def fit_smooth_status_a_base(target_dmin):
    """Fit a smooth strictly-positive 81-band clear ESTAR base spectrum whose Status A reading equals target_dmin."""
    sa = status_a_weights_81()
    b0 = [1.0] * kSpectralBands
    b1 = [math.exp(-0.5 * ((wl - 440.0) / 45.0) ** 2) for wl in kWavelengths]
    b2 = [math.exp(-0.5 * ((wl - 635.0) / 55.0) ** 2) for wl in kWavelengths]
    B = [b0, b1, b2]
    coeffs = [0.06, 0.055, 0.015]
    for _ in range(25):
        D = [coeffs[0] * b0[i] + coeffs[1] * b1[i] + coeffs[2] * b2[i] for i in range(kSpectralBands)]
        T = [math.exp(-d * kLn10) for d in D]
        res = [0.0, 0.0, 0.0]
        J = [[0.0] * 3 for _ in range(3)]
        for c in range(3):
            s = sum(sa[c][i] * T[i] for i in range(kSpectralBands))
            res[c] = -math.log10(max(s, 1e-30)) - target_dmin[c]
            for k in range(3):
                J[c][k] = sum(sa[c][i] * T[i] * B[k][i] for i in range(kSpectralBands)) / max(s, 1e-30)
        if max(abs(r) for r in res) < 1e-12:
            break
        step = solve_3x3(J, res)
        coeffs = [coeffs[k] - step[k] for k in range(3)]
    return [coeffs[0] * b0[i] + coeffs[1] * b1[i] + coeffs[2] * b2[i] for i in range(kSpectralBands)]


def paper_base_reflectance(body, warm_slope, brightener):
    """Parametric spectral reflectance of TiO2-pigmented photographic paper support on 380..780 nm."""
    out = []
    for nm in kWavelengths:
        uv_pass = 1.0 / (1.0 + math.exp(-(nm - 406.0) / 6.5))
        oba = brightener * math.exp(-0.5 * ((nm - 442.0) / 14.0) ** 2)
        tilt = warm_slope * min(max((nm - 550.0) / 150.0, -1.0), 1.0)
        visible = body + tilt + oba
        out.append(min(max(0.28 + (visible - 0.28) * uv_pass, 0.05), 0.98))
    return out


def solve_additive_printer_lamp(mg_trans, print_sens, target_rel_e, t3200_norm):
    """Matches FilmAssets::solveAdditiveReleasePrinterLamp() exactly (64-sweep NNLS over 3 dichroic beams)."""
    bands = [(590.0, 610.0, 700.0, 730.0), (490.0, 510.0, 580.0, 610.0), (400.0, 410.0, 480.0, 500.0)]
    beams = []
    for lo, ri, fa, hi in bands:
        beams.append([
            t3200_norm[i] * max(0.0, min(1.0, min((wl - lo) / (ri - lo), (hi - wl) / (hi - fa))))
            for i, wl in enumerate(kWavelengths)
        ])
    R = [[0.0] * 3 for _ in range(3)]
    norms = [0.0] * 3
    for b in range(3):
        for c in range(3):
            R[c][b] = sum(beams[b][w] * mg_trans[w] * print_sens[c][w] for w in range(kSpectralBands))
        norms[b] = max(R[0][b], R[1][b], R[2][b], 1e-18)
        for c in range(3):
            R[c][b] /= norms[b]
    x = [1.0, 1.0, 1.0]
    for _ in range(64):
        for b in range(3):
            num, den = 0.0, 0.0
            for c in range(3):
                res = target_rel_e[c] - sum(R[c][k] * x[k] for k in range(3) if k != b)
                num += R[c][b] * res
                den += R[c][b] * R[c][b]
            x[b] = max(0.0, num / den) if den > 1e-24 else 0.0
    lamp = [sum((x[b] / norms[b]) * beams[b][w] for b in range(3)) for w in range(kSpectralBands)]
    pk = max(lamp)
    return [v / pk for v in lamp] if pk > 1e-18 else lamp


def extract_swift_2d_array(text: str, name: str):
    m = re.search(rf"static let {name}\s*:\s*\[\[Float\]\]\s*=\s*\[(.*?)\n    \]", text, re.S)
    if not m:
        raise ValueError(f"Could not find 2D array {name}")
    blocks = re.findall(r"\[([^\[\]]+)\]", m.group(1), re.S)
    return [[float(x.strip()) for x in b.replace("\n", " ").split(",") if x.strip()] for b in blocks]


def extract_swift_1d_array(text: str, name: str):
    m = re.search(rf"static let {name}\s*:\s*\[Float\]\s*=\s*\[([^\]]+)\]", text, re.S)
    if not m:
        raise ValueError(f"Could not find 1D array {name}")
    return [float(x.strip()) for x in m.group(1).replace("\n", " ").split(",") if x.strip()]


def extract_swift_curve(text: str, name: str):
    m = re.search(rf"static let {name}\s*=\s*CharacteristicCurve\((.*?)\)", text, re.S)
    if not m:
        raise ValueError(f"Could not find CharacteristicCurve {name}")
    body = m.group(1)

    def getf(key):
        km = re.search(rf"{key}\s*:\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)", body)
        if not km:
            raise ValueError(f"Missing field {key} in {name}")
        return float(km.group(1))

    return (
        getf("dMin"),
        getf("gamma"),
        getf("toe"),
        getf("toeWidth"),
        getf("shoulder"),
        getf("shoulderWidth"),
    )


def interp_curve(xs, ys, x):
    if x <= xs[0]:
        return ys[0]
    if x >= xs[-1]:
        return ys[-1]
    lo, hi = 0, len(xs) - 1
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if xs[mid] <= x:
            lo = mid
        else:
            hi = mid
    t = (x - xs[lo]) / max(xs[hi] - xs[lo], 1e-12)
    return ys[lo] + t * (ys[hi] - ys[lo])


def softplus(x):
    if x > 30.0:
        return x
    if x < -30.0:
        return 0.0
    return math.log1p(math.exp(x))


def eval_param_curve_tuple(p, lh):
    d_min, gamma, toe, tw, sh, sw = p
    t = tw * softplus((lh - toe) / tw)
    s = sw * softplus((lh - sh) / sw)
    return d_min + gamma * min(max(t - s, 0.0), sh - toe)


def inv_param_curve_tuple(p, target_d):
    lo, hi = p[2] - 6.0, p[4] + 6.0
    for _ in range(64):
        mid = 0.5 * (lo + hi)
        if eval_param_curve_tuple(p, mid) < target_d:
            lo = mid
        else:
            hi = mid
    return 0.5 * (lo + hi)


def eval_curve_spec(curve_spec, lh):
    """Evaluate a JSON CharacteristicCurve (sampled takes precedence; else analytic + optional secondary)."""
    sampled = curve_spec.get("sampled")
    if sampled is not None:
        return interp_curve(sampled["logExposure"], sampled["density"], lh)
    d_min = float(curve_spec["dMin"])
    gamma = float(curve_spec["gamma"])
    toe = float(curve_spec["toe"])
    tw = max(float(curve_spec["toeWidth"]), 1e-6)
    sh = float(curve_spec["shoulder"])
    sw = max(float(curve_spec["shoulderWidth"]), 1e-6)
    t = tw * softplus((lh - toe) / tw)
    s = sw * softplus((lh - sh) / sw)
    val = d_min + gamma * min(max(t - s, 0.0), sh - toe)
    sec = curve_spec.get("secondary")
    if sec is not None:
        sg = float(sec["gamma"])
        stoe = float(sec["toe"])
        stw = max(float(sec["toeWidth"]), 1e-6)
        ssh = float(sec["shoulder"])
        ssw = max(float(sec["shoulderWidth"]), 1e-6)
        st = stw * softplus((lh - stoe) / stw)
        ss = ssw * softplus((lh - ssh) / ssw)
        val += sg * min(max(st - ss, 0.0), ssh - stoe)
    return val


def curve_spec_dmax(curve_spec):
    sampled = curve_spec.get("sampled")
    if sampled is not None:
        return max(float(v) for v in sampled["density"])
    dmax = float(curve_spec["dMin"]) + float(curve_spec["gamma"]) * (float(curve_spec["shoulder"]) - float(curve_spec["toe"]))
    sec = curve_spec.get("secondary")
    if sec is not None:
        dmax += float(sec["gamma"]) * (float(sec["shoulder"]) - float(sec["toe"]))
    return dmax


def infer_stock_iso(stock_id, display_name):
    if stock_id in kKnownStockISO:
        return kKnownStockISO[stock_id]
    for src in (stock_id, display_name):
        nums = re.findall(r"(?<!\d)(25|50|64|80|100|125|160|200|250|400|500|800|1600|3200)(?!\d)", src)
        if nums:
            return float(nums[-1])
        m = re.search(r"(25|50|64|80|100|125|160|200|250|400|500|800|1600|3200)", src)
        if m:
            return float(m.group(1))
    return 400.0


def resolve_stock_spectral(stock_json):
    """Return (layer_sens_3x81, image_dyes_3x81, minimum_density_81_or_None)."""
    sp = stock_json["spectral"]
    kind = sp["kind"]
    if kind == "separatedBase":
        sens = [[max(0.0, float(v)) for v in ch] for ch in sp["layerSensitivity"]]
        dyes = [[float(v) for v in ch] for ch in sp["imageDyeDensity"]]
        base = [float(v) for v in sp["minimumDensity"]]
    elif kind == "samples":
        sens = [[max(0.0, float(v)) for v in ch] for ch in sp["layerSensitivity"]]
        dyes = [[float(v) for v in ch] for ch in sp["imageDyeDensity"]]
        base = None
    elif kind == "measured":
        raw_sens = [[max(0.0, float(v)) for v in ch] for ch in sp["layerSensitivity"]]
        # Preserve existing hp5plus400 sensitivity when no tail continuation needed, or continue tails consistently
        if stock_json.get("id") == "hp5plus400":
            sens = raw_sens
        else:
            sens = normalize_sensitivities_d65([continued_tails_81(ch) for ch in raw_sens])
        dyes = family_dyes_81(sp["dyeFamily"])
        base = None
    elif kind == "color":
        peaks = [float(v) for v in sp["peaksNM"]]
        widths = [float(v) for v in (sp.get("widthsNM") or [58.0, 46.0, 42.0])]
        layers = []
        for layer in range(3):
            lsig = widths[layer] * (0.54 if layer == 0 else 0.62)
            rsig = widths[layer] * (0.32 if layer == 0 else (0.62 if layer == 2 else 0.78))
            layers.append(asymmetric_gaussian_81(peaks[layer], lsig, rsig))
        sens = normalize_sensitivities_d65(layers)
        dyes = family_dyes_81(sp["dyeFamily"])
        base = None
    elif kind == "monochrome":
        weights = [float(v) for v in sp["rgbWeights"]]
        centers = [610.0, 545.0, 445.0]
        widths = [68.0, 62.0, 58.0]
        resp = [0.0] * kSpectralBands
        for c in range(3):
            band = asymmetric_gaussian_81(centers[c], widths[c], widths[c])
            for i in range(kSpectralBands):
                resp[i] += weights[c] * band[i]
        sens = normalize_sensitivities_d65([resp, resp, resp])
        dyes = family_dyes_81("monochrome")
        base = None
    else:
        raise ValueError(f"Unknown spectral.kind '{kind}' in stock {stock_json.get('id')}")

    sfloor = float(stock_json.get("sensitivityFloor") or 0.0)
    if sfloor > 0.0:
        floored = []
        for ch in sens:
            fl = sfloor * max(ch)
            floored.append([max(v, fl) for v in ch])
        sens = floored
    return sens, dyes, base


DEFAULT_GRAIN_DENSITY_PROFILE = [
    20.0, 0.3373, 0.2629, 0.8187, 1.1811, 0.3212,
    20.0, 0.3583, 0.3183, 1.6514, 1.4856, 0.3631,
    20.0, 0.1069, 0.5457, 4.2644, 1.3800, 0.3446,
]


def extract_grain_physics(stock_json: dict, default_law: int, default_fog: float) -> dict:
    law_raw = stock_json.get("grainDensityLaw")
    density_law = int(law_raw) if law_raw is not None else default_law
    density_law = min(max(density_law, 0), 3)
    fog_raw = stock_json.get("grainFogDensity")
    fog_density = float(fog_raw) if fog_raw is not None else default_fog
    fog_density = min(max(fog_density, 0.0), 1.0)

    prof_raw = stock_json.get("grainDensityProfile")
    flat_prof = list(DEFAULT_GRAIN_DENSITY_PROFILE)
    if isinstance(prof_raw, list) and len(prof_raw) > 0:
        if isinstance(prof_raw[0], list) and len(prof_raw) == 3:
            flat = []
            for row in prof_raw:
                r = [float(x) for x in row]
                if len(r) == 3:
                    r = r + [0.0, 1.3, 0.35]
                if len(r) == 6:
                    flat.extend(r)
            if len(flat) == 18:
                flat_prof = flat
        elif all(isinstance(x, (int, float)) for x in prof_raw):
            r = [float(x) for x in prof_raw]
            if len(r) == 3:
                r = r + [0.0, 1.3, 0.35]
            if len(r) == 6:
                flat_prof = r + r + r

    rev_raw = stock_json.get("grainReversalProfile")
    rev_exp = 1.1
    rev_sh = 3.0
    if isinstance(rev_raw, list) and len(rev_raw) == 2:
        rev_exp = min(max(float(rev_raw[0]), 0.1), 2.5)
        rev_sh = min(max(float(rev_raw[1]), 0.1), 10.0)

    pop = stock_json.get("crystalGrainPopulation") or {}
    rad_span = min(max(float(pop.get("radiusSpan", 6.0)), 1.0), 20.0)
    shares_raw = pop.get("sublayerShares")
    if isinstance(shares_raw, list) and len(shares_raw) == 4 and all(float(x) > 0 for x in shares_raw):
        s_tot = sum(float(x) for x in shares_raw)
        shares = [float(x) / s_tot for x in shares_raw]
    else:
        shares = [0.25, 0.25, 0.25, 0.25]
    coat_scale = min(max(float(pop.get("coatingDensityScale", 1.0)), 0.25), 4.0)
    read_raw = stock_json.get("granularityReadDensity")
    read_basis = "Net" if read_raw == "net" else ("Gross" if read_raw == "gross" else "Auto")

    out_g = {
        "density_law": density_law,
        "fog_density": round(fog_density, 6),
        "density_profile": [round(x, 6) for x in flat_prof],
        "reversal_exponent": round(rev_exp, 6),
        "reversal_shoulder": round(rev_sh, 6),
        "crystal_radius_span": round(rad_span, 6),
        "crystal_sublayer_shares": [round(x, 6) for x in shares],
        "crystal_coating_scale": round(coat_scale, 6),
    }
    if read_basis != "Auto":
        out_g["read_basis"] = read_basis
    return out_g


def fit_cubic_neutral_basis(curves_spec, is_reversal):
    """Match SpectralRuntime.neutralDensityBasis cubic polynomial alignment for integral instant reflection prints."""
    normal = [[[0.0] * 4 for _ in range(4)] for _ in range(3)]
    moment = [[0.0] * 4 for _ in range(3)]
    n_steps = 91
    for i in range(n_steps):
        lh = -1.5 + 2.25 * i / (n_steps - 1)
        dens = []
        for c in range(3):
            formed = eval_curve_spec(curves_spec[c], lh)
            if is_reversal:
                d = float(curves_spec[c]["dMin"]) + curve_spec_dmax(curves_spec[c]) - formed
            else:
                d = formed
            dens.append(d)
        neutral = sum(dens) / 3.0
        w = 10.0 ** (-neutral)
        for c in range(3):
            d = dens[c]
            terms = [1.0, d, d * d, d * d * d]
            for r in range(4):
                for col in range(4):
                    normal[c][r][col] += w * terms[r] * terms[col]
                moment[c][r] += w * terms[r] * neutral
    coeffs = []
    for c in range(3):
        sol = solve_nxn(normal[c], moment[c])
        coeffs.append(sol if sol is not None else [0.0, 1.0, 0.0, 0.0])
    return coeffs


def import_film_stock(stock_json, silver_unit,
                      dye_sets, base_supports, optical_stacks, sensitometries, granularities, film_stocks,
                      emit_statusm_alias=False):
    sid = stock_json["id"]
    name = stock_json.get("name", sid)
    is_mono = bool(stock_json.get("isMonochrome", False))
    is_rev = bool(stock_json.get("isReversal", False))
    is_refl = bool(stock_json.get("isReflectionPrint", False)) and is_rev
    ref_kelvin = float(stock_json.get("referenceIlluminantKelvin") or 5500.0)
    fmt_id = stock_json.get("nativeFormatID") or "35mm"
    gauge_w, gauge_h, thickness_um, n_ref = kGaugePresets.get(fmt_id, kGaugePresets["35mm"])
    iso = infer_stock_iso(sid, name)

    sens_3, dyes_raw, sep_base = resolve_stock_spectral(stock_json)
    ref_curves_spec = stock_json["curves"]

    # Helper to build conditions list (reference stops=0.0 + all development.conditions sorted by push_pull_stops)
    base_adj_strength = round(max(0.0, min(4.0, float(stock_json.get("adjacencyStrength") or 0.0))), 6)
    raw_conds = [{
        "stops": 0.0,
        "curves": ref_curves_spec,
        "coupler_scale": 1.0,
        "has_coupler_scale": False,
        "adjacency_strength": None,
        "donor_curves": None,
        "grain_strength": None,
        "grain_size_mm": None,
        "grain_fog_density": None,
        "grain_layer_weights": None,
    }]
    dev_spec = stock_json.get("development")
    if dev_spec and dev_spec.get("conditions"):
        for cspec in dev_spec["conditions"]:
            stops = float(cspec["stops"])
            if abs(stops) < 1e-4:
                continue
            has_cscale = cspec.get("couplerScale") is not None
            raw_conds.append({
                "stops": stops,
                "curves": cspec["curves"],
                "coupler_scale": float(cspec["couplerScale"]) if has_cscale else 1.0,
                "has_coupler_scale": has_cscale,
                "adjacency_strength": float(cspec["adjacencyStrength"]) if cspec.get("adjacencyStrength") is not None else None,
                "donor_curves": cspec.get("donorCurves"),
                "grain_strength": float(cspec["grainStrength"]) if cspec.get("grainStrength") is not None else None,
                "grain_size_mm": float(cspec["grainSizeMM"]) if cspec.get("grainSizeMM") is not None else None,
                "grain_fog_density": float(cspec["grainFogDensity"]) if cspec.get("grainFogDensity") is not None else None,
                "grain_layer_weights": [float(x) for x in cspec["grainLayerWeights"][:3]] if cspec.get("grainLayerWeights") else None,
            })
    raw_conds.sort(key=lambda t: t["stops"])

    def condition_chemistry(rc):
        st = rc["stops"]
        # Physical diffusion-time scaling of DIR & adjacency reach when push/pull != 0:
        # longer development widens inhibitor diffusion (~sqrt(t/t0) ~ 1.12^stops) and slightly
        # increases accumulated interimage/adjacency interaction unless explicitly overridden.
        if abs(st) > 1e-4:
            eff_cscale = rc["coupler_scale"] if rc["has_coupler_scale"] else max(0.75, min(1.30, 1.0 + 0.06 * st))
            eff_adj_rad = max(0.0, min(5.0, adj_rad * max(0.70, min(1.60, 1.12 ** st))))
        else:
            eff_cscale = rc["coupler_scale"]
            eff_adj_rad = adj_rad
        dir_mat = [v * eff_cscale for v in base_dir_flat]
        return dir_mat, eff_adj_rad

    def condition_overrides(rc):
        ov = {}
        if rc["grain_strength"] is not None:
            ov["grain_strength_override"] = min(max(rc["grain_strength"], 0.0), 1.0)
        if rc["grain_size_mm"] is not None:
            ov["grain_size_mm_override"] = min(max(rc["grain_size_mm"], 0.0), 1.0)
        if rc["grain_fog_density"] is not None:
            ov["grain_fog_density_override"] = min(max(rc["grain_fog_density"], 0.0), 1.0)
        if rc["grain_layer_weights"] is not None and len(rc["grain_layer_weights"]) == 3:
            ov["grain_layer_weights_override"] = rc["grain_layer_weights"]
        if rc["adjacency_strength"] is not None:
            ov["adjacency_strength_override"] = min(max(rc["adjacency_strength"], 0.0), 4.0)
        return ov

    base_dir_flat = [float(x) for row in stock_json.get("couplerInhibition", [[0.0] * 3] * 3) for x in row]
    base_kappa = [max(float(x), 1e-4) for x in (stock_json.get("couplerReleaseKappa") or [1.0, 1.0, 1.0])]
    base_gamma = [max(float(x), 0.1) for x in (stock_json.get("couplerReleaseGamma") or [1.0, 1.0, 1.0])]
    adj_rad = max(0.0, min(5.0, float(stock_json.get("adjacencyRadiusMM") or 0.0)))

    def sample_donor_activation_curve(cspec):
        dmin = float(cspec["dMin"])
        rng = max(curve_spec_dmax(cspec) - dmin, 1e-6)
        pts = []
        for i in range(121):
            lh = -3.5 + 6.0 * i / 120.0
            act = min(max((eval_curve_spec(cspec, lh) - dmin) / rng, 0.0), 1.0)
            pts.append({"log_h": round(lh, 6), "density": round(act, 6)})
        return {"layer": "Donor", "basis": "AnalyticalNet", "points": pts}

    donor_entries = []
    if not is_mono:
        for idx, dspec in enumerate((stock_json.get("donorLayers") or [])[:3]):
            dsens = [max(0.0, float(v)) for v in (dspec.get("sensitivity") or [])]
            if len(dsens) != kSpectralBands or max(dsens) <= 0.0:
                continue
            dinhib = ([float(v) for v in (dspec.get("inhibition") or [])] + [0.0, 0.0, 0.0])[:3]
            dkappa = max(float(dspec.get("releaseKappa") if dspec.get("releaseKappa") is not None else 1.0), 1e-4)
            dgamma = max(float(dspec.get("releaseGamma") if dspec.get("releaseGamma") is not None else 1.0), 0.1)
            dcurve = sample_donor_activation_curve(dspec["curve"])
            donor_entries.append({
                "name": str(dspec.get("name") or f"Donor{idx}"),
                "spectral_sensitivity": sampled_curve(dsens),
                "inhibition": [round(v, 6) for v in dinhib],
                "release_kappa": round(dkappa, 6),
                "release_gamma": round(dgamma, 6),
                "curve": dcurve,
            })

    # Determine halation stack directly from profile's per-channel halationStrength * halationLookScale
    mtf_raw = [float(x) for x in (stock_json.get("emulsionDiffusionMM") or [0.006, 0.005, 0.005])]
    # Two-scale emulsion MTF (emulsionDiffusionPrimaryShare / emulsionDiffusionSecondaryMM): the profile's
    # measured roll-off is share * G(primary) + (1 - share) * G(secondary) per layer. Written only where a
    # layer really has a second scale, so a single-Gaussian stock's record is unchanged.
    mtf_share_raw = [min(max(float(x), 0.0), 1.0) for x in (stock_json.get("emulsionDiffusionPrimaryShare") or [])]
    mtf_secondary_raw = [max(float(x), 0.0) for x in (stock_json.get("emulsionDiffusionSecondaryMM") or [])]
    if not mtf_secondary_raw and sid in kUnfittedCatalogMtf:
        fb_m1, fb_m2, fb_sh = kUnfittedCatalogMtf[sid]
        mtf_raw = list(fb_m1)
        mtf_secondary_raw = list(fb_m2)
        mtf_share_raw = list(fb_sh)

    turb_fields = derive_emulsion_turbidity(stock_json, iso, is_mono, is_rev, is_refl)
    halo_mat_fields = extract_halo_return_matrix(stock_json, is_mono)

    def mtf_two_scale(layers):
        share = [(mtf_share_raw[i] if i < len(mtf_share_raw) else 1.0) for i in range(layers)]
        secondary = [(mtf_secondary_raw[i] if i < len(mtf_secondary_raw) else 0.0) for i in range(layers)]
        if all(s >= 1.0 for s in share):
            return {}
        return {"mtf_secondary_sigma_mm": secondary, "mtf_primary_share": share}
    hal_look_scale = max(0.0, float(stock_json.get("halationLookScale") if stock_json.get("halationLookScale") is not None else 1.0))
    raw_hal = [max(0.0, float(x)) * hal_look_scale for x in (stock_json.get("halationStrength") or [0.0, 0.0, 0.0])]
    hal_strength = (raw_hal + [0.0, 0.0, 0.0])[:3]
    derived_halo = derive_base_halation(stock_json, is_mono, hal_look_scale, hal_strength)
    if derived_halo is not None:
        hal_strength = derived_halo[2]

    if is_mono:
        ref_dmin = float(ref_curves_spec[0]["dMin"])
        lh_grid = [-3.0 + 6.0 * i / 120.0 for i in range(121)]
        mono_sens = [max(0.0, v) for v in sens_3[0]]
        if max(mono_sens) <= 0.0:
            mono_sens = [max(0.0, v) for v in sens_3[1]]

        cond_entries = []
        for rc in raw_conds:
            stops = rc["stops"]
            c0 = rc["curves"][0]
            c_adj = rc["adjacency_strength"]
            _, eff_adj_rad = condition_chemistry(rc)
            # Preserve push/pull base fog delta above reference dMin!
            pts = [
                {"log_h": round(lh, 6), "density": round(max(0.0, eval_curve_spec(c0, lh) - ref_dmin), 6)}
                for lh in lh_grid
            ]
            cond_adj = round(max(0.0, min(4.0, float(c_adj))), 6) if c_adj is not None else base_adj_strength
            cond_obj = {
                "push_pull_stops": float(stops),
                "curves": [{"layer": "Mono", "basis": "AnalyticalNet", "points": pts}],
                "adjacency_radius_mm": eff_adj_rad,
                **condition_overrides(rc),
            }
            if cond_adj > 0.0:
                cond_obj["adjacency_strength"] = cond_adj
            cond_entries.append(cond_obj)

        # Published B&W sensitometry curves are calibrated in diffuse visual density
        # (matching SpectralGrid.dyes(family: .monochrome) where sum of 3x(1/3) == 1.0).
        mono_unit = [1.0] * kSpectralBands
        dye_sets.append({
            "id": f"dyes_{sid}",
            "polarity": "Negative",
            "unit_dyes": [sampled_curve(mono_unit)],
            "callier_q": [1.42],
        })
        mono_base_spec = [ref_dmin] * kSpectralBands
        hmeta = extract_halo_stack_meta(stock_json, True, False, False, mono_base_spec, hal_strength,
                                        thickness_um, n_ref, [8.0, 8.0, 8.0])
        bs_obj = {
            "id": f"base_{sid}",
            "base_mask_spectrum": sampled_curve(mono_base_spec),
            "thickness_um": hmeta["thickness_um"],
            "refractive_index": hmeta["refractive_index"],
        }
        if hmeta["has_backing_absorber"]:
            bs_obj["backing_absorber"] = sampled_curve(hmeta["backing_absorber"])
        base_supports.append(bs_obj)
        hw = min(hal_strength[0], 1.0)
        halo_comps = derived_halo[0] if derived_halo is not None else [0.05]
        halo_w = derived_halo[1] if derived_halo is not None else [round(hw, 6)]
        opt = {
            "id": f"opt_{sid}",
            "emulsion_depths_um": hmeta["emulsion_depths_um"],
            "mtf_sigma_mm": [mtf_raw[0]],
            **mtf_two_scale(1),
            "halo_components_mm": halo_comps,
            "halo_weights": halo_w,
            "halo_strength_rgb": [round(hal_strength[0], 8)],
            **turb_fields,
            "backing_kind": hmeta["backing_kind"],
            "halo_stack_params": hmeta["halo_stack_params"],
        }
        optical_stacks.append(opt)
        sensitometries.append({
            "id": f"sens_{sid}",
            "iso": iso,
            "reference_illuminant_kelvin": ref_kelvin,
            "spectral_sensitivities": [sampled_curve(mono_sens)],
            "conditions": cond_entries,
        })
        mottle_share = float(stock_json.get("grainMottleShare") if stock_json.get("grainMottleShare") is not None else 0.12)
        mottle_ratio = float(stock_json.get("grainMottleSizeRatio") if stock_json.get("grainMottleSizeRatio") is not None else 4.0)
        g_phys = extract_grain_physics(stock_json, default_law=1, default_fog=0.03)
        granularities.append({
            "id": f"grain_{sid}",
            "rms_at_d1": min(max(float(stock_json.get("grainStrength", 0.015)), 0.0), 1.0),
            "clump_radius_mm": min(max(float(stock_json.get("grainSizeMM", 0.0055)), 0.0), 1.0),
            "mottle_share": min(max(mottle_share, 0.0), 1.0),
            "mottle_radius_ratio": min(max(mottle_ratio, 2.0), 64.0),
            "luma_corr_share": 1.0,
            "layer_weights": [1.0, 1.0, 1.0],
            **g_phys,
        })
        film_stocks.append({
            "id": sid,
            "display_name": name,
            "dye_set_id": f"dyes_{sid}",
            "base_support_id": f"base_{sid}",
            "optical_stack_id": f"opt_{sid}",
            "sensitometry_id": f"sens_{sid}",
            "granularity_id": f"grain_{sid}",
            "default_gauge_mm_w": gauge_w,
            "default_gauge_mm_h": gauge_h,
        })
        return None

    # Color stocks (Negative, Positive Slide, or Positive Instant Reflection Print)
    dye_peaks = [max(ch) for ch in dyes_raw]
    unit_dyes = [[v / pk for v in ch] for ch, pk in zip(dyes_raw, dye_peaks)]
    ref_dmins = [float(ref_curves_spec[c]["dMin"]) for c in range(3)]

    if is_rev:
        # Positive transparency or instant reflection print
        base_dmin = min(ref_dmins)
        use_fitted_sa_base = (not is_refl) and (stock_json["spectral"]["kind"] != "color") and (max(ref_dmins) - min(ref_dmins) > 1e-4)
        base_spec = fit_smooth_status_a_base(ref_dmins) if use_fitted_sa_base else [base_dmin] * kSpectralBands
        lh_grid = [-3.0 + 5.5 * i / 165.0 for i in range(166)]

        cond_entries = []
        for rc in raw_conds:
            stops = rc["stops"]
            cspecs = rc["curves"]
            c_adj = rc["adjacency_strength"]
            cdonors = rc["donor_curves"]
            dmaxes = [curve_spec_dmax(cspecs[c]) for c in range(3)]
            if is_refl:
                # Integral instant reflection print: cubic neutral alignment in AnalyticalNet
                cubic = fit_cubic_neutral_basis(cspecs, is_reversal=True)
                curves_out = []
                for c in range(3):
                    a0, a1, a2, a3 = cubic[c]
                    pts = []
                    for lh in lh_grid:
                        formed = eval_curve_spec(cspecs[c], lh)
                        dev = float(cspecs[c]["dMin"]) + dmaxes[c] - formed
                        aligned = max(0.0, a0 + a1 * dev + a2 * dev * dev + a3 * dev * dev * dev)
                        d_net = max(0.0, aligned - base_dmin) * dye_peaks[c]
                        pts.append({"log_h": round(lh, 6), "density": round(d_net, 6)})
                    curves_out.append({"layer": kLayerNames[c], "basis": "AnalyticalNet", "points": pts})
            elif stock_json["spectral"]["kind"] == "color":
                # Synthetic example reversal with partitioned family dyes: AnalyticalNet directly
                curves_out = []
                for c in range(3):
                    pts = []
                    for lh in lh_grid:
                        formed = eval_curve_spec(cspecs[c], lh)
                        d_net = max(0.0, (float(cspecs[c]["dMin"]) + dmaxes[c] - formed) - base_dmin) * dye_peaks[c]
                        pts.append({"log_h": round(lh, 6), "density": round(d_net, 6)})
                    curves_out.append({"layer": kLayerNames[c], "basis": "AnalyticalNet", "points": pts})
            else:
                # Measured color reversal slide transparency: exact Status A complement.
                # Verify all knots sit strictly inside the nonnegative dye cone (< 5e-4 D);
                # if any extreme toe/shoulder knot touches the dye gamut boundary (e.g. unequal D-min
                # residual crosstalk), project onto the nonnegative dye boundary matching StatusADyeUnmix.
                sa_w = status_a_weights_81()
                raw_sa_triples = []
                for lh in lh_grid:
                    triple = []
                    for c in range(3):
                        formed = eval_curve_spec(cspecs[c], lh)
                        if use_fitted_sa_base:
                            d_net_sa = max(0.0, (float(cspecs[c]["dMin"]) - ref_dmins[c]) + (dmaxes[c] - formed))
                        else:
                            d_net_sa = max(0.0, (float(cspecs[c]["dMin"]) + dmaxes[c] - formed) - base_dmin)
                        triple.append(d_net_sa)
                    raw_sa_triples.append(triple)

                max_unmix_err = 0.0
                unmixed_triples = []
                for triple in raw_sa_triples:
                    u_d, u_err = unmix_status_a_nonneg(triple, unit_dyes, base_spec, sa_w)
                    max_unmix_err = max(max_unmix_err, u_err)
                    unmixed_triples.append(u_d)

                curves_out = []
                if max_unmix_err <= 5e-4:
                    for c in range(3):
                        pts = [{"log_h": round(lh_grid[i], 6), "density": round(raw_sa_triples[i][c], 6)}
                               for i in range(len(lh_grid))]
                        curves_out.append({"layer": kLayerNames[c], "basis": "StatusA", "points": pts})
                else:
                    for c in range(3):
                        pts = [{"log_h": round(lh_grid[i], 6), "density": round(unmixed_triples[i][c], 6)}
                               for i in range(len(lh_grid))]
                        curves_out.append({"layer": kLayerNames[c], "basis": "AnalyticalNet", "points": pts})

            cond_adj = round(max(0.0, min(4.0, float(c_adj))), 6) if c_adj is not None else base_adj_strength
            cond_obj = {
                "push_pull_stops": float(stops),
                "curves": curves_out,
                **condition_overrides(rc),
            }
            any_dir = any(abs(v) > 1e-6 for v in base_dir_flat)
            dir_mat, eff_adj_rad = condition_chemistry(rc)
            if any_dir:
                cond_obj["dir_matrix_3x3"] = dir_mat
                cond_obj["dir_release_kappa"] = base_kappa
                cond_obj["dir_release_gamma"] = base_gamma
            if any_dir or cond_adj > 1e-6 or len(donor_entries) > 0:
                cond_obj["adjacency_radius_mm"] = eff_adj_rad
            if cond_adj > 0.0:
                cond_obj["adjacency_strength"] = cond_adj
            if cdonors and len(donor_entries) > 0:
                cond_obj["donor_curves"] = [sample_donor_activation_curve(dc) for dc in cdonors[:len(donor_entries)]]
            cond_entries.append(cond_obj)

        dye_sets.append({
            "id": f"dyes_{sid}",
            "polarity": "Positive",
            "unit_dyes": [sampled_curve(ch) for ch in unit_dyes],
            "callier_q": [1.0, 1.0, 1.0],
        })
        hmeta = extract_halo_stack_meta(stock_json, False, True, is_refl, base_spec, hal_strength,
                                        thickness_um, n_ref, [12.0, 7.0, 3.0])
        bs_obj = {
            "id": f"base_{sid}",
            "base_mask_spectrum": sampled_curve(base_spec),
            "thickness_um": hmeta["thickness_um"],
            "refractive_index": hmeta["refractive_index"],
        }
        if hmeta["has_backing_absorber"]:
            bs_obj["backing_absorber"] = sampled_curve(hmeta["backing_absorber"])
        base_supports.append(bs_obj)
        opt = {
            "id": f"opt_{sid}",
            "emulsion_depths_um": hmeta["emulsion_depths_um"],
            "mtf_sigma_mm": mtf_raw[:3],
            **mtf_two_scale(3),
            "halo_strength_rgb": [round(hal_strength[c], 8) for c in range(3)],
            **turb_fields,
            **halo_mat_fields,
            "backing_kind": hmeta["backing_kind"],
            "halo_stack_params": hmeta["halo_stack_params"],
        }
        if max(hal_strength) > 0.0:
            if derived_halo is not None:
                opt["halo_components_mm"] = derived_halo[0]
                opt["halo_weights"] = derived_halo[1]
            else:
                opt["halo_components_mm"] = [0.035, 0.14]
                opt["halo_weights"] = [round(hal_strength[0] * 0.714, 6), round(hal_strength[0] * 0.286, 6)]
        optical_stacks.append(opt)
        sens_obj = {
            "id": f"sens_{sid}",
            "iso": iso,
            "reference_illuminant_kelvin": ref_kelvin,
            "spectral_sensitivities": [sampled_curve(ch) for ch in sens_3],
            "conditions": cond_entries,
        }
        if donor_entries:
            sens_obj["donor_layers"] = donor_entries
        sensitometries.append(sens_obj)
        luma_corr = float(stock_json.get("grainLumaCorrelation") if stock_json.get("grainLumaCorrelation") is not None else 0.55)
        lw = [float(x) for x in (stock_json.get("grainLayerWeights") or [1.0, 1.0, 1.15])]
        g_phys = extract_grain_physics(stock_json, default_law=3, default_fog=0.02)
        granularities.append({
            "id": f"grain_{sid}",
            "rms_at_d1": min(max(float(stock_json.get("grainStrength", 0.008)), 0.0), 1.0),
            "clump_radius_mm": min(max(float(stock_json.get("grainSizeMM", 0.003)), 0.0), 1.0),
            "luma_corr_share": min(max(luma_corr, 0.0), 1.0),
            "layer_weights": lw[:3],
            **g_phys,
        })
        film_stocks.append({
            "id": sid,
            "display_name": name,
            "dye_set_id": f"dyes_{sid}",
            "base_support_id": f"base_{sid}",
            "optical_stack_id": f"opt_{sid}",
            "sensitometry_id": f"sens_{sid}",
            "granularity_id": f"grain_{sid}",
            "default_gauge_mm_w": gauge_w,
            "default_gauge_mm_h": gauge_h,
        })
        return None

    # Color Negative (separatedBase OR total-record samples/color where base = sum(dMin[c] * dyes_raw[c]))
    if sep_base is not None:
        base_spec = sep_base
    else:
        base_spec = [
            sum(ref_dmins[c] * dyes_raw[c][w] for c in range(3))
            for w in range(kSpectralBands)
        ]

    lh_grid = [-3.5 + 6.0 * i / 120.0 for i in range(121)]
    cond_entries = []
    ref_curves_anal = None
    for rc in raw_conds:
        stops = rc["stops"]
        cspecs = rc["curves"]
        c_adj = rc["adjacency_strength"]
        cdonors = rc["donor_curves"]
        dir_mat, eff_adj_rad = condition_chemistry(rc)
        curves_anal = []
        for c in range(3):
            # Subtract reference dMin so push/pull fog elevation above reference base is preserved!
            pts = []
            for lh in lh_grid:
                d_net_anal = max(0.0, eval_curve_spec(cspecs[c], lh) - ref_dmins[c]) * dye_peaks[c]
                pts.append({"log_h": round(lh, 6), "density": round(d_net_anal, 6)})
            curves_anal.append({"layer": kLayerNames[c], "basis": "AnalyticalNet", "points": pts})
        if abs(stops) < 1e-4:
            ref_curves_anal = curves_anal
        cond_adj = round(max(0.0, min(4.0, float(c_adj))), 6) if c_adj is not None else base_adj_strength
        cond_obj = {
            "push_pull_stops": float(stops),
            "curves": curves_anal,
            "dir_matrix_3x3": dir_mat,
            "dir_release_kappa": base_kappa,
            "dir_release_gamma": base_gamma,
            "adjacency_radius_mm": eff_adj_rad,
            **condition_overrides(rc),
        }
        if cond_adj > 0.0:
            cond_obj["adjacency_strength"] = cond_adj
        if cdonors and len(donor_entries) > 0:
            cond_obj["donor_curves"] = [sample_donor_activation_curve(dc) for dc in cdonors[:len(donor_entries)]]
        cond_entries.append(cond_obj)

    dye_sets.append({
        "id": f"dyes_{sid}",
        "polarity": "Negative",
        "unit_dyes": [sampled_curve(ch) for ch in unit_dyes],
        "silver_spectrum": sampled_curve(silver_unit),
        "mask_headroom_d": [round(ref_dmins[c], 4) for c in range(3)],
        "callier_q": [1.0, 1.0, 1.0, 1.45],
    })
    hmeta = extract_halo_stack_meta(stock_json, False, False, False, base_spec, hal_strength,
                                    thickness_um, n_ref, [14.0, 8.0, 3.0])
    bs_obj = {
        "id": f"base_{sid}",
        "base_mask_spectrum": sampled_curve(base_spec),
        "thickness_um": hmeta["thickness_um"],
        "refractive_index": hmeta["refractive_index"],
        "haze_sigma_mm": max(0.0, float(stock_json.get("halationHazeMM") or 0.002)),
    }
    if hmeta["has_backing_absorber"]:
        bs_obj["backing_absorber"] = sampled_curve(hmeta["backing_absorber"])
    base_supports.append(bs_obj)
    hw = min(hal_strength[0], 1.0)
    if derived_halo is not None:
        halo_comps = derived_halo[0]
        halo_w = derived_halo[1]
    else:
        halo_comps = [0.035, 0.14]
        halo_w = [round(min(hw * 0.714, 0.5), 6), round(min(hw * 0.286, 0.25), 6)]
    optical_stacks.append({
        "id": f"opt_{sid}",
        "emulsion_depths_um": hmeta["emulsion_depths_um"],
        "mtf_sigma_mm": mtf_raw[:3],
        **mtf_two_scale(3),
        "halo_components_mm": halo_comps,
        "halo_weights": halo_w,
        "halo_strength_rgb": [round(hal_strength[c], 8) for c in range(3)],
        **turb_fields,
        **halo_mat_fields,
        "backing_kind": hmeta["backing_kind"],
        "halo_stack_params": hmeta["halo_stack_params"],
    })
    sens_obj = {
        "id": f"sens_{sid}",
        "iso": iso,
        "reference_illuminant_kelvin": ref_kelvin,
        "spectral_sensitivities": [sampled_curve(ch) for ch in sens_3],
        "conditions": cond_entries,
    }
    if donor_entries:
        sens_obj["donor_layers"] = donor_entries
    sensitometries.append(sens_obj)
    mottle_share = float(stock_json.get("grainMottleShare") if stock_json.get("grainMottleShare") is not None else 0.08)
    mottle_ratio = float(stock_json.get("grainMottleSizeRatio") if stock_json.get("grainMottleSizeRatio") is not None else 4.0)
    luma_corr = float(stock_json.get("grainLumaCorrelation") if stock_json.get("grainLumaCorrelation") is not None else 0.60)
    lw = [float(x) for x in (stock_json.get("grainLayerWeights") or [0.9, 1.0, 2.0])]
    g_phys = extract_grain_physics(stock_json, default_law=0, default_fog=0.03)
    granularities.append({
        "id": f"grain_{sid}",
        "rms_at_d1": min(max(float(stock_json.get("grainStrength", 0.009)), 0.0), 1.0),
        "clump_radius_mm": min(max(float(stock_json.get("grainSizeMM", 0.0045)), 0.0), 1.0),
        "mottle_share": min(max(mottle_share, 0.0), 1.0),
        "mottle_radius_ratio": min(max(mottle_ratio, 2.0), 64.0),
        "luma_corr_share": min(max(luma_corr, 0.0), 1.0),
        "layer_weights": lw[:3],
        **g_phys,
    })
    film_stocks.append({
        "id": sid,
        "display_name": name,
        "dye_set_id": f"dyes_{sid}",
        "base_support_id": f"base_{sid}",
        "optical_stack_id": f"opt_{sid}",
        "sensitometry_id": f"sens_{sid}",
        "granularity_id": f"grain_{sid}",
        "default_gauge_mm_w": gauge_w,
        "default_gauge_mm_h": gauge_h,
    })

    if emit_statusm_alias and ref_curves_anal is not None:
        sm_weights = status_m_weights_81()
        sm_pts = [[], [], []]
        for i, lh in enumerate(lh_grid):
            d_anal = [ref_curves_anal[c]["points"][i]["density"] for c in range(3)]
            d_sm = forward_integral_net(d_anal, unit_dyes, base_spec, sm_weights)
            for c in range(3):
                sm_pts[c].append({"log_h": round(lh, 6), "density": round(d_sm[c], 6)})
        curves_sm = [{"layer": kLayerNames[c], "basis": "StatusM", "points": sm_pts[c]} for c in range(3)]
        sensitometries.append({
            "id": f"sens_{sid}_statusm",
            "iso": iso,
            "reference_illuminant_kelvin": ref_kelvin,
            "spectral_sensitivities": [sampled_curve(ch) for ch in sens_3],
            "conditions": [{
                "push_pull_stops": 0.0,
                "curves": curves_sm,
                "dir_matrix_3x3": base_dir_flat,
                "dir_release_kappa": base_kappa,
                "dir_release_gamma": base_gamma,
                "adjacency_radius_mm": adj_rad,
            }],
        })
        film_stocks.append({
            "id": f"{sid}_statusm",
            "display_name": f"{name} (Status M Unmixed Test)",
            "dye_set_id": f"dyes_{sid}",
            "base_support_id": f"base_{sid}",
            "optical_stack_id": f"opt_{sid}",
            "sensitometry_id": f"sens_{sid}_statusm",
            "granularity_id": f"grain_{sid}",
            "default_gauge_mm_w": gauge_w,
            "default_gauge_mm_h": gauge_h,
        })

    # Return mid-grey transmittance info if this is the anchor negative (vision500t)
    if sid == "vision500t" and ref_curves_anal is not None:
        mg_d = [
            interp_curve([p["log_h"] for p in ref_curves_anal[c]["points"]],
                         [p["density"] for p in ref_curves_anal[c]["points"]], 0.0)
            for c in range(3)
        ]
        mg_trans = [
            10.0 ** (-(base_spec[w] + sum(mg_d[k] * unit_dyes[k][w] for k in range(3))))
            for w in range(kSpectralBands)
        ]
        return mg_trans
    return None


def import_transmission_print(pid, display_name, dyes_raw, sens_raw, curve_params, lad_aim,
                              sens_above_min, mg_trans, t3200_norm,
                              dye_sets, base_supports, sensitometries, transmission_prints,
                              keep_raw_sens=False):
    peaks = [max(ch) for ch in dyes_raw]
    unit_dyes = [[v / pk for v in ch] for ch, pk in zip(dyes_raw, peaks)]
    if keep_raw_sens:
        sens = [[max(0.0, v) for v in ch] for ch in sens_raw]
    else:
        sens = [[max(0.0, v) for v in continued_tails_81(ch)] for ch in sens_raw]

    dmin = [p[0] for p in curve_params]
    base_spec = fit_smooth_status_a_base(dmin)

    lad_lh = [inv_param_curve_tuple(curve_params[c], lad_aim[c]) for c in range(3)]
    ref_target = [dmin[c] + 1.0 if sens_above_min else 1.0 for c in range(3)]
    ref_lh = [inv_param_curve_tuple(curve_params[c], ref_target[c]) for c in range(3)]
    target_rel_e = [10.0 ** (lad_lh[c] - ref_lh[c]) for c in range(3)]
    add_lamp = solve_additive_printer_lamp(mg_trans, sens, target_rel_e, t3200_norm)

    timing = []
    for c in range(3):
        e = sum(add_lamp[w] * mg_trans[w] * sens[c][w] for w in range(kSpectralBands))
        timing.append(round(-math.log10(max(e, 1e-12)), 6))

    lh_grid = [-1.5 + 3.0 * i / 150.0 for i in range(151)]
    curves_out = []
    for c in range(3):
        pts = [
            {
                "log_h": round(delta, 6),
                "density": round(max(0.0, eval_param_curve_tuple(curve_params[c], delta + lad_lh[c]) - dmin[c]), 6),
            }
            for delta in lh_grid
        ]
        curves_out.append({"layer": kLayerNames[c], "basis": "StatusA", "points": pts})

    dye_sets.append({
        "id": f"dyes_{pid}",
        "polarity": "Positive",
        "unit_dyes": [sampled_curve(ch) for ch in unit_dyes],
        "callier_q": [1.0, 1.0, 1.0],
    })
    base_supports.append({
        "id": f"base_{pid}",
        "base_mask_spectrum": sampled_curve(base_spec),
        "thickness_um": 120.0,
        "refractive_index": 1.50,
    })
    sensitometries.append({
        "id": f"sens_{pid}",
        "iso": 12.0,
        "reference_illuminant_kelvin": 3200.0,
        "spectral_sensitivities": [sampled_curve(ch) for ch in sens],
        "conditions": [{
            "push_pull_stops": 0.0,
            "curves": curves_out,
        }],
    })
    transmission_prints.append({
        "id": pid,
        "display_name": display_name,
        "is_intermediate": False,
        "dye_set_id": f"dyes_{pid}",
        "base_support_id": f"base_{pid}",
        "optical_stack_id": "opt_vision500t",
        "sensitometry_id": f"sens_{pid}",
        "granularity_id": "grain_vision500t",
        "timing_offset_logh": timing,
        "nominal_lad_status_a": list(lad_aim),
    })


def import_silver_print(pid, display_name, sens_raw, curve_params, mid_density, dye_sets, base_supports,
                        sensitometries, transmission_prints):
    """A black-and-white release print: one silver record, stated as three equal ones that each carry a
    third of its flat density. It has no LAD aim, so mid-grey is `mid_density` above clear film."""
    dmin = curve_params[0]
    mid_lh = inv_param_curve_tuple(curve_params, dmin + mid_density)
    points = []
    for i in range(151):
        delta = -1.5 + 3.0 * i / 150.0
        d = eval_param_curve_tuple(curve_params, delta + mid_lh) - dmin
        points.append({"log_h": round(delta, 6), "density": round(max(0.0, d / 3.0), 6)})
    sens = [max(0.0, v) for v in continued_tails_81(sens_raw)]
    dye_sets.append({
        "id": f"dyes_{pid}",
        "polarity": "Positive",
        "unit_dyes": [sampled_curve([1.0] * kSpectralBands)] * 3,
        "callier_q": [1.0, 1.0, 1.0],
    })
    base_supports.append({
        "id": f"base_{pid}",
        "base_mask_spectrum": sampled_curve([0.0] * kSpectralBands),
        "thickness_um": 120.0,
        "refractive_index": 1.50,
    })
    sensitometries.append({
        "id": f"sens_{pid}",
        "iso": 12.0,
        "reference_illuminant_kelvin": 3200.0,
        "spectral_sensitivities": [sampled_curve(sens)] * 3,
        "conditions": [{
            "push_pull_stops": 0.0,
            "curves": [{"layer": name, "basis": "AnalyticalNet", "points": points} for name in kLayerNames],
        }],
    })
    transmission_prints.append({
        "id": pid,
        "display_name": display_name,
        "is_intermediate": False,
        "dye_set_id": f"dyes_{pid}",
        "base_support_id": f"base_{pid}",
        "optical_stack_id": "opt_vision500t",
        "sensitometry_id": f"sens_{pid}",
        "granularity_id": "grain_vision500t",
        "timing_offset_logh": [0.0, 0.0, 0.0],
    })


def import_measured_color_paper(pid, display_name, dyes_raw, neutral_amounts, sens_raw,
                                curve_params, base_refl, positive_working,
                                dye_sets, reflection_papers):
    scaled = [[v * a for v in ch] for ch, a in zip(dyes_raw, neutral_amounts)]
    peaks = [max(ch) for ch in scaled]
    unit_dyes = [[v / pk for v in ch] for ch, pk in zip(scaled, peaks)]
    sens = normalize_sensitivities_d65([[max(0.0, v) for v in continued_tails_81(ch)] for ch in sens_raw])

    dmin = [p[0] for p in curve_params]
    dmax = [p[0] + p[1] * (p[4] - p[2]) for p in curve_params]
    lh_grid = [-2.5 + 5.0 * i / 150.0 for i in range(151)]

    curves_out = []
    for c in range(3):
        if positive_working:
            # Positive-working Cibachrome: more exposure -> less density; anchor mid-density 0.744 at delta = 0.0
            formed_mid = max(dmin[c], dmax[c] - 0.744)
            xmid = inv_param_curve_tuple(curve_params[c], formed_mid)
            pts = [
                {
                    "log_h": round(delta, 6),
                    "density": round(max(0.0, dmax[c] - eval_param_curve_tuple(curve_params[c], delta + xmid)), 6),
                }
                for delta in lh_grid
            ]
        else:
            xmid = inv_param_curve_tuple(curve_params[c], dmin[c] + 0.744)
            pts = [
                {
                    "log_h": round(delta, 6),
                    "density": round(max(0.0, eval_param_curve_tuple(curve_params[c], delta + xmid) - dmin[c]), 6),
                }
                for delta in lh_grid
            ]
        curves_out.append({"layer": kLayerNames[c], "basis": "StatusA", "points": pts})

    dye_sets.append({
        "id": f"dyes_{pid}",
        "polarity": "Positive" if positive_working else "Negative",
        "unit_dyes": [sampled_curve(ch) for ch in unit_dyes],
        "callier_q": [1.0, 1.0, 1.0],
    })
    reflection_papers.append({
        "id": pid,
        "display_name": display_name,
        "dye_set_id": f"dyes_{pid}",
        "substrate_reflectance": sampled_curve(base_refl),
        "emulsion_components": [{
            "name": "color_rgb",
            "spectral_sensitivities": [sampled_curve(ch) for ch in sens],
            "curves": curves_out,
        }],
        "paper_mtf_sigma_mm": 0.004,
    })


def build_synthetic_inputs():
    """Self-contained synthetic fallback stock/print profiles for hermetic builds without external stock JSONs."""
    lh_grid = [-4.0 + 8.0 * i / 160.0 for i in range(161)]

    def logistic(lh, dmin, dmax, mid, slope):
        return dmin + (dmax - dmin) / (1.0 + math.exp(-slope * (lh - mid)))

    c_dye = [eval_gaussian_81(655.0, 95.0, 1.0)[i] + 0.14 * eval_gaussian_81(430.0, 65.0, 1.0)[i] for i in range(81)]
    m_dye = [eval_gaussian_81(545.0, 80.0, 1.0)[i] - 0.04 * eval_gaussian_81(445.0, 55.0, 1.0)[i] for i in range(81)]
    y_dye = [eval_gaussian_81(440.0, 75.0, 1.0)[i] for i in range(81)]
    orange_mask = [0.18 + 0.58 * eval_gaussian_81(455.0, 110.0, 1.0)[i] for i in range(81)]
    sens_neg = [eval_gaussian_81(640.0, 55.0, 1.0), eval_gaussian_81(545.0, 55.0, 1.0), eval_gaussian_81(445.0, 50.0, 1.0)]

    v500t = {
        "id": "vision500t",
        "name": "Kodak VISION3 500T",
        "nativeFormatID": "super35",
        "referenceIlluminantKelvin": 3200.0,
        "couplerInhibition": [[0.23, 0.16, 0.12], [0.28, 0.40, 0.29], [0.22, 0.32, 0.44]],
        "couplerReleaseKappa": [0.31, 0.30, 0.26],
        "adjacencyRadiusMM": 0.024,
        "emulsionDiffusionMM": [0.010, 0.0053, 0.0061],
        "halationStrength": [0.0008, 0.00008344, 0.0],
        "grainStrength": 0.00709,
        "grainSizeMM": 0.004,
        "grainLumaCorrelation": 0.60,
        "grainLayerWeights": [0.9, 1.0, 2.71],
        "spectral": {"kind": "separatedBase", "imageDyeDensity": [c_dye, m_dye, y_dye], "minimumDensity": orange_mask, "layerSensitivity": sens_neg},
        "curves": [
            {"dMin": 0.19, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.19, 1.85, 0.2, 1.35) for lh in lh_grid]}},
            {"dMin": 0.58, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.58, 2.72, 0.2, 1.35) for lh in lh_grid]}},
            {"dMin": 0.84, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.84, 2.91, 0.2, 1.40) for lh in lh_grid]}},
        ],
    }
    hp5 = {
        "id": "hp5plus400",
        "name": "Ilford HP5 Plus 400",
        "isMonochrome": True,
        "nativeFormatID": "35mm",
        "emulsionDiffusionMM": [0.006],
        "halationStrength": [0.03],
        "adjacencyRadiusMM": 0.02,
        "grainStrength": 0.015,
        "grainSizeMM": 0.0055,
        "spectral": {"kind": "measured", "dyeFamily": "monochrome",
                     "layerSensitivity": [eval_gaussian_81(530.0, 180.0, 1.0)] * 3},
        "curves": [{"dMin": 0.18, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.18, 2.75, 0.3, 1.45) for lh in lh_grid]}}] * 3,
    }
    provia = {
        "id": "provia100f",
        "name": "Fujichrome Provia 100F",
        "isReversal": True,
        "nativeFormatID": "35mm",
        "emulsionDiffusionMM": [0.005, 0.004, 0.004],
        "halationStrength": [0.008, 0.00114379, 0.0000195],
        "grainStrength": 0.008,
        "grainSizeMM": 0.003,
        "spectral": {"kind": "samples",
                     "imageDyeDensity": [[max(0.0, v) for v in ch] for ch in [c_dye, [max(0.0, x) for x in m_dye], y_dye]],
                     "layerSensitivity": sens_neg},
        "curves": [
            {"dMin": 0.0735, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.0735, 3.30, -0.55, 2.3) for lh in lh_grid]}},
            {"dMin": 0.0735, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.0735, 3.40, -0.55, 2.3) for lh in lh_grid]}},
            {"dMin": 0.0735, "sampled": {"logExposure": lh_grid, "density": [logistic(lh, 0.0735, 3.35, -0.55, 2.3) for lh in lh_grid]}},
        ],
    }
    p2383_dyes = [[max(0.01, v) for v in ch] for ch in [c_dye, [max(0.01, x) for x in m_dye], y_dye]]
    p2383_sens = [eval_gaussian_81(690.0, 48.0, 1.0), eval_gaussian_81(545.0, 46.0, 1.0), eval_gaussian_81(465.0, 42.0, 1.0)]
    return [v500t, hp5, provia], p2383_dyes, p2383_sens


def build_pack_json(stocks_dir: Path | None,
                    v2383_swift_path: Path | None,
                    core_swift_dir: Path | None = None,
                    synthetic: bool = False):
    use_synthetic = (
        synthetic
        or stocks_dir is None
        or not stocks_dir.exists()
        or not (stocks_dir / "vision500t.json").exists()
    )

    if core_swift_dir is None and v2383_swift_path is not None and v2383_swift_path.exists():
        core_swift_dir = v2383_swift_path.parent

    if use_synthetic:
        stock_jsons, p2383_dyes_raw, p2383_sens = build_synthetic_inputs()
    else:
        stock_jsons = [json.loads(p.read_text()) for p in sorted(stocks_dir.glob("*.json"))]
        if v2383_swift_path is not None and v2383_swift_path.exists():
            v2383_txt = v2383_swift_path.read_text()
            p2383_dyes_raw = extract_swift_2d_array(v2383_txt, "dyeDensity")
            p2383_sens = extract_swift_2d_array(v2383_txt, "layerSensitivity")
        elif core_swift_dir is not None and (core_swift_dir / "Vision2383PrintSpectra.swift").exists():
            v2383_txt = (core_swift_dir / "Vision2383PrintSpectra.swift").read_text()
            p2383_dyes_raw = extract_swift_2d_array(v2383_txt, "dyeDensity")
            p2383_sens = extract_swift_2d_array(v2383_txt, "layerSensitivity")
        else:
            _, p2383_dyes_raw, p2383_sens = build_synthetic_inputs()

    dye_sets = []
    base_supports = []
    optical_stacks = []
    sensitometries = []
    granularities = []
    film_stocks = []
    reflection_papers = []
    transmission_prints = []

    # Shared colloidal silver spectrum (sloped Mie-scattering silver, normalized peak = 1.0)
    silver_raw = [1.15 - 0.30 * ((wl - 380.0) / 400.0) for wl in kWavelengths]
    silver_pk = max(silver_raw)
    silver_unit = [v / silver_pk for v in silver_raw]

    # ------------------------------------------------------------------
    # 1. Import all Film Stocks (all 50 JSON profiles or 3 synthetic fallbacks)
    # ------------------------------------------------------------------
    mg_trans = None
    hp5_json = None
    for sj in stock_jsons:
        sid = sj["id"]
        if sid == "hp5plus400":
            hp5_json = sj
        res_mg = import_film_stock(
            sj, silver_unit,
            dye_sets, base_supports, optical_stacks, sensitometries, granularities, film_stocks,
            emit_statusm_alias=(sid == "vision500t"),
        )
        if res_mg is not None:
            mg_trans = res_mg

    if mg_trans is None:
        mg_trans = [0.25] * kSpectralBands

    t3200_norm = planckian_norm_81(3200.0)

    # ------------------------------------------------------------------
    # 2. Cinema Release Transmission Print Stocks (Vision 2383 + all 5 sibling stocks if present)
    # ------------------------------------------------------------------
    p2383_curve_params = [
        (0.075077462, 8.0,       1.0037479,  0.18808844, 1.5102138,  0.19810258),
        (0.059956807, 6.4092376, 0.65255915, 0.21583477, 1.2849948,  0.20276041),
        (0.1145942,   8.0,       0.42881204, 0.21798468, 0.92582811, 0.17628637),
    ]
    import_transmission_print(
        "vision2383", "Kodak VISION 2383 Print Film",
        p2383_dyes_raw, p2383_sens, p2383_curve_params, [1.09, 1.06, 1.03], False,
        mg_trans, t3200_norm, dye_sets, base_supports, sensitometries, transmission_prints,
        keep_raw_sens=True,
    )

    if not use_synthetic and core_swift_dir is not None and core_swift_dir.exists():
        extra_prints = [
            ("vision2393", "Kodak VISION Premier 2393 Print Film",
             "Vision2393PrintSpectra.swift", None, ["redCurve", "greenCurve", "blueCurve"], [1.09, 1.06, 1.03], False),
            ("eterna-cp", "Fujifilm ETERNA-CP 3513DI Print Film",
             "EternaCPPrintSpectra.swift", None, ["cyanCurve", "magentaCurve", "yellowCurve"], [1.10, 1.05, 1.05], True),
            ("eterna-cp-3521xd", "Fujifilm ETERNA-CP 3521XD Print Film",
             "EternaCP3521XDPrintSpectra.swift", "EternaCPPrintSpectra.swift", ["redCurve", "greenCurve", "blueCurve"], [1.10, 1.05, 1.05], True),
            ("exr-5386", "Kodak EXR 5386 Print Film",
             "EXR5386PrintSpectra.swift", None, ["redCurve", "greenCurve", "blueCurve"], [1.10, 1.06, 1.03], False),
            ("agfa-cp30", "Agfa CP30 Colour Print Film",
             "AgfaCP30PrintSpectra.swift", None, ["redCurve", "greenCurve", "blueCurve"], [1.15, 1.05, 1.05], False),
        ]
        for pid, dname, curve_fn, spectra_fn, cnames, lad, sens_above_min in extra_prints:
            cpath = core_swift_dir / curve_fn
            spath = core_swift_dir / (spectra_fn or curve_fn)
            if not cpath.exists() or not spath.exists():
                continue
            ctxt = cpath.read_text()
            stxt = spath.read_text()
            dyes = extract_swift_2d_array(stxt, "dyeDensity")
            sens = extract_swift_2d_array(stxt, "layerSensitivity")
            cparams = [extract_swift_curve(ctxt, cn) for cn in cnames]
            import_transmission_print(
                pid, dname, dyes, sens, cparams, lad, sens_above_min,
                mg_trans, t3200_norm, dye_sets, base_supports, sensitometries, transmission_prints,
                keep_raw_sens=False,
            )
        silver_path = core_swift_dir / "Kodak2302PrintSpectra.swift"
        if silver_path.exists():
            silver_txt = silver_path.read_text()
            import_silver_print(
                "kodak-2302", "Kodak Black-and-White Print Film 2302",
                extract_swift_1d_array(silver_txt, "sensitivity"), extract_swift_curve(silver_txt, "curve"), 1.0,
                dye_sets, base_supports, sensitometries, transmission_prints,
            )

    # ------------------------------------------------------------------
    # 3. Variable-Contrast B&W Fiber Paper (2-component split-grade: vc_soft_green + vc_hard_blue)
    # ------------------------------------------------------------------
    paper_silver_raw = [1.05 - 0.12 * ((wl - 380.0) / 400.0) for wl in kWavelengths]
    paper_silver_pk = max(paper_silver_raw)
    paper_silver_unit = [v / paper_silver_pk for v in paper_silver_raw]
    fiber_substrate = [0.87 + 0.05 * ((wl - 380.0) / 400.0) for wl in kWavelengths]

    vc_green_band = eval_gaussian_81(535.0, 65.0, 1.0)
    vc_blue_band = eval_gaussian_81(430.0, 50.0, 1.0)
    vc_soft_sens = [min(1.0, vc_green_band[i] + 0.35 * vc_blue_band[i]) for i in range(kSpectralBands)]
    vc_hard_sens = vc_blue_band

    if hp5_json is not None:
        hp5_c0 = hp5_json["curves"][0]
        hp5_dmin = float(hp5_c0["dMin"])
        hp5_mg_d = max(0.0, eval_curve_spec(hp5_c0, 0.0) - hp5_dmin)
    else:
        hp5_dmin, hp5_mg_d = 0.18, 0.85
    hp5_mg_trans = [10.0 ** (-(hp5_dmin + hp5_mg_d)) for _ in range(kSpectralBands)]
    e_soft_mg = sum(t3200_norm[w] * hp5_mg_trans[w] * vc_soft_sens[w] for w in range(kSpectralBands))
    e_hard_mg = sum(t3200_norm[w] * hp5_mg_trans[w] * vc_hard_sens[w] for w in range(kSpectralBands))
    lh_soft_mg = math.log10(max(e_soft_mg, 1e-12))
    lh_hard_mg = math.log10(max(e_hard_mg, 1e-12))

    def vc_hd(lh, center_lh, gamma, dmax, anchor_d):
        x = (lh - center_lh) * gamma * 2.2
        return dmax / (1.0 + math.exp(-(x - math.log(dmax / anchor_d - 1.0))))

    vc_lh_grid = [-3.0 + 6.0 * i / 120.0 for i in range(121)]
    vc_soft_pts = [{"log_h": round(lh, 6), "density": round(vc_hd(lh, lh_soft_mg, 1.05, 1.05, 0.42), 6)} for lh in vc_lh_grid]
    vc_hard_pts = [{"log_h": round(lh, 6), "density": round(vc_hd(lh, lh_hard_mg, 2.85, 1.15, 0.45), 6)} for lh in vc_lh_grid]

    dye_sets.append({
        "id": "dyes_vc_bw_paper",
        "polarity": "Negative",
        "unit_dyes": [sampled_curve(paper_silver_unit)],
        "callier_q": [1.0],
    })
    reflection_papers.append({
        "id": "vc_bw_multigrade",
        "display_name": "Multigrade Fiber VC B&W Paper",
        "dye_set_id": "dyes_vc_bw_paper",
        "substrate_reflectance": sampled_curve(fiber_substrate),
        "emulsion_components": [
            {
                "name": "vc_soft_green",
                "spectral_sensitivities": [sampled_curve(vc_soft_sens)],
                "curves": [{"layer": "Mono", "basis": "AnalyticalNet", "points": vc_soft_pts}],
            },
            {
                "name": "vc_hard_blue",
                "spectral_sensitivities": [sampled_curve(vc_hard_sens)],
                "curves": [{"layer": "Mono", "basis": "AnalyticalNet", "points": vc_hard_pts}],
            },
        ],
        "paper_mtf_sigma_mm": 0.004,
    })

    # ------------------------------------------------------------------
    # 4. Generic RA-4 Chromogenic Reflection Paper (`ra4_color_paper`, kept for compatibility)
    # ------------------------------------------------------------------
    p2383_peaks = [max(ch) for ch in p2383_dyes_raw]
    p2383_unit_dyes = [[v / pk for v in ch] for ch, pk in zip(p2383_dyes_raw, p2383_peaks)]
    ra4_sens = [
        eval_gaussian_81(685.0, 50.0, 1.0),
        eval_gaussian_81(545.0, 48.0, 1.0),
        eval_gaussian_81(465.0, 45.0, 1.0),
    ]
    ra4_substrate = [0.91 + 0.02 * ((wl - 380.0) / 400.0) for wl in kWavelengths]
    ra4_curves = []
    for c in range(3):
        e_mg = sum(t3200_norm[w] * mg_trans[w] * ra4_sens[c][w] for w in range(kSpectralBands))
        lh_mg = math.log10(max(e_mg, 1e-12))
        pts = [{"log_h": round(lh, 6), "density": round(vc_hd(lh, lh_mg, 2.1, 2.20, 0.75), 6)} for lh in vc_lh_grid]
        ra4_curves.append({"layer": kLayerNames[c], "basis": "AnalyticalNet", "points": pts})

    dye_sets.append({
        "id": "dyes_ra4_paper",
        "polarity": "Negative",
        "unit_dyes": [sampled_curve(ch) for ch in p2383_unit_dyes],
        "callier_q": [1.0, 1.0, 1.0],
    })
    reflection_papers.append({
        "id": "ra4_color_paper",
        "display_name": "Chromogenic RA-4 Glossy Paper",
        "dye_set_id": "dyes_ra4_paper",
        "substrate_reflectance": sampled_curve(ra4_substrate),
        "emulsion_components": [{
            "name": "color_rgb",
            "spectral_sensitivities": [sampled_curve(ch) for ch in ra4_sens],
            "curves": ra4_curves,
        }],
        "paper_mtf_sigma_mm": 0.004,
    })

    # ------------------------------------------------------------------
    # 5. Measured RA-4 Papers (Ektacolor Edge, Endura Premier, Crystal Archive)
    #    + Positive Cibachrome Papers (Ilfochrome CPS.1K & CLM.1K)
    # ------------------------------------------------------------------
    if not use_synthetic and core_swift_dir is not None and core_swift_dir.exists():
        cat_path = core_swift_dir / "PrintStockCatalogue.swift"
        edge_path = core_swift_dir / "PrintPaperSpectra.swift"
        endura_path = core_swift_dir / "EnduraPremierPaperSpectra.swift"
        crystal_path = core_swift_dir / "CrystalArchivePaperSpectra.swift"

        if cat_path.exists() and edge_path.exists():
            cat_txt = cat_path.read_text()
            edge_curves = [extract_swift_curve(cat_txt, k) for k in ("red", "green", "blue")]
            edge_txt = edge_path.read_text()
            edge_dyes = extract_swift_2d_array(edge_txt, "dyeDensity")
            edge_na = extract_swift_1d_array(edge_txt, "neutralAmounts")
            edge_sens = extract_swift_2d_array(edge_txt, "layerSensitivity")

            import_measured_color_paper(
                "ektacolor-edge", "Kodak Ektacolor Edge Paper",
                edge_dyes, edge_na, edge_sens, edge_curves,
                paper_base_reflectance(0.896, 0.012, 0.010), False,
                dye_sets, reflection_papers,
            )

            if endura_path.exists():
                endura_txt = endura_path.read_text()
                endura_dyes = extract_swift_2d_array(endura_txt, "dyeDensity")
                endura_na = extract_swift_1d_array(endura_txt, "neutralAmounts")
                endura_sens = extract_swift_2d_array(endura_txt, "layerSensitivity")
                endura_curves = [extract_swift_curve(endura_txt, k) for k in ("redCurve", "greenCurve", "blueCurve")]
                import_measured_color_paper(
                    "endura-premier", "Kodak Professional Endura Premier Paper",
                    endura_dyes, endura_na, endura_sens, endura_curves,
                    paper_base_reflectance(0.892, 0.022, 0.002), False,
                    dye_sets, reflection_papers,
                )

            if crystal_path.exists():
                crys_txt = crystal_path.read_text()
                crys_dyes = extract_swift_2d_array(crys_txt, "dyeDensity")
                crys_na = extract_swift_1d_array(crys_txt, "neutralAmounts")
                crys_sens = extract_swift_2d_array(crys_txt, "layerSensitivity")
                import_measured_color_paper(
                    "crystal-archive", "Fujicolor Crystal Archive Paper Type CA",
                    crys_dyes, crys_na, crys_sens, [edge_curves[1]] * 3,
                    paper_base_reflectance(0.900, -0.008, 0.032), False,
                    dye_sets, reflection_papers,
                )

            # Ilfochrome Classic CPS.1K & CLM.1K (positive-working paper for slide films)
            def ilfo_curve(d_range, contrast):
                gamma = contrast / math.tanh(2.5)
                span = d_range / gamma
                return (0.0, gamma, -0.5 * span, 0.1 * span, 0.5 * span, 0.1 * span)

            ilfo_base = paper_base_reflectance(0.914, 0.000, 0.008)
            import_measured_color_paper(
                "ilfochrome-cps-1k", "Ilfochrome Classic CPS.1K (Cibachrome)",
                edge_dyes, edge_na, edge_sens, [ilfo_curve(2.0, 1.40)] * 3,
                ilfo_base, True, dye_sets, reflection_papers,
            )
            import_measured_color_paper(
                "ilfochrome-clm-1k", "Ilfochrome Classic CLM.1K (Cibachrome)",
                edge_dyes, edge_na, edge_sens, [ilfo_curve(2.05, 1.15)] * 3,
                ilfo_base, True, dye_sets, reflection_papers,
            )

    key_sort = lambda items: sorted(items, key=lambda x: x["id"])
    return {
        "schema_version": 1,
        "dye_sets": key_sort(dye_sets),
        "base_supports": key_sort(base_supports),
        "optical_stacks": key_sort(optical_stacks),
        "sensitometries": key_sort(sensitometries),
        "granularities": key_sort(granularities),
        "film_stocks": key_sort(film_stocks),
        "reflection_papers": key_sort(reflection_papers),
        "transmission_prints": key_sort(transmission_prints),
    }


def main():
    ap = argparse.ArgumentParser(description="Compile open stock & print profiles into a zero-copy .ffpack FlatBuffers binary.")
    ap.add_argument("--stocks-dir", type=Path, default=None, help="Directory containing open stock JSON profiles")
    ap.add_argument("--v2383-swift", type=Path, default=None, help="Path to Vision2383PrintSpectra.swift")
    ap.add_argument("--core-swift-dir", type=Path, default=None, help="Optional directory containing all *PrintSpectra.swift / *PaperSpectra.swift files")
    ap.add_argument("--synthetic", action="store_true", help="Use built-in synthetic fallback stocks (hermetic builds)")
    ap.add_argument("--schema", type=Path, default=Path(__file__).resolve().parent.parent / "schemas/film_assets.fbs")
    ap.add_argument("--flatc", type=str, default="flatc")
    ap.add_argument("--output", type=Path, required=True, help="Output .ffpack binary path")
    ap.add_argument("--dump-json", type=Path, default=None, help="Optional path to also write intermediate JSON")
    args = ap.parse_args()

    pack = build_pack_json(args.stocks_dir, args.v2383_swift, core_swift_dir=args.core_swift_dir, synthetic=args.synthetic)
    args.output.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        stem = args.output.stem
        json_path = td_path / f"{stem}.json"
        json_text = json.dumps(pack, separators=(",", ":"))
        json_path.write_text(json_text)
        if args.dump_json:
            args.dump_json.parent.mkdir(parents=True, exist_ok=True)
            args.dump_json.write_text(json.dumps(pack, indent=2))

        cmd = [args.flatc, "--binary", "-o", str(td_path), str(args.schema), str(json_path)]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(f"flatc failed ({proc.returncode}):\n{proc.stdout}\n{proc.stderr}")

        built = td_path / f"{stem}.ffpack"
        if not built.exists():
            raise RuntimeError(f"Expected FlatBuffers binary at {built}, not found")
        args.output.write_bytes(built.read_bytes())

    print(
        f"[ffpack-import] Wrote {args.output} ({args.output.stat().st_size} bytes) | "
        f"stocks={len(pack['film_stocks'])}, prints={len(pack['transmission_prints'])}, "
        f"papers={len(pack['reflection_papers'])}"
    )


if __name__ == "__main__":
    main()
