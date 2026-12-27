"""입구 안전복 확인 (OpenCV)

안전복마다 붙인 표식(ArUco)을 읽어 6가지가 모두 있는지, 그리고 몸의 제자리에 있는지 본다.
표식만 보면 '손에 들고만 있는 것'도 통과하므로, 가슴 표식을 기준으로 위치까지 확인한다.

  check(사진)            → 있는 것 · 빠진 것 · 자리가 틀린 것, 표시한 사진
  virtual_worker(...)    → 가상 작업자 사진 (카메라 없이 시연 · 시험)
  tag_pdf()              → 인쇄용 표식 (A4 한 장, 실제 크기 100%)
얼굴은 읽지 않고, 사진도 저장하지 않는다. 옷 자체를 알아보는 것이 아니라 표식을 읽는 방식이다.
"""
from __future__ import annotations

import io

import cv2
import numpy as np

ITEMS = ["후드", "방진복", "오른손 장갑", "왼손 장갑", "오른발 방진화", "왼발 방진화"]      # DB fn_gate_items 와 같은 이름
IDS = {20 + i: n for i, n in enumerate(ITEMS)}
DICT = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
TAG = 80.0                                          # 표식 한 변 (mm)
EN = {"후드": "HOOD", "방진복": "SUIT", "오른손 장갑": "GLOVE R", "왼손 장갑": "GLOVE L", "오른발 방진화": "SHOE R", "왼발 방진화": "SHOE L"}


def tag_pdf() -> bytes:
    from PIL import Image
    k = 300 / 25.4
    page = np.full((round(297 * k), round(210 * k)), 255, np.uint8)
    s = round(TAG * k)
    for i, n in enumerate(ITEMS):
        x, y = round((18 + (i % 2) * 94) * k), round((12 + (i // 2) * 94) * k)
        page[y:y + s, x:x + s] = cv2.aruco.generateImageMarker(DICT, 20 + i, s)
        cv2.putText(page, f"{EN[n]}  ({20 + i})", (x, y + s + 70), cv2.FONT_HERSHEY_SIMPLEX, 1.9, 0, 4, cv2.LINE_AA)
    out = io.BytesIO()
    Image.fromarray(page).save(out, "PDF", resolution=300)
    return out.getvalue()


def _place_ok(n: str, d: np.ndarray) -> bool:
    """가슴 표식에서 본 위치 d (표식 한 변 = 1, 아래쪽 +). 카메라가 앞에서 보므로 오른손은 화면 왼쪽이다"""
    x, y = d
    if n == "후드":
        return abs(x) < 2.5 and -9 < y < -2
    if n.endswith("장갑"):
        return (-9 < x < -1.3 if n.startswith("오른") else 1.3 < x < 9) and -6 < y < 9
    if n.endswith("방진화"):
        return (-6 < x < 0.6 if n.startswith("오른") else -0.6 < x < 6) and 8 < y < 22
    return True


def check(img: np.ndarray) -> dict:
    if img is None:
        return {"error": "사진을 읽을 수 없습니다"}
    if max(img.shape[:2]) > 2400:
        f = 2400 / max(img.shape[:2])
        img = cv2.resize(img, None, fx=f, fy=f, interpolation=cv2.INTER_AREA)
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    prm = cv2.aruco.DetectorParameters()
    prm.minMarkerPerimeterRate = 0.02
    cs, ids, _ = cv2.aruco.ArucoDetector(DICT, prm).detectMarkers(gray)
    got: dict[str, np.ndarray] = {}
    for i, c in zip([] if ids is None else np.ravel(ids), cs):
        if int(i) in IDS:
            c = c.reshape(4, 2)
            n = IDS[int(i)]
            if n not in got or cv2.contourArea(c) > cv2.contourArea(got[n]):
                got[n] = c
    wrong: list[str] = []
    if "방진복" in got:
        o = got["방진복"]
        u = float(np.mean([np.linalg.norm(o[k] - o[(k + 1) % 4]) for k in range(4)]))
        for n, c in got.items():
            if not _place_ok(n, (c.mean(0) - o.mean(0)) / u):
                wrong.append(n)
    found = [n for n in ITEMS if n in got and n not in wrong and "방진복" in got]
    view = img.copy() if img.ndim == 3 else cv2.cvtColor(img, cv2.COLOR_GRAY2BGR)
    t = max(3, round(max(view.shape[:2]) / 260))
    for n, c in got.items():
        cv2.polylines(view, [np.rint(c).astype(int)], True, (90, 200, 90) if n in found else (50, 50, 235), t, cv2.LINE_AA)
    return {"found": found, "missing": [n for n in ITEMS if n not in found], "seen": [n for n in ITEMS if n in got], "wrong": [n for n in ITEMS if n in wrong],
            "ok": len(found) == len(ITEMS), "view": view}


# ---------------------------------------------------------------- 가상 작업자
def _limb(img, a, b, w, col):
    cv2.line(img, a, b, col, w, cv2.LINE_AA)


def _tag(img, i, cx, cy, s, ang=0.0):
    m = cv2.copyMakeBorder(cv2.aruco.generateImageMarker(DICT, i, 120), 18, 18, 18, 18, cv2.BORDER_CONSTANT, value=255)
    k = s / 120
    M = cv2.getRotationMatrix2D((78, 78), ang, k)
    M[:, 2] += [cx - 78, cy - 78]
    h, w = img.shape[:2]
    t = cv2.warpAffine(m, M, (w, h), flags=cv2.INTER_AREA)
    a = cv2.warpAffine(np.full_like(m, 255), M, (w, h), flags=cv2.INTER_AREA)[..., None] / 255
    img[:] = (img * (1 - a) + t[..., None] * a).astype(np.uint8)


def virtual_worker(wear: list[str], carry: list[str] | None = None, seed: int = 0) -> np.ndarray:
    """wear: 입은 것, carry: 입지 않고 손에 들고만 있는 것"""
    rng, carry = np.random.default_rng(seed), [c for c in (carry or []) if c not in wear]
    W, H = 900, 1500
    img = np.full((H, W, 3), (206, 200, 190), np.uint8)
    img[:] = (img * np.linspace(1.06, 0.92, H)[:, None, None]).clip(0, 255).astype(np.uint8)
    cv2.rectangle(img, (0, 1370), (W, H), (150, 148, 142), -1)                    # 바닥
    cv2.rectangle(img, (110, 60), (790, 1375), (222, 218, 210), -1)               # 확인 구역
    cv2.rectangle(img, (110, 60), (790, 1375), (168, 160, 148), 6, cv2.LINE_AA)
    white, edge, skin, shirt, jean = (244, 243, 240), (196, 190, 182), (170, 196, 226), (120, 96, 70), (96, 74, 52)
    x = 450 + int(rng.integers(-18, 19))
    suit = "방진복" in wear
    body, leg = (white, white) if suit else (shirt, jean)
    hr, hl = (x - 215, 760 + int(rng.integers(-14, 15))), (x + 215, 760 + int(rng.integers(-14, 15)))
    for grow, up, lo in ((14, edge if suit else (92, 72, 52), edge if suit else (74, 56, 40)), (0, body, leg)):
        for s in (-1, 1):
            _limb(img, (x + s * 62, 800), (x + s * 78, 1270), 104 + grow, lo)
            _limb(img, (x + s * 128, 430), (hr if s < 0 else hl), 78 + grow, up)
        cv2.fillPoly(img, [np.array([[x - 150 - grow, 400], [x - 118, 372 - grow // 2], [x + 118, 372 - grow // 2], [x + 150 + grow, 400], [x + 122 + grow, 850], [x - 122 - grow, 850]])], up, cv2.LINE_AA)
    if suit:
        cv2.line(img, (x, 380), (x, 840), edge, 4, cv2.LINE_AA)
    for s, (cx, cy), n in ((-1, hr, "오른손 장갑"), (1, hl, "왼손 장갑")):
        on = n in wear
        cv2.circle(img, (cx, cy + 34), 47, (178, 132, 66) if on else (140, 166, 198), -1, cv2.LINE_AA)
        cv2.circle(img, (cx, cy + 34), 42, (214, 168, 92) if on else skin, -1, cv2.LINE_AA)
    for s, n in ((-1, "오른발 방진화"), (1, "왼발 방진화")):
        on, cx = n in wear, x + s * 92
        cv2.ellipse(img, (cx, 1322), (76, 46), 0, 0, 360, edge if on else (40, 40, 44), -1, cv2.LINE_AA)
        cv2.ellipse(img, (cx, 1318), (70, 41), 0, 0, 360, white if on else (62, 62, 70), -1, cv2.LINE_AA)
    cv2.rectangle(img, (x - 34, 320), (x + 34, 392), white if "후드" in wear else skin, -1)                    # 목
    if "후드" in wear:
        cv2.ellipse(img, (x, 246), (112, 134), 0, 0, 360, edge, -1, cv2.LINE_AA)
        cv2.ellipse(img, (x, 246), (105, 127), 0, 0, 360, white, -1, cv2.LINE_AA)
        cv2.ellipse(img, (x, 276), (66, 62), 0, 0, 360, skin, -1, cv2.LINE_AA)
    else:
        cv2.ellipse(img, (x, 236), (98, 116), 0, 0, 360, (52, 44, 40), -1, cv2.LINE_AA)
        cv2.ellipse(img, (x, 262), (80, 92), 0, 0, 360, skin, -1, cv2.LINE_AA)
    for s in (-1, 1):
        cv2.circle(img, (x + s * 27, 262), 7, (60, 50, 46), -1, cv2.LINE_AA)
    cv2.ellipse(img, (x, 306), (46, 28), 0, 0, 360, (226, 214, 196), -1, cv2.LINE_AA)                          # 마스크
    j = lambda: float(rng.uniform(-7, 7))
    at = {"후드": (x, 170), "방진복": (x, 520), "오른손 장갑": (hr[0], hr[1] + 34), "왼손 장갑": (hl[0], hl[1] + 34), "오른발 방진화": (x - 92, 1318), "왼발 방진화": (x + 92, 1318)}
    for i, n in enumerate(ITEMS):
        if n in wear:
            _tag(img, 20 + i, *at[n], 54, j())
    for q, n in enumerate(carry):                                                                              # 배 앞에 들고 있다
        cx, cy = x - 60 + q * 104, 690
        cv2.ellipse(img, (cx, cy), (54, 44), 0, 0, 360, edge, -1, cv2.LINE_AA)
        cv2.ellipse(img, (cx, cy), (49, 39), 0, 0, 360, white, -1, cv2.LINE_AA)
        _tag(img, 20 + ITEMS.index(n), cx, cy, 50, j())
    src = np.float32([[0, 0], [W, 0], [W, H], [0, H]])
    P = cv2.getPerspectiveTransform(src, src + rng.uniform(-26, 26, (4, 2)).astype(np.float32))
    img = cv2.warpPerspective(img, P, (W, H), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    img = cv2.GaussianBlur(img, (0, 0), float(rng.uniform(0.5, 1.2))).astype(np.float32) * float(rng.uniform(0.8, 1.05)) + rng.normal(0, 4, (H, W, 1))
    return np.clip(img, 0, 255).astype(np.uint8)
