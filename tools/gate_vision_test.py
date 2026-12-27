"""입구 안전복 확인 시험: 입은 것 · 빠진 것 · 들고만 있는 것을 섞은 가상 작업자 200명으로 판정이 맞는지 센다.
실행: python tools/gate_vision_test.py
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "streamlit"))
import gate_vision as G  # noqa: E402

rng = np.random.default_rng(7)
right = opened_wrong = closed_wrong = 0
for i in range(200):
    wear = [n for n in G.ITEMS if rng.random() > (0 if i % 3 == 0 else 0.22)]
    off = [n for n in G.ITEMS if n not in wear and n != "방진복"]
    carry = [off[0]] if off and i % 2 else []
    r = G.check(G.virtual_worker(wear, carry, i))
    want = set(wear) if "방진복" in wear else set()
    right += set(r["found"]) == want
    full = len(wear) == 6
    opened_wrong += r["ok"] and not full
    closed_wrong += full and not r["ok"]
print(f"항목까지 모두 맞음 {right}/200 · 잘못 열림 {opened_wrong} · 잘못 닫힘 {closed_wrong}")
