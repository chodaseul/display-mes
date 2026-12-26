"""설비 대수 시뮬레이션: 공정별 소요시간과 하루 물량을 주면 LOT 을 실제로 흘려 보고 줄(대기)을 잰다.

- LOT 은 순차(8시간)마다 한꺼번에 입고된다
- 공정마다 줄은 하나, 먼저 온 LOT 부터 비어 있는 설비로 간다 (열처리만 모델별 전용 호기)
- 소요시간은 ±15% 흔들리고, 설비는 평균 5일에 한 번 49분 멈춘다 (분석 화면의 평균 복구 시간)
- 최적 = "모든 공정의 평균 대기가 목표 이하" 를 만족하는 가장 적은 대수
"""
from math import ceil
import random

PROCS = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"]
DEFAULT_MIN = {"가공": 240, "열처리": 360, "외관검사": 50, "필름포장": 100, "포장검사": 150, "포장·출하": 60}
B_SHARE = 1 / 3                     # LOT 3개 중 1개는 B200 (열처리 전용 호기)
WARM, DAYS = 5, 30                  # 앞 5일은 빈 공장이 차는 기간이라 빼고 잰다


def groups(proc, n):
    """설비를 어떤 모델이 쓰나: 열처리만 A100 용 / B200 용으로 나뉜다"""
    if proc != "열처리":
        return {"A": range(n), "B": range(n)}
    b = max(1, round(n * B_SHARE))
    return {"A": range(n - b), "B": range(n - b, n)}


def run(times, counts, lots_day=9, seed=1, days=DAYS, mtbf_day=5.0, mttr=49):
    rnd = random.Random(seed)
    total = WARM + days
    per, lots, k = lots_day / 3, [], 0.0
    for s in range(total * 3):
        k += per
        while k >= 1 - 1e-9:
            k -= 1
            lots.append([s * 480 + rnd.uniform(0, 50), "B" if len(lots) % 3 == 2 else "A"])
    ready = [(t, i) for i, (t, _) in enumerate(lots)]
    waits, busy = {}, {}
    for p in PROCS:
        n, g = counts[p], groups(p, counts[p])
        free, stops = [0.0] * n, [rnd.expovariate(1 / (mtbf_day * 1440)) for _ in range(n)]
        w, b, out = [], 0.0, []
        for t, i in sorted(ready):
            m = min(g[lots[i][1]], key=lambda x: (free[x], x))
            st = max(t, free[m])
            dur = times[p] * rnd.uniform(0.85, 1.15)
            end = st + dur
            while stops[m] < end:                        # 작업 중 고장이면 그만큼 늦게 끝난다
                if stops[m] > st:
                    end += mttr
                stops[m] += rnd.expovariate(1 / (mtbf_day * 1440)) + mttr
            free[m] = end
            if lots[i][0] >= WARM * 1440:
                w.append(st - t)
                b += dur
            out.append((end, i))
        waits[p], busy[p], ready = w, b / (n * days * 1440), out
    lead = [e - lots[i][0] for e, i in ready if lots[i][0] >= WARM * 1440]
    late = sum(e > total * 1440 + 1440 for e, _ in ready)
    return {"wait": {p: sum(w) / len(w) for p, w in waits.items()},
            "wait_max": {p: max(w) for p, w in waits.items()},
            "util": busy, "lead": sum(lead) / len(lead), "late": late}


def avg(times, counts, lots_day=9, reps=8):
    rs = [run(times, counts, lots_day, seed=s) for s in range(1, reps + 1)]
    m = lambda f: sum(f(r) for r in rs) / reps
    return {"wait": {p: m(lambda r: r["wait"][p]) for p in PROCS}, "wait_max": {p: m(lambda r: r["wait_max"][p]) for p in PROCS},
            "util": {p: m(lambda r: r["util"][p]) for p in PROCS}, "lead": m(lambda r: r["lead"]), "late": m(lambda r: r["late"])}


def minimum(times, lots_day):
    c = {p: max(1, ceil(times[p] * lots_day / 1440 / 0.95)) for p in PROCS}
    c["열처리"] = max(2, c["열처리"])
    while any(times["열처리"] * lots_day * sh / 1440 / len(groups("열처리", c["열처리"])[g]) > 0.95 for g, sh in (("A", 1 - B_SHARE), ("B", B_SHARE))):
        c["열처리"] += 1
    return c


def optimize(times, lots_day=9, target=60, cap=15):
    """최소 대수에서 시작해 대기가 가장 긴 공정에 1대씩 더한다 → 마지막에 뺄 수 있는 설비가 있으면 뺀다"""
    c, steps = minimum(times, lots_day), []
    r = avg(times, c, lots_day)
    steps.append((dict(c), r, None))
    while max(r["wait"].values()) > target:
        p = max((q for q in PROCS if c[q] < cap), key=lambda q: r["wait"][q])
        if r["wait"][p] <= target:
            break
        c[p] += 1
        r = avg(times, c, lots_day)
        steps.append((dict(c), r, p))
    for p in PROCS:
        while c[p] > 1:
            d = {**c, p: c[p] - 1}
            if d[p] < minimum(times, lots_day)[p]:
                break
            rd = avg(times, d, lots_day)
            if max(rd["wait"].values()) > target:
                break
            c, r = d, rd
    return c, r, steps
