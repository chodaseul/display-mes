"""지그 틀어짐 측정 (OpenCV)

기준판(A4)의 모서리 표식 4개로 사진의 기울기를 펴고, 지그의 격자 교차점 100개를 찾아
자리마다 반듯한 격자에서 몇 mm 벗어났는지 잰다. 교차점 1개 = 지그 자리 1개 (10행 × 10열).

  measure(사진)            → 최대 · 평균 편차, 자리별 편차, 표시한 사진
  virtual_photo(...)       → 정답을 아는 가상 사진 (카메라 없이 시연 · 시험)
  sheet_pdf()              → 인쇄용 기준판 · 지그 무늬 (A4, 실제 크기 100%로 인쇄)
"""
from __future__ import annotations

import io

import cv2
import numpy as np

N, SQ = 10, 11.0                                   # 교차점 10 × 10, 칸 한 변 11mm
A4 = (210.0, 297.0)
MK, MG = 28.0, 12.0                                # 표식 크기 · 여백 (mm)
CARD = SQ * (N + 1) + 20                           # 지그 무늬 판 한 변 (둘레 10mm 여백)
C0 = np.array([A4[0] / 2, A4[1] / 2])
DICT = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
MK_AT = np.array([[MG, MG], [A4[0] - MG - MK, MG], [A4[0] - MG - MK, A4[1] - MG - MK], [MG, A4[1] - MG - MK]])
IDEAL = np.array([[(c - (N - 1) / 2) * SQ, (r - (N - 1) / 2) * SQ] for r in range(N) for c in range(N)])      # 가운데가 0
LIMIT = 1.00


# ---------------------------------------------------------------- 그림 (기준판 · 지그 무늬)
def base_sheet(k: float) -> np.ndarray:
    img = np.full((round(A4[1] * k), round(A4[0] * k)), 255, np.uint8)
    for i, (x, y) in enumerate(MK_AT):
        s = round(MK * k)
        img[round(y * k):round(y * k) + s, round(x * k):round(x * k) + s] = cv2.aruco.generateImageMarker(DICT, i, s)
    h = CARD / 2 * k
    p, q = (C0 * k - h).astype(int), (C0 * k + h).astype(int)
    cv2.rectangle(img, tuple(map(int, p)), tuple(map(int, q)), 190, max(1, round(0.3 * k)))
    return img


def jig_card(k: float) -> np.ndarray:
    s = round(CARD * k)
    img = np.full((s, s), 255, np.uint8)
    for r in range(N + 1):
        for c in range(N + 1):
            if (r + c) % 2 == 0:
                a, b = 10 + c * SQ, 10 + r * SQ
                img[round(b * k):round((b + SQ) * k), round(a * k):round((a + SQ) * k)] = 0
    return img


def sheet_pdf() -> bytes:
    from PIL import Image
    k = 300 / 25.4
    a = Image.fromarray(base_sheet(k))
    page = np.full_like(np.asarray(a), 255)
    j = jig_card(k)
    y, x = (page.shape[0] - j.shape[0]) // 2, (page.shape[1] - j.shape[1]) // 2
    page[y:y + j.shape[0], x:x + j.shape[1]] = j
    cv2.rectangle(page, (x, y), (x + j.shape[1], y + j.shape[0]), 150, 2)
    out = io.BytesIO()
    a.save(out, "PDF", resolution=300, save_all=True, append_images=[Image.fromarray(page)])
    return out.getvalue()


# ---------------------------------------------------------------- 측정
def _fit(p: np.ndarray, ideal: np.ndarray):
    """회전 · 이동 · 크기만 맞춘다 (놓인 방향과 판 두께는 틀어짐이 아니다) → 남은 차이, 각도"""
    a, b = p - p.mean(0), ideal - ideal.mean(0)
    u, s, vt = np.linalg.svd(b.T @ a)
    d = np.sign(np.linalg.det(u @ vt))
    m = np.diag([1, d])
    rot = u @ m @ vt
    sc = (s * [1, d]).sum() / (b ** 2).sum()
    return (a / sc) @ rot.T - b, float(np.degrees(np.arctan2(rot[0, 1], rot[0, 0]))), d


def measure(img: np.ndarray, limit: float = LIMIT) -> dict:
    """img: BGR 또는 흑백 사진. 실패하면 {'error': 이유}"""
    if img is None:
        return {"error": "사진을 읽을 수 없습니다"}
    if max(img.shape[:2]) > 2600:
        f = 2600 / max(img.shape[:2])
        img = cv2.resize(img, None, fx=f, fy=f, interpolation=cv2.INTER_AREA)
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    prm = cv2.aruco.DetectorParameters()
    prm.cornerRefinementMethod = cv2.aruco.CORNER_REFINE_SUBPIX
    cs, ids, _ = cv2.aruco.ArucoDetector(DICT, prm).detectMarkers(gray)
    got = {} if ids is None else {int(i): c.reshape(4, 2) for i, c in zip(np.ravel(ids), cs) if int(i) < 4}
    if len(got) < 4:
        return {"error": f"기준판 표식이 {len(got)}개만 보입니다 · 모서리 표식 4개가 모두 나오게 찍어 주세요"}
    sq = np.array([[0, 0], [MK, 0], [MK, MK], [0, MK]])
    H, _ = cv2.findHomography(np.vstack([got[i] for i in range(4)]).astype(np.float64), np.vstack([MK_AT[i] + sq for i in range(4)]))
    ok, pts = cv2.findChessboardCornersSB(gray, (N, N), flags=cv2.CALIB_CB_EXHAUSTIVE | cv2.CALIB_CB_ACCURACY | cv2.CALIB_CB_NORMALIZE_IMAGE)
    if not ok:
        return {"error": "격자 교차점 100개를 찾지 못했습니다 · 그림자나 반사 없이 지그 전체가 나오게 찍어 주세요"}
    px = pts.reshape(-1, 2).astype(np.float64)
    mm = cv2.perspectiveTransform(px.reshape(-1, 1, 2), H).reshape(-1, 2)
    best = None                                    # 무늬가 대칭이라 1행 1열이 왼쪽 위로 오는 순서를 고른다
    g = np.arange(N * N).reshape(N, N)
    for f in (g, g.T):
        for t in range(4):
            o = np.rot90(f, t).ravel()
            dv, ang, d = _fit(mm[o], IDEAL)
            if d > 0 and abs(ang) <= 45 and (best is None or abs(ang) < abs(best[1])):
                best = (dv, ang, o)
    if best is None:
        return {"error": "지그 방향을 알 수 없습니다"}
    dv, ang, o = best
    dist = np.hypot(dv[:, 0], dv[:, 1])
    i = int(dist.argmax())
    view = cv2.cvtColor(gray, cv2.COLOR_GRAY2BGR) if img.ndim == 2 else img.copy()
    r0 = max(4, round(np.linalg.norm(px[o][1] - px[o][0]) * 0.2))
    for q, e in zip(px[o], dist):
        col = (90, 190, 90) if e <= limit * 0.7 else (40, 165, 240) if e <= limit else (60, 60, 230)
        cv2.circle(view, tuple(int(v) for v in np.rint(q)), r0, col, -1, cv2.LINE_AA)
    cv2.circle(view, tuple(int(v) for v in np.rint(px[o][i])), r0 * 2, (60, 60, 230) if dist[i] > limit else (40, 165, 240), max(2, r0 // 3), cv2.LINE_AA)
    return {"max_mm": float(dist.max()), "mean_mm": float(dist.mean()), "dev": dist.reshape(N, N), "worst": (i // N + 1, i % N + 1),
            "angle": ang, "result": "합격" if round(float(dist.max()), 2) <= limit else "불합격", "view": view}


# ---------------------------------------------------------------- 가상 사진 (정답을 아는 사진)
KINDS = ["마름모로 기울어짐", "모서리가 밀림", "가운데가 휨"]


def _bend(q: np.ndarray, kind: str) -> np.ndarray:
    """지그가 틀어졌을 때 자리가 밀리는 양 (크기 1 기준). q: 가운데가 0인 mm"""
    u, h = q / (SQ * (N - 1) / 2), np.zeros_like(q)
    if kind == KINDS[0]:
        h[..., 0], h[..., 1] = u[..., 1], u[..., 0]
    elif kind == KINDS[1]:
        w = np.clip((u[..., 0] + u[..., 1]) / 2, 0, 1.2) ** 2
        h[..., 0], h[..., 1] = w, w * 0.6
    else:
        h[..., 0] = 1 - np.clip(u[..., 1] ** 2, 0, 1.5)
    return h


def _amp(skew: float, kind: str) -> tuple[float, np.ndarray]:
    """최대 편차가 skew 가 되는 크기를 찾는다 → (크기, 교차점의 진짜 위치)"""
    lo, hi = 0.0, 12.0
    for _ in range(40):
        a = (lo + hi) / 2
        p = IDEAL.copy()
        for _ in range(25):
            p = IDEAL + a * _bend(p, kind)
        e = np.hypot(*_fit(p, IDEAL)[0].T).max()
        lo, hi = (a, hi) if e < skew else (lo, a)
    return a, p


def virtual_photo(skew: float, kind: str = KINDS[0], seed: int = 0, w: int = 1500) -> np.ndarray:
    """틀어짐이 skew(mm)인 지그를 폰으로 비스듬히 찍은 것 같은 사진"""
    rng, k = np.random.default_rng(seed), 8.0
    a, _ = _amp(skew, kind)
    top, card = base_sheet(k), jig_card(k)
    t, sh = np.radians(rng.uniform(-6, 6)), rng.uniform(-3, 3, 2)              # 지그를 조금 돌아가게 놓는다
    yy, xx = np.mgrid[0:top.shape[0], 0:top.shape[1]].astype(np.float32)
    q = np.stack([(xx + 0.5) / k - C0[0] - sh[0], (yy + 0.5) / k - C0[1] - sh[1]], -1)
    q = np.stack([q[..., 0] * np.cos(t) + q[..., 1] * np.sin(t), -q[..., 0] * np.sin(t) + q[..., 1] * np.cos(t)], -1)
    s = q - a * _bend(q, kind)
    m = ((s + CARD / 2) * k - 0.5).astype(np.float32)
    j = cv2.remap(card, m[..., 0], m[..., 1], cv2.INTER_LINEAR, borderValue=0)
    on = cv2.remap(np.full_like(card, 255), m[..., 0], m[..., 1], cv2.INTER_LINEAR, borderValue=0)
    top = np.where(on > 127, np.clip(j.astype(np.int16) * 0.86 + 18, 0, 255), top * 0.93 + 8).astype(np.uint8)
    h = round(w * 1.32)
    src = np.float32([[0, 0], [top.shape[1], 0], [top.shape[1], top.shape[0]], [0, top.shape[0]]])
    pad = 0.07 * w
    dst = np.float32([[pad, pad], [w - pad, pad], [w - pad, h - pad], [pad, h - pad]]) + rng.uniform(-0.05, 0.05, (4, 2)).astype(np.float32) * w
    P = cv2.getPerspectiveTransform(src, dst)
    out = cv2.warpPerspective(top, P, (w, h), flags=cv2.INTER_AREA, borderValue=96)
    gy, gx = np.mgrid[0:h, 0:w].astype(np.float32)                              # 렌즈 왜곡 · 빛 · 흐림 · 잡음
    u, v = (gx - w / 2) / h, (gy - h / 2) / h
    r2 = u * u + v * v
    d = 1 + rng.uniform(-0.006, 0.006) * r2
    out = cv2.remap(out, u * d * h + w / 2, v * d * h + h / 2, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    light = 1 + rng.uniform(-0.18, 0.18) * u + rng.uniform(-0.18, 0.18) * v
    out = cv2.GaussianBlur(out, (0, 0), rng.uniform(0.6, 1.1)).astype(np.float32) * light + rng.normal(0, 3, (h, w))
    g8 = np.clip(out, 0, 255).astype(np.uint8)
    return cv2.merge([np.clip(g8 * 0.96, 0, 255).astype(np.uint8), g8, np.clip(g8 * 1.0, 0, 255).astype(np.uint8)])
