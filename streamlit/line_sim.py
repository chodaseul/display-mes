"""설비 대수 시뮬레이션: 소요시간 · 잡체인지 · 물량을 주면 LOT 을 실제로 흘려 보고 줄(대기)을 잰다.

- LOT 은 순차(8시간)마다 한꺼번에 입고된다 (3개 중 1개는 B200)
- 설비는 모델 전용(A100 용 / B200 용) 또는 공용. 공용 설비는 모델이 바뀔 때마다 잡체인지 시간이 든다
- 줄이 서면 납기 급한 LOT 부터, 같으면 먼저 온 LOT 부터
- 소요시간은 ±15% 흔들리고, 설비는 평균 5일에 한 번 49분 멈춘다 (분석 화면의 평균 복구 시간)
- 최적 = 평균 대기와 가동률이 목표 이하인 가장 적은 대수
"""
import random

PROCS = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"]
DEFAULT_MIN = {"가공": 240, "열처리": 360, "외관검사": 50, "필름포장": 100, "포장검사": 150, "포장·출하": 60}
DEFAULT_JC = {"가공": 40, "열처리": 60, "외관검사": 0, "필름포장": 60, "포장검사": 20, "포장·출하": 0}   # 잡체인지(분)
B_SHARE = 1 / 3
WARM, DAYS = 5, 30                   # 앞 5일은 빈 공장이 차는 기간이라 빼고 잰다


def total(c):
    return sum(c) if isinstance(c, tuple) else c


def make_lots(lots_day, rnd, days):
    lots, k = [], 0.0
    for s in range(days * 3):
        k += lots_day / 3
        while k >= 1 - 1e-9:
            k -= 1
            lots.append((s * 480 + rnd.uniform(0, 50), "B" if len(lots) % 3 == 2 else "A", s * 480 + rnd.choice((1, 2, 2, 3)) * 1440))
    return lots


def run(times, jc, counts, lots_day=9, seed=1, days=DAYS, mtbf_day=5.0, mttr=49):
    """counts[공정] = 정수(공용 n대) 또는 (A100 전용, B200 전용)"""
    rnd = random.Random(seed)
    lots = make_lots(lots_day, rnd, WARM + days)
    ready = {i: l[0] for i, l in enumerate(lots)}
    out = {"wait": {}, "wait_max": {}, "util": {}, "jc": {}}
    for p in PROCS:
        c = counts[p]
        use = ["A"] * c[0] + ["B"] * c[1] if isinstance(c, tuple) else ["*"] * c
        free, last = [0.0] * len(use), [u if u != "*" else None for u in use]
        stop = [rnd.expovariate(1 / (mtbf_day * 1440)) for _ in use]
        w, work, change, nchg, done = [], 0.0, 0.0, 0, {}
        left = set(ready)
        while left:
            best = None                                              # 가장 빨리 시작할 수 있는 (설비, 시각)
            for m, u in enumerate(use):
                c_ = [ready[i] for i in left if u in ("*", lots[i][1])]
                if c_:
                    t = max(free[m], min(c_))
                    if best is None or t < best[0]:
                        best = (t, m)
            t, m = best
            i = min((i for i in left if use[m] in ("*", lots[i][1]) and ready[i] <= t), key=lambda i: (lots[i][2], ready[i], i))
            left.discard(i)
            setup = jc[p] if last[m] not in (None, lots[i][1]) else 0
            last[m] = lots[i][1]
            dur = times[p] * rnd.uniform(0.85, 1.15)
            end = t + setup + dur
            while stop[m] < end:                                     # 작업 중 고장이면 그만큼 늦게 끝난다
                if stop[m] > t:
                    end += mttr
                stop[m] += rnd.expovariate(1 / (mtbf_day * 1440)) + mttr
            free[m], done[i] = end, end
            if lots[i][0] >= WARM * 1440:
                w.append(t - ready[i])
                work += dur
                change += setup
                nchg += setup > 0
        out["wait"][p], out["wait_max"][p] = sum(w) / len(w), max(w)
        out["util"][p], out["jc"][p] = (work + change) / (len(use) * days * 1440), nchg / days
        ready = done
    m = [i for i, l in enumerate(lots) if l[0] >= WARM * 1440]
    out["lead"] = sum(ready[i] - lots[i][0] for i in m) / len(m)
    out["late"] = 100 * sum(ready[i] > lots[i][2] for i in m) / len(m)
    return out


def avg(times, jc, counts, lots_day=9, reps=6):
    rs = [run(times, jc, counts, lots_day, seed=s) for s in range(1, reps + 1)]
    f = lambda k, p: sum(r[k][p] for r in rs) / reps
    r = {k: {p: f(k, p) for p in PROCS} for k in ("wait", "wait_max", "util", "jc")}
    r["lead"], r["late"] = (sum(x[k] for x in rs) / reps for k in ("lead", "late"))
    return r


def load(times, p, lots_day, model=None):
    return times[p] * lots_day * {"A": 1 - B_SHARE, "B": B_SHARE, None: 1}[model] / 1440


def optimize(times, jc, lots_day=9, target=30, util=0.80, dedicated=True, cap=15):
    """최소 대수에서 시작해 목표를 못 맞춘 공정에 1대씩 더한다. 잡체인지가 없는 공정은 공용으로 둔다"""
    def least(x):
        n = 1
        while x / n > util + 1e-9 and n < cap:
            n += 1
        return n
    c = {p: ((least(load(times, p, lots_day, "A")), least(load(times, p, lots_day, "B"))) if dedicated and jc[p] > 0
             else least(load(times, p, lots_day))) for p in PROCS}
    r = avg(times, jc, c, lots_day)
    while True:
        bad = [p for p in PROCS if (r["wait"][p] > target or r["util"][p] > util) and total(c[p]) < cap]
        if not bad:
            return c, r
        p = max(bad, key=lambda q: r["wait"][q])
        opts = [(c[p][0] + 1, c[p][1]), (c[p][0], c[p][1] + 1)] if isinstance(c[p], tuple) else [c[p] + 1]
        res = [(avg(times, jc, {**c, p: o}, lots_day), o) for o in opts]
        r, o = min(res, key=lambda x: x[0]["wait"][p])
        c[p] = o
