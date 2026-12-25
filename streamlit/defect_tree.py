"""불량 예측 결정트리 (scikit-learn)

입력: 열처리 호기 · 순차 · 모델 · 그때의 지그 사용 횟수 · 좌석 행 · 열
정답: 불량 또는 파손이면 1
결정트리가 "어떤 조건일 때 불량이 많은지"를 질문(분기) 형태로 스스로 찾는다.
트리를 사람이 읽는 규칙(조건 → 불량률 · 셀 수)으로 바꿔서 보여준다.
"""
from __future__ import annotations

import numpy as np
import pandas as pd
from sklearn.model_selection import train_test_split
from sklearn.tree import DecisionTreeClassifier

FEATURES = {
    "seq": "순차",
    "jig_use": "지그 사용 횟수",
    "row_no": "좌석 행",
    "col_no": "좌석 열",
}


def make_xy(df: pd.DataFrame):
    X = df[list(FEATURES)].astype(float).copy()
    for f in sorted(df.furnace.dropna().unique()):
        X[f"furnace_{f}"] = (df.furnace == f).astype(float)
    for m in sorted(df.model_id.dropna().unique()):
        X[f"model_{m}"] = (df.model_id == m).astype(float)
    return X, df["defect"].astype(int).values


def label(col: str) -> str:
    if col.startswith("furnace_"):
        return f"열처리기 {col.split('_', 1)[1]}"
    if col.startswith("model_"):
        return f"모델 {col.split('_', 1)[1]}"
    return FEATURES.get(col, col)


def train(df: pd.DataFrame, depth: int = 3, min_leaf: int = 800, seed: int = 7):
    X, y = make_xy(df)
    Xtr, Xte, ytr, yte = train_test_split(X, y, test_size=0.25, random_state=seed, stratify=y)
    model = DecisionTreeClassifier(max_depth=depth, min_samples_leaf=min_leaf, class_weight="balanced", random_state=seed)
    model.fit(Xtr, ytr)
    return model, X, y, (Xte, yte)


def rules(model: DecisionTreeClassifier, X: pd.DataFrame, y: np.ndarray) -> pd.DataFrame:
    """잎(leaf)마다: 조건 문장 · 셀 수 · 실제 불량률"""
    t = model.tree_
    cols = list(X.columns)
    paths = {}

    def walk(node, conds):
        if t.children_left[node] == -1:
            paths[node] = conds
            return
        f, thr = cols[t.feature[node]], t.threshold[node]
        name = label(f)
        if f.startswith(("furnace_", "model_")):
            walk(t.children_left[node], conds + [f"{name} 아님"])
            walk(t.children_right[node], conds + [f"{name}"])
        else:
            walk(t.children_left[node], conds + [f"{name} ≤ {thr:.0f}" if thr >= 1 else f"{name} ≤ {thr:.1f}"])
            walk(t.children_right[node], conds + [f"{name} > {thr:.0f}" if thr >= 1 else f"{name} > {thr:.1f}"])

    walk(0, [])
    leaf = model.apply(X)
    out = []
    for node, conds in paths.items():
        m = leaf == node
        n = int(m.sum())
        if n == 0:
            continue
        out.append({"조건": " · ".join(_merge(conds)) or "전체", "셀": n,
                    "불량": int(y[m].sum()), "불량률(%)": round(100 * y[m].mean(), 2)})
    return pd.DataFrame(out).sort_values("불량률(%)", ascending=False).reset_index(drop=True)


def _merge(conds):
    """같은 변수 조건은 하나로 합친다 (순차 > 2 · 순차 > 3 → 순차 > 3)"""
    keep = {}
    for c in conds:
        for op in (" ≤ ", " > "):
            if op in c:
                k, v = c.split(op)
                key = (k, op)
                v = float(v)
                if key not in keep or (op == " > " and v > keep[key]) or (op == " ≤ " and v < keep[key]):
                    keep[key] = v
                break
        else:
            keep[(c, "")] = None
    res = []
    for (k, op), v in keep.items():
        res.append(k if op == "" else f"{k}{op}{v:.0f}")
    return res


def importance(model: DecisionTreeClassifier, X: pd.DataFrame) -> pd.DataFrame:
    imp = pd.Series(model.feature_importances_, index=[label(c) for c in X.columns])
    imp = imp.groupby(level=0).sum().sort_values(ascending=False)
    return imp[imp > 0].rename("중요도").reset_index().rename(columns={"index": "변수"})


def evaluate(model, test):
    Xte, yte = test
    p = model.predict_proba(Xte)[:, 1]
    # 위험도 상위 20% 셀에 실제 불량이 몇 %나 몰려 있는지 (현장에서 쓰기 쉬운 지표)
    k = max(1, int(len(p) * 0.2))
    top = np.argsort(-p)[:k]
    capture = yte[top].sum() / max(1, yte.sum())
    return {"시험 셀": int(len(yte)), "시험 불량": int(yte.sum()), "상위 20% 위험 셀이 잡은 불량": round(100 * capture, 1)}


