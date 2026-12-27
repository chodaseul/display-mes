"""지그 틀어짐 측정 정확도 시험: 정답을 아는 가상 사진 60장을 만들어 재 보고 오차를 센다.
실행: python tools/jig_vision_test.py
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "streamlit"))
import jig_vision as V  # noqa: E402

rng = np.random.default_rng(1)
err, same, fail = [], 0, 0
for i in range(60):
    true = round(float(rng.uniform(0.15, 1.8)), 2)
    m = V.measure(V.virtual_photo(true, V.KINDS[i % 3], i))
    if "error" in m:
        fail += 1
        continue
    err.append(abs(m["max_mm"] - true))
    same += m["result"] == ("합격" if true <= V.LIMIT else "불합격")
print(f"측정 실패 {fail}장 · 평균 오차 {np.mean(err):.3f}mm · 최대 오차 {np.max(err):.3f}mm · 판정 일치 {same}/{len(err)}")
