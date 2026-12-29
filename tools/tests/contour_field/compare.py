#!/usr/bin/env python3
"""Render the C++ contour field and compare it with the numpy prototype.

    g++ -O2 -std=c++17 -o /tmp/cfdump tools/tests/contour_field/dump.cpp \
        src/hardware/contour_field.cpp
    /tmp/cfdump /tmp/field.bin
    python tools/tests/contour_field/compare.py /tmp/field.bin [out_dir]

Writes field.png (the C++ field drawn like contours::render with the mint
accent) and, when scipy is installed, prototype.png (the "noise topo XL1"
reference: seed 21, octaves 220/110/55, 16 levels, warp 30, blur 4). The
two use different random lattices, so they are compared by statistics:
line coverage against the range the prototype spans over several seeds,
and no tiny isolated line fragments (the prototype's warp-clamp artefact,
which the padded domain removes). Exit 1 if the C++
field falls outside the prototype's ranges.
"""
import sys
from pathlib import Path

import numpy as np
from PIL import Image

W, H = 320, 240
INK = np.array([10, 14, 16])
ACC = np.array([0x7F, 0xE3, 0xC4])


def luts():
    out = []
    for m in (0.11, 0.19):
        c = INK + (ACC - INK) * m
        out.append(np.array([INK + np.trunc((c - INK) * (16 - a)).astype(int) // 16
                             for a in range(17)]))
    return out


MINOR, MAJOR = luts()


def alpha(h, inv, t=0):
    v = h.astype(np.int64) + t
    ph, n = v & 4095, v >> 12
    m = ph > 2048
    ph = np.where(m, 4096 - ph, ph)
    return np.minimum((ph * inv.astype(np.int64)) >> 12, 16), n + m


def render(h, inv, t=0):
    a, n = alpha(h, inv, t)
    return np.where(((n & 3) == 0)[..., None], MAJOR[a], MINOR[a]).astype(np.uint8)


def inv_from_h(h):
    hp = np.pad(h.astype(np.float64), 1, mode="edge")
    gx = (hp[1:-1, 2:] - hp[1:-1, :-2]) / 2
    gy = (hp[2:, 1:-1] - hp[:-2, 1:-1]) / 2
    return np.minimum(65535, np.floor(65536 / np.maximum(1, np.hypot(gx, gy)) + 0.5)).astype(np.int64)


def prototype(seed=21):
    from scipy.ndimage import gaussian_filter, map_coordinates
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float64)

    def vnoise(seed, cell):
        g = np.random.default_rng(seed).random((int(H / cell) + 3, int(W / cell) + 3))
        return map_coordinates(g, [yy / cell + 1, xx / cell + 1], order=3, mode="nearest")

    acc = sum(a * vnoise(seed + i, c) for i, (c, a) in enumerate([(220, 1.0), (110, 0.4), (55, 0.12)]))
    wx, wy = vnoise(seed + 50, 90) * 30, vnoise(seed + 60, 90) * 30
    acc = map_coordinates(acc, [np.clip(yy + wy - 15, 0, H - 1), np.clip(xx + wx - 15, 0, W - 1)], order=1)
    acc = gaussian_filter(acc, 4)
    n = (acc - acc.min()) / (acc.max() - acc.min())
    h = np.minimum(65535, np.floor(n * 16 * 4096 + 0.5)).astype(np.int64)
    return h, inv_from_h(h)


def stats(h, inv):
    from scipy.ndimage import label
    a, _ = alpha(h, inv)
    line = a < 12
    lab, n = label(line)
    sizes = np.bincount(lab.ravel())
    edge = set(np.unique(np.concatenate([lab[0], lab[-1], lab[:, 0], lab[:, -1]])))
    # A line fragment under 12 px that does not touch the border is a dot
    # or a broken stub, never a real contour.
    stray = sum(1 for k in range(1, n + 1) if sizes[k] < 12 and k not in edge)
    return {"coverage_pct": round(float(line.mean()) * 100, 2), "stray": stray}


def main():
    field = np.fromfile(sys.argv[1], dtype="<u4").reshape(H, W)
    out = Path(sys.argv[2] if len(sys.argv) > 2 else ".")
    h, inv = (field & 0xFFFF).astype(np.int64), (field >> 16).astype(np.int64)
    # The stored slope is computed at working resolution and interpolated,
    # so it must track the slope of the stored height closely, not exactly.
    # Flat spots (inv near the 65535 clamp) are left out.
    ref_inv = inv_from_h(h)
    flat = ref_inv > 8000
    rel = np.abs(ref_inv - inv)[~flat] / ref_inv[~flat]
    med, p99 = float(np.median(rel)), float(np.percentile(rel, 99))
    bad = np.array([med > 0.02 or p99 > 0.15])
    Image.fromarray(render(h, inv)).resize((W * 2, H * 2), Image.NEAREST).save(out / "field.png")
    print(f"h range {h.min()}..{h.max()}, inverse-slope rel. error median {med:.4f} p99 {p99:.4f}")
    # The range is normalised over the working grid, so the visible window
    # spans slightly less than the full 0..65535.
    ok = not bad.any() and h.min() <= 2048 and h.max() >= 63000
    try:
        ph, pinv = prototype()
    except ImportError:
        print("scipy not installed: skipped the prototype comparison")
        return 0 if ok else 1
    Image.fromarray(render(ph, pinv)).resize((W * 2, H * 2), Image.NEAREST).save(out / "prototype.png")
    c = stats(h, inv)
    # Coverage depends on the random lattice, so the C++ field must fall in
    # the range the prototype spans over a few seeds (widened by 20 %).
    cov = [stats(*prototype(s))["coverage_pct"] for s in range(21, 29)]
    print("c++      ", c)
    print(f"prototype coverage over seeds 21..28: {min(cov)}..{max(cov)}, "
          f"seed 21 {stats(ph, pinv)}")
    ok = ok and min(cov) * 0.8 <= c["coverage_pct"] <= max(cov) * 1.2
    ok = ok and c["stray"] == 0
    print("OK" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
