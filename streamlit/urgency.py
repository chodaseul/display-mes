"""고장 코멘트 긴급도 (글자 단위 LSTM) · numpy 추론

학습은 ml/train_urgency.py (PyTorch)에서 하고, 여기서는 저장된 가중치로 계산만 한다.
배포 서버에 PyTorch를 설치하지 않으려고 LSTM 한 칸의 계산을 직접 적었다.

LSTM 한 칸 (글자 하나 읽을 때마다)
  i = 입력 게이트  : 새 정보를 얼마나 기억에 넣을지
  f = 망각 게이트  : 이전 기억을 얼마나 지울지
  g = 후보 기억    : 이번 글자에서 얻은 정보
  o = 출력 게이트  : 기억 중 얼마를 밖으로 내보낼지
  c = f*c + i*g    (기억 갱신) · h = o*tanh(c) (이번 칸의 출력)
마지막 글자까지 읽은 h → 숫자 하나 → sigmoid → 긴급 확률
"""
import json
from functools import lru_cache
from pathlib import Path

import numpy as np

_DIR = Path(__file__).resolve().parent / "model"


@lru_cache(maxsize=1)
def _load():
    w = np.load(_DIR / "urgency_lstm.npz")
    meta = json.loads((_DIR / "urgency_meta.json").read_text(encoding="utf-8"))
    return {k: w[k] for k in w.files}, meta


def _sigmoid(x):
    return 1.0 / (1.0 + np.exp(-x))


def urgency(text: str) -> float:
    """문장 → 긴급 확률 (0.0 ~ 1.0)"""
    w, meta = _load()
    vocab, max_len = meta["vocab"], meta["max_len"]
    ids = [vocab.get(c, 1) for c in (text or "").strip()[:max_len]] or [1]
    hid = w["w_hh"].shape[1]
    h = np.zeros(hid, dtype=np.float32)
    c = np.zeros(hid, dtype=np.float32)
    for t in ids:
        x = w["emb"][t]
        gates = w["w_ih"] @ x + w["b_ih"] + w["w_hh"] @ h + w["b_hh"]
        i, f, g, o = np.split(gates, 4)
        i, f, g, o = _sigmoid(i), _sigmoid(f), np.tanh(g), _sigmoid(o)
        c = f * c + i * g
        h = o * np.tanh(c)
    return float(_sigmoid(w["fc_w"] @ h + w["fc_b"])[0])


def urgency_label(p: float) -> str:
    return "긴급" if p >= 0.7 else ("주의" if p >= 0.4 else "보통")


def model_info() -> dict:
    _, meta = _load()
    return {k: meta[k] for k in ("train_rows", "test_acc", "unseen_rows", "unseen_acc", "note") if k in meta}


if __name__ == "__main__":
    check = json.loads((_DIR / "urgency_check.json").read_text(encoding="utf-8"))
    worst = max(abs(urgency(t) - v) for t, v in check.items())
    for t, v in check.items():
        print(f"torch {v:.4f} · numpy {urgency(t):.4f} · {urgency_label(urgency(t))} · {t}")
    print(f"최대 차이 {worst:.6f}")
