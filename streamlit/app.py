"""Display MES · 현장 작업 화면 (Streamlit)

실행:  streamlit run streamlit/app.py   (또는 run_streamlit.bat 더블클릭)
화면 구성은 Daseul Bread MES 와 같은 방식: 왼쪽 페이지 메뉴, 큰 제목 + ◈ 설명 ◈, [섹션] 단위
"""
import hmac
import html
import io
import json
import re
import time
from datetime import date, datetime, timedelta
from zoneinfo import ZoneInfo
from pathlib import Path

import altair as alt
import pandas as pd
import streamlit as st

from db import DbError, query, query_readonly
from db import call as _db_call          # 직접 쓰지 않는다: 아래 call() 이 편집 권한을 확인하고 부른다
from urgency import model_info, urgency, urgency_label

st.set_page_config(page_title="Display MES", page_icon="🏭", layout="wide")

LOT_PROCESSES = ["가공", "열처리", "외관검사", "세정", "필름포장", "포장검사", "포장·출하"]   # 세정 = REWORK LOT + 대기시간 넘긴 LOT 재세정
AFTER_END = {"가공": "셀 100개 생성 (셀 ID = 박스 · 지그 · 행 · 열) + 사용 가능 지그 1개 자동 배정",
             "열처리": "마지막 지그가 나오면 회차 종료 시각 기록",
             "외관검사": "외관 불량은 이물 포함 전부 폐기",
             "세정": "REWORK LOT 셀 세정 (이전 QR 스캔 · 지그 좌석 배정이 끝나야 시작)",
             "필름포장": "정상 셀 첫 QR · REWORK 셀은 이전 QR → 새 QR (재작업 이력) + 지그 하차 → 세척 대기",
             "포장검사": "얼룩 · 이물 · 필름 불량 → B급 대기로 분리 (새 QR 없음) · 파손 · 이 나감 · 스크래치 → 폐기",
             "포장·출하": "정상 셀 출하 · LOT 완료 (B급 대기 셀은 기다리지 않음)"}
MODEL_COLORS = {"DP-A100": ("#7FB3F0", "rgba(127,179,240,.14)"), "DP-B200": ("#6FD3A0", "rgba(111,211,160,.14)")}
FURNACE_COLORS = {"HT-01": ("#F0954A", "rgba(240,149,74,.14)"), "HT-02": ("#F0C24A", "rgba(240,194,74,.14)"), "HT-03": ("#B49CF0", "rgba(180,156,240,.14)")}


# =========================================================
# 공통 UI
# =========================================================
CSS = """
<style>
[data-testid="stLayoutWrapper"]:has([data-testid="stMetric"]) + [data-testid="stElementContainer"]:has([data-testid="stDataFrame"]){margin-top:26px}
@import url('https://cdn.jsdelivr.net/gh/orioncactus/pretendard@v1.3.9/dist/web/variable/pretendardvariable-dynamic-subset.min.css');
html, body, .stApp, [data-testid="stSidebar"], button, input, textarea, select {font-family:'Pretendard Variable',Pretendard,-apple-system,'Malgun Gothic',sans-serif !important}
.stApp {background:radial-gradient(1100px 520px at 85% -8%, rgba(240,149,74,.10), transparent 60%), radial-gradient(900px 500px at -10% 110%, rgba(111,159,208,.08), transparent 60%), #0B141F}
header[data-testid="stHeader"] {background:transparent}
.block-container {padding-top:2.2rem; max-width:1440px}
h1, h2, h3 {letter-spacing:-.01em}

/* 숫자 카드 */
[data-testid="stMetric"] {background:linear-gradient(180deg,#14212F,#111B27); border:1px solid #22344A; border-left:3px solid #F0954A; border-radius:12px; padding:14px 16px 12px}
[data-testid="stMetricLabel"] p {font-size:.78rem; color:#8FA1B3; font-weight:500}
[data-testid="stMetric"] {container-type:inline-size; min-height:92px}
[data-testid="stMetricValue"], [data-testid="stMetricValue"] > div, [data-testid="stMetricValue"] p {overflow:visible !important; text-overflow:clip !important; white-space:normal !important; overflow-wrap:anywhere; line-height:1.15}
[data-testid="stMetricLabel"], [data-testid="stMetricLabel"] > div, [data-testid="stMetricLabel"] p {overflow:visible !important; text-overflow:clip !important; white-space:normal !important}
@container (max-width:150px) {[data-testid="stMetricValue"], [data-testid="stMetricValue"] > div, [data-testid="stMetricValue"] p {font-size:1.12rem !important}}
[data-testid="stMetricValue"] {font-size:1.65rem; font-weight:700; font-variant-numeric:tabular-nums; color:#F2F5F8}

/* 박스 · 폼 · 표 */
[data-testid="stForm"] {background:#101B28; border:1px solid #22344A; border-radius:14px; padding:18px 20px}
[data-testid="stVerticalBlockBorderWrapper"]:has(> div > [data-testid="stVerticalBlock"]) {border-radius:14px}
[data-testid="stDataFrame"] > div:not([data-testid="stElementToolbar"]) {border:1px solid #22344A; border-radius:10px; overflow:hidden}
[data-testid="stAlert"] {border-radius:10px}
hr {border-color:#1E2E42 !important; margin:1.4rem 0 !important}

/* 버튼 */
button[kind^="primary"] {background:linear-gradient(135deg,#F5A25C,#E2762F) !important; color:#10161E !important; border:none !important; font-weight:700 !important; border-radius:10px !important; box-shadow:0 6px 18px rgba(240,149,74,.25)}
button[kind^="primary"]:hover {filter:brightness(1.07)}
button[kind^="secondary"] {border-radius:10px !important; border-color:#2B3F57 !important}

/* 탭 · 공정 선택 */
.stTabs [data-baseweb="tab-list"] {gap:4px; border-bottom:1px solid #1E2E42}
.stTabs [data-baseweb="tab"] {padding:8px 14px; border-radius:8px 8px 0 0}
[data-testid="stButtonGroup"] button {border-radius:999px !important; padding:4px 14px !important}

/* 사이드바 */
[data-testid="stSidebar"] {background:#0D1724; border-right:1px solid #1C2B3D}
[data-testid="stSidebarNav"] a {border-radius:8px}
[data-testid="stSidebarContent"] {display:flex; flex-direction:column}
[data-testid="stSidebarHeader"] {order:0} [data-testid="stSidebarUserContent"] {order:1; padding-bottom:0} [data-testid="stSidebarNav"] {order:2}
[data-testid="stSidebarNavSeparator"] {display:none}
.brand {display:flex; gap:10px; align-items:center; padding:4px 2px 14px}
.brand .logo {width:34px; height:34px; border-radius:9px; background:linear-gradient(135deg,#F5A25C,#E2762F); display:grid; place-items:center; color:#10161E; font-weight:800}
.brand b {display:block; font-size:1rem; color:#F2F5F8}
.brand span {font-size:.75rem; color:#8FA1B3}
.sbstat {display:grid; grid-template-columns:1fr 1fr 1fr; gap:6px; margin:4px 0 6px}
.sbstat div {background:#132030; border:1px solid #1F3045; border-radius:9px; padding:7px 6px; text-align:center}
.sbstat b {display:block; font-size:1.05rem; color:#F2F5F8; font-variant-numeric:tabular-nums}
.sbstat span {font-size:.68rem; color:#8FA1B3}
.sbstat .warn b {color:#F0B44A}

/* 제목 */
.hero {display:flex; justify-content:space-between; align-items:flex-end; gap:16px; flex-wrap:wrap; padding:6px 0 16px; margin-bottom:18px; border-bottom:1px solid #1E2E42; position:relative}
.hero:after {content:""; position:absolute; left:0; bottom:-1px; width:120px; height:2px; background:linear-gradient(90deg,#F0954A,transparent)}
.hero .eyebrow {font-size:.72rem; letter-spacing:.16em; text-transform:uppercase; color:#F0954A; font-weight:700}
.hero h1 {font-size:2rem; font-weight:800; margin:2px 0 2px; padding:0; color:#F2F5F8}
.hero .sub {color:#8FA1B3; font-size:.92rem}
.who {display:flex; flex-wrap:wrap; gap:6px 8px; align-items:center; margin:-6px 0 18px}
.wk {font-size:.82rem; padding:5px 11px 5px 6px; border-radius:8px; border:1px solid color-mix(in srgb,var(--c,#5A6F86) 45%,transparent); background:color-mix(in srgb,var(--c,#5A6F86) 10%,transparent); color:#D5DEE7}
.wk b {color:#0F1822; background:var(--c); border-radius:5px; padding:1px 7px; margin-right:7px; font-size:.76rem}
.wk.see {padding-left:11px}
.wt {font-size:.8rem; color:#8FA1B3}
.door {position:relative; height:250px; border-radius:12px; overflow:hidden; border:6px solid #33465C; background:radial-gradient(circle at 50% 60%,#DFF6EA,#7FC9A4)}
.door i {position:absolute; top:0; bottom:0; width:50%; background:linear-gradient(90deg,#4A5E75,#6B8199 60%,#4A5E75); border:1px solid #2A3A4D; transition:transform 1.1s ease}
.door i:nth-child(1) {left:0} .door i:nth-child(2) {right:0}
.door.open i:nth-child(1) {transform:translateX(-86%)} .door.open i:nth-child(2) {transform:translateX(86%)}
.door b {position:absolute; left:50%; top:16px; transform:translateX(-50%); padding:5px 16px; border-radius:20px; font-size:1rem; white-space:nowrap; color:#fff; background:#C0392B}
.door.open b {background:#1E8E5A}
@media (prefers-reduced-motion:reduce) {.door i {transition:none}}
.ppe {display:grid; grid-template-columns:repeat(2,1fr); gap:7px; margin-top:10px}
.ppe span {padding:8px 11px; border-radius:8px; font-size:.9rem; background:#1E6B4A; color:#fff}
.ppe span.x {background:#8E2F25}
.sm {border-collapse:separate; border-spacing:3px; font-size:.78rem}
.sm td {color:#fff; text-align:center; padding:5px 6px; border-radius:4px; min-width:42px}
.sm th {color:#8FA1B3; font-weight:500; padding:2px 4px; white-space:nowrap}
.rt {width:100%; border-collapse:collapse; font-size:.86rem; min-width:980px}
.rt th, .rt td {border-bottom:1px solid #1E2E42; padding:8px 9px; text-align:left; vertical-align:top; color:#C9D4DF}
.rt th {color:#8FA1B3; font-weight:600; white-space:nowrap}
.rt td:first-child {white-space:nowrap; font-weight:600; color:#F2F5F8; position:sticky; left:0; background:#0F1822}
.rt tr.g td {color:#F0954A; font-weight:700; background:#111C29; position:static}
.rt .on {color:#F2F5F8}
.rt .no {color:#3A4D63}
.chips {display:flex; gap:6px; flex-wrap:wrap}
.chip {font-size:.75rem; padding:4px 10px; border-radius:999px; border:1px solid #2B3F57; color:#B9C6D3; background:#111C29; white-space:nowrap}
.chip.live {color:#5FD39A; border-color:rgba(95,211,154,.45)}

/* 섹션 제목 */
.sec {display:flex; align-items:baseline; gap:10px; margin:6px 0 10px}
.sec .bar {width:4px; height:18px; border-radius:2px; background:#F0954A; align-self:center}
.sec .t {font-size:1.15rem; font-weight:700; color:#F2F5F8}
.sec .d {font-size:.82rem; color:#8FA1B3}

/* 공정 흐름 띠 */
.flow {display:flex; gap:6px; align-items:stretch; overflow-x:auto; padding:2px 0 10px}
.flow .st {flex:1; min-width:104px; background:#111C29; border:1px solid #22344A; border-radius:12px; padding:9px 10px}
.flow .st.on {border-color:#F0954A; background:linear-gradient(180deg,rgba(240,149,74,.16),rgba(240,149,74,.04))}
.flow .st .n {font-size:.82rem; font-weight:700; color:#E6EDF3}
.flow .st .c {font-size:.72rem; color:#8FA1B3; margin-top:3px}
.flow .st .c b {color:#F2F5F8}
.flow .st .c b.hold {color:#F0B44A}
.flow .ar {align-self:center; color:#3A4F68; font-size:.8rem}
.flow .st.jig {background:#0F1824; border-style:dashed}
</style>
"""


# 화면 하나 = (주로 쓰는 곳, [(역할, 할 일, 종류)]) · 종류: 입력 / 승인 · 부서 권한은 DB 함수(fn_need_dept)와 같다
ROLES = ["작업자", "제조 반장", "생산관리", "품질", "생산기술", "보전", "안전", "MES 담당자"]
ROLE_COLOR = {"작업자": "#F0954A", "제조 반장": "#E8B84A", "생산관리": "#6FA8FF", "품질": "#5FD39A", "생산기술": "#B79BFF", "보전": "#4CC9D9", "안전": "#C6D65B", "MES 담당자": "#F58FB4"}
USE = {
    "overview": ("조회", []), "wip": ("조회", []), "hourly": ("조회", []), "lot": ("조회", []), "history": ("조회", []), "defect": ("조회", []), "trace": ("조회", []), "seats": ("조회", []), "spec": ("조회", []), "analysis": ("조회", []),
    "ready": ("작업자", [("작업자", "입구 카메라로 안전복 확인, 설비 작업 전 점검", "입력"), ("제조 반장", "카메라 고장 때 눈으로 확인", "승인"), ("보전", "점검 이상 조치", "입력")]),
    "receive": ("작업자", [("작업자", "고객 박스 번호 스캔 → 입고, 가공 전 등록 취소", "입력")]),
    "work": ("작업자", [("작업자", "LOT 스캔 → 시작 · 종료, HOLD", "입력")]),
    "trouble": ("작업자", [("작업자", "파편 제거, 바코드 수동 입력, 미배출 셀 회수, 파손 등록, 시간 초과 사유", "입력"), ("품질", "인접 셀 재확인", "입력"), ("보전", "미배출 셀 처리", "입력")]),
    "rework": ("작업자", [("작업자", "이전 QR 스캔 → REWORK LOT", "입력"), ("생산관리", "100셀이 안 찬 REWORK LOT 구성", "승인")]),
    "box": ("작업자", [("작업자", "박스 스캔 → 상차, 재포장", "입력")]),
    "wash": ("작업자", [("작업자", "지그 세척 시작 · 종료", "입력")]),
    "plan": ("생산관리", [("생산관리", "계획 변경, 보충 투입 계획", "입력"), ("제조 반장", "확정 구간 변경", "승인")]),
    "delay": ("생산관리", [("생산관리", "생산 지연을 파트장에게 전달", "입력"), ("제조 반장", "현장 조절 기록", "입력")]),
    "order": ("생산관리", [("생산관리", "수주 등록", "입력")]),
    "ship": ("생산관리", [("생산관리", "재포장 지시", "입력"), ("생산관리", "출하 취소", "승인")]),
    "claim": ("품질", [("품질", "반품 QR 조회, 클레임 접수, 원인 · 조치 입력, 종결", "입력"), ("품질", "반품 입고, HOLD 해제", "승인")]),
    "match": ("품질", [("작업자", "수량 불일치 LOT 재확인", "입력"), ("품질", "수량 불일치 HOLD 해제", "승인")]),
    "stoplot": ("품질", [("생산기술", "정지 LOT 폐기 / 계속 / 재투입 의견", "입력"), ("생산관리", "재투입할 설비 배정 ([반장]도 가능)", "입력"), ("품질", "정지 LOT 폐기", "승인")]),
    "mix": ("품질", [("품질", "회차 혼적 예외", "승인")]),
    "clean": ("품질", [("작업자", "청소 완료, 미루기 요청", "입력"), ("보전", "청소 완료", "입력"), ("품질", "미루기, 주기 변경", "승인")]),
    "stdtime": ("생산기술", [("생산기술", "공정별 여유율 변경", "입력")]),
    "jig": ("생산기술", [("품질", "틀어짐 판정", "입력"), ("생산기술", "수리 / 폐기 결정", "입력"), ("보전", "수리 완료", "입력"), ("생산관리", "지그 폐기", "승인")]),
    "line": ("생산기술", []),
    "fault": ("보전", [("작업자", "고장 접수", "입력"), ("보전", "고장 조치", "입력"), ("MES 담당자", "고장 분류 수정", "입력")]),
    "alarm": ("보전", [("보전", "알람 확인 → 조치 → 해제", "입력")]),
    "jobchange": ("생산관리", [("생산관리", "날짜별 배분, 비상 지시, 취소", "승인"), ("보전", "기구 교체 완료", "입력"), ("작업자", "열처리 조건 변경 완료", "입력")]),
    "spare": ("보전", [("생산관리", "예비 설비 투입", "승인"), ("보전", "예비 설비 PM 완료", "입력"), ("품질", "예비 설비 품질", "승인")]),
    "furnace": ("보전", [("보전", "온도 이탈 조치 등록", "입력"), ("품질", "온도 이탈 HOLD 해제", "승인")]),
    "pad": ("보전", [("보전", "흡착 패드 교체", "입력")]),
    "amr": ("보전", [("작업자", "AMR 고장 접수", "입력"), ("보전", "AMR 수리", "입력")]),
    "safety": ("안전", [("작업자", "아차사고 등록 (전 부서)", "입력"), ("안전", "위험도 · 담당 부서 · 기한 지정", "입력"), ("안전", "개선 조치 완료", "승인"), ("보전", "담당 개선 조치", "입력"), ("생산기술", "담당 개선 조치", "입력"), ("제조 반장", "담당 개선 조치", "입력")]),
    "walk": ("안전", [("안전", "다발 정지 횡단보도 조치 결정", "입력")]),
    "stock": ("MES 담당자", [("MES 담당자", "ERP 대조, 전송 실패 건 재전송", "입력")]),
    "practice": ("MES 담당자", [("MES 담당자", "가상 공장 일시 정지 후 공정 모의 작업", "입력")]),
    "ai": ("MES 담당자", []),
}
LOOK = {"overview": "모두", "wip": "모두, 특히 반장과 생산관리", "hourly": "모두, 특히 반장", "lot": "모두, 특히 품질과 생산기술", "history": "모두, 특히 반장", "defect": "모두, 특히 품질", "trace": "품질", "analysis": "품질, 생산기술, 보전",
        "seats": "작업자, 품질, 생산기술", "spec": "모두, 특히 생산관리와 생산기술", "line": "생산기술, 생산관리", "ai": "MES 담당자"}      # 입력이 없는 화면을 주로 보는 사람


def who_strip(path) -> str:
    """이 화면에서 입력 · 승인하는 부서만 짧게 (하는 일은 마우스를 올리거나 [화면 안내]에서)"""
    acts = USE.get(path, ("", []))[1]
    by = {}
    for a, b, k in acts:
        by.setdefault(a, []).append((b, k))
    x = "".join(f'<span class="wk" style="--c:{ROLE_COLOR[a]}" title="{html.escape(" / ".join(b for b, _ in v))}"><b>{a}</b>{" · ".join(dict.fromkeys(k for _, k in v))}</span>' for a, v in by.items())
    return f'<div class="who">{x}</div>' if x else ""


NOTES = []                                             # 긴 설명은 화면 맨 아래 [설명 보기]에 모은다


def explain(t):
    if t not in NOTES:
        NOTES.append(t)


IN_HUB = False                                         # 합친 화면 안에서 그리는 중이면 큰 제목 대신 작은 제목


def _keep(k, was):
    """고른 것을 한 번 더 눌러도 선택이 풀리지 않게"""
    if st.session_state[k] is None:
        st.session_state[k] = was


def hub(key, parts):
    """한 화면에 모은 일: 고른 것 하나만 그린다. 기다리는 일이 있는 것을 먼저 연다. parts = {이름: (표시, 건수, 그리는 함수)}"""
    global IN_HUB
    ks, k = list(parts), f"{key}_hub"
    if f"{key}_go" in st.session_state:
        st.session_state[k] = st.session_state.pop(f"{key}_go")
    st.session_state.setdefault(k, next((x for x in ks if parts[x][1]), ks[0]))
    pick = st.segmented_control("구분", ks, format_func=lambda x: parts[x][0] + (f" · {parts[x][1]}" if parts[x][1] else ""), key=k, label_visibility="collapsed", on_change=_keep, args=(k, st.session_state[k])) or ks[0]
    IN_HUB = True
    try:
        parts[pick][2]()
    finally:
        IN_HUB = False


WHERE = {"robot": ("trouble", "파편 제거 · 인접 셀 확인"), "port": ("trouble", "바코드 수동 입력"), "reject": ("trouble", "미배출 셀 처리"), "worktime": ("trouble", "시간 초과 사유"), "breaks": ("trouble", "파손 등록")}


def go_link(k, key=""):
    """그 일을 하는 화면으로 가는 버튼. 합친 화면이면 그 칸까지 연다"""
    page, part = WHERE.get(k, (k, ""))
    if st.button(f"{_P[page].title}{f' · {part}' if part else ''} 화면으로 가기", icon="➡️", key=f"go_{k}_{key}"):
        if part:
            st.session_state[f"{page}_go"] = k
        st.switch_page(_P[page])


def model_pick(key, where=st):
    """제품 고르기. 다른 조회 화면으로 가도 고른 제품이 그대로 남는다. 전체면 None"""
    opts, k = ["전체"] + list(model_ids()), f"mdl_{key}"
    if st.session_state.get(k) not in opts:
        st.session_state[k] = st.session_state.get("mdl", "전체")
    v = where.segmented_control("제품", opts, key=k, on_change=_keep, args=(k, st.session_state[k])) or "전체"
    st.session_state["mdl"] = v
    return None if v == "전체" else v


def page_title(eyebrow: str, title: str, sub: str = ""):
    if IN_HUB:
        section(re.sub(r"^\[.*?\] ?| (입력|관리)$", "", title), sub)
        return
    now = pd.Timestamp.now(tz="Asia/Seoul").strftime("%m-%d %H:%M")
    st.markdown(f"""<div class="hero"><div><div class="eyebrow">{eyebrow}</div><h1>{title}</h1>
<div class="sub">{sub}</div></div><div class="chips"><span class="chip live">● LIVE</span>
{"" if can_edit() else '<span class="chip" style="color:#F0C24A">👀 보기 전용</span>'}<span class="chip">A-Line</span><span class="chip">{now} KST</span></div></div>{who_strip(globals().get("NOW_PAGE"))}""", unsafe_allow_html=True)


def section(title: str, desc: str = ""):
    st.markdown(f'<div class="sec"><span class="bar"></span><span class="t">{title}</span><span class="d">{desc}</span></div>',
                unsafe_allow_html=True)


STACK_COLORS = ["#4C8DD6", "#5CC8A1", "#C98BDB", "#E8C547"]
DEFECT_COLORS = {"스크래치": "#4C8DD6", "이물": "#F0954A", "이 나감 (칩핑)": "#5CC8A1", "얼룩": "#C98BDB", "필름 들뜸": "#E8C547", "필름 기포": "#E0708A", "필름 주름": "#4FC3D9",
                 "필름 불량 (기타)": "#A3A9B5", "로봇이 놓침": "#DCE3EA", "파손": "#D9694F", "분실 (실물 없음)": "#6F7F8F"}


def stacked_bars(df, x, y, by, xs, colors, pct=False, ytitle="셀", height=320, under=None):
    """누적 막대: 칸마다 그 값, 맨 위에 합계를 적는다. 막대가 좁은 화면(폰)에서는 숫자를 세로로 눕힌다."""
    d = df[df[y] > 0].copy()
    d["_o"] = d[by].map({k: i for i, k in enumerate(colors)})
    d = d.sort_values(["_o"])
    d["_b"] = d.groupby(x)[y].cumsum()
    d["_a"], d["_m"] = d["_b"] - d[y], d["_b"] - d[y] / 2
    show = (lambda v: f"{v:.2f}%") if pct else (lambda v: f"{int(v):,}")
    d["_t"] = d[y].map(show)
    top = d.groupby(x).agg(합계=(y, "sum"), n=(y, "size")).reset_index()
    top = top[top.n > 1]
    top["_t"] = top["합계"].map(show)
    peak = float(d["_b"].max())
    px = alt.X(f"{x}:N", sort=xs, scale=alt.Scale(domain=xs, paddingInner=.22, paddingOuter=.1), title=None, axis=alt.Axis(labelAngle=0, labelOverlap=True))
    need = max((len(v) for v in d["_t"]), default=1) * 6.2 + 4
    wide, thin = (alt.expr(f"width / {len(xs)} {op} {need:.0f} ? 1 : 0") for op in (">=", "<"))
    bars = alt.Chart(d).mark_bar(stroke="#0d1721", strokeWidth=1.5).encode(x=px, y=alt.Y("_a:Q", title=ytitle, scale=alt.Scale(domain=[0, peak * 1.18])), y2="_b:Q",
        color=alt.Color(f"{by}:N", scale=alt.Scale(domain=[k for k in colors if k in set(d[by])], range=[c for k, c in colors.items() if k in set(d[by])]), legend=alt.Legend(orient="top", title=None, columns=3)),
        tooltip=[x, by, alt.Tooltip("_t:N", title=ytitle)])
    rows = -(-d[by].nunique() // 3)
    height += 28 * (rows - 1)
    size = d[y] / (peak * 1.18) * (height - 60 - 30 * rows)                                   # 칸의 높이 (px). 너무 얇으면 글자를 넣지 않는다
    tip, mid = [x, by, alt.Tooltip("_t:N", title=ytitle)], dict(x=px, y="_m:Q", text="_t:N")
    ink, top_ = dict(color="#0d1721", fontWeight=600), dict(x=px, y="합계:Q", text="_t:N")
    text = [alt.Chart(d[size >= 13]).mark_text(fontSize=11, opacity=wide, **ink).encode(**mid, tooltip=tip),
            alt.Chart(d[size >= need]).mark_text(fontSize=10, angle=270, opacity=thin, **ink).encode(**mid, tooltip=tip),
            alt.Chart(top).mark_text(color="#dbe4ec", fontSize=11, dy=-8, opacity=wide).encode(**top_),
            alt.Chart(top).mark_text(color="#dbe4ec", fontSize=10, angle=270, align="left", dx=4, opacity=thin).encode(**top_)]
    return alt.layer(bars, *([under] if under is not None else []), *text).properties(height=height)


def metric_row(values):
    for col, (label, value) in zip(st.columns(len(values)), values):
        col.metric(label, value)


LESS = [{"방법", "다시 셈", "다시 센 사람", "확인 내용", "해제 승인자", "해제 사유", "해제 시각"}, {"구성 시각", "스캔", "다시 B급", "폐기", "100셀 전 승인자", "승인 사유"}, {"작업자", "HOLD(분)", "In", "비고"},
        {"온도 회복", "조치자", "해제 승인자", "해제 사유", "해제 시각"}, {"원인 추정", "의심 LOT", "출하됨", "폐기·파손"}, {"표준(분)", "셀", "확인", "종료"}, {"종류", "개선 조치", "등록자", "발생"}, {"집은 횟수", "확인", "배출함"},
        {"바코드", "셀", "상태", "늦은 이유"}, {"모델", "결정자", "수리 · 승인", "처리시각"}, {"지시시각", "지시", "작업 / 취소"}, {"로 자리", "지그 번호", "순차"}, {"의견 낸 사람", "승인자", "확인 내용"}, {"작업자", "취소 사유", "취소 승인"},
        {"패드 교체", "떨어뜨림", "흡착 실패"}, {"승인시각", "요청자", "셀"}, {"도착", "작업자"}, {"호출 단계", "확인시각"}, {"승인자", "종료시각"}]      # 칸이 많은 표에서 먼저 숨기는 칸 (표 위 눈 모양으로 다시 꺼낸다)


def less(cols) -> dict:
    """이 표에서 숨길 칸"""
    return {c: None for c in next((x for x in LESS if x <= set(cols)), ())} if len(cols) > 8 else {}


def short_time(df: pd.DataFrame) -> pd.DataFrame:
    """시각은 월-일 시:분만 (예: 01-10 20:08)"""
    out = df.copy()
    for c in out.columns:
        v = out[c].dropna()
        if str(c).endswith("(분)") and len(v):
            out[c] = pd.to_numeric(out[c], errors="coerce").round().astype("Int64")
        elif len(v) and isinstance(v.iloc[0], datetime):
            out[c] = pd.to_datetime(out[c], utc=True).dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M")
    return out


def show_df(df: pd.DataFrame, empty="조건에 해당하는 데이터가 없습니다."):
    if df.empty:
        st.warning(empty)
    else:
        st.dataframe(short_time(df), width="stretch", hide_index=True, placeholder="", column_config=less(list(df.columns)))


def centered_metric(label, value):
    st.markdown(f"""<div style="text-align:center;padding:6px 0 12px">
<div style="font-size:.85rem;opacity:.65;margin-bottom:4px">{label}</div>
<div style="font-size:1.9rem;line-height:1.2">{value}</div></div>""", unsafe_allow_html=True)


def card_header(name, sub, color):
    text, bg = color
    st.markdown(f"""<div style="background:{bg};border-radius:8px;padding:10px 14px;margin-bottom:6px">
<span style="font-size:1.35rem;font-weight:700;color:{text}">{name}</span>
<span style="font-size:.8rem;opacity:.6;margin-left:8px">{sub}</span></div>""", unsafe_allow_html=True)


def _show(kind, msg):
    {"error": st.error, "warning": st.warning, "success": st.success}[kind](msg)


def edit_key():
    try:
        return str(st.secrets.get("EDIT_KEY") or "")
    except Exception:
        return ""


def can_edit() -> bool:
    """입력할 수 있는 사람인가. 배포 사이트는 기본이 보기 전용이고, 편집 키를 넣어야 입력할 수 있다. 내 PC에서 켜면 바로 입력."""
    if edit_key():
        return bool(st.session_state.get("edit_ok"))
    return not Path(__file__).resolve().as_posix().startswith("/mount/src")


def call(sql, params=None):
    """DB에 쓰는 호출은 모두 여기를 거친다. 보기 전용이면 DB까지 가지 않고 멈춘다."""
    if not can_edit():
        raise DbError("보기 전용입니다")
    try:
        r = _db_call(sql, params)
    except DbError as e:
        raise DbError(_menu_name(str(e))) from None
    return _menu_name(r) if isinstance(r, str) else r


def _menu_name(t: str) -> str:
    """DB 안내 문구 속 화면 이름을 지금 메뉴 이름으로 바꿔 보여 준다"""
    for a, b in {"로봇이 놓친 셀": "작업 이상 처리 입력", "열처리 온도": "열처리 온도 관리", "공정 작업": "공정 작업 입력", "자동 배출": "작업 이상 처리 입력", "AMR · 설비 출입구": "작업 이상 처리 입력"}.items():
        t = t.replace(f"[{a}]", f"[{b}]")
    return t


def soft(sql, params=None) -> pd.DataFrame:
    """새 화면이 DB보다 먼저 배포돼도 다른 화면까지 멈추지 않게: 아직 없는 조회는 빈 표로 본다"""
    try:
        return query(sql, params) if params else query(sql)
    except Exception:
        return pd.DataFrame()


def locked() -> bool:
    """보기 전용이면 입력칸과 버튼을 회색으로 잠근다"""
    return not can_edit()


def run(sql, params, ok_msg, rerun=True):
    """DB 함수를 실행. 성공하면 메시지 + 새로고침, 인터락이면 이유를 그대로 보여준다."""
    if not can_edit():
        st.error("🔒 보기 전용입니다")
        return None
    try:
        result = call(sql, params)
    except DbError as e:
        st.error(f"🔒 {e}")
        return None
    if isinstance(result, str) and result.startswith(("폐기", "⚠")):
        st.session_state["flash"] = ("warning", f"⚠️ {result.lstrip('⚠ ')}")
    else:
        st.session_state["flash"] = ("success", ok_msg.format(result=result))
    if rerun:
        st.rerun()
    return result


def workers():
    w = query("select worker_id, name from worker where active and role in ('작업자','반장') order by worker_id")
    return dict(zip(w.worker_id, w.name))


def workers_of(*depts):
    """부서 사람들. 지금 근무 중인 조를 맨 위에 보여 준다"""
    w = soft("select worker_id, name, crew, fn_crew(now()) as now_crew from worker where active and dept = any(%s) order by (crew is distinct from fn_crew(now()) and crew is not null), worker_id", (list(depts),))
    if w.empty:
        w = query("select worker_id, name, null::text as crew, '' as now_crew from worker where active and dept = any(%s) order by worker_id", (list(depts),))
    return {i: n + (f" · {c}조" + (" 근무 중" if c == k else "") if c else "") for i, n, c, k in zip(w.worker_id, w.name, w.crew, w.now_crew)}


@st.cache_data(ttl=600, show_spinner=False)
def model_ids():
    return list(query("select model_id from model order by 1")["model_id"])


def today_kst() -> date:
    """배포 서버(Streamlit Cloud)는 UTC라서 한국 날짜를 따로 계산한다."""
    return datetime.now(ZoneInfo("Asia/Seoul")).date()


def date_range(key):
    # 기본 기간 = 오늘 포함 최근 2주 (가상 공장이 매일 00:05에 하루치를 마감한다)
    end = today_kst()
    c1, c2 = st.columns(2)
    d_from = c1.date_input("시작일", value=end - timedelta(days=13), key=f"{key}_from")
    d_to = c2.date_input("종료일", value=end, key=f"{key}_to")
    if d_from > d_to:
        st.error("시작일은 종료일보다 늦을 수 없습니다.")
        st.stop()
    return d_from, d_to


# =========================================================
# 0. 생산 현황 (첫 화면)
# =========================================================
def match_row():
    """실물 = 전산 (최근 7일). 실물을 직접 본 것과 전산끼리 비교한 것을 나눠서 보여 준다"""
    m = query("select * from v_match order by ord")
    c = query("select * from v_match_caught").iloc[0]
    real, sysm = m[m.kind == "실물"], m[m.kind != "실물"]
    rate = lambda d: f"{100 * (d.checked.sum() - d.bad.sum()) / d.checked.sum():.2f} %" if d.checked.sum() else "-"
    section("실물 · 전산 정합성", "최근 7일")
    metric_row([("실물 = 전산", rate(real)), ("지금 어긋난 LOT", f"{int(real.bad.sum())} 개"), ("실물에서 잡아낸 것", f"{int(c.count_diff + c.wrong_cell + c.wrong_bin)} 건"), ("전산끼리 비교", rate(sysm))])
    if real.bad.sum():
        st.error("실물이 전산과 달라 HOLD 중입니다: " + " · ".join(f"{x.name} {x.sample}" for x in real[real.bad > 0].itertuples(index=False)))
    if sysm.bad.sum():
        st.error("전산끼리 수가 맞지 않습니다: " + " · ".join(f"{x.name} {int(x.bad)}건 ({x.sample})" for x in sysm[sysm.bad > 0].itertuples(index=False)))
    return m, c


def page_match():
    page_title("Match", "[품질] 정합성 관리", "실물과 전산이 다르면 바로 HOLD")
    explain("지금은 가상 설비가 셉니다")
    m, c = match_row()
    d = query("select * from v_count where result = '다름' order by count_id desc limit 200")
    todo, qa = d[d.state == "다시 세기 대기"], d[d.state == "품질 확인 대기"]
    keys = ["now", "re", "ok", "log"]
    names = {"now": "비교 현황", "re": f"① 수량 재확인 [작업자]{f' · {len(todo)}' if len(todo) else ''}", "ok": f"② HOLD 해제 [품질]{f' · {len(qa)}' if len(qa) else ''}", "log": "수량 불일치 이력"}
    tab = st.segmented_control("할 일", keys, default="now", format_func=names.get, key="mt_tab", label_visibility="collapsed") or "now"
    t = lambda x: pd.to_datetime(x).tz_convert("Asia/Seoul").strftime("%m-%d %H:%M") if pd.notna(x) else ""
    what = lambda x: " · ".join(([f"없음 {', '.join(x.missing[:3])}{' 외' if len(x.missing) > 3 else ''}"] if len(x.missing) else []) + ([f"섞임 {', '.join(x.extra[:3])}{' 외' if len(x.extra) > 3 else ''}"] if len(x.extra) else []))
    lab = lambda g: (lambda k: f"#{k} | {g.lot_id[k]} | {g.process[k]} | 전산 {g.expected[k]} · 실물 {g.counted[k]} | {what(g.loc[k])}")
    if tab == "now":
        st.expander("실물을 세는 방법").markdown("""| 어디서 | 무엇으로 세나 |
|---|---|
| 외관검사, 필름포장에 들어갈 때 | 지그 사진으로 100자리 중 어디에 셀이 있는지 |
| 포장검사, 포장·출하에 들어갈 때 | 셀 QR을 하나씩 읽음 |
| 불량을 뺄 때 | 배출함에서 QR을 다시 읽음 |

수만 세지 않고 **있어야 할 셀과 하나씩** 비교합니다. 그래서 수가 같아도 다른 LOT의 셀이 섞이면 잡아냅니다.""")
        section("비교 결과", "최근 7일")
        show_df(m.assign(결과=["✅ 모두 같음" if b == 0 and n else "아직 비교할 것 없음" if not n else f"⛔ {b}건 다름" for b, n in zip(m.bad, m.checked)], 맞춰본=[f"{n:,} {u}" for n, u in zip(m.checked, m.unit)], 방법=["👁️ 실물" if k == "실물" else "🖥️ 전산끼리" for k in m.kind])
                .rename(columns={"name": "곳", "rule": "맞춰 보는 것", "맞춰본": "맞춰 본 수", "sample": "어긋난 것 (최근 3건)"})[["방법", "곳", "맞춰 보는 것", "맞춰 본 수", "결과", "어긋난 것 (최근 3건)"]])
        b = query("select * from v_match_bad order by at desc limit 200")
        if len(b):
            nm = dict(zip(m.ord, m.name))
            show_df(b.assign(곳=b.ord.map(nm), at=b["at"].map(t)).rename(columns={"key": "LOT / 박스", "place": "공정", "sys_qty": "전산", "real_qty": "확인한 수", "at": "시각"})[["곳", "LOT / 박스", "공정", "전산", "확인한 수", "시각"]])
        section("실물 불일치 검출 내역", "최근 7일")
        metric_row([("정말 없어진 셀", f"{int(c.lost)} 셀"), ("잘못 읽음 (다시 세니 있음)", f"{int(c.misread)} 건"), ("엉뚱한 셀을 뺌", f"{int(c.wrong_cell)} 셀"), ("다른 함에 넣음", f"{int(c.wrong_bin)} 셀")])
    elif tab == "re":
        if todo.empty:
            st.success("다시 셀 LOT이 없습니다.")
        else:
            g = todo.set_index("count_id")
            show_df(todo.assign(다른=[what(x) for x in todo.itertuples()]).rename(columns={"count_id": "번호", "lot_id": "LOT", "process": "센 곳", "다른": "다른 셀", "last_seen": "마지막으로 본 곳 → 그 뒤부터 찾기"})[["번호", "LOT", "센 곳", "다른 셀", "마지막으로 본 곳 → 그 뒤부터 찾기"]])
            with st.form("mt_re"):
                k = st.selectbox("다시 셀 LOT", list(g.index), format_func=lab(g), disabled=locked())
                c1, c2, c3 = st.columns([1, 1, 2])
                res = c1.selectbox("다시 센 결과", ["찾음", "없음"], format_func={"찾음": "찾음 (셀이 있음)", "없음": "없음 (정말 없어짐)"}.get, index=None, placeholder="선택하세요", disabled=locked())
                ws = workers_of("제조")
                who = c2.selectbox("다시 센 사람", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
                note = c3.text_input("어디서 어떻게 확인했나 (필수)", placeholder="예: 지그와 설비 안, 바닥까지 찾았으나 없음", disabled=locked())
                if st.form_submit_button("다시 센 결과 등록", type="primary", disabled=locked()):
                    if not res or not who or not note.strip():
                        st.error("🔒 결과, 사람, 확인한 내용을 모두 입력해야 합니다")
                    else:
                        run("select fn_count_recheck(%s, %s, %s, %s)", (int(k), who, res, note), "{result}")
        st.caption("섞인 셀은 제자리로 돌려놓고 [찾음]으로 적으세요.")
    elif tab == "ok":
        if qa.empty:
            st.success("해제를 기다리는 LOT이 없습니다.")
        else:
            g = qa.set_index("count_id")
            k = st.selectbox("해제할 LOT", list(g.index), format_func=lab(g), key="mt_ok")
            st.markdown(f"**다시 센 결과** {g.recheck[k]} · {html.escape(g.recheck_note[k])} · {g.recheck_by[k]}")
            if g.recheck[k] == "없음":
                st.warning(f"해제하면 전산에서도 {len(g.missing[k])}셀을 '분실'로 빼서 실물과 맞춥니다")
            with st.form("mt_release"):
                c1, c2 = st.columns([1, 2])
                qs = workers_of("품질")
                who = c1.selectbox("승인자 (품질)", list(qs), format_func=lambda x: qs[x], index=None, placeholder="선택하세요", disabled=locked())
                why = c2.text_input("해제 사유 (필수)", placeholder="예: 분실 확인 · 전산에서 뺌", disabled=locked())
                if st.form_submit_button("HOLD 해제", type="primary", disabled=locked()):
                    if not who or not why.strip():
                        st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_count_release(%s, %s, %s)", (int(k), who, why), "{result}")
    else:
        show_df(d.assign(at=d["at"].map(t), closed_at=d.closed_at.map(t), 다른=[what(x) for x in d.itertuples()]).rename(columns={"count_id": "번호", "state": "상태", "lot_id": "LOT", "process": "공정", "method": "방법", "expected": "전산", "counted": "실물", "다른": "다른 셀", "at": "센 시각",
                "recheck": "다시 셈", "recheck_by": "다시 센 사람", "recheck_note": "확인 내용", "released_by": "해제 승인자", "release_reason": "해제 사유", "closed_at": "해제 시각"})
                [["번호", "상태", "LOT", "공정", "방법", "전산", "실물", "다른 셀", "센 시각", "다시 셈", "다시 센 사람", "확인 내용", "해제 승인자", "해제 사유", "해제 시각"]] if len(d) else d, "수량이 달랐던 LOT이 없습니다.")


def page_overview():
    page_title("Production Overview", "생산 현황 조회", "기간별 투입 · 출하 · Loss")
    match_row()
    m = model_pick("ov")
    d_from, d_to = date_range("ov")
    st.caption(f"조회 기준: {d_from} ~ {d_to} | 열처리 투입일 기준 | {m or '전체 제품'}")

    section("생산 실적 현황")
    s = query("""select count(distinct c.lot_id) lots, count(*) input,
                        count(*) filter (where c.status in ('출하', '반품')) shipped,
                        count(*) filter (where c.status in ('불량','폐기')) defects,
                        count(*) filter (where c.status = '파손') breaks,
                        count(*) filter (where c.status in ('B급 대기', '리워크')) bgrade
                 from heat_run h join cell c on c.heat_run_id = h.heat_run_id join lot l on l.lot_id = c.lot_id
                 where h.run_date between %s and %s and (%s::text is null or l.model_id = %s)""", (d_from, d_to, m, m)).iloc[0]
    loss = int(s.defects + s.breaks)
    bg = int(s.bgrade)
    wip = int(s.input - s.shipped - loss - bg)
    metric_row([("투입 셀", f"{int(s.input):,}"), ("출하 셀", f"{int(s.shipped):,}"), ("재공", f"{wip:,}"),
                ("B급", f"{bg:,}"), ("Loss", f"{loss:,} ({(loss / s.input * 100) if s.input else 0:.2f}%)")])
    y = query(f"""select sum(cell_ok) co, sum(cell_in) ci, sum(pack_ok) po, sum(pack_in) pi from v_yield_{"model" if m else "split"} where day between %s and %s{" and model_id = %s" if m else ""}""", (d_from, d_to) + ((m,) if m else ())).iloc[0]
    pct = lambda a, b: "-" if pd.isna(b) or not b else f"{100 * float(a) / float(b):.2f}%"
    er = query("select entries, hand, hand_pct from v_entry_ratio where process = '전체'")
    has = not er.empty and er.entries[0] > 0
    metric_row([("셀 수율", pct(y.co, y.ci)), ("포장 수율", pct(y.po, y.pi)), ("수동 입력 (전 제품, 7일)", f"{er.hand_pct[0]:.1f}%" if has else "-")])
    explain("셀 수율 = 외관검사 합격 ÷ 가공 투입 · 포장 수율 = 포장검사 첫 합격 ÷ 필름포장 투입 (B급은 합격이 아님) · 공정이 끝난 날 기준")
    explain("투입 = 출하 + 재공 + B급 분리 + 폐기·파손 · B급은 REWORK LOT으로 재작업해 출하되면 원래 LOT의 출하로 들어갑니다")
    st.divider()

    def cards(group_col, colors, title):
        df = query(f"""select {group_col} as k, count(*) input,
                              count(*) filter (where c.status in ('출하', '반품')) out_cells,
                              count(*) filter (where c.status = '정상') wip,
                              count(*) filter (where c.status in ('불량','폐기','파손')) loss,
                              count(distinct h.lot_id) boxes, count(distinct c.lot_id) lots
                       from heat_run h join cell c on c.heat_run_id = h.heat_run_id join lot l on l.lot_id = c.lot_id
                       where h.run_date between %s and %s and (%s::text is null or l.model_id = %s) group by 1 order by 1""", (d_from, d_to, m, m))
        section(title)
        if df.empty:
            st.info("조회 기간에 실적이 없습니다.")
            return
        cols = st.columns(3)
        for i, r in enumerate(df.itertuples()):
            with cols[i % 3], st.container(border=True):
                card_header(r.k, f"박스 {r.boxes}개", colors.get(r.k, ("#9AA7B4", "rgba(154,167,180,.14)")))
                a, b = st.columns(2)
                with a:
                    centered_metric("In", f"{r.input:,}")
                    centered_metric("Loss", f"{r.loss:,}")
                with b:
                    centered_metric("Out", f"{r.out_cells:,}")
                    centered_metric("Loss Rate", f"{r.loss / r.input * 100:.2f}%")
                st.caption(f"단위: 셀 · 박스 {r.boxes}개 (LOT {r.lots}개) · 재공 {r.wip:,}")

    cards("l.model_id", MODEL_COLORS, "모델별 생산 요약")
    cards("h.equipment_id", FURNACE_COLORS, "열처리 호기별 생산 요약")

    section("일자별 투입 수량", "열처리에 넣은 날 · 모델별 · 맨 위 숫자 = 하루 합계")
    tr = query("""select h.run_date as 일자, l.model_id as 모델, count(*) as 셀
                  from heat_run h join cell c on c.heat_run_id = h.heat_run_id join lot l on l.lot_id = c.lot_id
                  where h.run_date between %s and %s and (%s::text is null or l.model_id = %s) group by 1, 2 order by 1""", (d_from, d_to, m, m))
    if not tr.empty:
        tr["일자"] = pd.to_datetime(tr["일자"]).dt.strftime("%m-%d")
        st.altair_chart(stacked_bars(tr, "일자", "셀", "모델", list(tr["일자"].unique()), dict(zip(model_ids(), STACK_COLORS)), ytitle="투입 (셀)"), width="stretch")
        explain("투입 = 넣은 셀 수 · 시간대별 생산량 = 그 시간에 끝난 양품 수 · 불량이 있으면 생산량이 투입보다 적습니다")
        go_link("defect", "ov")

    section("현재 공정별 재공")
    wq = query("select process, work_status, count(*)::int n from v_work_queue where %s::text is null or model_id = %s group by 1, 2", (m, m))
    rows = []
    for p in LOT_PROCESSES:
        sub = wq[wq.process == p]
        rows.append({"공정": p, **{f"{s} LOT": int(sub[sub.work_status == s].n.sum()) for s in ["대기", "진행", "HOLD"]}})
    show_df(pd.DataFrame(rows))


# =========================================================
# 0-2. 수주 · 출하 (간이 ERP)
# =========================================================
def repack_ask():
    live = query("select * from v_ship_box where status = '포장됨' order by packed_at, box_no")
    ask = query("select * from v_repack where status = '지시' order by requested_at")
    busy = set(", ".join(ask.old_boxes).split(", ")) if len(ask) else set()
    can = live[live.order_no.notna() & ~live.box_no.isin(busy)]
    if can.empty:
        st.info("다시 포장할 수 있는 박스가 없습니다 (상차 전 박스만 됩니다).")
    else:
        od = can.groupby("order_no").agg(n=("box_no", "size"), q=("qty", "sum"), c=("customer_id", "first"), m=("model_id", "first"))
        o = st.selectbox("수주", list(od.index), format_func=lambda k: f"{k} | {od.c[k]} · {od.m[k]} | 상차 대기 {od.n[k]}박스 {int(od.q[k]):,}셀", key="rp_order", disabled=locked())
        mine = can[can.order_no == o].set_index("box_no")
        c1, c2 = st.columns([3, 1])
        pick = c1.multiselect("다시 포장할 박스", list(mine.index), default=list(mine.index), format_func=lambda b: f"{b} ({int(mine.qty[b])}셀)", key=f"rp_box_{o}", disabled=locked())
        per = int(c2.number_input("새 박스당 수량 (셀)", 1, 500, 50, 10, key="rp_qty", disabled=locked()))
        if pick:
            tot = int(mine.qty[pick].sum())
            a, b, c = st.columns([5, 1, 5])
            a.metric("지금", f"{len(pick)} 박스", f"{tot:,}셀 · " + " + ".join(str(int(x)) for x in mine.qty[pick][:6]) + (" …" if len(pick) > 6 else ""), delta_color="off", delta_arrow="off")
            b.markdown("<div style='font-size:2rem;text-align:center;padding-top:22px;color:#F0954A'>→</div>", unsafe_allow_html=True)
            c.metric("재포장 뒤", f"{-(-tot // per)} 박스", f"{tot:,}셀 · {split_text(tot, per)}", delta_color="off", delta_arrow="off")
        with st.form("rp_ask"):
            c1, c2 = st.columns([1, 2])
            pm = workers_of("생산관리")
            w = c1.selectbox("지시자 (생산관리)", list(pm), index=None, placeholder="선택하세요", format_func=lambda x: pm[x], disabled=locked())
            why = c2.text_input("고객 요청 내용 (필수)", placeholder="예: 고객 창고 선반에 맞춰 50셀 박스로 변경", disabled=locked())
            nxt = st.checkbox("이 수주의 다음 박스부터도 같은 수량으로 포장", value=True, disabled=locked())
            if st.form_submit_button("재포장 지시", type="primary", disabled=locked()):
                if not w or not why.strip() or not pick:
                    st.error("🔒 박스, 지시자, 요청 내용을 모두 입력해야 합니다")
                else:
                    run("select fn_repack_request(%s, %s, %s, %s, %s, %s)", (o, pick, per, w, why, nxt), "재포장 지시 #{result} 등록 · 그 박스들은 상차가 막힙니다")
    if len(ask):
        ai = ask.set_index("repack_id")
        st.warning("📦 재포장을 기다리는 지시 " + " · ".join(f"#{k} {ai.order_no[k]} {ai.old_n[k]}박스" for k in ai.index) + " → 작업자가 [출하 작업 입력]에서 처리합니다")
        with st.expander("지시 취소"), st.form("rp_drop", border=False):
            i = st.selectbox("취소할 지시", list(ai.index), format_func=lambda k: f"#{k} | {ai.order_no[k]} | {ai.old_n[k]}박스", disabled=locked())
            c1, c2 = st.columns([1, 2])
            pm = workers_of("생산관리")
            w = c1.selectbox("담당자 (생산관리)", list(pm), index=None, placeholder="선택하세요", format_func=lambda k: pm[k], disabled=locked())
            why = c2.text_input("취소 사유 (필수)", placeholder="예: 고객이 요청을 거둠", disabled=locked())
            if st.form_submit_button("지시 취소", disabled=locked()):
                if not w or not why.strip():
                    st.error("🔒 담당자와 사유를 모두 입력해야 합니다")
                else:
                    run("select fn_repack_drop(%s, %s, %s)", (int(i), w, why), "{result}")


def page_ship():
    page_title("Shipment", "[생산관리] 출하 관리", "출하 확정 · 재포장 지시 · 취소")
    explain("확정된 출하는 고치거나 지울 수 없고, 취소는 따로 기록합니다")
    sh = query("select * from v_shipment order by confirmed_at desc, ship_id desc limit 60")
    done = sh.rename(columns={"ship_id": "출하번호", "confirmed_at": "확정시각", "lot_id": "LOT", "order_no": "수주", "model_id": "모델", "qty": "셀", "worker_name": "작업자", "state": "상태",
                              "cancel_reason": "취소 사유", "cancel_by": "취소 승인"})[["출하번호", "확정시각", "LOT", "수주", "모델", "셀", "작업자", "상태", "취소 사유", "취소 승인"]]
    t1, t3, t2 = st.tabs(["확정된 출하", "재포장 지시", "출하 취소"])
    with t3:
        repack_ask()
    with t1:
        show_df(done, "확정된 출하가 없습니다.")
    with t2:
        on = query("select distinct x.lot_id from ship_box b join ship_box_lot x using (ship_box_id) where b.status = '포장됨'").lot_id
        ok = sh[(sh.state == "확정") & sh.lot_id.isin(on)].set_index("ship_id")
        explain("상차 전인 출하만 나옵니다 · 이미 상차했으면 돌아온 뒤 [클레임 · 반품 관리]에서 처리합니다")
        if ok.empty:
            st.info("취소할 수 있는 출하가 없습니다.")
        else:
            with st.form("ship_cancel"):
                pick = st.selectbox("출하", list(ok.index), format_func=lambda i: f"#{i} | {ok.loc[i, 'lot_id']} | {int(ok.loc[i, 'qty']):,}셀 | {pd.to_datetime(ok.loc[i, 'confirmed_at']).tz_convert('Asia/Seoul'):%m-%d %H:%M}")
                c1, c2 = st.columns([1, 2])
                ws = workers_of("생산관리")
                w = c1.selectbox("승인자 (생산관리)", list(ws), index=None, placeholder="선택하세요", format_func=lambda x: ws[x], disabled=locked())
                why = c2.text_input("취소 사유 (필수)", placeholder="예: 상차 전에 출하 보류", disabled=locked())
                if st.form_submit_button("출하 취소", type="primary", disabled=locked()):
                    if not w or not why.strip():
                        st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_ship_cancel(%s, %s, %s)", (int(pick), w, why), "{result}")


def page_return():
    page_title("Return", "[품질] 반품 입고 관리", "돌아온 셀의 QR을 찍어 입고")
    with st.form("ship_return"):
        qrs = st.text_area("돌아온 셀 QR (한 줄에 하나, 스캐너로 계속 찍어도 됩니다)", height=110, disabled=locked())
        c1, c2 = st.columns([1, 2])
        qs = workers_of("품질")
        w = c1.selectbox("승인자 (품질)", list(qs), index=None, placeholder="선택하세요", format_func=lambda x: qs[x], disabled=locked())
        why = c2.text_input("반품 사유 (필수)", placeholder="예: 고객 입고검사 스크래치", disabled=locked())
        if st.form_submit_button("반품 입고", type="primary", disabled=locked()):
            if not w or not why.strip() or not qrs.strip():
                st.error("🔒 QR, 승인자, 사유를 모두 입력해야 합니다")
            else:
                run("select fn_ship_return(%s, %s, %s)", (qrs.split(), w, why), "{result}")
    show_df(query("""select r.at as 입고시각, r.qr_code as "QR", c.lot_id as "원래 LOT", r.ship_id as 출하번호, r.reason as 사유, w.name as 승인자
                     from ship_return r join cell c using (cell_id) join worker w on w.worker_id = r.approved_by order by r.id desc limit 40"""), "반품 입고 기록이 없습니다.")


# =========================================================
# 안전: 입구 안전복 · 작업 전 점검 · 아차사고
# =========================================================
def door(ok, found, wrong=()) -> str:
    import gate_vision as G
    tag = lambda n: "✓ " + n if n in found else ("✕ " + n + (" · 들고만 있음" if n in wrong else " · 없음"))
    return (f'<div class="door {"open" if ok else ""}"><i></i><i></i><b>{"문 열림" if ok else "문 닫힘"}</b></div>'
            + '<div class="ppe">' + "".join(f'<span class="{"" if n in found else "x"}">{tag(n)}</span>' for n in G.ITEMS) + "</div>")


def gate_measure(img, virtual):
    import cv2
    import gate_vision as G
    m = G.check(img)
    if "error" not in m:
        v = m.pop("view")
        f = min(1, 900 / max(v.shape[:2]))
        m["jpg"] = cv2.imencode(".jpg", cv2.resize(v, None, fx=f, fy=f, interpolation=cv2.INTER_AREA), [cv2.IMWRITE_JPEG_QUALITY, 85])[1].tobytes()
    st.session_state["gate_m"] = {**m, "virtual": virtual}


def page_gate(part="gate"):
    gate = part == "gate"
    page_title("Gate check" if gate else "Safety check", "안전복 확인 입력" if gate else "설비 작업 전 점검 입력", "확인해야 문이 열림" if gate else "교대(08시 · 20시)마다 점검")
    gates = query("""select w.worker_id, w.name, g.at, g.method, g.approved_by, t.n as tries, t.missing from worker w
                     left join lateral (select * from safety_gate x where x.worker_id = w.worker_id and x.shift_at = fn_shift_start(now()) and x.result = '통과' order by x.at limit 1) g on true
                     left join lateral (select count(*)::int as n, (array_agg(array_to_string(x.missing, ', ') order by x.at desc) filter (where x.result = '막힘'))[1] as missing from safety_gate x where x.worker_id = w.worker_id and x.shift_at = fn_shift_start(now())) t on true
                     where w.active and w.dept = '제조' order by 1""")
    eq = query("select * from v_safety_equipment order by equipment_id")
    bad = eq[eq.state.isin(["조치 대기", "재점검 대기"])]
    metric_row(([("안전복 통과", f"{int(gates['at'].notna().sum())} / {len(gates)} 명")] if gate else [("설비 점검 완료", f"{int((eq.state == '정상').sum())} / {len(eq)} 대"), ("점검 이상", f"{len(bad)} 대")]) + [("이번 교대", "주간 08~20시" if 8 <= datetime.now(ZoneInfo("Asia/Seoul")).hour < 20 else "야간 20~08시")])
    tabs = ["안전복 확인", "① 작업 전 점검 [작업자]", "② 점검 이상 조치 [보전]", "이력"]
    view = [tabs[0], tabs[3]] if gate else tabs[1:]
    tab = st.segmented_control("할 일", view, default=view[0], key=f"{part}_tab", label_visibility="collapsed") or view[0]
    ws = workers_of("제조")
    if tab == tabs[0]:
        import gate_vision as G
        section("입구 카메라", "표식 6개 확인 (OpenCV)")
        ways = ["가상 작업자 시험", "카메라 확인", "카메라 고장 시 반장 확인"]
        how = st.segmented_control("확인 방법", ways, default=ways[0], key="gate_how", label_visibility="collapsed") or ways[0]
        if how == ways[2]:
            explain("카메라를 쓸 수 없을 때만 씁니다. 반장이 눈으로 확인하고 사유를 남깁니다.")
            with st.form("gate_leader"):
                c1, c2 = st.columns(2)
                who = c1.selectbox("들어갈 사람", list(ws), format_func=lambda w: ws[w], index=None, placeholder="선택하세요", disabled=locked())
                ld = {k: v for k, v in ws.items() if "반장" in v}
                l_ = c2.selectbox("확인한 반장", list(ld), format_func=lambda w: ld[w], index=None, placeholder="선택하세요", disabled=locked())
                why = st.text_input("카메라를 못 쓰는 사유 (필수)", placeholder="예: 카메라 화면이 안 나옴", disabled=locked())
                if st.form_submit_button("확인 · 문 열기", type="primary", disabled=locked()):
                    if not who or not l_ or not why.strip():
                        st.error("🔒 사람, 반장, 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_gate_leader(%s, %s, %s)", (who, l_, why), "{result}")
        else:
            if how == ways[0]:
                c1, c2, c3 = st.columns([3, 2, 1], vertical_alignment="bottom")
                wear = c1.multiselect("입은 것", G.ITEMS, default=[n for n in G.ITEMS if n != "왼손 장갑"], key="gv_wear", placeholder="없음")
                hold = c2.multiselect("안 입고 손에 들고만 있는 것", [n for n in G.ITEMS if n not in wear and n != "방진복"], key="gv_hold", max_selections=2, placeholder="없음")
                if c3.button("입구에 서기", type="primary", key="gv_go"):
                    n = st.session_state["gv_n"] = st.session_state.get("gv_n", 0) + 1
                    gate_measure(G.virtual_worker(wear, hold, n), True)
            else:
                with st.expander("준비 · 인쇄용 표식"):
                    st.markdown("""1. PDF를 **실제 크기(100%)** 로 인쇄해 표식 6개를 자릅니다.
2. 후드 이마, 방진복 가슴, 장갑 손등(좌우), 방진화 발등(좌우)에 붙입니다. 시험할 때는 평소 옷에 붙여도 됩니다.
3. 정면에서 머리부터 발까지 나오게 찍습니다. 세로로 찍으면 더 잘 읽힙니다.

사진은 확인에만 쓰고 저장하지 않습니다. 얼굴도 읽지 않습니다.""")
                    st.download_button("안전복 표식 PDF", G.tag_pdf(), "gate_tags.pdf", "application/pdf", key="gv_pdf")
                c1, c2 = st.columns(2)
                up = c1.file_uploader("사진 올리기", ["jpg", "jpeg", "png"], key="gv_up", disabled=locked())
                cam = c2.camera_input("바로 찍기", key="gv_cam", disabled=locked()) if c2.toggle("카메라 켜기", key="gv_on", disabled=locked()) else None
                f = cam or up
                if f is not None and st.session_state.get("gv_id") != f.file_id:
                    import cv2
                    import numpy as np
                    st.session_state["gv_id"] = f.file_id
                    gate_measure(cv2.imdecode(np.frombuffer(f.getvalue(), np.uint8), cv2.IMREAD_COLOR), False)
            m = st.session_state.get("gate_m")
            if m and m["virtual"] == (how == ways[0]):
                if "error" in m:
                    st.error("확인 실패 · " + m["error"])
                else:
                    a, b = st.columns([2, 3])
                    a.image(m["jpg"], caption="초록 = 제자리에 입음 · 빨강 = 제자리가 아님")
                    b.markdown(door(m["ok"], m["found"], m["wrong"]), unsafe_allow_html=True)
                    if "방진복" not in m["seen"]:
                        explain("방진복 표식이 기준이라, 방진복이 안 보이면 나머지도 입은 것으로 보지 않습니다.")
                    with b.form("gate_save"):
                        who = st.selectbox("들어갈 사람 (사원증)", list(ws), format_func=lambda w: ws[w], index=None, placeholder="선택하세요", disabled=locked())
                        if st.form_submit_button("이 결과로 기록 · " + ("문 열기" if m["ok"] else "문 닫힘"), type="primary", disabled=locked()):
                            if not who:
                                st.error("🔒 들어갈 사람을 선택하세요")
                            elif run("select fn_gate_camera(%s, %s, %s)", (who, m["found"], m["virtual"]), "{result}", rerun=False) is not None:
                                st.session_state.pop("gate_m", None)
                                st.rerun()
        section("이번 교대 출입")
        g = gates.copy()
        g["상태"] = ["🟢 통과" if pd.notna(a) else "🔴 막힘" if t else "⚪ 아직" for a, t in zip(g["at"], g.tries)]
        show_df(g.rename(columns={"name": "작업자", "at": "통과 시각", "method": "방법", "tries": "시도", "missing": "막혔을 때 빠진 것"})[["작업자", "상태", "통과 시각", "방법", "시도", "막혔을 때 빠진 것"]])
    elif tab == tabs[1]:
        section("설비 작업 전 점검", "이상이 있으면 작업 시작이 막힘")
        need = eq[eq.state.isin(["점검 전", "재점검 대기"])]
        if need.empty:
            st.success("이번 교대에 점검할 설비가 남아 있지 않습니다.")
        else:
            ni = need.set_index("equipment_id")
            e = st.selectbox("설비", list(ni.index), format_func=lambda k: f"{k} | {ni.name[k]} | {ni.state[k]}", key="sc_eq")
            it = query("select name from safety_item where process is null or process = %s order by item_id", (ni.process[e],)).name.tolist()
            with st.form(f"sc_{e}"):
                st.caption("확인한 항목에 체크하세요. 체크하지 않은 항목은 이상으로 기록됩니다.")
                cs = st.columns(len(it))
                ok = [c.checkbox(n, key=f"sc_{e}_{n}", disabled=locked()) for c, n in zip(cs, it)]
                c1, c2 = st.columns([1, 2])
                ck = workers_of("제조", "보전")
                who = c1.selectbox("점검자", list(ck), format_func=lambda w: ck[w], index=None, placeholder="선택하세요", disabled=locked())
                note = c2.text_input("이상 내용 (있으면)", disabled=locked())
                if st.form_submit_button("점검 저장", type="primary", disabled=locked()):
                    if not who:
                        st.error("🔒 점검자를 선택하세요")
                    else:
                        run("select fn_safety_check(%s, %s, %s, %s)", (e, who, [n for n, o in zip(it, ok) if not o], note), e + " {result}")
        show_df(eq.assign(ng=[", ".join(x) if isinstance(x, list) else "" for x in eq.ng]).rename(columns={"equipment_id": "설비", "name": "설비명", "process": "공정", "state": "상태", "at": "점검시각", "checked_by": "점검자", "ng": "이상 항목"})[["설비", "설비명", "공정", "상태", "점검시각", "점검자", "이상 항목"]])
    elif tab == tabs[2]:
        fx = eq[eq.state == "조치 대기"].set_index("equipment_id")
        if fx.empty:
            st.success("조치를 기다리는 점검 이상이 없습니다.")
        else:
            with st.form("sc_fix"):
                e = st.selectbox("설비", list(fx.index), format_func=lambda k: f"{k} | {', '.join(fx.ng[k])}" + (f" | {fx.note[k]}" if fx.note[k] else ""), disabled=locked())
                c1, c2 = st.columns([1, 2])
                mt = workers_of("보전")
                who = c1.selectbox("조치자 (보전)", list(mt), format_func=lambda w: mt[w], index=None, placeholder="선택하세요", disabled=locked())
                note = c2.text_input("조치 내용 (필수)", placeholder="예: 비상정지 스위치 교체", disabled=locked())
                if st.form_submit_button("조치 완료", type="primary", disabled=locked()):
                    if not who or not note.strip():
                        st.error("🔒 조치자와 조치 내용을 모두 입력해야 합니다")
                    else:
                        run("select fn_safety_fix(%s, %s, %s)", (int(fx.check_id[e]), who, note), "{result}")
            explain("조치한 뒤 [① 작업 전 점검]에서 다시 점검해야 작업을 시작할 수 있습니다.")
    else:
        if gate:
            section("출입 이력")
            show_df(query("""select g.at as 시각, w.name as 작업자, g.method as 방법, g.result as 결과, array_to_string(g.missing, ', ') as "빠진 것", l.name as "확인한 반장", g.reason as 사유
                             from safety_gate g join worker w using (worker_id) left join worker l on l.worker_id = g.approved_by order by g.at desc limit 60"""))
        else:
            section("점검 이상 이력")
            show_df(query("""select c.at as 점검시각, c.equipment_id as 설비, array_to_string(c.ng, ', ') as "이상 항목", c.note as 내용, w.name as 점검자, f.name as 조치자, c.fixed_at as 조치시각, c.fix_note as "조치 내용"
                             from safety_check c join worker w using (worker_id) left join worker f on f.worker_id = c.fixed_by where c.result = '이상' order by c.at desc limit 60"""))


def page_check():
    page_gate("check")


# =========================================================
# 포장검사 자동 배출 (검사기에 달린 로봇)
# =========================================================
def page_reject():
    page_title("Auto reject", "자동 배출 입력", "로봇이 못 뺀 셀만 사람이 처리")
    explain("지금은 가상 로봇입니다. 배출함에서 QR을 다시 읽어 확인합니다")
    rb = query("select * from v_reject_robot order by equipment_id")
    lg = query("select * from v_reject order by reject_id desc limit 300")
    todo = lg[lg.status.isin(["실패", "오배출"])]
    n = int(rb.orders.sum())
    mt, ct = query("select * from v_match where ord = 1").iloc[0], query("select * from v_match_caught").iloc[0]
    metric_row([("전산 = 배출함 (7일)", f"{100 * (mt.checked - mt.bad) / mt.checked:.2f} %" if mt.checked else "-"), ("엉뚱한 셀 잡아냄 (7일)", f"{int(ct.wrong_cell + ct.wrong_bin)} 셀"),
                ("오늘 뺀 불량", f"{int((rb.robot + rb.hand).sum())} 셀"), ("로봇이 처리", f"{100 * rb.robot.sum() / n:.1f} %" if n else "-"), ("지금 사람을 부르는 셀", f"{len(todo)} 셀")])
    if len(todo):
        st.error("로봇이 못 뺀 셀이 있습니다: " + ", ".join(f"{x.lot_id} {x.qr_code}" for x in todo.head(3).itertuples()) + " · 처리하기 전에는 그 LOT을 끝낼 수 없습니다")
    keys = ["view", "hand", "log"]
    names = {"view": "배출 동작 보기", "hand": f"① 미배출 셀 처리 [작업자]{f' · {len(todo)}' if len(todo) else ''}", "log": "배출 이력"}
    tab = st.segmented_control("할 일", keys, default="view", format_func=names.get, key="rj_tab", label_visibility="collapsed") or "view"
    if tab == "view":
        if lg.empty:
            st.info("아직 배출 기록이 없습니다. 포장검사에서 불량이 나오면 자동으로 생깁니다.")
            return
        lots = lg.drop_duplicates("process_id")
        cnt = lg.process_id.value_counts()
        li = lots.set_index("process_id")
        k = st.selectbox("LOT", list(li.index), format_func=lambda i: f"{li.lot_id[i]} | {li.equipment_name[i]} | 불량 {cnt[i]}셀 | {pd.to_datetime(li.ordered_at[i]).tz_convert('Asia/Seoul'):%m-%d %H:%M}", key="rj_lot")
        import reject_view as R
        d = lg[(lg.process_id == k) & lg.defect_code.notna()].sort_values("reject_id")
        q = query("select in_qty from process_history where id = %s", (int(k),))
        doc = R.replay(li.lot_id[k], int(q.in_qty[0] or 0), [{"qr": x.qr_code, "cell_id": x.cell_id, "name": x.defect_name, "bin": x.bin, "status": x.status, "tries": x.tries, "who": x.worker_name if isinstance(x.worker_name, str) else None} for x in d.itertuples()],
                       query("select cell_id from cell where lot_id = %s and exists (select 1 from qr_history h where h.cell_id = cell.cell_id)", (li.lot_id[k],)).cell_id)
        if hasattr(st, "iframe"):
            st.iframe(doc)                                     # 높이는 내용에 맞춘다
        else:
            import streamlit.components.v1 as components
            components.html(doc, height=440)
        explain("기록을 순서대로 다시 보여 주는 그림입니다. 파란 신호는 MES가 보낸 것, 초록 신호는 로봇(PLC)이 답한 것입니다. 주소는 LS PLC 표기로 정해 두었습니다.")
        with st.expander("주고받은 신호 보기"):
            sg = query("""select s.at as 시각, r.qr_code as "QR", s.dir as 방향, s.device as 주소, s.name as 신호, s.value as 값
                          from plc_signal s join reject_log r using (reject_id) where r.process_id = %s order by s.id""", (int(k),))
            show_df(sg.assign(시각=pd.to_datetime(sg["시각"]).dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M:%S")) if len(sg) else sg)
    elif tab == "hand":
        if todo.empty:
            st.success("로봇이 못 뺀 셀이 없습니다. 사람이 할 일은 없습니다.")
        else:
            d = todo.set_index("reject_id")
            with st.form("rj_hand"):
                k = st.selectbox("꺼낼 셀", list(d.index), format_func=lambda i: f"{d.qr_code[i]} | {d.lot_id[i]} | {d.equipment_id[i]} | " + (f"{d.defect_name[i]} → {d.bin[i]}" if pd.notna(d.defect_code[i]) else "양품 → 트레이로 되돌리기"), disabled=locked())
                c1, c2, c3 = st.columns([1, 1, 2])
                qr = c1.text_input("꺼낸 셀 QR 스캔 (필수)", disabled=locked())
                ws = workers_of("제조", "보전")
                who = c2.selectbox("처리한 사람", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
                why = c3.text_input("사유 (필수)", placeholder="예: 필름이 들떠 흡착이 안 됨", disabled=locked())
                if st.form_submit_button("처리 완료", type="primary", disabled=locked()):
                    if not who or not qr.strip() or not why.strip():
                        st.error("🔒 QR, 처리한 사람, 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_reject_hand(%s, %s, %s, %s)", (int(k), who, qr, why), "{result}")
        explain("로봇이 3번 못 집었거나 엉뚱한 셀을 뺐을 때만 사람을 부릅니다. 찍은 QR이 꺼내야 할 셀과 다르면 저장되지 않습니다.")
    else:
        t = lambda x: pd.to_datetime(x).tz_convert("Asia/Seoul").strftime("%m-%d %H:%M") if pd.notna(x) else ""
        show_df(lg.assign(ordered_at=lg.ordered_at.map(t), done_at=lg.done_at.map(t)).rename(columns={"ordered_at": "지시", "equipment_id": "설비", "lot_id": "LOT", "qr_code": "QR", "defect_name": "불량", "bin": "배출함", "status": "결과", "tries": "집은 횟수", "done_at": "확인", "worker_name": "사람", "reason": "사유"})
                [["지시", "설비", "LOT", "QR", "불량", "배출함", "결과", "집은 횟수", "확인", "사람", "사유"]], "배출 기록이 없습니다.")


# =========================================================
# 로봇이 놓친 셀 (흡착 실패 · 떨어뜨림)
# =========================================================
def near_map(g) -> str:
    """다시 볼 자리를 지그 그림으로: ✕ = 깨진 자리, 노랑 = 다시 볼 자리"""
    out = ""
    for jig, x in g.groupby("jig_id"):
        look = {(int(r.row_no), int(r.col_no)) for r in x.itertuples()}
        hit = {tuple(int(v) for v in m.split(" ")[-1].split("-")) for m in x.missed_spot if m.startswith(jig)}
        head = "<tr><th></th>" + "".join(f"<th>{c}</th>" for c in range(1, 11)) + "</tr>"
        body = "".join(f"<tr><th>{r}</th>" + "".join('<td class="hit">✕</td>' if (r, c) in hit else '<td class="look">●</td>' if (r, c) in look else "<td></td>" for c in range(1, 11)) + "</tr>" for r in range(1, 11))
        out += f'<div class="nm-t">{jig}</div><table class="nm">{head}{body}</table>'
    return """<style>.nm-t{font-weight:700;margin:2px 0 4px}table.nm{border-collapse:separate;border-spacing:3px;font-size:11px}table.nm th{color:#7a8794;font-weight:500;border:0;padding:0 4px}
        table.nm td{width:26px;height:24px;text-align:center;border-radius:4px;background:rgba(127,140,155,.16);border:0;padding:0}table.nm td.look{background:#F0C24A;color:#5b4300}table.nm td.hit{background:#E5484D;color:#fff;font-weight:700}</style>""" + out


def page_robot(part="robot"):
    pad = part == "pad"
    page_title("Vacuum pad" if pad else "Robot miss", "[보전] 흡착 패드 교체 관리" if pad else "파편 제거 · 인접 셀 확인 입력", "오래 쓴 패드는 셀을 더 놓침" if pad else "치웠다고 확인해야 설비가 다시 돔")
    explain("지금은 가상 로봇입니다")
    d = query("select * from v_robot order by equipment_id")
    miss, picks = int(d.missed_7d.sum()), int(d.picks_7d.sum())
    metric_row([("놓친 셀 (7일)", f"{miss:,} 셀"), ("떨어뜨림", f"{int(d.dropped_7d.sum()):,} 셀"), ("흡착 실패", f"{int(d.vacuum_7d.sum()):,} 셀"), ("파편 치우느라 멈춘 시간", f"{int(d.stop_min_7d.sum()):,} 분"), ("지금 세운 설비", f"{int(d.stopped.sum())} 대")])
    sh = query("select * from v_shard where cleaned_at is null order by opened_at")
    if len(sh) and not pad:
        st.error("🔒 파편을 치워야 다시 돌아갑니다: " + ", ".join(f"{x.name} ({x.stop_min}분째 · {x.missed})" for x in sh.itertuples()))
    rc = soft("select * from v_recheck where result is null order by process_id, row_no, col_no")
    if len(rc) and not pad:
        st.warning("🔍 다시 볼 옆 셀이 있습니다: " + ", ".join(f"{g.equipment_name.iloc[0]} {k} ({len(g)}개)" for k, g in rc.groupby("lot_id")) + " · 다 볼 때까지 그 LOT은 끝낼 수 없습니다")
    if d.need_pad.any() and pad:
        st.error("흡착 패드를 점검해야 합니다: " + ", ".join(d[d.need_pad].name) + " · 8시간 안에 셀을 3번 이상 놓쳤습니다")
    keys = ["now", "pad", "log"] if pad else ["shard", "near", "log"]
    names = {"now": "설비별 현황", "shard": f"① 파편 제거 [작업자]{f' · {len(sh)}' if len(sh) else ''}", "near": f"② 인접 셀 확인 [품질]{f' · {len(rc)}' if len(rc) else ''}", "pad": f"① 패드 교체 [보전]{f' · {int(d.need_pad.sum())}' if d.need_pad.any() else ''}", "log": "이력"}
    tab = st.segmented_control("할 일", keys, default=keys[0], format_func=names.get, key=f"{part}_tab", label_visibility="collapsed") or keys[0]
    t = lambda x: pd.to_datetime(x).tz_convert("Asia/Seoul").strftime("%m-%d %H:%M") if pd.notna(x) else ""
    if tab == "now":
        section("설비별", "집은 횟수는 지금 패드로 집은 수")
        show_df(d.assign(상태=["⛔ 세움 · 파편" if z else "🔧 패드 점검" if x else "정상" for x, z in zip(d.need_pad, d.stopped)], changed_at=d.changed_at.map(t)).rename(columns={"name": "설비", "process": "공정", "picks": "이 패드로 집은 횟수", "pad_missed": "이 패드로 놓침", "changed_at": "패드 교체", "missed_7d": "7일 놓침", "dropped_7d": "떨어뜨림", "vacuum_7d": "흡착 실패", "per_10k": "1만 번당", "stop_min_7d": "멈춘 시간(분)"})
                [["상태", "설비", "이 패드로 집은 횟수", "이 패드로 놓침", "패드 교체", "7일 놓침", "떨어뜨림", "흡착 실패", "1만 번당", "멈춘 시간(분)"]])
        w = query("select * from v_robot_wear order by from_picks")
        section("흡착 패드 교체 기준", "집은 횟수별 놓침")
        w = w[w.picks >= 1000]
        if len(w) < 2:
            st.info("아직 자료가 적습니다. 며칠 쌓이면 그래프가 나옵니다.")
        else:
            w = w.assign(구간=[f"{int(a) // 1000}천~" if a else "0~" for a in w.from_picks], 놓침=w.per_10k.astype(float), 집은=w.picks, 셀=w.missed)
            st.altair_chart(alt.Chart(w).mark_bar(size=34, cornerRadiusEnd=4, color="#6FA8FF").encode(x=alt.X("구간:N", sort=None, title="이 패드로 집은 횟수", axis=alt.Axis(labelAngle=0)), y=alt.Y("놓침:Q", title="1만 번 집을 때 놓친 셀"),
                            tooltip=["구간", alt.Tooltip("놓침:Q", format=".1f", title="1만 번당"), alt.Tooltip("셀:Q", title="놓친 셀"), alt.Tooltip("집은:Q", format=",", title="집은 횟수")]).properties(height=260), width="stretch")
            base = w[w.from_picks < 6000]
            b = 10000 * base.missed.sum() / base.picks.sum() if base.picks.sum() else 0
            hi = w[(w.from_picks >= 6000) & (w["놓침"] >= max(3 * b, 5))]
            if len(hi):
                k = int(hi.from_picks.iloc[0])
                st.info(f"**발견** 6천 번까지는 1만 번에 {b:.1f}셀을 놓치는데, {k // 1000}천 번부터는 {hi['놓침'].iloc[0]:.1f}셀을 놓칩니다  \n**제안** 알람을 기다리지 말고 {k // 1000}천 번쯤에 미리 바꾸기  \n**주의** 가상 로봇의 자료라 실제 교체 시점은 진짜 로봇의 기록으로 다시 봐야 합니다")
        explain("로봇도 모르고 지나간 셀은 다음 공정에서 실물을 셀 때 걸려 HOLD 됩니다 → [정합성 관리]")
    elif tab == "shard":
        if sh.empty:
            st.success("세운 설비가 없습니다.")
        else:
            g = sh.set_index("shard_id")
            with st.form("rb_shard"):
                k = st.selectbox("세운 설비", list(g.index), format_func=lambda i: f"{g.name[i]} | {g.stop_min[i]}분째 | {g.lot_id[i]} | {g.missed[i]}", disabled=locked())
                st.markdown("**파편이 없는지 확인한 곳** (모두 확인해야 합니다)")
                spots = [x for col, x in zip(st.columns(3), ["바닥", "작업대", "센서 · 흡착 패드"]) if col.checkbox(x, key=f"rb_{x}", disabled=locked())]
                c1, c2 = st.columns([1, 2])
                ws = workers_of("제조")
                who = c1.selectbox("치운 사람 (제조)", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
                note = c2.text_input("무엇을 치웠나 (필수)", placeholder="예: 진공청소기로 파편을 치우고 작업대를 닦음", disabled=locked())
                if st.form_submit_button("확인하고 다시 돌리기", type="primary", disabled=locked()):
                    if not who or not note.strip():
                        st.error("🔒 치운 사람과 내용을 모두 입력해야 합니다")
                    else:
                        run("select fn_shard_clean(%s, %s, %s, %s)", (int(k), who, spots, note), "{result}")
        explain("세운 동안에는 하던 LOT을 끝낼 수 없고, 그 설비에서 새 LOT도 시작할 수 없습니다. 시간이 지나도 저절로 풀리지 않습니다.")
    elif tab == "near":
        if rc.empty:
            st.success("다시 볼 셀이 없습니다.")
        else:
            lots = rc.groupby("process_id").agg(lot=("lot_id", "first"), eq=("equipment_name", "first"), n=("cell_id", "size"), wait=("shard_open", "first"))
            pid = st.selectbox("LOT", list(lots.index), format_func=lambda i: f"{lots.lot[i]} | {lots.eq[i]} | 다시 볼 셀 {lots.n[i]}개", key="rb_near") if len(lots) > 1 else lots.index[0]
            g = rc[rc.process_id == pid]
            if lots.wait[pid]:
                st.info("파편을 먼저 치워야 합니다 → [① 파편 제거]")
            c1, c2 = st.columns([1, 1.4])
            with c1:
                st.markdown(near_map(g), unsafe_allow_html=True)
            with c2, st.form("rb_near_form"):
                st.markdown(f"**{lots.lot[pid]}** · 노란 자리만 꺼내 봅니다")
                spot = {r.cell_id: f"{r.jig_id} {r.row_no}-{r.col_no}" for r in g.itertuples()}
                bad = st.multiselect("긁힌 셀 (없으면 비워 두세요)", list(spot), format_func=spot.get, placeholder="긁힌 자리만 고르세요", disabled=locked())
                qa = workers_of("품질")
                who = st.selectbox("확인한 사람 (품질)", list(qa), format_func=lambda x: qa[x], index=None, placeholder="선택하세요", disabled=locked())
                note = st.text_input("어떻게 확인했나 (필수)", placeholder="예: 확대경으로 표면을 확인함", disabled=locked())
                if st.form_submit_button(f"{len(g)}개 모두 확인", type="primary", disabled=locked()):
                    if not who or not note.strip():
                        st.error("🔒 확인한 사람과 방법을 모두 입력해야 합니다")
                    else:
                        run("select fn_recheck_done(%s, %s, %s, %s)", (int(pid), who, bad, note), "{result}")
        explain("셀이 깨지면 파편이 옆자리로 튈 수 있어 상하좌우와 대각 자리만 다시 봅니다. 긁힌 셀은 폐기합니다. 필름을 씌운 뒤에는 셀이 필름 안에 있어 표시하지 않습니다.")
    elif tab == "pad":
        with st.form("rb_pad"):
            g = d.sort_values(["need_pad", "picks"], ascending=False).set_index("equipment_id")
            k = st.selectbox("설비", list(g.index), format_func=lambda e: f"{'🔧 ' if g.need_pad[e] else ''}{g.name[e]} | {int(g.picks[e]):,}번 집음 | {int(g.pad_missed[e])}번 놓침", disabled=locked())
            c1, c2 = st.columns([1, 2])
            mt = workers_of("보전")
            who = c1.selectbox("교체한 사람 (보전)", list(mt), format_func=lambda x: mt[x], index=None, placeholder="선택하세요", disabled=locked())
            note = c2.text_input("교체 내용 (필수)", placeholder="예: 패드 끝이 닳아 새것으로 교체 · 진공 확인", disabled=locked())
            if st.form_submit_button("패드 교체 등록", type="primary", disabled=locked()):
                if not who or not note.strip():
                    st.error("🔒 교체한 사람과 내용을 모두 입력해야 합니다")
                else:
                    run("select fn_pad_change(%s, %s, %s)", (k, who, note), "{result}")
        explain("등록하면 패드 점검 알람이 풀리고, 집은 횟수를 0부터 다시 셉니다.")
    elif pad:
        section("패드 교체 이력")
        q = query("select l.at, e.name, l.picks, l.missed, w.name as worker, l.note from robot_pad_log l join equipment e using (equipment_id) join worker w using (worker_id) order by l.id desc limit 100")
        show_df(q.assign(at=q["at"].map(t)).rename(columns={"at": "시각", "name": "설비", "picks": "집은 횟수", "missed": "놓친 셀", "worker": "교체한 사람", "note": "내용"}), "아직 교체 기록이 없습니다.")
    else:
        section("이송 불량 셀", "최근 200개")
        m = query("select * from v_robot_miss order by miss_id desc limit 200")
        show_df(m.assign(at=m["at"].map(t)).rename(columns={"at": "시각", "equipment_name": "설비", "process": "공정", "cause": "원인", "lot_id": "LOT", "spot": "자리 / QR", "cell_id": "셀 ID"})[["시각", "설비", "공정", "원인", "LOT", "자리 / QR", "셀 ID"]], "아직 놓친 셀이 없습니다.")
        section("파편 제거 이력")
        z = query("select * from v_shard where cleaned_at is not null order by shard_id desc limit 200")
        show_df(z.assign(opened_at=z.opened_at.map(t)).rename(columns={"opened_at": "세운 시각", "name": "설비", "lot_id": "LOT", "missed": "놓친 셀", "stop_min": "멈춘 시간(분)", "cleaned_by": "치운 사람", "note": "내용"})[["세운 시각", "설비", "LOT", "놓친 셀", "멈춘 시간(분)", "치운 사람", "내용"]], "아직 기록이 없습니다.")
        section("인접 셀 확인 이력")
        y = soft("""select max(checked_at) as at, equipment_name, lot_id, count(*)::int as n, count(*) filter (where result = '이상 없음')::int as good, count(*) filter (where result = '폐기')::int as bad, count(*) filter (where result = '먼저 빠짐')::int as gone, max(checked_by) as who, max(note) as note
                     from v_recheck where result is not null group by process_id, equipment_name, lot_id order by 1 desc limit 200""")
        show_df(y if y.empty else y.assign(at=y["at"].map(t)).rename(columns={"at": "시각", "equipment_name": "설비", "lot_id": "LOT", "n": "본 셀", "good": "이상 없음", "bad": "폐기", "gone": "먼저 빠짐", "who": "확인한 사람", "note": "확인 방법"}), "아직 옆 셀 확인 기록이 없습니다.")


def page_pad():
    page_robot("pad")


# =========================================================
# 작업 시간 (셀당 표준시간 × 셀 수보다 오래 걸리는 작업)
# =========================================================
OVER_REASON = ["종료를 늦게 찍음", "설비 정지", "파편 · 재확인", "자재 · 지그 대기", "작업이 오래 걸림"]
OVER_GO = {"종료 확인 필요": ("실물이 끝났으면 LOT을 다시 찍어 종료", "work"), "설비 정지": ("보전이 조치 중인지 확인", "fault"), "파편 치우기": ("파편을 치우고 세 곳 확인", "robot"), "옆 셀 확인": ("깨진 자리 옆 셀 다시 보기", "robot"),
           "못 뺀 셀": ("셀을 꺼내고 QR 찍기", "reject"), "배출구 지그 확인": ("배출구에 있는 지그 번호 찍기", "port"), "멈춘 LOT 의견": ("폐기 / 계속 / 재투입 의견 등록", "stoplot"), "멈췄다 다시 돎": ("멈춘 만큼 늦어진 것이라 기다리면 됨", "work")}


def time_bars(d) -> str:
    """작업마다 막대 하나: 채운 길이 = 지난 시간, 세로선 = 표준시간, 막대 끝 = 기준시간"""
    color = {"초과": "#FF8A7A", "표준 넘음": "#F0C24A", "정상": "#5CC8A1", "HOLD": "#8fa1b2"}
    out = ""
    for r in d.itertuples():
        c = color[r.state]
        tail = f"기준보다 {r.run_min - r.limit_min}분 넘음 · <b>{r.cause}</b> [{r.next_dept}]" if r.state == "초과" else "HOLD 중 · 시간을 세지 않음" if r.state == "HOLD" else f"기준까지 {r.limit_min - r.run_min}분"
        out += (f'<div class="tb"><div class="tn"><b>{r.equipment_name}</b><span>{r.lot_id} · {r.cells:,}셀</span></div>'
                f'<div class="tr"><i style="width:{min(100, 100 * r.run_min / max(1, r.limit_min)):.0f}%;background:{c}"></i><u style="left:{100 * r.std_min / max(1, r.limit_min):.0f}%"></u></div>'
                f'<div class="tv"><b style="color:{c}">{r.run_min}분</b> / 표준 {r.std_min}분<span>{tail}</span></div></div>')
    return """<style>.tb{display:grid;grid-template-columns:minmax(150px,1.1fr) 2fr minmax(210px,1.5fr);gap:14px;align-items:center;padding:9px 0;border-top:1px solid rgba(143,161,178,.22)}
        .tn b,.tn span,.tv span{display:block}.tn span,.tv span{font-size:13px;color:#8fa1b2}.tv{font-size:14px}.tv span b{color:#FF8A7A}
        .tr{position:relative;height:14px;border-radius:7px;background:rgba(143,161,178,.2);overflow:hidden}.tr i{display:block;height:100%}.tr u{position:absolute;top:0;bottom:0;width:2px;background:#eaf2f9}
        @media(max-width:700px){.tb{grid-template-columns:1fr;gap:5px}}</style>""" + out


def page_worktime(part="worktime"):
    std = part == "stdtime"
    page_title("Standard time" if std else "Work time", "[생산기술] 표준시간 관리" if std else "표준시간 초과 사유 입력", "표준시간 + 여유를 넘기면 알림" if std else "끝날 시간이 지난 작업과 이유")
    d = soft("select * from v_work_time order by (state = '초과') desc, run_min::numeric / greatest(limit_min, 1) desc")
    lg = soft("select * from v_over where found_at > now() - interval '7 days' order by over_id desc")
    rl = soft("select * from v_over_rule")
    if rl.empty:
        st.info("준비 중입니다.")
        return
    procs = [p for p in LOT_PROCESSES if p in set(rl.process)]
    if std:
        section("표준시간", "LOT 1개(100셀) 기준")
        z = rl.set_index("process").loc[procs].reset_index()
        z["셀당(초)"] = [f"{x:.1f}" if pd.notna(x) else "회차당" for x in z.sec_per_cell]
        show_df(z.rename(columns={"process": "공정", "lot_min": "표준(분)", "margin_pct": "여유(%)", "lot_limit": "기준(분)"})[["공정", "셀당(초)", "표준(분)", "여유(%)", "기준(분)"]])
        explain("셀이 적은 LOT은 표준시간도 그만큼 짧아집니다. 열처리는 셀 수와 상관없이 회차 1번의 시간입니다. HOLD로 멈춘 시간은 빼고 셉니다. 여유는 최소 5분입니다.")
        section("여유율 변경", "[생산기술]")
        g = rl.set_index("process")
        with st.form("wt_rule"):
            c1, c2 = st.columns(2)
            p = c1.selectbox("공정", procs, format_func=lambda x: f"{x} | 표준 {g.lot_min[x]}분 · 지금 여유 {g.margin_pct[x]}% → 기준 {g.lot_limit[x]}분", disabled=locked())
            pct = c2.number_input("여유 (%)", 10, 200, 30, 5, disabled=locked())
            c3, c4 = st.columns(2)
            ws = workers_of("생산기술")
            who = c3.selectbox("바꾸는 사람 (생산기술)", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
            note = c4.text_input("이유 (필수)", placeholder="예: 검사 항목이 늘어 시간이 더 걸림", disabled=locked())
            if st.form_submit_button("여유 바꾸기", type="primary", disabled=locked()):
                if not who or not note.strip():
                    st.error("🔒 바꾸는 사람과 이유를 모두 입력해야 합니다")
                else:
                    run("select fn_over_rule_set(%s, %s, %s, %s)", (p, who, int(pct), note), "{result}")
        explain("여유가 너무 작으면 정상 작업도 걸리고, 너무 크면 늦게 알게 됩니다. 기록의 실제 시간을 보고 정합니다.")
        return
    over = d[d.state == "초과"]
    todo = lg[lg.reason.isna()]
    metric_row([("작업 중", f"{len(d)} 건"), ("시간 초과", f"{len(over)} 건"), ("그중 종료 확인 필요", f"{int((over.cause == '종료 확인 필요').sum())} 건"), ("초과 (7일)", f"{len(lg)} 건"),
                ("종료를 늦게 찍음 (7일)", f"{int((lg.reason == '종료를 늦게 찍음').sum())} 건")])
    keys = ["now", "why", "log"]
    names = {"now": "현재 현황", "why": f"① 초과 사유 등록 [작업자]{f' · {len(todo)}' if len(todo) else ''}", "log": "이력"}
    tab = st.segmented_control("할 일", keys, default="now", format_func=names.get, key="wt_tab", label_visibility="collapsed") or "now"
    t = lambda x: pd.to_datetime(x).tz_convert("Asia/Seoul").strftime("%m-%d %H:%M") if pd.notna(x) else ""
    if tab == "now":
        section("작업 중", "흰 선 = 표준 · 막대 끝 = 기준")
        if d.empty:
            st.info("작업 중인 LOT이 없습니다.")
        else:
            st.markdown(time_bars(d), unsafe_allow_html=True)
            for c, g in over.groupby("cause", sort=False):
                st.warning(f"**{c}** · {', '.join(g.lot_id)} · {OVER_GO[c][0]}")
                go_link(OVER_GO[c][1], f"ov{c}")
    elif tab == "why":
        if todo.empty:
            st.success("이유를 고를 작업이 없습니다.")
        else:
            g = todo.set_index("over_id")
            with st.form("wt_why"):
                k = st.selectbox("시간을 넘긴 작업", list(g.index), format_func=lambda i: f"{g.lot_id[i]} | {g.equipment_name[i]} | " + (f"{int(g.total_min[i])}분 걸림" if pd.notna(g.total_min[i]) else "작업 중") + f" (표준 {g.std_min[i]}분) | {g.cause[i]}", disabled=locked())
                c1, c2 = st.columns(2)
                why = c1.selectbox("실제 이유", OVER_REASON, index=None, placeholder="선택하세요", disabled=locked())
                ws = workers_of("제조")
                who = c2.selectbox("확인한 사람 (제조)", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
                if st.form_submit_button("이유 등록", type="primary", disabled=locked()):
                    if not who or not why:
                        st.error("🔒 이유와 확인한 사람을 모두 골라야 합니다")
                    else:
                        run("select fn_over_reason(%s, %s, %s)", (int(k), who, why), "{result}")
        explain("시스템이 나눈 원인은 짐작입니다. 현장에서 본 이유를 고르면 공정마다 어떤 이유가 잦은지 모입니다.")
    else:
        if lg.empty:
            st.info("최근 7일 동안 기준시간을 넘긴 작업이 없습니다.")
            return
        section("공정별 초과 사유", "최근 7일 · 건수")
        c = lg.assign(이유=lg.reason.fillna("확인 전")).groupby(["process", "이유"]).size().reset_index(name="건수")
        dom = OVER_REASON + ["확인 전"]
        st.altair_chart(alt.Chart(c).mark_bar(size=20, stroke="#0d1721", strokeWidth=2).encode(y=alt.Y("process:N", sort=procs, title=None), x=alt.X("건수:Q", title="건수", axis=alt.Axis(tickMinStep=1, format="d")),
                        color=alt.Color("이유:N", scale=alt.Scale(domain=dom, range=["#F0954A", "#4C8DD6", "#5CC8A1", "#C98BDB", "#E8C547", "#6b7b8a"]), legend=alt.Legend(orient="top", title=None, columns=3)), order=alt.Order("이유:N"),
                        tooltip=[alt.Tooltip("process:N", title="공정"), "이유", "건수"]).properties(height=alt.Step(34)), width="stretch")
        late = lg[lg.reason == "종료를 늦게 찍음"].process.value_counts()
        if len(late) and late.sum() >= 5 and late.iloc[0] >= 0.4 * late.sum():
            st.info(f"**발견** 종료를 늦게 찍은 {int(late.sum())}건 중 {int(late.iloc[0])}건이 {late.index[0]}입니다  \n**제안** {late.index[0]} 작업이 끝나는 자리에서 바로 찍을 수 있는지 확인하기")
        elif len(late):
            explain(f"종료를 늦게 찍은 {int(late.sum())}건은 아직 한 공정에 몰려 있지 않습니다. 한 공정이 40%를 넘으면 여기에 알려 줍니다.")
        section("표준시간 초과 작업")
        show_df(lg.assign(found_at=lg.found_at.map(t), ended_at=lg.ended_at.map(t)).rename(columns={"found_at": "찾은 시각", "lot_id": "LOT", "equipment_name": "설비", "cells": "셀", "std_min": "표준(분)", "limit_min": "기준(분)", "total_min": "걸린 시간(분)", "cause": "시스템 판단", "reason": "실제 이유", "reason_by": "확인", "ended_at": "종료"})
                [["찾은 시각", "LOT", "설비", "셀", "표준(분)", "기준(분)", "걸린 시간(분)", "시스템 판단", "실제 이유", "확인", "종료"]])


def page_stdtime():
    page_worktime("stdtime")


# =========================================================
# AMR · 설비 출입구 (나갈 때 종료, 들어올 때 시작을 설비가 찍는다)
# =========================================================
def amr_cards(u) -> str:
    """AMR마다 배터리 막대 하나: 색 = 상태"""
    look = {"운반": ("#4C8DD6", "옮기는 중"), "대기": ("#5CC8A1", "대기"), "충전": ("#F0C24A", "충전 중"), "고장": ("#FF8A7A", "멈춤")}
    out = ""
    for r in u.itertuples():
        c, name = look[r.state]
        sub = f"{r.charger} · {int(r.full_in)}분 뒤 80%" if r.state == "충전" else f"{r.fault} · [보전] 수리 필요" if r.state == "고장" else "일을 받을 수 있음" if r.battery >= 30 else "배터리 부족 · 충전 차례를 기다림"
        out += (f'<div class="ac"><div class="ah"><b>AMR {r.amr_no}</b><i style="background:{c}">{name}</i></div><div class="av">{r.battery}%</div>'
                f'<div class="ab"><u style="width:{r.battery}%;background:{c}"></u><s style="left:30%"></s><s style="left:80%"></s></div><span>{sub}</span><span>24시간 · 운반 {r.trips}번 · 충전 {r.charges}번 {int(r.charge_min or 0)}분</span></div>')
    return """<style>.ag{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}.ac{border:1px solid rgba(143,161,178,.35);border-radius:10px;padding:14px 16px}.ah{display:flex;justify-content:space-between;align-items:center}.ah b{font-size:17px}.ah i{font-style:normal;font-weight:700;font-size:13px;color:#10223a;border-radius:5px;padding:2px 9px}
        .av{font-size:30px;font-weight:800;margin:6px 0 4px}.ab{position:relative;height:12px;border-radius:6px;background:rgba(143,161,178,.2);overflow:hidden;margin-bottom:8px}.ab u{display:block;height:100%}.ab s{position:absolute;top:0;bottom:0;width:2px;background:#eaf2f9}.ac span{display:block;font-size:14px;color:#a9b8c6}
        @media(max-width:900px){.ag{grid-template-columns:1fr}}</style><div class="ag">""" + out + "</div>"


def page_port(part="port"):
    page_title(*{"port": ("AMR & ports", "AMR 이송 · 바코드 입력"), "amr": ("AMR fleet", "[보전] AMR 운영 · 고장 관리"), "walk": ("Pedestrian", "[안전] 보행자 안전 관리")}[part], {"amr": "배터리와 충전, 고장 접수와 수리 · 지금은 가상 장비", "walk": "횡단보도에서 AMR이 멈춘 기록을 보고, 자주 멈추는 곳의 조치를 정합니다 · 지금은 가상 장비"}.get(part) or "물건은 AMR이 옮기고, 설비는 나갈 때와 들어올 때 바코드를 읽어 종료와 시작을 찍습니다 · 지금은 가상 장비")
    w = soft("select * from v_entry_way")
    d = soft("select * from v_port where opened_at > now() - interval '7 days' order by port_id desc limit 3000")
    v = soft("select * from v_move where assigned_at > now() - interval '7 days' order by coalesce(arrived_at, assigned_at) desc limit 4000")
    if w.empty or v.empty:
        st.info("준비 중입니다. AMR이 움직이면 자동으로 채워집니다.")
        return
    t = lambda x, f="%m-%d %H:%M": pd.to_datetime(x).tz_convert("Asia/Seoul").strftime(f) if pd.notna(x) else ""
    out = d[d.done_at.isna()] if len(d) else d
    inn = v[v.arrived_at.isna() & v.issue_at.notna()]
    back = inn[inn.status == "잘못 온 곳"]
    hand = inn[inn.status == "못 읽음"]
    u = soft("select * from v_amr order by amr_no")
    fault = soft("select * from v_amr_fault where at > now() - interval '30 days' order by fault_id desc")
    down = fault[fault.fixed_at.isna()] if len(fault) else fault
    an = lambda x: f"AMR {int(x)}" if pd.notna(x) else "사람 · 대차"
    todo = len(out) + len(hand)
    day = soft("select * from v_amr_day order by amr_no")
    if part == "amr" and len(u):
        metric_row([("운행 가능", f"{int(((u.state != '고장') & ~u.must & (u.battery >= 30)).sum())} 대"), ("충전 중", f"{int((u.state == '충전').sum())} 대"), ("고장", f"{int((u.state == '고장').sum())} 대"), ("AMR 운반 (24시간)", f"{int(day.trips.sum()) if len(day) else 0:,} 번")])
    if part == "port":
        metric_row([("설비가 찍은 시작 · 종료 (7일)", f"{100 * w.machine.sum() / max(1, w.n.sum()):.1f} %"), ("AMR 운반 (24시간)", f"{int(day.trips.sum()) if len(day) else 0:,} 번"), ("평균 옮기는 시간", f"{(day.avg_min * day["items"]).sum() / day["items"].sum():.0f} 분" if len(day) else "-"), ("지금 막힌 곳", f"{todo} 곳")])
    if todo and part == "port":
        st.error("🔒 바코드를 확인해야 합니다: " + ", ".join([f"{x.equipment_name} 나가는 곳 ({x.wait_min}분째)" for x in out.itertuples()] + [f"{x.to_name} 들어가는 곳 ({x.code})" for x in hand.itertuples()]))
    if len(back) and part == "port":
        st.warning("↩️ 잘못 내려놓아 AMR이 다시 싣는 중: " + ", ".join(f"{x.code} · {x.wrong_name} → {x.to_name}" for x in back.itertuples()))
    for x in (down.itertuples() if part == "amr" else ()):
        st.warning(f"🛠️ AMR {x.amr_no} 멈춤 · {x.what} · {x.stop_min}분째" + (f" · 싣고 있던 것은 AMR {int(x.taken_by)}이(가) 이어받음" if pd.notna(x.taken_by) else " · 싣고 있던 것은 사람이 대차로" if pd.notna(x.lot_id) else ""))
    if part != "walk" and len(u) and not ((u.state != "고장") & ~u.must & (u.battery >= 30)).any():
        st.error("🚧 일을 받을 수 있는 AMR이 없습니다 (충전 · 고장) · 사람이 대차로 옮기고 [공정 작업 입력]에서 찍으세요")
    rv = soft("select * from v_cross_review order by rv_id desc")
    look = rv[rv.state.isin(["검토 대기", "다시 검토"])] if len(rv) else rv
    keys = {"port": ["now", "hand", "log"], "amr": ["amr", "fix"], "walk": ["walk"]}[part]
    names = {"now": "이송 현황", "amr": "배터리 · 충전", "walk": f"보행자 안전{f' · {len(look)}' if len(look) else ''}", "hand": f"① 바코드 수동 입력 [작업자]{f' · {todo}' if todo else ''}", "fix": f"① 고장 접수 · 수리 [작업자 · 보전]{f' · {len(down)}' if len(down) else ''}", "log": "이력"}
    tab = (st.segmented_control("할 일", keys, default=keys[0], format_func=names.get, key=f"{part}_tab", label_visibility="collapsed") if len(keys) > 1 else None) or keys[0]
    if tab == "now":
        z = v[(v.status == "도착") & v.lot_id.notna() & v.from_place.isin(d.equipment_id if len(d) else [])]
        if len(z):
            x = z.iloc[0]
            o = d[(d.lot_id == x.lot_id) & (d.equipment_id == x.from_place) & d.done_at.notna()]
            section("최근 이송 내역", f"{x.lot_id} · {t(x.assigned_at)}")
            who = "설비가 읽음" if o.empty or o.status.iloc[0] == "일치" else "사람이 찍음"
            box = [("① 나가는 곳", [x.from_name, f"{x.code if o.empty else o.jig_id.iloc[0]} · {who}", "→ 작업 종료"]), ("② AMR에 알림", [f"셀 {int(x.cells):,}개", f"다음 공정 {x.to_process}", f"{an(x.amr_no)} 배정"]),
                   ("③ 옮김", [f"{t(x.assigned_at, '%H:%M')} → {t(x.arrived_at, '%H:%M')}", f"{x.move_min}분"]), ("④ 들어가는 곳", [x.to_name, f"{x.code} · 설비가 읽음", "→ 작업 시작"])]
            st.markdown("""<style>.pf{display:grid;grid-template-columns:repeat(4,1fr);gap:26px;margin:4px 0 8px}.pf>div{position:relative;border:1px solid rgba(143,161,178,.35);border-radius:10px;padding:12px 14px}
                .pf>div+div::before{content:"▶";position:absolute;left:-21px;top:50%;translate:0 -50%;color:#F0954A}.pf b{display:block;font-size:16px;margin-bottom:4px}.pf span{display:block;font-size:14px;color:#a9b8c6}
                @media(max-width:900px){.pf{grid-template-columns:1fr}.pf>div+div::before{content:"▼";left:50%;top:-14px;translate:-50% -50%}}</style>"""
                + '<div class="pf">' + "".join(f"<div><b>{a}</b>{''.join(f'<span>{b}</span>' for b in r)}</div>" for a, r in box) + "</div>", unsafe_allow_html=True)
        section("시작 · 종료 입력 주체", "최근 7일 · 건수")
        m = w[w.process.isin(LOT_PROCESSES)].melt(["process", "action"], ["machine", "scan", "hand"], "누가", "건수").replace({"machine": "설비", "scan": "사람이 스캔", "hand": "수동 입력"})
        base = alt.Chart(m[m["건수"] > 0]).mark_bar(size=18, stroke="#0d1721", strokeWidth=2).encode(y=alt.Y("process:N", sort=LOT_PROCESSES, title=None), x=alt.X("건수:Q", title=None), order=alt.Order("누가:N"),
            color=alt.Color("누가:N", scale=alt.Scale(domain=["설비", "사람이 스캔", "수동 입력"], range=["#5CC8A1", "#4C8DD6", "#F0954A"]), legend=alt.Legend(orient="top", title=None)), tooltip=["action", alt.Tooltip("process:N", title="공정"), "누가", alt.Tooltip("건수:Q", format=",")])
        for c, a in zip(st.columns(2), ("시작", "종료")):
            c.markdown(f"**{a}**")
            c.altair_chart(base.transform_filter(alt.datum.action == a).properties(height=alt.Step(32)), width="stretch")
        explain("포장검사, 포장·출하, 세정의 종료는 사람이 찍습니다. 나올 때 지그에 앉아 있지 않거나 사람이 확인하는 공정입니다.")
    elif tab == "amr":
        if u.empty:
            st.info("준비 중입니다.")
            return
        section("AMR 현재 상태", "흰 선 = 30% 충전 시작, 80% 끝")
        st.markdown(amr_cards(u), unsafe_allow_html=True)
        section("충전 규칙")
        show_df(pd.DataFrame([("65% 아래이고 5분 넘게 쉼", "빈 충전기가 있으면 틈새 충전 · 50%를 넘으면 급할 때 불러 쓴다"), ("30% 아래", "하던 일을 마치고 충전 · 80%까지 일을 받지 않는다"), ("옮기고 나면 20%가 안 남음", "그 일은 맡기지 않는다"), ("모두 충전 · 고장", "사람이 대차로 옮기고 [공정 작업 입력]에서 찍는다")], columns=["언제", "어떻게"]))
        section("충전 이력", "최근 100번")
        g = soft("select * from amr_charge order by charge_id desc limit 100")
        show_df(g.assign(amr_no=g.amr_no.map(an), from_at=g.from_at.map(t), to_at=g.to_at.map(t), 배터리=[f"{a:.0f}% → {b:.0f}%" if pd.notna(b) else f"{a:.0f}% → 충전 중" for a, b in zip(g.from_pct, g.to_pct)]).rename(columns={"amr_no": "AMR", "charger": "충전기", "kind": "종류", "from_at": "시작", "to_at": "끝"})[["시작", "끝", "AMR", "충전기", "종류", "배터리"]] if len(g) else g, "아직 충전 기록이 없습니다.")
    elif tab == "walk":
        s = soft("select * from v_amr_stop where at > now() - interval '30 days' order by at desc")
        cross = s[s.kind == "횡단보도"] if len(s) else s
        lane = s[s.kind == "길에 사람"] if len(s) else s
        week = lambda g: int((pd.to_datetime(g["at"], utc=True) > pd.Timestamp.now("UTC") - pd.Timedelta(days=7)).sum()) if len(g) else 0
        section("보행자 우선 규칙")
        show_df(pd.DataFrame([("횡단보도에서 사람을 만남", "AMR이 멈추고 사람이 먼저 간다", "멈춘 곳과 시간을 기록"), ("횡단보도가 아닌 AMR 길에 사람이 있음", "AMR이 멈춘다", "아차사고로 자동 접수 → [안전]이 담당과 기한 지정"), ("한 횡단보도만 유독 자주 멈춤", "-", "7일 20번 초과 + 다른 곳 평균의 1.5배 초과 → [안전]에 알림")], columns=["언제", "AMR", "MES"]))
        explain("사람을 알아보고 서는 일은 AMR에 달린 안전 센서가 합니다. MES나 통신이 끊겨도 서야 하기 때문입니다. MES는 기록을 남기고, 위험한 곳을 고치도록 이어 줍니다.")
        metric_row([("횡단보도 양보 (7일)", f"{week(cross)} 번"), ("한 번에 멈춘 시간", f"{cross.sec.mean():.0f} 초" if len(cross) else "-"), ("길에 사람 (30일)", f"{len(lane)} 번"), ("그중 조치 전", f"{int((lane.near_status != '완료').sum()) if len(lane) else 0} 건")])
        if len(rv):
            section("다발 정지 횡단보도", "예산이 없어도 그동안 할 조치를 남긴다")
            for x in look.itertuples():
                st.warning(f"🦓 {x.place} · 최근 7일 {x.now_cnt}번, 모두 {x.now_sec / 60:.0f}분 멈춤 (다른 곳 평균 {x.other_avg:.0f}번)" + (" · 보류했던 곳, 다시 볼 날이 됐습니다" if x.state == "다시 검토" else ""))
            todo_rv = rv[rv.state != "조치함"].set_index("rv_id")
            z = "".join(f"{i}{x}" for i, x in todo_rv.state.items())          # 상태가 바뀌면 입력칸을 새로 연다
            if len(todo_rv):
                c0, c1 = st.columns([2, 3])
                k = c0.selectbox("어디", list(todo_rv.index), format_func=lambda i: f"{todo_rv.place[i]} | {todo_rv.state[i]}", disabled=locked(), key=f"rv_k{z}")
                how = c1.segmented_control("어떻게 할까요 [안전]", ["조치함", "예산 올림", "보류"], default="조치함", disabled=locked(), key=f"rv_how{z}") or "조치함"
                with st.form(f"rv_form{z}"):
                    note = st.text_input({"조치함": "무엇을 했나 (필수)", "예산 올림": "어떤 공사가 필요한가 (필수)", "보류": "보류하는 이유 (필수)"}[how], placeholder={"조치함": "예: 바닥에 멈춤 선을 긋고 AMR 속도를 낮춤", "예산 올림": "예: 사람 길을 설비 뒤쪽으로 돌리는 공사", "보류": "예: 올해 공사 예산이 없음"}[how], key=f"rv_n{z}{how}", disabled=locked())
                    inter, nxt = None, None
                    if how == "보류":
                        d1, d2 = st.columns([3, 1])
                        inter = d1.text_input("그동안 할 임시 조치 (필수)", placeholder="예: 바닥 표시, 교대 시간에 AMR 속도 낮춤", key=f"rv_i{z}", disabled=locked())
                        nxt = d2.date_input("다시 볼 날", value=today_kst() + timedelta(days=90), min_value=today_kst() + timedelta(days=1), disabled=locked())
                    sw = workers_of("안전")
                    who = st.selectbox("정한 사람 (안전)", list(sw), format_func=lambda x: sw[x], index=None, placeholder="선택하세요", key=f"rv_w{z}", disabled=locked())
                    if st.form_submit_button("저장", type="primary", disabled=locked()):
                        if not note.strip() or not who or (how == "보류" and not inter.strip()):
                            st.error("🔒 " + ("이유, 임시 조치, 정한 사람을 모두 입력해야 합니다" if how == "보류" else "내용과 정한 사람을 모두 입력해야 합니다"))
                        else:
                            run("select fn_cross_decide(%s, %s, %s, %s, %s, %s)", (int(k), who, how, note, inter, nxt), "{result}")
            show_df(rv.assign(전후=[f"{int(b)}번 → {int(a)}번" + ("" if d >= 7 else f" ({int(d)}일째)") if pd.notna(a) else "-" for b, a, d in zip(rv.before_cnt, rv.after_cnt, rv.after_days)], next_at=[f"{pd.to_datetime(d):%Y-%m-%d}" if pd.notna(d) else "" for d in rv.next_at], opened_at=rv.opened_at.map(lambda x: t(x, "%m-%d")), 내용=[" · 그동안: ".join([z for z in (a, b) if isinstance(z, str)]) for a, b in zip(rv.note, rv.interim)])
                    .rename(columns={"place": "장소", "state": "상태", "opened_at": "알린 날", "week_cnt": "그때 7일 멈춤", "전후": "조치 전 → 후 (7일)", "next_at": "다시 볼 날"})[["장소", "상태", "알린 날", "그때 7일 멈춤", "조치 전 → 후 (7일)", "다시 볼 날", "내용"]])
        if len(s):
            section("정지 위치", "최근 30일")
            st.altair_chart(alt.Chart(s).mark_bar(size=18, stroke="#0d1721", strokeWidth=2).encode(y=alt.Y("place:N", sort="-x", title=None, axis=alt.Axis(labelLimit=260)), x=alt.X("count():Q", title=None, axis=alt.Axis(tickMinStep=1, format="d")),
                color=alt.Color("kind:N", scale=alt.Scale(domain=["횡단보도", "길에 사람"], range=["#4C8DD6", "#FF8A7A"]), legend=alt.Legend(orient="top", title=None)), tooltip=[alt.Tooltip("place:N", title="장소"), alt.Tooltip("kind:N", title="까닭"), alt.Tooltip("count():Q", title="번"), alt.Tooltip("mean(sec):Q", title="평균 초", format=".0f")]).properties(height=alt.Step(32)), width="stretch")
        section("정지 이력", "최근 100번")
        g = s.head(100)
        show_df(g.assign(at=g["at"].map(t), amr_no=g.amr_no.map(an), lots=[", ".join(x) if isinstance(x, list) else "빈 차" for x in g.lots], 다음=[f"아차사고 #{int(n)} · {q}" if pd.notna(n) else "" for n, q in zip(g.nm_id, g.near_status)]).rename(columns={"at": "시각", "amr_no": "AMR", "kind": "까닭", "place": "장소", "sec": "멈춘 시간(초)", "lots": "싣고 있던 LOT", "다음": "이어진 일"})
                [["시각", "AMR", "까닭", "장소", "멈춘 시간(초)", "싣고 있던 LOT", "이어진 일"]] if len(g) else g, "아직 멈춘 기록이 없습니다.")
    elif tab == "fix":
        c1, c2 = st.columns(2)
        with c1, st.form("amr_fault"):
            st.markdown("**AMR이 멈췄을 때** [작업자 · 보전]")
            ok = list(u[u.state != "고장"].amr_no) if len(u) else []
            n = st.selectbox("어느 AMR", ok, format_func=an, disabled=locked())
            what = st.text_input("어떻게 멈췄나 (필수)", placeholder="예: 바닥의 비닐에 걸려 멈춤", disabled=locked())
            ws = workers_of("제조", "보전")
            who = st.selectbox("접수한 사람", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
            if st.form_submit_button("고장 접수", type="primary", disabled=locked()):
                if not what.strip() or not who or n is None:
                    st.error("🔒 AMR, 증상, 접수한 사람을 모두 입력해야 합니다")
                else:
                    run("select fn_amr_fault(%s, %s, %s, '사람')", (int(n), what, who), "{result}")
        with c2, st.form("amr_fix"):
            st.markdown("**고친 뒤** [보전]")
            g = down.set_index("fault_id") if len(down) else down
            k = st.selectbox("고장", list(g.index) if len(down) else [], format_func=lambda i: f"AMR {g.amr_no[i]} | {g.what[i]} | {g.stop_min[i]}분째", placeholder="멈춘 AMR이 없습니다", disabled=locked() or down.empty)
            act = st.text_input("어떻게 고쳤나 (필수)", placeholder="예: 바퀴에 낀 비닐 제거 후 시운전", disabled=locked() or down.empty)
            mw = workers_of("보전")
            by = st.selectbox("고친 사람 (보전)", list(mw), format_func=lambda x: mw[x], index=None, placeholder="선택하세요", disabled=locked() or down.empty)
            if st.form_submit_button("다시 일하게 하기", type="primary", disabled=locked() or down.empty):
                if not act.strip() or not by:
                    st.error("🔒 고친 내용과 고친 사람을 모두 입력해야 합니다")
                else:
                    run("select fn_amr_fix(%s, %s, %s)", (int(k), by, act), "{result}")
        section("고장 이력", "최근 30일")
        show_df(fault.assign(at=fault["at"].map(t), amr_no=fault.amr_no.map(an), taken_by=[an(x) if pd.notna(x) else "사람 · 대차" if pd.notna(l) else "-" for x, l in zip(fault.taken_by, fault.lot_id)]).rename(columns={"at": "시각", "amr_no": "AMR", "what": "증상", "lot_id": "싣고 있던 LOT", "taken_by": "이어받음", "stop_min": "멈춘 시간(분)", "fixed_by": "고친 사람", "action": "조치"})
                [["시각", "AMR", "증상", "싣고 있던 LOT", "이어받음", "멈춘 시간(분)", "고친 사람", "조치"]] if len(fault) else fault, "최근 30일 동안 AMR 고장이 없습니다.")
    elif tab == "hand":
        if not todo:
            st.success("막힌 곳이 없습니다. 사람이 할 일은 없습니다.")
        else:
            opt = {("out", int(x.port_id)): f"나가는 곳 | {x.equipment_name} | {x.lot_id} | " + (f"다른 지그가 읽힘 ({x.wrong_jig})" if x.status == "다름" else "3번 못 읽음") for x in out.itertuples()}
            opt |= {("in", int(x.move_id)): f"들어가는 곳 | {x.to_name} | {x.lot_id} | 3번 못 읽음" for x in hand.itertuples()}
            with st.form("pt_hand"):
                k = st.selectbox("막힌 곳", list(opt), format_func=opt.get, disabled=locked())
                c1, c2, c3 = st.columns([1, 1, 2])
                j = c1.text_input("바코드 (지그 번호 또는 LOT)", placeholder="예: J-0123", disabled=locked())
                ws = workers_of("제조")
                who = c2.selectbox("확인한 사람 (제조)", list(ws), format_func=lambda x: ws[x], index=None, placeholder="선택하세요", disabled=locked())
                why = c3.text_input("이유 (필수)", placeholder="예: 바코드가 긁혀 있어 닦고 다시 찍음", disabled=locked())
                b1, b2 = st.columns([1, 1])
                go = b1.form_submit_button("확인", type="primary", width="stretch", disabled=locked())
                stop = b2.form_submit_button("운반 취소 (들어가는 곳만)", width="stretch", disabled=locked())
                if go or stop:
                    if not who or not why.strip() or (go and not j.strip()):
                        st.error("🔒 바코드, 확인한 사람, 이유를 모두 입력해야 합니다")
                    elif stop and k[0] == "out":
                        st.error("🔒 나가는 곳은 취소할 수 없습니다 · 지그 번호를 찍어야 작업이 끝납니다")
                    elif stop:
                        run("select fn_move_cancel(%s, %s, %s)", (k[1], who, why), "{result}")
                    else:
                        run(f"select {'fn_port_hand' if k[0] == 'out' else 'fn_load_hand'}(%s, %s, %s, %s)", (k[1], who, j, why), "{result}")
        explain("나가는 곳을 확인하면 작업이 끝나고, 들어가는 곳을 확인하면 작업이 시작됩니다. 다른 물건의 바코드나 세척하지 않은 지그는 받지 않습니다. 설비를 못 쓰게 됐으면 운반을 취소하세요. LOT은 대기로 돌아갑니다.")
    else:
        section("바코드 미인식 내역", "최근 7일")
        a = [] if d.empty else [{"at": x.opened_at, "어디": "나가는 곳", "설비": x.equipment_name, "LOT": x.lot_id, "무슨 일": f"다른 지그가 읽힘 ({x.wrong_jig})" if pd.notna(x.wrong_jig) else "못 읽음", "해결": f"{x.worker_name} · 직접 찍음" if x.status == "사람 확인" else "확인 전" if pd.isna(x.done_at) else "다시 읽음", "이유": x.reason} for x in d[(d.status != "일치") | d.wrong_jig.notna()].itertuples()]
        a += [{"at": x.issue_at, "어디": "들어가는 곳", "설비": x.to_name, "LOT": x.lot_id, "무슨 일": f"다른 설비에 내려놓음 ({x.wrong_name})" if pd.notna(x.wrong_equipment) else f"AMR {int(x.taken_from)}이 가다가 멈춤" if pd.notna(getattr(x, "taken_from", None)) else "못 읽음", "해결": {"도착": "AMR이 이어서 옮김", "취소": "운반 취소", "사람 확인": f"{x.worker_name} · 직접 찍음"}.get(x.status, "확인 전"), "이유": x.reason} for x in v[v.issue_at.notna()].itertuples()]
        g = pd.DataFrame(a, columns=["at", "어디", "설비", "LOT", "무슨 일", "해결", "이유"]).sort_values("at", ascending=False)
        show_df(g.assign(at=g["at"].map(t), 이유=g["이유"].fillna("")).rename(columns={"at": "시각"}), "설비가 모두 읽었습니다.")
        section("AMR 이송 이력", "최근 300건")
        r = v.head(300)
        late = soft("select trip, sum(sec)::int as sec from v_amr_stop where at > now() - interval '8 days' and trip is not null group by trip")
        late = dict(zip(late.trip, late.sec)) if len(late) else {}
        show_df(r.assign(늦은이유=[" · ".join(([f"사람 먼저 {late[p]}초"] if p in late else []) + (["다시 옮김"] if pd.notna(x) else []) + ([f"AMR {int(k)} 고장"] if pd.notna(k) else [])) for p, x, k in zip(r.trip, r.wrong_equipment, r.taken_from)], assigned_at=r.assigned_at.map(t), arrived_at=r.arrived_at.map(t), lot_id=r.lot_id.fillna("빈 지그"), cells=[f"{int(c)}" if c else "원장" if p == "원장 창고" else "-" for c, p in zip(r.cells, r.from_place)], amr_no=r.amr_no.map(an)).rename(columns={"늦은이유": "늦은 이유", "assigned_at": "출발", "arrived_at": "도착", "amr_no": "AMR", "code": "바코드", "lot_id": "LOT", "cells": "셀", "from_name": "어디서", "to_name": "어디로", "move_min": "분", "status": "상태"})
                [["출발", "도착", "분", "늦은 이유", "AMR", "바코드", "LOT", "셀", "어디서", "어디로", "상태"]])


def page_amr():
    page_port("amr")


def page_walk():
    page_port("walk")


# =========================================================
# 직접 써 보기 (가상 공장 잠깐 멈추기 + 내가 넣은 LOT의 다음 할 일)
# =========================================================
BLOCK = {"파편": ("로봇이 셀을 놓쳐 설비가 서 있습니다 · ① 파편 제거 [작업자]", "robot"), "옆 셀": ("깨진 자리의 옆 셀을 다시 봐야 합니다 · ② 인접 셀 확인 [품질]", "robot"),
         "배출구": ("배출구가 지그 바코드를 못 읽었습니다 · 지그 번호를 직접 찍어야 합니다", "port"),
         "배출": ("로봇이 못 뺀 셀이 남아 있습니다 · 사람이 꺼내고 QR을 찍어야 합니다", "reject"), "멈춤": ("작업 중에 설비가 멈췄던 LOT입니다 · [생산기술] 의견이 필요합니다", "stoplot"),
         "HOLD": ("작업 HOLD 중입니다 · 아래 목록에서 재개해야 합니다", "work")}


def next_step(l, busy):
    """이 LOT으로 지금 할 일 한 줄, 찍을 번호, 먼저 가야 할 화면"""
    if l.status == "완료":
        return "끝났습니다 · 출하 박스가 생겼는지 확인하세요", [], "box"
    if l.hold:
        return "품질 HOLD 중입니다 · 이유는 [정합성 관리], [열처리 온도 관리], [클레임 · 반품 관리] 중 한 곳에 있습니다", [], "match"
    if l.work_status in ("진행", "HOLD"):
        why = busy[busy.lot_id == l.lot_id].block.iloc[0]
        if why:
            return "🔒 " + BLOCK[why][0] + " · 풀고 나서 다시 찍으세요", [], BLOCK[why][1]
        return f"{l.equipment_name}에서 {l.status} 작업 중 · 시작하고 1분이 지나면 한 번 더 찍어 종료하세요", [l.lot_id], "work"
    if isinstance(l.free, str):
        return f"{l.status} 대기 · 비어 있는 설비 {l.free} · 찍으면 시작됩니다", [l.lot_id], "work"
    b = busy[(busy.process == l.status) & (busy.model_id.isna() | (busy.model_id == l.model_id))]
    if b.empty:
        return f"{l.status} 대기 · 지금 쓸 수 있는 설비가 없습니다 · 정지, 파편, 청소, 온도 이탈 중 무엇인지 알람에서 확인하세요", [], "alarm"
    ok = b[b.block.isna() | (b.block == "")]
    e = (ok if len(ok) else b).equipment_id.iloc[0]
    mine = b[b.equipment_id == e]
    if not len(ok):
        return f"{l.status} 대기 · {mine.name.iloc[0]}에 있는 {mine.lot_id.iloc[0]}이 막혀 있습니다 · {BLOCK[mine.block.iloc[0]][0]}", [], BLOCK[mine.block.iloc[0]][1]
    return f"{l.status} 대기 · 설비가 차 있습니다 · {mine.name.iloc[0]}에 있는 LOT {len(mine)}개를 먼저 찍어 끝내세요", list(mine.lot_id), "work"


def page_practice():
    page_title("Practice", "[MES 담당자] 공정 모의 작업", "가상 공장을 멈추고 직접 찍어 보기")
    z = soft("select *, greatest(0, extract(epoch from until_at - now()) / 60)::int as left_min from v_sim_pause order by pause_id desc limit 1")
    on = len(z) and bool(z.active[0])
    if not on:
        section("가상 공장 일시 정지", "")
        with st.form("pause"):
            m = st.radio("얼마나 멈출까요?", [30, 60, 120], index=1, format_func=lambda x: f"{x}분", horizontal=True, disabled=locked())
            if st.form_submit_button("⏸ 멈추고 시작하기", type="primary", disabled=locked()):
                run("select fn_sim_pause(%s)", (int(m),), "{result}")
        explain("멈춘 동안 화면의 기록은 그대로 남습니다. 다시 돌면 밀린 작업을 원래 시각대로 이어서 처리하므로 실적이 비지 않습니다.")
        if len(z) and pd.isna(z.ended_at[0]):
            st.info("5분 안에 다시 돌기 시작합니다.")
        return
    till = pd.to_datetime(z.until_at[0]).tz_convert("Asia/Seoul")
    c1, c2 = st.columns([4, 1], vertical_alignment="center")
    c1.success(f"⏸ 가상 공장이 멈춰 있습니다 · {till:%H:%M}에 저절로 다시 돕니다 ({int(z.left_min[0])}분 남음)")
    if c2.button("▶ 지금 다시 돌리기", width="stretch", disabled=locked()):
        run("select fn_sim_resume()", (), "{result}")
    who = query("select worker_id, name from worker where worker_id = fn_on('작업자', now())")
    st.caption(f"작업자는 **{who.name[0]}** 를 고르세요 (이번 교대에 안전복 확인을 마친 사람입니다). 08시와 20시에 교대하므로, 그 시각을 넘기면 [작업 전 확인 입력]부터 하세요.")
    busy = query("""select p.equipment_id, e.name, p.process, p.lot_id, d.model_id,
                           case when fn_shard_blocked(p.equipment_id) then '파편' when fn_port_open(p.id) then '배출구' when fn_recheck_open(p.id) > 0 then '옆 셀' when fn_reject_open(p.id) > 0 then '배출' when fn_stop_since(p.id) is not null then '멈춤' when p.status = 'HOLD' then 'HOLD' else '' end as block from process_history p join equipment e using (equipment_id)
                    left join model_equipment d using (equipment_id) where p.ended_at is null order by p.started_at, p.lot_id""")
    mine = query("""select l.lot_id, l.model_id, l.status, r.cust_box_no, r.box_id, q.work_status, e.name as equipment_name, coalesce(fn_lot_qhold(l.lot_id), false) as hold,
                           (select string_agg(x.name, ', ' order by x.equipment_id) from equipment x where x.process = l.status and x.active and x.status <> '정지' and not fn_shard_blocked(x.equipment_id) and not fn_sensor_blocked(x.equipment_id)
                              and not exists (select 1 from process_history h where h.equipment_id = x.equipment_id and h.ended_at is null and not (l.status = '열처리' and h.lot_id in (select b.lot_id from lot b where b.box_id = l.box_id)))
                              and (not exists (select 1 from model_equipment m where m.equipment_id = x.equipment_id) or exists (select 1 from model_equipment m where m.equipment_id = x.equipment_id and m.model_id = l.model_id)) and (l.status <> '열처리' or fn_recipe_now(x.equipment_id) = l.model_id)) as free
                    from raw_box r join lot l using (box_id) left join v_work_queue q on q.lot_id = l.lot_id left join process_history p on p.lot_id = l.lot_id and p.ended_at is null left join equipment e on e.equipment_id = p.equipment_id
                    where r.received_at >= %s order by l.lot_id""", (z.started_at[0],))
    mine = mine[~mine.lot_id.isin(list(canceled_lots()))]
    section("직접 투입한 LOT", "하나만 끝까지 해 봐도 됩니다")
    if mine.empty:
        st.info("아직 넣은 LOT이 없습니다 → [원장 입고 입력]에서 고객 박스 번호를 넣고 입고하세요")
        st.page_link(_P["receive"], label="원장 입고 입력으로 가기", icon="📥")
    else:
        mi = mine.set_index("lot_id")
        k = st.selectbox("따라갈 LOT", list(mi.index), format_func=lambda x: f"{x} | {mi.status[x]}{' · 작업 중' if mi.work_status[x] == '진행' else ''}", key="pr_lot")
        order = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하", "완료"]
        cur = order.index(mi.status[k]) if mi.status[k] in order else 0
        st.markdown('<div class="flow">' + '<div class="ar">▶</div>'.join(f'<div class="st{" on" if i == cur else ""}"><div class="n">{p}</div><div class="c">{"✅ 끝" if i < cur or p == "완료" == mi.status[k] else "지금" if i == cur else "·"}</div></div>' for i, p in enumerate(order)) + "</div>", unsafe_allow_html=True)
        msg, codes_, where = next_step(mine[mine.lot_id == k].iloc[0], busy)
        with st.container(border=True):
            st.markdown(f"**👉 다음 할 일** · {msg}")
            for c in codes_:
                st.code(c, language=None)
            if codes_:
                a, b = st.columns([1.3, 2], vertical_alignment="center")
                if a.button(f"📷 {'이 번호 찍기' if len(codes_) == 1 else f'{len(codes_)}개 차례로 찍기'}", type="primary", width="stretch", disabled=locked()):
                    if not can_edit():
                        st.error("🔒 보기 전용입니다")
                        st.stop()
                    out = []
                    for c in codes_:
                        try:
                            out.append(call("select fn_scan(%s, %s)", (c, who.worker_id[0])))
                        except DbError as e:
                            out.append(f"🔒 {c} · {e}")
                    st.session_state["flash"] = ("warning" if any(x.startswith(("🔒", "⚠")) for x in out) else "success", "  \n".join(out))
                    st.rerun()
                explain("스캐너 대신입니다. 평소에는 AMR이 옮기고 설비가 찍지만, 멈춘 동안은 직접 찍습니다. [공정 작업 입력] 맨 위 칸에 번호를 넣고 [확인]을 눌러도 똑같습니다")
            go_link(where, "pr")
    with st.expander("지금 설비에 있는 LOT"):
        show_df(busy.drop_duplicates(["equipment_id", "lot_id"]).rename(columns={"name": "설비", "process": "공정", "lot_id": "LOT", "block": "막힘"})[["공정", "설비", "LOT", "막힘"]], "비어 있습니다.")


# =========================================================
# 열처리 온도 (센서 → 이탈 → HOLD)
# =========================================================
def page_furnace():
    page_title("Furnace sensor", "[보전] 열처리 온도 관리", "온도가 벗어나면 로 안 LOT 자동 HOLD")
    explain("센서 값은 가상입니다. HOLD는 품질이 확인한 뒤 풉니다")
    ss = query("select * from v_sensor_status order by equipment_id")
    ev = query("select * from v_sensor_event order by event_id desc limit 200")
    r0 = ss.iloc[0]
    kst = lambda x, f="%m-%d %H:%M": pd.to_datetime(x).tz_convert("Asia/Seoul").strftime(f) if pd.notna(x) else ""
    section("현재 온도", f"설정 온도와의 차이 · 주의 {r0.warn_dev:.0f}℃ · 이탈 {r0.limit_dev:.0f}℃")
    for col, x in zip(st.columns(len(ss)), ss.itertuples()):
        with col, st.container(border=True):
            st.markdown(f"**{x.name}** · {'LOT ' + str(x.lots) + '개 작업 중' if x.lots else '비어 있음'}")
            st.metric("설정보다", "-" if pd.isna(x.dev) else f"{x.dev:+.1f} ℃", help=f"마지막 값 {kst(x.read_at)}")
            {"정상": st.success, "주의": st.warning, "조치 대기": st.warning, "값 없음": st.warning}.get(x.state, st.error)(
                {"정상": "정상", "주의": "주의 · 온도 편차", "조치 대기": "🔒 온도는 돌아옴 · 보전 조치 전이라 투입 막힘", "값 없음": "센서 값이 15분 넘게 안 들어옵니다"}.get(x.state, "🔒 온도 이탈 · 투입 막힘"))

    act, hold = ev[ev.fixed_at.isna()], ev[ev.open_lots > 0]
    tabs = ["온도 그래프", f"① 보전 조치 [보전]{f' · {len(act)}' if len(act) else ''}", f"② HOLD 해제 [품질]{f' · {len(hold)}' if len(hold) else ''}", "이탈 이력"]
    keys = ["graph", "fix", "hold", "log"]
    tab = st.segmented_control("할 일", keys, default="graph", format_func=lambda k: tabs[keys.index(k)], key="fn_tab", label_visibility="collapsed") or "graph"
    name = lambda d: (lambda k: f"#{k} | {d.name[k]} | {kst(d.opened_at[k])} | 최대 {d.peak_dev[k]:+.1f}℃ | LOT {d.open_lots[k]}개 HOLD | {d.state[k]}")
    if tab == "graph":
        hrs = st.segmented_control("기간", [6, 24, 72], default=24, format_func=lambda h: f"{h}시간", key="fn_hrs", label_visibility="collapsed") or 24
        rd = query("""select r.read_at, e.name as 설비, r.dev::float as 차이 from sensor_reading r join equipment e using (equipment_id)
                      where r.read_at > now() - make_interval(hours => %s) order by r.read_at""", (hrs,))
        if rd.empty:
            st.info("이 기간에 들어온 센서 값이 없습니다.")
        else:
            rd["시각"] = pd.to_datetime(rd.read_at).dt.tz_convert("Asia/Seoul").dt.tz_localize(None)
            w, l = float(r0.warn_dev), float(r0.limit_dev)
            top = max(l + 3, rd["차이"].abs().max() + 1)
            for n, d in rd.groupby("설비"):
                lim = alt.Chart(pd.DataFrame({"y": [w, -w, l, -l], "선": ["주의", "주의", "이탈", "이탈"]})).mark_rule(strokeDash=[5, 4]).encode(
                    y="y:Q", color=alt.Color("선:N", scale=alt.Scale(domain=["주의", "이탈"], range=["#F0B44A", "#F06A5A"]), legend=None))
                ln = alt.Chart(d).mark_line(color="#6FA8FF", strokeWidth=2).encode(
                    x=alt.X("시각:T", title=None, axis=alt.Axis(format="%m/%d %H시", labelOverlap=True, tickCount=6)),
                    y=alt.Y("차이:Q", title="설정과의 차이 (℃)", scale=alt.Scale(domain=[-top, top])),
                    tooltip=[alt.Tooltip("시각:T", format="%m-%d %H:%M"), alt.Tooltip("차이:Q", format="+.1f", title="차이 (℃)")])
                st.markdown(f"**{n}**")
                st.altair_chart((lim + ln).properties(height=170), width="stretch")
            st.caption(f"노란 선 = 주의({r0.warn_dev:.0f}℃ 이상이 {r0.warn_min}분), 빨간 선 = 이탈({r0.limit_dev:.0f}℃ 이상이 {r0.limit_min}분). 기준은 가상 값입니다. 한 번만 튄 값은 센서 튐으로 보고 막지 않습니다.")
        with st.expander("온도 이탈 시험 (가상)"):
            explain("5분마다 값이 바뀝니다. 이탈은 약 20분 뒤에 판정되고, 가상이라 텔레그램은 보내지 않습니다. 그냥 두면 가상 공장이 조치와 해제까지 합니다.")
            with st.form("fn_sim"):
                c1, c2 = st.columns(2)
                e = c1.selectbox("설비", list(ss.equipment_id), format_func=lambda k: ss.set_index("equipment_id").name[k], disabled=locked())
                kd = c2.selectbox("종류", ["이탈", "주의", "튐"], format_func={"이탈": "이탈 (HOLD까지)", "주의": "주의 (알람만)", "튐": "한 번 튐 (막지 않음)"}.get, disabled=locked())
                if st.form_submit_button("시작", disabled=locked()):
                    run("select fn_sim_sensor_start(%s, %s)", (e, kd), "{result}")
    elif tab == "fix":
        if act.empty:
            st.success("조치할 온도 이탈이 없습니다.")
        else:
            d = act.set_index("event_id")
            with st.form("fn_fix"):
                k = st.selectbox("온도 이탈", list(d.index), format_func=name(d), disabled=locked())
                c1, c2 = st.columns([1, 2])
                mt = workers_of("보전")
                who = c1.selectbox("조치자 (보전)", list(mt), format_func=lambda x: mt[x], index=None, placeholder="선택하세요", disabled=locked())
                note = c2.text_input("조치 내용 (필수)", placeholder="예: 열전대를 바꾸고 온도 확인", disabled=locked())
                if st.form_submit_button("조치 완료", type="primary", disabled=locked()):
                    if not who or not note.strip():
                        st.error("🔒 조치자와 조치 내용을 모두 입력해야 합니다")
                    else:
                        run("select fn_sensor_fix(%s, %s, %s)", (int(k), who, note), "{result}")
        explain("온도가 두 번 이어서 정상이어야 조치를 마칠 수 있습니다. 조치하면 그 로에 다시 투입할 수 있지만, HOLD는 품질이 풀 때까지 그대로입니다.")
    elif tab == "hold":
        if hold.empty:
            st.success("온도 이탈로 묶인 LOT이 없습니다.")
        else:
            d = hold.set_index("event_id")
            k = st.selectbox("온도 이탈", list(d.index), format_func=name(d), key="fn_hold")
            lots = query("select lot_id, model_id, lot_status, cells, held_at from v_quality_hold where event_id = %s and released_at is null order by lot_id", (int(k),))
            show_df(lots.assign(held_at=lots.held_at.map(kst)).rename(columns={"lot_id": "LOT", "model_id": "모델", "lot_status": "지금 공정", "cells": "셀", "held_at": "HOLD 시각"}))
            with st.form("fn_release"):
                c1, c2 = st.columns([1, 2])
                qs = workers_of("품질")
                who = c1.selectbox("승인자 (품질)", list(qs), format_func=lambda x: qs[x], index=None, placeholder="선택하세요", disabled=locked())
                why = c2.text_input("해제 사유 (필수)", placeholder="예: 표본 두께와 외관 재검사 · 이상 없음", disabled=locked())
                if st.form_submit_button(f"LOT {len(lots)}개 HOLD 해제", type="primary", disabled=locked()):
                    if not who or not why.strip():
                        st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_sensor_release(%s, %s, %s)", (int(k), who, why), "{result}")
        explain("로 안의 작업은 끝까지 하고 꺼냅니다. 꺼낸 LOT은 해제 전까지 외관검사를 시작할 수 없습니다. 온도가 돌아오기 전에는 해제할 수 없습니다.")
    else:
        show_df(ev.assign(**{c: ev[c].map(kst) for c in ("opened_at", "recovered_at", "released_at")}).rename(columns={"event_id": "번호", "name": "설비", "opened_at": "이탈 판정", "peak_dev": "최대 차이(℃)", "lots": "HOLD LOT", "cells": "셀", "recovered_at": "온도 회복", "fixed_by": "조치자", "fix_note": "조치 내용",
                                   "released_by": "해제 승인자", "release_reason": "해제 사유", "released_at": "해제 시각", "state": "상태"})
                [["번호", "상태", "설비", "이탈 판정", "최대 차이(℃)", "HOLD LOT", "셀", "온도 회복", "조치자", "조치 내용", "해제 승인자", "해제 사유", "해제 시각"]], "온도 이탈 기록이 없습니다.")


def page_safety():
    page_title("Near miss", "[안전] 아차사고 · 개선 조치 관리", "등록 → 담당 지정 → 조치 → 완료 확인")
    n = query("select * from v_near_miss order by nm_id desc limit 300")
    op = n[n.status != "완료"]
    metric_row([("담당 지정 대기", f"{int((n.status == '접수').sum())} 건"), ("조치 중", f"{int((n.status == '조치 중').sum())} 건"), ("확인 대기", f"{int((n.status == '확인 대기').sum())} 건"), ("기한 지남", f"{int(op.overdue.fillna(False).sum())} 건"), ("완료", f"{int((n.status == '완료').sum())} 건")])
    tabs = ["진행 현황", "① 등록 [전 부서]", "② 위험도 · 담당 [안전]", "③ 개선 조치 [담당 부서]", "④ 완료 확인 [안전]"]
    tab = st.segmented_control("할 일", tabs, default=tabs[0], key="nm_tab", label_visibility="collapsed") or tabs[0]
    lab = lambda d: (lambda k: f"#{k} | {d.place[k]} | {d.kind[k]} | {d.what[k][:40]}")
    pick = lambda stt: n[n.status == stt].sort_values("nm_id").set_index("nm_id")
    if tab == tabs[0]:
        if n.empty:
            st.info("등록된 아차사고가 없습니다.")
        else:
            v = n.assign(risk=n.risk.fillna("-"), 다음=[f"[{d}]" if pd.notna(d) else "" for d in n.next_dept], 기한=[f"{pd.to_datetime(d):%m-%d}{' ⏰' if o else ''}" if pd.notna(d) else "" for d, o in zip(n.due_date, n.overdue)])
            show_df(v.rename(columns={"nm_id": "번호", "status": "단계", "at": "발생", "place": "장소", "kind": "종류", "what": "내용", "risk": "위험도", "action": "개선 조치", "reporter": "등록자"})[["번호", "단계", "다음", "기한", "위험도", "장소", "종류", "내용", "개선 조치", "등록자", "발생"]])
            c1, c2 = st.columns(2)
            c1.markdown("**장소별 건수**")
            c1.bar_chart(n.place.value_counts(), horizontal=True, color="#F0954A", height=230)
            c2.markdown("**종류별 건수**")
            c2.bar_chart(n.kind.value_counts(), horizontal=True, color="#6FA8FF", height=230)
    elif tab == tabs[1]:
        aw = query("select worker_id, name from worker where active order by worker_id")
        aw = dict(zip(aw.worker_id, aw.name))
        eqs = query("select equipment_id, name from equipment where active order by 1").set_index("equipment_id").name
        with st.form("nm_new"):
            c1, c2, c3 = st.columns(3)
            place = c1.text_input("장소 (필수)", placeholder="예: 가공실, AMR 통로", disabled=locked())
            kind = c2.selectbox("종류", ["베임", "화상", "끼임", "넘어짐", "부딪힘", "떨어짐", "기타"], disabled=locked())
            e = c3.selectbox("관련 설비 (있으면)", list(eqs.index), format_func=lambda k: f"{k} {eqs[k]}", index=None, placeholder="없음", disabled=locked())
            what = st.text_area("무슨 일이 있을 뻔했나요 (필수)", height=80, placeholder="예: 파편 담는 통이 넘쳐 손에 닿을 뻔함", disabled=locked())
            who = st.selectbox("등록자", list(aw), format_func=lambda k: aw[k], index=None, placeholder="선택하세요", disabled=locked())
            if st.form_submit_button("등록", type="primary", disabled=locked()):
                if not who or not place.strip() or not what.strip():
                    st.error("🔒 장소, 내용, 등록자를 모두 입력해야 합니다")
                else:
                    run("select fn_near_report(%s, %s, %s, %s, %s)", (place, e, kind, what, who), "아차사고 #{result} 등록 · [안전]이 담당을 정합니다")
    elif tab == tabs[2]:
        d = pick("접수")
        if d.empty:
            st.success("담당을 정할 아차사고가 없습니다.")
        else:
            with st.form("nm_assign"):
                k = st.selectbox("아차사고", list(d.index), format_func=lab(d), disabled=locked())
                c1, c2, c3, c4 = st.columns(4)
                risk = c1.selectbox("위험도", ["상", "중", "하"], index=1, disabled=locked())
                dept = c2.selectbox("조치할 부서", ["보전", "제조", "생산기술", "품질", "생산관리"], disabled=locked())
                due = c3.date_input("기한", today_kst() + timedelta(days=3), disabled=locked())
                sw = workers_of("안전")
                who = c4.selectbox("담당자 (안전)", list(sw), format_func=lambda w: sw[w], disabled=locked())
                if st.form_submit_button("담당 지정", type="primary", disabled=locked()):
                    run("select fn_near_assign(%s, %s, %s, %s, %s)", (int(k), who, risk, dept, due), "{result}")
    elif tab == tabs[3]:
        d = pick("조치 중")
        if d.empty:
            st.success("조치할 아차사고가 없습니다.")
        else:
            k = st.selectbox("아차사고", list(d.index), format_func=lambda x: f"[{d.owner_dept[x]}] " + lab(d)(x), key="nm_act")
            if d.return_note[k]:
                st.warning(f"돌아온 조치입니다 · {d.return_note[k]}")
            with st.form("nm_action"):
                ow = workers_of(d.owner_dept[k])
                act = st.text_area("개선 조치 내용 (필수)", height=80, placeholder="예: 모퉁이에 거울을 달고 AMR 속도를 낮춤", disabled=locked())
                who = st.selectbox(f"조치자 ({d.owner_dept[k]})", list(ow), format_func=lambda w: ow[w], index=None, placeholder="선택하세요", disabled=locked())
                if st.form_submit_button("조치 등록", type="primary", disabled=locked()):
                    if not who or not act.strip():
                        st.error("🔒 조치 내용과 조치자를 모두 입력해야 합니다")
                    else:
                        run("select fn_near_action(%s, %s, %s)", (int(k), who, act), "{result}")
    else:
        d = pick("확인 대기")
        if d.empty:
            st.success("확인할 개선 조치가 없습니다.")
        else:
            k = st.selectbox("개선 조치", list(d.index), format_func=lab(d), key="nm_conf")
            st.markdown(f"**조치** {html.escape(d.action[k])} · {d.action_by[k]}")
            with st.form("nm_confirm"):
                c1, c2 = st.columns([1, 2])
                sw = workers_of("안전")
                who = c1.selectbox("확인자 (안전)", list(sw), format_func=lambda w: sw[w], disabled=locked())
                note = c2.text_input("돌려보낼 때 이유", disabled=locked())
                a, b = st.columns(2)
                y = a.form_submit_button("완료 확인", type="primary", width="stretch", disabled=locked())
                x = b.form_submit_button("다시 조치", width="stretch", disabled=locked())
                if y or x:
                    run("select fn_near_confirm(%s, %s, %s, %s)", (int(k), who, bool(y), note), "{result}")


# =========================================================
# 출하 박스 · 재포장
# =========================================================
def split_text(total, per):
    n, rest = divmod(int(total), int(per))
    return " + ".join(([f"{per}셀 × {n}개"] if n else []) + ([f"{rest}셀 1개"] if rest else []))


def codes(raw):
    return list(dict.fromkeys(x.upper() for x in re.split(r"[\s,;]+", (raw or "").strip()) if x))


def page_box():
    page_title("Shipping", "출하 작업 입력", "상차 · 재포장 · 박스 찾기")
    explain("박스당 수량이 바뀌면 박스 번호만 새로 받고, 셀 ID와 QR은 그대로입니다")
    live = query("select * from v_ship_box where status = '포장됨' order by packed_at, box_no")
    ask = query("select * from v_repack where status = '지시' order by requested_at")
    out = query("select count(*)::int as n, coalesce(sum(qty), 0)::int as q from ship_box where status = '상차됨' and loaded_at >= date_trunc('day', now() at time zone 'Asia/Seoul') at time zone 'Asia/Seoul'").iloc[0]
    metric_row([("상차 대기", f"{len(live):,} 박스"), ("상차 대기 셀", f"{int(live.qty.sum()) if len(live) else 0:,}"), ("재포장 지시 중", f"{len(ask):,} 건"), ("오늘 상차", f"{out.n:,} 박스")])
    explain("포장·출하가 끝나면 박스가 생기고, 매일 17시에 상차합니다. 재포장은 상차 전까지만 됩니다.")
    tabs = ["상차 대기", "", "재포장" + (f" · {len(ask)}" if len(ask) else ""), "상차", "재포장 이력", "박스 조회"]
    view = [tabs[0], tabs[3], tabs[2], tabs[5], tabs[4]]
    if len(ask):
        st.warning("📦 기다리는 재포장 " + " · ".join(f"#{a} {o} {n}박스" for a, o, n in zip(ask.repack_id, ask.order_no, ask.old_n)) + " → 재포장에서 이전 박스를 찍으면 끝납니다")
    tab = st.segmented_control("할 일", view, default=view[0], key=f"box_tab_{len(ask)}", label_visibility="collapsed") or view[0]
    if tab == tabs[0]:
        if live.empty:
            st.info("상차를 기다리는 박스가 없습니다.")
        else:
            g = live.groupby(["order_no", "customer_id", "model_id"], dropna=False).agg(박스=("box_no", "size"), 셀=("qty", "sum"), 막힌_박스=("block", "count")).reset_index()
            show_df(g.rename(columns={"order_no": "수주", "customer_id": "고객사", "model_id": "모델", "막힌_박스": "막힌 박스"}))
            show_df(live.rename(columns={"box_no": "출하 박스", "order_no": "수주", "model_id": "모델", "qty": "셀", "lot_ids": "담긴 LOT (셀)", "packed_at": "포장시각", "prev_boxes": "이전 박스", "block": "상차 막힘 이유"})[["출하 박스", "수주", "모델", "셀", "담긴 LOT (셀)", "포장시각", "상차 막힘 이유", "이전 박스"]])
    elif tab == tabs[2]:
        if ask.empty:
            st.info("기다리는 재포장 지시가 없습니다.")
        else:
            ai = ask.set_index("repack_id")
            i = st.selectbox("재포장 지시", list(ai.index), format_func=lambda k: f"#{k} | {ai.order_no[k]} | {ai.old_n[k]}박스 {ai.cells[k]:,}셀 → {split_text(ai.cells[k], ai.new_qty[k])}", key="rp_pick")
            x = ai.loc[i]
            st.markdown(f"**요청** {html.escape(x.reason)} · {x.requested_by}")
            st.code(x.old_boxes.replace(", ", "\n"), language=None)
            with st.form("rp_do"):
                raw = st.text_area("이전 박스 번호를 모두 찍으세요", height=110, placeholder="스캐너로 계속 찍어도 됩니다 (한 줄에 하나)", disabled=locked())
                ws = {k: v for k, v in workers_of("제조").items() if "반장" not in v}
                w = st.selectbox("작업자 (제조)", list(ws), index=None, placeholder="선택하세요", format_func=lambda k: ws[k], disabled=locked())
                if st.form_submit_button("재포장 완료 → 새 박스 번호 받기", type="primary", disabled=locked()):
                    if not w:
                        st.error("🔒 작업자를 선택하세요")
                    else:
                        run("select fn_repack_done(%s, %s, %s)", (int(i), codes(raw), w), "{result}")
    elif tab == tabs[3]:
        with st.form("box_load"):
            raw = st.text_area("상차할 박스 번호", height=130, placeholder="스캐너로 계속 찍어도 됩니다 (한 줄에 하나)", disabled=locked())
            ws = {k: v for k, v in workers_of("제조").items() if "반장" not in v}
            w = st.selectbox("작업자 (제조)", list(ws), index=None, placeholder="선택하세요", format_func=lambda k: ws[k], disabled=locked())
            if st.form_submit_button("상차", type="primary", disabled=locked()):
                if not w:
                    st.error("🔒 작업자를 선택하세요")
                else:
                    run("select fn_box_load(%s, %s)", (codes(raw), w), "{result}")
        explain("해체된 예전 번호를 찍거나, 재포장 중이거나 클레임 의심 셀이 든 박스를 찍으면 막힙니다. 하나라도 막히면 아무것도 상차되지 않습니다.")
    elif tab == tabs[4]:
        h = query("select * from v_repack order by requested_at desc limit 60")
        if h.empty:
            st.info("재포장 이력이 없습니다.")
        else:
            h["박스"] = [f"{a} → {int(b)}" if s == "완료" else f"{a} → -" for a, b, s in zip(h.old_n, h.new_n, h.status)]
            show_df(h.rename(columns={"repack_id": "번호", "requested_at": "지시시각", "order_no": "수주", "cells": "셀", "new_qty": "박스당 (새)", "reason": "고객 요청", "requested_by": "지시", "done_by": "작업 / 취소", "done_at": "끝난 시각", "status": "상태"})[["번호", "지시시각", "수주", "박스", "셀", "박스당 (새)", "고객 요청", "지시", "작업 / 취소", "끝난 시각", "상태"]])
            hi = h.set_index("repack_id")
            k = st.selectbox("자세히", list(hi.index), format_func=lambda v: f"#{v} | {hi.order_no[v]} | {hi['박스'][v]} 박스 | {hi.status[v]}", key="rp_hist")
            a, b = st.columns(2)
            a.markdown("**이전 박스 (해체됨)**" if hi.status[k] == "완료" else "**대상 박스**")
            a.code("\n".join(f"{n}  {q}셀" for n, q in zip(hi.old_boxes[k].split(", "), hi.old_sizes[k].split(" + "))), language=None)
            b.markdown("**새 박스**")
            b.code("\n".join(f"{n}  {q}셀" for n, q in zip(hi.new_boxes[k].split(", "), hi.new_sizes[k].split(" + "))) if hi.new_boxes[k] else (f"지시 취소 · {hi.drop_reason[k]}" if hi.status[k] == "취소" else "작업 대기"), language=None)
    elif tab == tabs[5]:
        no = st.text_input("출하 박스 번호", placeholder="예: SB-261227-001 · 일부만 입력해도 됩니다 · 해체된 이전 번호도 됩니다", key="box_find").strip().upper()
        if no:
            f = query("select * from v_ship_box where box_no like %s order by box_no desc limit 30", ("%" + re.sub(r"[%_\\]", "", no) + "%",))
            if f.empty:
                st.warning("해당 박스를 찾을 수 없습니다.")
            else:
                fi = f.set_index("box_no")
                k = st.selectbox("찾은 박스", list(fi.index), format_func=lambda v: f"{v} | {fi.status[v]} | {fi.qty[v]}셀") if len(f) > 1 else f.box_no[0]
                x = fi.loc[k]
                metric_row([("상태", x.status), ("셀", f"{x.qty:,}"), ("수주", x.order_no or "-"), ("담긴 LOT", f"{x.lots} 개")])
                kst = lambda v: pd.to_datetime(v).tz_convert("Asia/Seoul").strftime("%m-%d %H:%M") if pd.notna(v) else "-"
                st.markdown(f"포장 **{kst(x.packed_at)}** · 상차 **{kst(x.loaded_at)}**" + (f" · 해체 **{kst(x.opened_at)}** ({x.open_reason})" if x.status == "해체됨" else ""))
                if x.prev_boxes:
                    st.info(f"이전 박스 · {x.prev_boxes}")
                if x.next_boxes:
                    st.warning(f"해체된 번호입니다 · 새 박스 {x.next_boxes}")
                show_df(query("""select c.current_qr as "QR", c.cell_id as "셀 ID", x.lot_id as "LOT", l.box_id as "원장 박스", rb.cust_box_no as "고객 원장 박스 번호", c.status as 상태
                                 from ship_box_lot x cross join lateral unnest(x.cells) u(cell_id) join cell c on c.cell_id = u.cell_id join lot l on l.lot_id = c.lot_id left join raw_box rb on rb.box_id = l.box_id
                                 where x.ship_box_id = %s order by 2""", (int(x.ship_box_id),)))


# =========================================================
# 화면 안내: 누가 무엇을 하나
# =========================================================
def page_guide():
    page_title("Who does what", "화면 안내", "부서별 담당 화면과 업무 범위")
    explain("다른 부서가 누르면 DB에서 막힙니다")
    names = _P
    me = st.segmented_control("담당 부서", ROLES, key="gd_role", default="작업자") or "작업자"
    todo = [(k, b, t) for k, (_, a) in USE.items() for r_, b, t in a if r_ == me and k in names]
    section(f"{me} · 담당 업무", "누르면 그 화면으로 갑니다")
    for k, b, t in todo:
        c1, c2 = st.columns([1, 2], vertical_alignment="center")
        c1.page_link(names[k])
        c2.markdown(f"{'✅ 승인' if t == '승인' else '✋ 입력'} · {b}")
    explain("👀 조회 화면은 누구나 봅니다: " + " · ".join(names[k].title for k in USE if USE[k][0] == "조회" and k in names))
    section("화면별 담당 업무", "✋ 입력 · ✅ 승인")
    rows, last = "", None
    for g, label in _G.items():
        for k in [k for k in USE if USE[k][0] == g and k in _P]:
            p, acts = _P[k], USE[k][1]
            if g != last:
                rows += f'<tr class="g"><td colspan="{len(ROLES) + 1}">{label}</td></tr>'
                last = g
            if not acts:
                rows += f'<tr><td>{p.title}</td><td colspan="{len(ROLES)}">👀 보기만 · 주로 {LOOK[k]}</td></tr>'
                continue
            rows += f"<tr><td>{p.title}</td>" + "".join('<td class="on">' + "<br>".join(f"{'✅' if t == '승인' else '✋'} {b}" for a, b, t in acts if a == r_) + "</td>" if any(a == r_ for a, _, _ in acts) else '<td class="no">·</td>' for r_ in ROLES) + "</tr>"
    st.markdown('<div style="overflow-x:auto"><table class="rt"><tr><th>화면</th>' + "".join(f'<th style="color:{ROLE_COLOR[r_]}">{r_}</th>' for r_ in ROLES) + f"</tr>{rows}</table></div>", unsafe_allow_html=True)


# =========================================================
# 재고 · 간이 ERP 대조
# =========================================================
def page_stock():
    page_title("Stock & ERP", "[MES 담당자] 재고 · ERP 대조 관리", "MES 수량과 ERP 수량 비교 (매일 00:10)")
    s = query("select * from v_stock order by ord, model_id")
    section("현재 재고", "원장은 장, 나머지는 셀")
    show_df(s.rename(columns={"item": "재고", "model_id": "모델", "mes_qty": "MES", "erp_qty": "ERP", "diff": "차이"})[["재고", "모델", "MES", "ERP", "차이"]])
    explain("원장 입고 +원장 → 가공 시작 −원장 → 외관검사 합격 +반제품 → 필름포장 시작 −반제품 → 포장검사 합격 +완제품 → 출하 확정 −완제품 · B급은 반제품이 아니라 재작업 재공")
    last = query("select max(checked_at) t, count(*) filter (where diff <> 0)::int bad from erp_recon where day = (select max(day) from erp_recon)").iloc[0]
    if pd.isna(last.t):
        st.info("아직 대조한 적이 없습니다.")
    else:
        msg = f"마지막 대조 {pd.to_datetime(last.t).tz_convert('Asia/Seoul'):%m-%d %H:%M} · " + ("모두 일치" if not last.bad else f"차이 {int(last.bad)}건")
        (st.error if last.bad else st.success)(msg)
    if can_edit():
        if st.button("지금 대조"):
            run("select fn_erp_recon()", (), "{result}")
    st.divider()
    section("전송 실패", "다시 보내도 한 번만 들어감")
    f = query("select id, created_at, kind, item, model_id, lot_id, qty, tries, error from erp_tx where status <> '완료' order by id")
    if f.empty:
        st.success("실패한 전송이 없습니다.")
    else:
        show_df(f.rename(columns={"id": "번호", "created_at": "발생", "kind": "내용", "item": "재고", "model_id": "모델", "lot_id": "LOT", "qty": "수량", "tries": "시도", "error": "이유"}))
        fi = f.set_index("id")
        if can_edit():
            with st.form("resend"):
                i = st.selectbox("다시 보낼 건", list(fi.index), format_func=lambda x: f"#{x} | {fi.loc[x, 'kind']} | {fi.loc[x, 'lot_id']} | {int(fi.loc[x, 'qty']):+,}")
                if st.form_submit_button("재전송", type="primary"):
                    run("select fn_erp_resend(%s)", (int(i),), "{result}")
    with st.expander("전송 기록 · 실패 시연" if can_edit() else "전송 기록"):
        show_df(query("""select created_at as 시각, kind as 내용, item as 재고, model_id as 모델, lot_id as "LOT", qty as 수량, status as 상태 from erp_tx order by id desc limit 60"""), "전송 기록이 없습니다.")
        if can_edit() and st.button("다음 전송 1건 실패시키기 (시연)"):
            run("select fn_erp_fail_demo(1)", (), "{result}")
    st.divider()
    section("반제품 LOT", "필름포장을 기다리는 셀")
    show_df(query("""select semi_id as "반제품 LOT", lot_id as "원래 LOT", carrier_id as 지그, qty as "입고 셀", in_at as 입고, out_at as "출고 (필름포장)" from semi_lot
                     where out_at is null or out_at > now() - interval '1 day' order by out_at nulls first, semi_id desc limit 60"""), "반제품 기록이 없습니다.")


def makeup_section():
    mk = query("select * from v_makeup where status in ('계획 대기', '계획됨') order by status, due_date, id")
    section("보충 투입", "폐기한 만큼 다음 계획에 추가")
    if mk.empty:
        st.success("보충할 수주가 없습니다.")
    ws = workers_of("생산관리")
    for r in mk.itertuples():
        with st.container(border=True):
            st.markdown(f"**{r.order_no}** · {r.model_id} · 폐기한 LOT {r.scrap_lot_id} · 납기 {r.due_date:%m-%d}")
            left = (r.due_date - today_kst()).days
            metric_row([("폐기한 셀", f"{int(r.cells):,} 셀"), ("수주 잔량", f"{int(r.remaining):,} 셀"), ("그중 재공", f"{int(r.wip):,} 셀"),
                        ("납기까지", "오늘" if left == 0 else f"{left}일" if left > 0 else f"{-left}일 지남"), ("상태", r.status)])
            if r.status == "계획됨":
                st.info(f"{r.plan_date:%m-%d} 계획에 넣었습니다 ({r.planned_by}) · 그날 [원장 입고 입력]에서 입고하세요. 날짜를 바꾸려면 다시 저장하면 됩니다.")
            if can_edit():
                with st.form(f"makeup_{r.id}"):
                    c1, c2, c3 = st.columns([1, 1, 2])
                    w = c1.selectbox("담당자 (생산관리)", list(ws), index=None, placeholder="선택하세요", format_func=lambda x: ws[x])
                    d = c2.date_input("투입일", value=max(today_kst() + timedelta(days=1), r.plan_date or today_kst()), min_value=today_kst())
                    note = c3.text_input("비고 / 안 넣는 사유", placeholder="예: 여유 셀로 채울 수 있음")
                    op = st.radio("처리", ["다음 계획에 넣기", "투입 안 함"], horizontal=True, captions=["투입한 다음 날 안에 출하되는 것이 보통입니다", "사유를 꼭 적어야 합니다"])
                    if st.form_submit_button("저장", type="primary"):
                        if not w or (op == "투입 안 함" and not note.strip()):
                            st.error("🔒 담당자를 고르고, 투입하지 않을 때는 사유를 적어야 합니다")
                        elif op == "투입 안 함":
                            run("select fn_makeup_skip(%s, %s, %s)", (int(r.id), w, note), "{result}")
                        else:
                            run("select fn_makeup_plan(%s, %s, %s, %s)", (int(r.id), w, d, note), "{result}")
    with st.expander("보충 이력"):
        show_df(query("""select order_no as 수주, scrap_lot_id as "폐기한 LOT", cells as "폐기 셀", status as 처리, planned_by as 담당, plan_date as 투입일,
                                new_lot_id as "채운 LOT", new_lot_status as "지금 공정", note as 비고 from v_makeup order by id desc limit 40"""), "보충 이력이 없습니다.")


def page_order():
    page_title("Sales Order", "[생산관리] 수주 관리", "수주 등록 · 진행률 · 납기")
    o = query("select * from v_order_progress order by due_date desc, order_no desc")
    if not o.empty:
        metric_row([("진행 중 수주", f"{int(o.status.isin(['접수', '생산 중']).sum())} 건"),
                    ("납기 지연", f"{int((o.status == '지연').sum())} 건"),
                    ("출하 완료", f"{int((o.status == '출하 완료').sum())} 건"),
                    ("지연 완료", f"{int((o.status == '지연 완료').sum())} 건"),
                    ("누적 출하 셀", f"{int(o.shipped.sum()):,}")])
    if can_edit():
        section("수주 등록", "등록한 뒤에는 고칠 수 없음")
        models = query("select m.model_id, c.name as customer from model m join customer c using (customer_id) order by 1")
        mi = models.set_index("model_id")
        with st.form("order"):
            c1, c2, c3 = st.columns(3)
            model = c1.selectbox("모델", models.model_id, format_func=lambda m: f"{m} | {mi.loc[m, 'customer']}")
            qty = c2.number_input("수량 (셀)", min_value=100, step=100, value=1900)
            due = c3.date_input("납기", value=today_kst() + timedelta(days=7), min_value=today_kst())
            if st.form_submit_button("수주 등록", type="primary"):
                run("select fn_order_create(%s, %s, %s)", (model, int(qty), due), "수주 {result} 등록 · 원장 입고에서 LOT을 만드세요")
    st.divider()
    section("수주 진행 현황", "진행률 = 출하 ÷ 수주")
    if o.empty:
        st.info("수주가 없습니다.")
        return
    st.dataframe(
        o.rename(columns={"order_no": "수주", "customer_id": "고객사", "model_id": "모델", "order_qty": "수주 수량",
                          "due_date": "납기", "lots": "LOT", "shipped": "출하", "wip": "재공", "remaining": "잔량",
                          "progress_pct": "진행률", "status": "상태"})
         [["수주", "상태", "고객사", "모델", "수주 수량", "납기", "LOT", "출하", "재공", "잔량", "진행률"]],
        width="stretch", hide_index=True,
        column_config={"진행률": st.column_config.ProgressColumn("진행률", min_value=0, max_value=100, format="%.0f%%")})


# =========================================================
# 1. 원장 입고
# =========================================================
def page_receive():
    page_title("Receiving", "원장 입고 입력", "박스 1개 = LOT 5개")
    section("원장 입고")
    explain("고객이 붙인 박스 번호를 찍으면 우리 박스 번호와 짝이 지어져, 나중에 어느 번호로도 찾을 수 있습니다. 박스를 입고하면 지그 1개(원장 10장, 셀 100개)마다 LOT이 하나씩 만들어집니다. 셀 ID는 가공이 끝나 지그에 앉을 때 생기고, 박스 · 지그 · 행 · 열로 되어 있습니다 (예: L-261227-02-3-07-04 = 3번 지그 7행 4열)")
    orders = query("""select order_no, model_id, customer_id, remaining, due_date, status from v_order_progress
                      where status in ('접수','생산 중','지연') order by due_date, order_no""")
    if orders.empty:
        st.info("진행 중인 수주가 없습니다. 먼저 [수주 관리] 화면에서 수주를 등록하세요.")
    else:
        oi = orders.set_index("order_no")
        with st.form("receive"):
            order_no = st.selectbox("▼ 수주 선택 (모델은 수주를 따라갑니다)", orders.order_no,
                                    format_func=lambda o: f"{o} | {oi.loc[o, 'model_id']} · {oi.loc[o, 'customer_id']} | "
                                                          f"남은 {int(oi.loc[o, 'remaining']):,}셀 | 납기 {oi.loc[o, 'due_date']} | {oi.loc[o, 'status']}", disabled=locked())
            box_no = st.text_input("고객 박스 번호", placeholder="원장 박스에 붙어 있는 바코드를 찍으세요", max_chars=40, disabled=locked())
            over = st.checkbox("수주 수량을 넘겨도 입고합니다 (경고가 떴을 때만)", disabled=locked())
            if st.form_submit_button("입고", type="primary", disabled=locked()):
                run("select fn_receive_for_order(%s, %s, %s)", (order_no, over, box_no), f"고객 번호 {html.escape(box_no.strip().upper())} → " + "우리 박스 {result} 입고 완료 · 가공 대기" + (" · 수주 수량 초과 입고" if over else ""))
    mk = query("select id, order_no, model_id, scrap_lot_id, plan_date from v_makeup where status = '계획됨' order by plan_date, id")
    if not mk.empty:
        st.divider()
        section("보충 투입 입고", "폐기한 LOT을 채우는 건")
        mi = mk.set_index("id")
        with st.form("makeup_receive"):
            pick = st.selectbox("▼ 보충 건", mk.id, format_func=lambda i: f"{mi.loc[i, 'plan_date']:%m-%d} 투입 | {mi.loc[i, 'order_no']} · {mi.loc[i, 'model_id']} | {mi.loc[i, 'scrap_lot_id']} 폐기분", disabled=locked())
            mk_no = st.text_input("고객 박스 번호", placeholder="원장 박스에 붙어 있는 바코드를 찍으세요", max_chars=40, key="mk_box_no", disabled=locked())
            if st.form_submit_button("보충 LOT 입고", type="primary", disabled=locked()):
                run("select fn_makeup_receive(%s, %s)", (int(pick), mk_no), "{result} 입고 완료 · 가공 대기")
    st.divider()
    section("가공 대기")
    show_df(query("""select b.cust_box_no as "고객 박스 번호", q.box_id as "우리 박스 번호", count(*)::int as "LOT(지그)", sum(q.sheet_count)::int as "원장(장)", min(q.model_id) as 모델, min(q.created_at) as 입고시각
                     from v_work_queue q join raw_box b using (box_id) where q.process = '가공' and q.work_status = '대기' group by 1, 2 order by 6"""),
            "가공 대기 중인 박스가 없습니다.")
    receive_cancel()


def canceled_lots(box=None):
    """입고를 취소한 LOT → (언제, 누가, 왜). DB에 아직 없으면 빈 것으로 본다"""
    d = soft("""select x.lot_id, x.canceled_at, w.name, x.reason from lot_cancel x join worker w using (worker_id)""" + (" where x.box_id = %s" if box else ""), (box,) if box else None)
    return {r.lot_id: (r.canceled_at, r.name, r.reason) for r in d.itertuples(index=False)} if len(d) else {}


def receive_cancel():
    if "n" not in soft("select count(*)::int as n from lot_cancel").columns:
        return
    st.divider()
    section("입고 · LOT 등록 취소", "가공을 시작하기 전까지")
    w = query("""select b.box_id, b.cust_box_no, b.model_id, l.lot_id, l.status = '가공' and not exists (select 1 from process_history h where h.lot_id = l.lot_id) as ok
                 from raw_box b join lot l using (box_id) where b.box_id in (select q.box_id from v_work_queue q where q.process = '가공' and q.work_status = '대기') and not exists (select 1 from lot_cancel x where x.lot_id = l.lot_id)
                 order by b.received_at desc, l.lot_id""")
    if w.empty or not w.ok.any():
        st.info("취소할 수 있는 박스가 없습니다 (가공을 시작한 LOT은 취소할 수 없습니다).")
    else:
        bi = w.drop_duplicates("box_id").set_index("box_id")
        b = st.selectbox("박스", list(bi.index), index=None, placeholder="취소할 박스를 고르세요", format_func=lambda k: f"{k} | {bi.cust_box_no[k]} · {bi.model_id[k]}", key="rc_box", disabled=locked())
        if b:
            mine = w[w.box_id == b]
            can, gone = mine[mine.ok].lot_id.tolist(), mine[~mine.ok].lot_id.tolist()
            if gone:
                st.warning(f"이미 시작한 LOT {len(gone)}개는 취소할 수 없습니다 · {', '.join(gone)}")
            with st.form(f"receive_cancel_{b}"):
                lots = st.multiselect("취소할 LOT (다 고르면 박스 통째로 취소)", can, default=can, key=f"rc_lots_{b}", disabled=locked())
                c1, c2 = st.columns([1, 2])
                ws = workers_of("제조")
                who = c1.selectbox("취소하는 사람 [제조]", list(ws), index=None, placeholder="선택하세요", format_func=lambda k: ws[k], key=f"rc_who_{b}", disabled=locked())
                why = c2.text_input("취소 사유 (필수)", placeholder="예: 수주를 잘못 고름", key=f"rc_why_{b}", disabled=locked())
                if st.form_submit_button("등록 취소", type="primary", disabled=locked()):
                    if not lots or not who or not why.strip():
                        st.error("🔒 LOT, 취소하는 사람, 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_receive_cancel(%s, %s, %s, %s)", (b, lots, who, why), "{result}")
        explain("취소하면 원장 재고, ERP, 수주 투입 수량에서 함께 빠집니다 · 박스를 통째로 취소하면 같은 고객 박스 번호로 다시 입고할 수 있습니다")
    h = query("""select x.canceled_at as "취소 시각", x.box_id as "우리 박스 번호", x.cust_box_no as "고객 박스 번호", string_agg(right(x.lot_id, 2), ' ' order by x.lot_id) as "LOT", max(x.order_no) as 수주, max(w.name) as "취소한 사람", max(x.reason) as "취소 사유"
                 from lot_cancel x join worker w using (worker_id) group by 1, 2, 3 order by 1 desc limit 20""")
    if len(h):
        with st.expander(f"취소 이력 (최근 {len(h)}건)"):
            show_df(h)


# =========================================================
# 2. 공정 작업 (작업 시작 → HOLD/재개 → 작업 종료)
# =========================================================
def scan_box():
    """바코드를 찍으면 시작 / 종료를 DB가 판단한다. 스캐너는 글자 + Enter 를 보내므로 입력칸 하나면 된다."""
    ws = workers()
    with st.container(border=True):
        section("LOT 바코드 스캔", "대기 중이면 시작, 작업 중이면 종료")
        c1, c2 = st.columns([1, 3])
        wk = c1.selectbox("작업자", list(ws), format_func=lambda w: ws[w], key="scan_worker", disabled=locked())
        with c2.form("scan", clear_on_submit=True, border=False):
            a, b = st.columns([4, 1], vertical_alignment="bottom")
            code = a.text_input("LOT 바코드", placeholder="여기에 커서를 두고 스캔 (LOT 번호 + Enter)", key="scan_code", disabled=locked())
            ok = b.form_submit_button("확인", type="primary", width="stretch", disabled=locked())
        if ok and code.strip():
            run("select fn_scan(%s, %s)", (code, wk), "{result}")
        r = query("select process, entries, hand, hand_pct from v_entry_ratio where process = '전체'")
        if not r.empty and r.entries[0]:
            st.caption(f"최근 7일 수동 입력 비율 **{r.hand_pct[0]:.1f}%** · 입력 {int(r.entries[0]):,}건 중 {int(r.hand[0]):,}건")


def mix_rule(short=True):
    """열처리 회차 섞기: 기본은 금지, 고객이 승인한 제품만 [품질]이 예외로 등록"""
    live = query("""select a.customer_id, c.name, a.basis, w.name as who, a.approved_at,
                           (select string_agg(m.model_id, ', ' order by m.model_id) from model m where m.customer_id = a.customer_id) as models
                    from mix_approval a join customer c using (customer_id) join worker w on w.worker_id = a.approved_by where a.revoked_at is null order by 1""")
    if short:
        st.caption("회차 혼적 · " + (f"예외 고객 {len(live)}곳" if len(live) else "예외 없음 (다른 박스는 섞지 않음)") + " · 예외 등록은 [열처리 회차 혼적 예외 관리]에서 [품질]이 합니다")
    else:
        explain("섞어 넣으려면 어느 셀이 어느 박스 · 지그 · 회차 · 로 안 자리에 있었는지 고객에게 보여 줄 수 있어야 합니다. 고객이 승인한 근거가 있을 때만 [품질]이 풀 수 있고, 모델이 다르면 예외도 없습니다.")
        if len(live):
            show_df(live.rename(columns={"customer_id": "고객", "name": "고객명", "basis": "승인 근거", "who": "등록 [품질]", "approved_at": "등록시각", "models": "모델"}))
        cs = query("select customer_id, name from customer order by 1").set_index("customer_id")["name"]
        ws = workers_of("품질")
        with st.form("mix_rule"):
            c1, c2 = st.columns(2)
            cu = c1.selectbox("고객", list(cs.index), format_func=lambda x: f"{x} · {cs[x]} · 지금 {'예외 허용' if x in set(live.customer_id) else '섞지 않음'}", disabled=locked())
            wk = c2.selectbox("[품질] 담당", list(ws), format_func=lambda w: ws[w], disabled=locked())
            note = st.text_input("근거 (필수)", placeholder="예: 고객 승인서 번호와 날짜 / 거둘 때는 이유", disabled=locked())
            b1, b2 = st.columns(2)
            allow, stop = b1.form_submit_button("예외 등록", width="stretch", disabled=locked()), b2.form_submit_button("예외 거두기", width="stretch", disabled=locked())
            if allow or stop:
                run("select fn_mix_set(%s, %s, %s, %s)", (cu, wk, bool(allow), note), "{result}")


def page_mix():
    page_title("Mixing rule", "[품질] 열처리 회차 혼적 예외 관리", "고객이 승인한 제품만 예외")
    mix_rule(False)


def lot_process(proc):
    q = query("select * from v_work_queue where process = %s order by due_date nulls last, ready_at nulls first, lot_id", (proc,))
    done_today = int(query("select count(*) n from v_work_done where process = %s and ended_at::date = current_date", (proc,))["n"][0])
    metric_row([("대기 LOT", int((q.work_status == "대기").sum())), ("진행 중", int((q.work_status == "진행").sum())),
                ("HOLD", int((q.work_status == "HOLD").sum())), ("오늘 완료", done_today)])

    # ---------- 대기 LOT
    section("대기 LOT", "납기 급한 순")
    held = q[q.qhold]
    if not held.empty:
        st.error("🔒 품질 HOLD · 작업 시작 · 재개 · 출하가 막혀 있습니다: "
                 + ", ".join(f"{h.lot_id} ({h.qhold_claims})" for h in held.itertuples()) + " · 해제는 [품질] (클레임은 [클레임 · 반품 관리], 온도 이탈은 [열처리 온도 관리], 수량 다름은 [정합성 관리])")
    wait = q[(q.work_status == "대기") & ~q.qhold]
    if proc == "필름포장" and (q.film_wait.notna()).any():
        lim = int(q.film_limit.iloc[0])
        over = q[q.film_wait > lim]
        st.caption(f"외관검사가 끝나고 {lim}분 안에 필름포장을 시작해야 합니다 · "
                   + " / ".join(f"{r.lot_id} {int(r.film_wait)}분째" for r in q[q.film_wait.notna()].itertuples()))
        if not over.empty:
            st.warning(f"⏱️ 대기시간 초과 · 필름포장이 막혔습니다: {', '.join(over.lot_id)} · 재세정하면 재검사 없이 바로 필름포장할 수 있습니다 (B급 재작업 횟수에는 들어가지 않습니다)")
            with st.form("reclean"):
                pick = st.selectbox("재세정할 LOT", list(over.lot_id), disabled=locked())
                if st.form_submit_button("재세정 보내기", type="primary", disabled=locked()):
                    run("select fn_reclean_send(%s)", (pick,), "{result}")
    rc = soft("select equipment_id, model_id, round(temp_set)::int as temp from v_furnace_recipe").set_index("equipment_id") if proc == "열처리" else pd.DataFrame()
    eqs = query("""select e.equipment_id, e.name, e.status, e.models, e.kind, coalesce(p.lot_id, '') busy
                   from v_equipment e left join process_history p on p.equipment_id = e.equipment_id and p.ended_at is null and p.started_at > now() - interval '24 hours'
                   where e.process = %s and e.active order by 1""", (proc,)).drop_duplicates("equipment_id")
    if len(rc):                                            # 열처리기는 전용이 아니라 지금 걸린 조건으로 가린다
        eqs["name"] = [f"{n} · {rc.loc[i, 'model_id'].replace('DP-', '')} 조건 {rc.loc[i, 'temp']}℃" if i in rc.index else n for i, n in zip(eqs.equipment_id, eqs.name)]
        explain("로에 걸린 조건과 다른 모델은 투입이 막힙니다 · 조건은 생산계획에 맞춰 [잡체인지 관리]의 스케줄표대로 바꿉니다")
    if proc == "세정":
        explain("REWORK LOT의 세정과, 필름포장 대기시간을 넘긴 LOT의 재세정을 합니다 · REWORK LOT은 [B급 · REWORK LOT 입력]에서 이전 QR을 전부 스캔해야 시작할 수 있습니다 (인터락)")
    if proc == "가공":
        free = int(query("select count(*) n from carrier where status = '사용 가능'")["n"][0])
        explain(f"가공이 끝나면 LOT마다 사용 가능한 지그 1개가 자동으로 배정됩니다 · 현재 사용 가능 지그 {free:,}개")
    if proc == "열처리":
        explain("인터락 · 세척 · 검사를 마친 지그만 투입할 수 있습니다 · 청소 주기가 지난 호기는 막힙니다")
        explain("한 회차에 지그 5개까지 · 기본은 같은 원장 박스의 지그만 · 돌기 시작하고 30분이 지나면 더 넣을 수 없습니다")
        mix_rule()
    st.caption("설비 · " + " / ".join(f"{r.name} {'(' + r.models.replace('DP-', '') + ' 전용)' if r.models else '(공용)'}" for r in eqs.itertuples())
               + " · 줄이 서면 납기 급한 LOT부터")
    if wait.empty:
        st.info(f"현재 {proc} 작업을 시작할 수 있는 LOT이 없습니다.")
    else:
        show_df(wait.assign(good_cells=wait.good_cells.where(wait.good_cells > 0, wait.sheet_count * 10))[["queue_no", "lot_id", "model_id", "due_date", "good_cells"]].rename(columns={
            "queue_no": "순번", "lot_id": "LOT 바코드", "model_id": "모델", "due_date": "납기", "good_cells": "셀"}))

    st.divider()
    section("작업 중 LOT", "바코드를 다시 찍으면 종료")
    act = q[q.work_status != "대기"]
    if act.empty:
        st.info("현재 진행 중이거나 HOLD 상태인 작업이 없습니다.")
    else:
        wt = soft("select process_id, limit_min, std_min, state, h.lot_id from v_work_time v join process_history h on h.equipment_id = v.equipment_id and h.process = v.process and h.ended_at is null where v.process = %s", (proc,))
        ws_ = wt.drop_duplicates("lot_id").set_index("lot_id") if len(wt) else pd.DataFrame(columns=["std_min", "state"])
        act = act.assign(std=act.lot_id.map(ws_["std_min"]), late=act.lot_id.map(ws_["state"]).map({"초과": "⌛ 초과", "표준 넘음": "표준 넘음"}).fillna(""))
        show_df(act[["lot_id", "model_id", "work_status", "equipment_id", "worker_name", "started_at", "elapsed_min", "std", "late", "in_qty"]]
                .rename(columns={"lot_id": "LOT 바코드", "model_id": "모델", "work_status": "상태", "equipment_id": "설비",
                                 "worker_name": "작업자", "started_at": "시작시각", "elapsed_min": "경과(분)", "std": "표준(분)", "late": "시간", "in_qty": "In"}))
        if proc in AFTER_END:
            explain(f"작업을 종료하면 자동으로: {AFTER_END[proc]}")
        ai = act.set_index("lot_id")
        c0, c1, c2 = st.columns([2, 3, 1], vertical_alignment="bottom")
        lot = c0.selectbox("HOLD / 재개할 LOT", act.lot_id, key=f"hold_lot_{proc}", format_func=lambda l: f"{l} | {ai.loc[l, 'work_status']}")
        row = ai.loc[lot]
        if row.work_status == "HOLD":
            c1.warning(f"품질 HOLD 중입니다 ({row.qhold_claims}). [품질] 해제 후 진행할 수 있습니다." if row.qhold
                       else "HOLD 상태입니다. 재개한 뒤 바코드를 찍어 종료합니다.")
            if c2.button("작업 재개", type="primary", key=f"resume_{lot}", disabled=locked() or bool(row.qhold), width="stretch"):
                run("select fn_work_resume(%s)", (lot,), f"{lot} 작업을 재개했습니다.")
        else:
            reason = c1.text_input("HOLD 사유", placeholder="예: 설비 점검, 자재 대기", key=f"hold_reason_{lot}", disabled=locked())
            if c2.button("HOLD", key=f"hold_{lot}", width="stretch", disabled=locked()):
                run("select fn_work_hold(%s, %s)", (lot, reason or None), f"{lot} 작업을 HOLD했습니다.")

    # ---------- 손 입력: 스캐너 · 검사기가 안 될 때만
    st.divider()
    with st.expander("수동 입력 (스캐너 · 검사기가 안 될 때만 · 사유 필수)"):
        ws = workers()
        kinds = (["작업 시작"] if not wait.empty else []) + (["작업 종료"] if not act.empty else []) \
            + (["불량"] if not act.empty and proc in ("열처리", "외관검사", "포장검사") else [])
        if not kinds:
            st.info("손으로 입력할 LOT이 없습니다.")
        else:
            kind = st.segmented_control("입력할 것", kinds, default=kinds[0], key=f"hand_kind_{proc}_{len(kinds)}") or kinds[0]
            src = wait if kind == "작업 시작" else act
            with st.form(f"hand_{proc}_{kind}"):
                c1, c2 = st.columns(2)
                lot = c1.selectbox("LOT", src.lot_id, disabled=locked())
                wk = c2.selectbox("작업자", list(ws), format_func=lambda w: ws[w], disabled=locked())
                eq = jig = code = qr = None
                r = c = 1
                if kind == "작업 시작":
                    ei = eqs.set_index("equipment_id")
                    eq = st.selectbox("설비", eqs.equipment_id, format_func=lambda e: f"{ei.loc[e, 'name']}{' · ' + ei.loc[e, 'models'].replace('DP-', '') + ' 전용' if ei.loc[e, 'models'] else ''} ({'작업 중 ' + ei.loc[e, 'busy'] if ei.loc[e, 'busy'] else ei.loc[e, 'status']})", disabled=locked())
                elif kind == "불량":
                    names = query("select r.defect_code, d.name from defect_rule r join defect_code d using (defect_code) where r.process = %s order by 1", (proc,))
                    names = dict(zip(names.defect_code, names.name))
                    if proc == "포장검사":
                        c1, c2 = st.columns(2)
                        qr = c1.text_input("셀 QR", disabled=locked())
                        code = c2.selectbox("불량", list(names), format_func=lambda x: names[x], disabled=locked())
                    else:
                        c1, c2, c3, c4 = st.columns([2, 1, 1, 2])
                        jig = c1.text_input("지그 번호", placeholder="J-0001", disabled=locked())
                        r = c2.number_input("행", 1, 10, 1, disabled=locked())
                        c = c3.number_input("열", 1, 10, 1, disabled=locked())
                        code = c4.selectbox("불량", list(names), format_func=lambda x: names[x], disabled=locked())
                why = st.text_input("사유 (필수)", placeholder="예: 스캐너 배터리 방전, 검사기 카메라 가림", disabled=locked())
                if st.form_submit_button("손으로 입력", type="primary", disabled=locked()):
                    if not why.strip():
                        st.error("🔒 수동 입력은 사유가 있어야 합니다")
                    elif kind == "작업 시작":
                        run("select fn_manual_start(%s, %s, %s, %s)", (lot, eq, wk, why), f"{lot} | " + "{result}")
                    elif kind == "작업 종료":
                        run("select fn_manual_end(%s, %s, %s)", (lot, wk, why), "{result}")
                    else:
                        item = {"qr": qr, "code": code} if proc == "포장검사" else {"jig": (jig or "").strip().upper(), "row": int(r), "col": int(c), "code": code}
                        run("select fn_defect_report(%s, %s::jsonb, '손 입력', %s, %s)", (lot, json.dumps([item]), wk, why), "{result}")

    # ---------- 실적
    st.divider()
    section(f"{proc} 실적")
    explain("작업 시간은 HOLD 시간을 뺀 값입니다")
    show_df(query("""select lot_id as "LOT", equipment_id as 설비, worker_name as 작업자, started_at as 시작시각, ended_at as 종료시각,
                            work_min as "작업(분)", hold_min as "HOLD(분)", in_qty as "In", loss_qty as "Loss", out_qty as "Out", note as 비고
                     from v_work_done where process = %s order by ended_at desc limit 30""", (proc,)),
            "완료된 작업 실적이 없습니다.")


def jig_wash():
    cnt = dict(query("select status, count(*)::int n from carrier group by 1").values)
    metric_row([(s, f"{cnt.get(s, 0):,} 개") for s in ["세척 대기", "세척 중", "검사 대기", "사용 가능", "사용 금지"]])
    explain("필름포장이 끝나면 빈 지그가 자동으로 '세척 대기'가 됩니다. 세척기에 여러 개를 한 번에 넣습니다.")
    section("세척 시작")
    ws = workers()
    with st.form("wash_start"):
        c1, c2 = st.columns(2)
        n = c1.number_input("투입 지그 수 (오래 기다린 순)", 1, 50, 20, disabled=locked())
        wk = c2.selectbox("작업자", list(ws), format_func=lambda w: ws[w], disabled=locked())
        if st.form_submit_button("세척 시작", type="primary", disabled=locked()):
            run("select fn_wash_start(%s, %s)", (int(n), wk), "{result}")
    st.divider()
    section("세척 종료")
    ow = query("""select wash_id, array_length(carriers,1) jigs, w.name worker, started_at,
                         round(extract(epoch from now()-started_at)/60.0)::int elapsed
                  from jig_wash j left join worker w using (worker_id) where ended_at is null order by wash_id""")
    if ow.empty:
        st.info("현재 진행 중인 세척이 없습니다.")
    else:
        show_df(ow.rename(columns={"wash_id": "세척 번호", "jigs": "지그 수", "worker": "작업자", "started_at": "시작시각", "elapsed": "경과(분)"}))
        wid = st.selectbox("▼ 세척 번호 선택", ow.wash_id)
        if st.button("세척 종료 → 검사 대기", type="primary", disabled=locked()):
            run("select fn_wash_end(%s)", (int(wid),), "{result}")
    st.divider()
    section("세척 실적")
    show_df(query("""select wash_id as 번호, array_length(carriers,1) as 지그수, started_at as 시작시각, ended_at as 종료시각,
                            round(extract(epoch from ended_at-started_at)/60.0,1) as "작업(분)"
                     from jig_wash where ended_at is not null order by wash_id desc limit 20"""), "세척 실적이 없습니다.")


@st.cache_data(show_spinner=False)
def jig_sheet() -> bytes:
    import jig_vision as V
    return V.sheet_pdf()


def seat_map(dev, limit=1.0) -> str:
    """자리 100개의 편차를 색으로 (초록 → 주황 → 빨강)"""
    col = lambda v: "#C0392B" if round(v, 2) > limit else "#B9770E" if v > limit * 0.7 else "#1E6B4A"
    head = "<tr><th></th>" + "".join(f"<th>{c}열</th>" for c in range(1, 11)) + "</tr>"
    rows = "".join(f"<tr><th>{r + 1}행</th>" + "".join(f'<td style="background:{col(v)}">{v:.2f}</td>' for v in dev[r * 10:r * 10 + 10]) + "</tr>" for r in range(10))
    return f'<div style="overflow-x:auto"><table class="sm">{head}{rows}</table></div>'


def jig_measure(img, virtual: bool, truth=None):
    """사진 1장 → 측정 → 화면에 남긴다 (저장은 [품질]이 판정할 때)"""
    import cv2
    import jig_vision as V
    m = V.measure(img)
    if "error" not in m:
        v = m.pop("view")
        f = min(1, 1100 / max(v.shape[:2]))
        m["jpg"] = cv2.imencode(".jpg", cv2.resize(v, None, fx=f, fy=f, interpolation=cv2.INTER_AREA), [cv2.IMWRITE_JPEG_QUALITY, 86])[1].tobytes()
        m["dev"] = [round(float(x), 3) for x in m["dev"].ravel()]
    st.session_state["jig_m"] = {**m, "virtual": virtual, "truth": truth}


def jig_inspect():
    insp = query("select carrier_id, use_count from carrier where status = '검사 대기' order by updated_at limit 300")
    metric_row([("검사 대기 지그", f"{len(insp):,} 개"), ("판정 기준", "1.00 mm 이하"), ("불합격 시", "사용 금지 → 생산기술 처리 결정")])
    ways = ["가상 사진 시험", "사진 측정", "수치 직접 입력"]
    section("틀어짐 검사", "사진 1장으로 100자리 측정")
    how = st.segmented_control("측정 방법", ways, default=ways[0], key="jig_how", label_visibility="collapsed") or ways[0]
    ii, qs = insp.set_index("carrier_id"), workers_of("품질")
    if how == ways[2]:
        with st.form("jig_insp"):
            c1, c2 = st.columns(2)
            j = c1.selectbox("▼ 지그 선택", insp.carrier_id, format_func=lambda x: f"{x} | 사용 {int(ii.loc[x, 'use_count'])}회", disabled=locked())
            skew = c2.number_input("틀어짐 (mm)", 0.0, 5.0, 0.45, 0.05, disabled=locked())
            who = st.selectbox("점검자 (품질)", list(qs), format_func=lambda w: qs[w], disabled=locked())
            if st.form_submit_button("판정", type="primary", disabled=locked()):
                if not j:
                    st.error("🔒 검사 대기 지그가 없습니다")
                else:
                    run("select fn_inspect_carrier(%s, %s::numeric, 1.00, %s)", (j, skew, who), j + " 판정: {result}")
    else:
        import jig_vision as V
        if how == ways[0]:
            explain("카메라가 없어도 해볼 수 있습니다. 틀어짐을 정하면 폰으로 비스듬히 찍은 것 같은 사진을 만들고, OpenCV는 그 값을 모른 채 사진만 보고 잽니다.")
            c1, c2, c3 = st.columns([2, 2, 1], vertical_alignment="bottom")
            t = c1.slider("실제 틀어짐 (mm)", 0.1, 2.0, 1.3, 0.1, key="jv_t")
            kd = c2.selectbox("틀어진 모양", V.KINDS, index=1, key="jv_k")
            if c3.button("사진 만들고 측정", type="primary", key="jv_go"):
                with st.spinner("사진을 만들고 재는 중"):
                    n = st.session_state.get("jv_n", 0) + 1
                    st.session_state["jv_n"] = n
                    jig_measure(V.virtual_photo(t, kd, n), True, t)
        else:
            with st.expander("찍는 방법 · 인쇄용 기준판"):
                st.markdown("""1. 아래 PDF를 **실제 크기(100%)** 로 인쇄합니다. 1쪽은 기준판, 2쪽은 지그 무늬입니다.
2. 지그 무늬를 테두리대로 잘라 판지에 붙이고, 기준판 가운데 칸에 올립니다.
3. 모서리 표식 4개가 모두 나오게 위에서 찍습니다. 조금 비스듬해도 됩니다.""")
                st.download_button("기준판 · 지그 무늬 PDF", jig_sheet(), "jig_sheet.pdf", "application/pdf", key="jv_pdf")
            c1, c2 = st.columns(2)
            up = c1.file_uploader("사진 올리기", ["jpg", "jpeg", "png"], key="jv_up", disabled=locked())
            cam = c2.camera_input("바로 찍기", key="jv_cam", disabled=locked()) if c2.toggle("카메라 켜기", key="jv_on", disabled=locked()) else None
            f = cam or up
            if f is not None and st.session_state.get("jv_id") != f.file_id:
                import cv2
                import numpy as np
                st.session_state["jv_id"] = f.file_id
                jig_measure(cv2.imdecode(np.frombuffer(f.getvalue(), np.uint8), cv2.IMREAD_COLOR), False)
        m = st.session_state.get("jig_m")
        if m and m["virtual"] == (how == ways[0]):
            if "error" in m:
                st.error("측정 실패 · " + m["error"])
            else:
                ok = m["result"] == "합격"
                metric_row([("최대 틀어짐", f"{m['max_mm']:.2f} mm"), ("평균", f"{m['mean_mm']:.2f} mm"), ("가장 벗어난 자리", f"{m['worst'][0]}행 {m['worst'][1]}열"), ("판정", ("✅ " if ok else "⛔ ") + m["result"])])
                if m["truth"] is not None:
                    st.caption(f"정답 {m['truth']:.2f}mm → 사진으로 잰 값 {m['max_mm']:.2f}mm · 차이 {abs(m['max_mm'] - m['truth']):.2f}mm")
                a, b = st.columns([2, 3])
                a.image(m["jpg"], caption="초록 = 정상 · 주황 = 기준의 70% 초과 · 빨강 = 1.00mm 초과")
                b.markdown("**자리별로 벗어난 거리 (mm)**")
                b.markdown(seat_map(m["dev"]), unsafe_allow_html=True)
                explain("기준판 표식 4개로 사진의 기울기를 펴서 재므로, 비스듬히 찍거나 지그가 조금 돌아가 있어도 틀어짐으로 보지 않습니다.")
                with st.form("jig_photo"):
                    c1, c2 = st.columns(2)
                    j = c1.selectbox("▼ 이 사진의 지그", insp.carrier_id, format_func=lambda x: f"{x} | 사용 {int(ii.loc[x, 'use_count'])}회", disabled=locked())
                    who = c2.selectbox("점검자 (품질)", list(qs), format_func=lambda w: qs[w], disabled=locked())
                    if st.form_submit_button(f"{m['result']}으로 판정 저장", type="primary", disabled=locked()):
                        if not j:
                            st.error("🔒 검사 대기 지그가 없습니다")
                        elif run("select fn_inspect_photo(%s, %s::real[], %s, %s)", (j, m["dev"], who, m["virtual"]), j + " 판정: {result}", rerun=False) is not None:
                            st.session_state.pop("jig_m", None)
                            st.rerun()
    st.divider()
    section("검사 실적")
    h = query("""select id, inspected_at, carrier_id, skew_mm, mean_mm, result, method, seat_dev from jig_inspection order by inspected_at desc limit 20""")
    show_df(h.rename(columns={"inspected_at": "검사시각", "carrier_id": "지그", "skew_mm": "틀어짐(mm)", "mean_mm": "평균(mm)", "result": "결과", "method": "측정 방법"}).drop(columns=["id", "seat_dev"]))
    ph = query("select id, carrier_id, inspected_at, skew_mm, seat_dev from jig_inspection where seat_dev is not null order by id desc limit 30")
    if len(ph):
        pi = ph.set_index("id")
        with st.expander("사진으로 잰 지그 · 자리별 편차 다시 보기"):
            k = st.selectbox("검사", list(pi.index), format_func=lambda v: f"{pi.carrier_id[v]} | {pd.to_datetime(pi.inspected_at[v]).tz_convert('Asia/Seoul'):%m-%d %H:%M} | {pi.skew_mm[v]}mm", key="jv_hist")
            st.markdown(seat_map([float(x) for x in pi.seat_dev[k]]), unsafe_allow_html=True)


def page_work():
    page_title("Production", "공정 작업 입력", "찍으면 시작, 또 찍으면 종료")
    scan_box()
    wq = query("select process, work_status, count(*)::int n from v_work_queue group by 1, 2")
    cur = st.session_state.get("proc") or "가공"
    steps = []
    for p in LOT_PROCESSES:
        sub = wq[wq.process == p]
        g = lambda k: int(sub[sub.work_status == k].n.sum())
        hold = f' · <b class="hold">HOLD {g("HOLD")}</b>' if g("HOLD") else ""
        steps.append(f'<div class="st{" on" if p == cur else ""}"><div class="n">{p}</div>'
                     f'<div class="c">대기 <b>{g("대기")}</b> · 진행 <b>{g("진행")}</b>{hold}</div></div>')
    st.markdown('<div class="flow">' + '<div class="ar">▶</div>'.join(steps) + "</div>", unsafe_allow_html=True)
    proc = st.segmented_control("공정 선택", LOT_PROCESSES, default="가공", key="proc", label_visibility="collapsed")
    if not proc:
        st.info("공정을 선택하세요.")
        return
    lot_process(proc)


def page_wash():
    page_title("Jig wash", "지그 세척 입력", "빈 지그 세척 → 틀어짐 검사로")
    jig_wash()


# =========================================================
# 3. 지그 좌석판
# =========================================================
def page_seats(part="seats"):
    brk_ = part == "breaks"
    page_title("Cell break" if brk_ else "Jig Seat Map", "파손 수동 입력" if brk_ else "지그 셀 배치 조회", "설비가 못 보낸 파손만" if brk_ else "행 = 원장, 열 = 원장 안 위치")
    used = query("select s.carrier_id, min(s.lot_id) lot_id, min(l.model_id) model_id, count(*)::int n from v_carrier_seats s left join lot l on l.lot_id = s.lot_id group by 1 order by 1")
    section("지그 선택")
    m = None if brk_ else model_pick("seat")
    used = used[used.model_id == m] if m else used
    if used.empty:
        st.info("현재 셀이 배정된 지그가 없습니다.")
    else:
        ui = used.set_index("carrier_id")
        jig = st.selectbox("▼ 지그 선택", used.carrier_id, format_func=lambda x: f"{x} | {ui.loc[x, 'model_id']} | {ui.loc[x, 'lot_id']} | 셀 {ui.loc[x, 'n']}")
        seats = query("select row_no, col_no, cell_id from v_carrier_seats where carrier_id = %s", (jig,))
        seat = {(r.row_no, r.col_no): r.cell_id for r in seats.itertuples()}
        look = {(int(r.row_no), int(r.col_no)) for r in soft("select row_no, col_no from v_recheck where jig_id = %s and result is null", (jig,)).itertuples()}
        if look:
            st.warning(f"🔍 노란 자리 {len(look)}개는 다시 볼 옆 셀입니다 → [작업 이상 처리 입력]")
        brk = int(query("select count(*) n from break_log where carrier_id = %s", (jig,))["n"][0])
        metric_row([("LOT", ui.loc[jig, "lot_id"]), ("배정 셀", f"{len(seats)} / 100"), ("파손 누적", f"{brk} 건")])
        rows = []
        for r in range(1, 11):
            tds = [f"<th>{r}</th>"]
            for c in range(1, 11):
                cid = seat.get((r, c))
                tds.append(f'<td class="on{" look" if (r, c) in look else ""}" title="{html.escape(cid)}">{cid.split("-", 3)[-1]}</td>' if cid
                           else '<td class="off" title="빈 좌석">·</td>')
            rows.append("<tr>" + "".join(tds) + "</tr>")
        head = "<tr><th></th>" + "".join(f"<th>{c}</th>" for c in range(1, 11)) + "</tr>"
        st.markdown("""<style>
            table.seat{border-collapse:separate;border-spacing:3px;font-family:ui-monospace,Consolas,monospace;font-size:12px}
            table.seat td.look{background:#F0C24A !important;color:#4a3600 !important}
            table.seat th{color:#7a8794;font-weight:500;padding:2px 4px}
            table.seat td{min-width:52px;height:30px;text-align:center;border-radius:4px;white-space:nowrap;padding:0 4px}
            table.seat th{background:transparent;border:none}
            table.seat td.on{background:#2E5E8C;color:#fff}
            table.seat td.off{border:1px dashed #F0954A;color:#F0954A}</style>"""
                    + f'<div style="overflow-x:auto"><table class="seat">{head}{"".join(rows)}</table></div>',
                    unsafe_allow_html=True)
        explain("칸 글자 = 원장 번호-위치 (가상 셀 ID 뒷부분). 주황 점선 = 파손으로 비게 된 좌석")
        if brk_:
            st.divider()
            section("파손 수동 입력")
            explain("열처리 파손은 설비가 좌표(행·열)를 보냅니다. 여기는 설비가 못 보낸 파손만 사유와 함께 넣는 곳입니다 · 뒤 셀들의 좌석은 한 칸씩 당겨집니다.")
            with st.form("brk"):
                c1, c2, c3 = st.columns(3)
                row = c1.number_input("행", 1, 10, 1, disabled=locked())
                col = c2.number_input("열", 1, 10, 3, disabled=locked())
                eq = c3.selectbox("보고 설비", query("select equipment_id from equipment where active and process in ('가공','열처리','외관검사') order by 1")["equipment_id"], disabled=locked())
                ws = workers()
                c1, c2 = st.columns([1, 2])
                wk = c1.selectbox("작업자", list(ws), format_func=lambda w: ws[w], disabled=locked())
                why = c2.text_input("사유 (필수)", placeholder="예: 꺼내다가 깨짐", disabled=locked())
                if st.form_submit_button("파손 등록", type="primary", disabled=locked()):
                    run("select fn_manual_break(%s, %s, %s, %s, %s, %s)", (jig, int(row), int(col), eq, wk, why), "파손 처리 완료 · 뒤 셀 {result}개 좌석 당김")
    if brk_:
        st.divider()
        section("파손 이력")
        show_df(query("""select occurred_at as 발생시각, carrier_id as 지그, row_no as 행, col_no as 열, cell_id as "가상 셀 ID",
                                equipment_id as 설비, shifted_cells as 당긴셀 from break_log order by occurred_at desc limit 20"""))


def page_breaks():
    page_seats("breaks")


# =========================================================
# 4. QR · 리워크
# =========================================================
def page_rework():
    page_title("Rework", "B급 · REWORK LOT 입력", "B급 100셀 → REWORK LOT")
    st.expander("처리 순서").markdown(
        """
| 단계 | 하는 일 |
|---|---|
| ① 포장검사 판정 | 얼룩 · 이물 · 필름 불량 → **B급 대기** (새 QR 없음, 원래 LOT은 기다리지 않고 출하) · 파손 · 이 나감 · 스크래치 → 폐기 |
| ② REWORK LOT 구성 | 같은 모델끼리 **100셀(지그 1개)을 채워서** 구성 · 번호 R-YYMMDD-NN · 100셀 전 구성은 예외라 [생산관리] 승인 + 사유 필수 |
| ③ 이전 QR 스캔 | 셀마다 이전 QR을 찍으면 사용 가능 지그 1개에 좌석 배정 |
| ④ 공정 작업 | [공정 작업 입력]에서 세정 → 필름포장(새 QR) → 포장검사 → 출하 · 재검사 불량은 다시 B급 대기 · 재작업 2회 초과는 폐기 |
""")
    rules = query("""select r.process as 공정, d.name as 불량, r.defect_code as 코드, r.disposition as 판정, coalesce(r.route, '-') as 처리
                     from defect_rule r join defect_code d using (defect_code)
                     order by case r.process when '열처리' then 1 when '외관검사' then 2 else 3 end, r.disposition, r.defect_code""")
    with st.expander("판정 기준 (공정 + 불량 코드)", expanded=False):
        show_df(rules, "")

    # ② B급 대기 · 구성
    section("B급 대기", "모델별로 100셀이 모이면 구성")
    bw = query("select * from v_bgrade_wait order by model_id")
    if bw.empty:
        st.info("B급 대기 셀이 없습니다.")
    else:
        cols = st.columns(len(bw))
        for col, r in zip(cols, bw.itertuples()):
            with col, st.container(border=True):
                st.markdown(f"**{r.model_id}**")
                age = (pd.Timestamp.now(tz="Asia/Seoul") - pd.to_datetime(r.oldest).tz_convert("Asia/Seoul"))
                st.metric("B급 대기", f"{r.cells}셀", help="100셀이 모이면 지그 1개 분량")
                st.progress(min(r.cells, 100) / 100, text=f"{r.cells} / 100셀")
                st.caption(f"가장 오래 기다린 셀 {age.days}일 {age.seconds // 3600}시간 · "
                           + ("**100셀 충족 · 구성 가능**" if r.ready else f"100셀까지 {r.to_full}셀"))
                if r.overdue:
                    st.warning(f"3일 넘게 기다린 셀이 있습니다 ({r.age_days}일째)")
                if r.ready:
                    if st.button("REWORK LOT 구성", key=f"build_{r.model_id}", type="primary", disabled=locked()):
                        run("select fn_rework_lot_build(%s)", (r.model_id,), "REWORK LOT {result} 구성")
                else:
                    with st.expander("예외: 100셀 전에 구성"):
                        with st.form(f"early_{r.model_id}"):
                            ps = workers_of("생산관리")
                            who = st.selectbox("승인자 (생산관리)", list(ps), index=None, placeholder="선택하세요", format_func=lambda w: ps[w], disabled=locked())
                            why = st.text_input("사유 (필수)", placeholder="예: 고객 납기 당김 · 모델 단종 전 마감", disabled=locked())
                            if st.form_submit_button(f"{r.cells}셀로 구성 승인", disabled=locked()):
                                if not who or not why.strip():
                                    st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                                else:
                                    run("select fn_rework_lot_build(%s, %s, %s)", (r.model_id, who, why), "REWORK LOT {result} 구성 (예외 승인)")
        show_df(query("""select cell_id as "가상 셀 ID", lot_id as "원래 LOT", model_id as 모델, current_qr as "이전 QR",
                                bgrade_code as 사유, bgrade_at as "B급 분리 시각", rework_count as "재작업 횟수"
                         from v_bgrade_cell order by bgrade_at limit 200"""))

    # ③ 이전 QR 스캔
    st.divider()
    section("REWORK LOT · 이전 QR 스캔", "셀을 하나씩 찍어 지그에 싣기")
    rl = query("select * from v_rework_lot order by created_at desc limit 30")
    open_lots = rl[(rl.status == "세정") & (rl.scanned < rl.cells)] if not rl.empty else rl
    if open_lots.empty:
        st.info("스캔할 REWORK LOT이 없습니다.")
    else:
        oi = open_lots.set_index("lot_id")
        lot = st.selectbox("▼ REWORK LOT", open_lots.lot_id,
                           format_func=lambda x: f"{x} | {oi.loc[x, 'model_id']} | 스캔 {oi.loc[x, 'scanned']}/{oi.loc[x, 'cells']}")
        todo = query("""select c.current_qr from cell c where c.current_lot_id = %s and c.status = 'B급 대기' order by c.bgrade_at""", (lot,))
        with st.form("scan", clear_on_submit=True):
            c1, c2 = st.columns([3, 1], vertical_alignment="bottom")
            qr = c1.text_input("이전 QR (바코드 스캐너로 찍으면 바로 입력됩니다)",
                               placeholder=(todo.current_qr.iloc[0] if not todo.empty else ""), disabled=locked())
            if c2.form_submit_button("스캔", type="primary", width="stretch", disabled=locked()) and qr.strip():
                run("select fn_rework_scan(%s, %s)", (lot, qr.strip()), "{result}")
        if not todo.empty:
            st.caption("남은 이전 QR: " + ", ".join(todo.current_qr.head(10)) + (" …" if len(todo) > 10 else ""))
    if not rl.empty:
        show_df(rl.rename(columns={"lot_id": "REWORK LOT", "model_id": "모델", "status": "공정", "created_at": "구성 시각",
                                   "cells": "셀", "scanned": "스캔", "shipped": "출하", "bgrade_again": "다시 B급",
                                   "scrapped": "폐기", "from_lots": "원래 LOT", "carrier_id": "지그",
                                   "early_by": "100셀 전 승인자", "early_reason": "승인 사유"}))

    # 이력
    st.divider()
    section("재작업 이력 (QR 교체)")
    show_df(query("""select r.cell_id as "가상 셀 ID", c.lot_id as "원래 LOT", c.current_lot_id as "현재 LOT", r.rework_no as 회차,
                            r.defect_code as 사유, r.old_qr as 이전QR, r.new_qr as 새QR, r.created_at as 시각
                     from rework r join cell c using (cell_id) order by r.id desc limit 30"""), "재작업 이력이 없습니다.")


# =========================================================
# 5. 작업 실적 조회
# =========================================================
# =========================================================
# 5-0. 조회창: 재고 · 재공 / 시간대별 생산량 / LOT 이력
# =========================================================
def with_total(df, label="합계"):
    """맨 아래 합계 줄, 0 은 흐리게."""
    return pd.concat([df, df.sum().to_frame(label).T.astype(df.dtypes)]).rename_axis(df.index.name) if len(df) else df


def dim_zero(df):
    dim = lambda v: "color:#4d5b69" if pd.isna(v) or v == 0 else ""
    return df.style.map(dim).format("{:,.0f}", na_rep="")


WIP_COLS = ["가공", "열처리", "외관검사", "세정", "필름포장", "포장검사", "포장·출하"]


@st.fragment(run_every="10s")
def wip_board():
    m = model_pick("wip")
    c1, c2 = st.columns(2)
    unit = c1.segmented_control("단위", ["셀", "LOT"], default="셀", key="wip_unit") or "셀"
    state = c2.segmented_control("상태", ["전체", "대기", "진행", "HOLD"], default="전체", key="wip_state") or "전체"
    q = query("""select q.model_id as 제품, q.process as 공정, q.work_status as 상태, q.lot_id as "LOT", q.lot_type, q.box_id, q.jig_no,
                        case when q.process = '가공' then coalesce(nullif(q.good_cells, 0), q.sheet_count * 10) else q.good_cells end as 셀,
                        e.name as 설비명, q.worker_name as 작업자, q.started_at, q.ready_at, q.due_date as 납기, q.qhold
                 from v_work_queue q left join equipment e using (equipment_id)""")
    q.loc[q.qhold.fillna(False).astype(bool), "상태"] = "HOLD"
    models = [m] if m else list(model_ids())
    q = q[q["제품"].isin(models)]
    now = datetime.now(ZoneInfo("Asia/Seoul"))
    f = q if state == "전체" else q[q["상태"] == state]
    val = f.assign(n=1 if unit == "LOT" else f["셀"])
    wip = val.pivot_table(index="제품", columns="공정", values="n", aggfunc="sum").reindex(index=models, columns=WIP_COLS).fillna(0).astype(int)
    if state == "전체" and unit == "셀":                 # B급 대기 셀은 LOT이 없어서 셀로만 센다
        bg = query("""select l.model_id, count(*)::int n from cell c join lot l using (lot_id) where c.status = 'B급 대기' group by 1""").set_index("model_id")["n"]
        wip["B급 대기"] = bg.reindex(models).fillna(0).astype(int)
    wip["합계"] = wip.sum(axis=1)
    wip.index.name = "제품명"
    section("공정별 현재 총수량", f"{now:%H:%M:%S} 기준 · 단위 {unit}")
    cards = [c for c in wip.columns if c != "합계"] + ["합계"]
    lots = f.groupby("공정")["LOT"].nunique()
    sub = lambda c: "" if c == "B급 대기" else f"LOT {int(f['LOT'].nunique() if c == '합계' else lots.get(c, 0))}개"
    st.markdown("""<style>.wipk{display:grid;grid-template-columns:repeat(auto-fit,minmax(94px,1fr));gap:8px;margin-bottom:14px}
        .wipk div{border:1px solid #22303d;border-radius:12px;background:#101c27;padding:10px 12px} .wipk span{font-size:12px;color:#8fa1b2;display:block}
        .wipk b{font-size:23px;font-variant-numeric:tabular-nums} .wipk .z b{color:#4d5b69} .wipk .t{border-color:#F0954A} .wipk small{color:#8fa1b2;font-size:11px;display:block;min-height:16px}</style>"""
                + '<div class="wipk">' + "".join(f'<div class="{"t" if c == "합계" else "z" if not wip[c].sum() else ""}"><span>{c}</span><b>{int(wip[c].sum()):,}</b><small>{sub(c)}</small></div>' for c in cards) + "</div>",
                unsafe_allow_html=True)
    section("제품별 재공", "숫자를 누르면 아래에 그 자리만")
    pick = st.dataframe(dim_zero(with_total(wip)), width="stretch", on_select="rerun", selection_mode="single-cell", key=f"wip_{unit}_{state}_{m}")
    # 목록: 이 공정에 온 지 오래된 순
    came = pd.to_datetime(f.ready_at.fillna(f.started_at), utc=True)
    f = f.assign(온시각=came)
    if not c2.toggle("지그별로 펼치기", key="wip_jig"):              # 같은 박스가 같은 공정 · 상태에 있으면 한 줄로
        names = lambda x: ", ".join(sorted({v for v in x if isinstance(v, str)})) or None
        jig = f[f.jig_no.notna()]
        box = jig.groupby(["box_id", "제품", "공정", "상태"], as_index=False).agg(
            지그=("jig_no", lambda x: " · ".join(str(int(v)) for v in sorted(x))), 온시각=("온시각", "min"), 셀=("셀", "sum"),
            설비명=("설비명", names), 작업자=("작업자", names), 납기=("납기", "min")) if len(jig) else jig.assign(지그="")
        f = pd.concat([f[f.jig_no.isna()], box.assign(LOT=box.box_id + "  지그 " + box["지그"])], ignore_index=True)
    d = f[["LOT", "제품", "공정", "상태", "온시각", "셀", "설비명", "작업자", "납기"]]
    if state == "전체":
        b = query("""select c.lot_id as "LOT", l.model_id as 제품, 'B급 대기' as 공정, '대기' as 상태, min(c.bgrade_at) as 온시각, count(*)::int as 셀
                     from cell c join lot l using (lot_id) where c.status = 'B급 대기' group by 1, 2""")
        b = b[b["제품"].isin(models)]
        hit = pick.selection.cells
        if not b.empty and not (hit and hit[0][1] == "B급 대기"):               # 전체 목록에서는 제품별 한 줄로 묶는다
            b = b.groupby(["제품", "공정", "상태"], as_index=False).agg(LOT=("LOT", lambda x: f"원래 LOT {len(x)}개"), 온시각=("온시각", "min"), 셀=("셀", "sum"))
        if not b.empty:
            d = pd.concat([d, b.assign(온시각=pd.to_datetime(b["온시각"], utc=True), 설비명=None, 작업자=None, 납기=None)], ignore_index=True)
    title = "전체"
    cell = pick.selection.cells
    if cell and cell[0][0] <= len(models) and cell[0][1] in wip.columns:
        row, col = cell[0]
        who = models[row] if row < len(models) else None
        title = f"{who or '전체 제품'} · {col}"
        d = d[(d["제품"] == who) if who else d["제품"].notna()]
        d = d if col == "합계" else d[d["공정"] == col]
    d = d.sort_values("온시각")
    mins = ((pd.Timestamp(now) - d["온시각"]).dt.total_seconds() // 60) if len(d) else pd.Series(dtype=float)
    span = lambda m: "-" if pd.isna(m) else f"{int(m // 1440)}일 {int(m % 1440 // 60)}시간" if m >= 1440 else f"{int(m // 60)}시간 {int(m % 60)}분" if m >= 60 else f"{int(max(m, 0))}분"
    d.insert(0, "머문 시간", [span(m) for m in mins])
    d["온시각"] = d["온시각"].dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M") if len(d) else d["온시각"]
    section(f"체류 시간순 목록 · {title}", f"{len(d)}줄 · 오래된 것부터")
    show_df(d.rename(columns={"온시각": "도착"}), "여기에 있는 LOT이 없습니다.")
    stock = query("select model_id, item, qty from v_stock_mes order by ord")
    sv = stock.pivot_table(index="model_id", columns="item", values="qty", aggfunc="sum").reindex(index=models, columns=["원장", "반제품", "재작업 재공", "완제품", "반품"]).fillna(0).astype(int)
    sv.index.name = "제품명"
    section("재고 현황", "원장은 장, 나머지는 셀")
    st.dataframe(dim_zero(with_total(sv).rename(columns={"원장": "원장 (장)"})), width="stretch")
    explain("재고는 재공 중에서 창고 자리에 있는 것입니다 · 원장 = 가공 앞 대기 · 반제품 = 필름포장 앞 대기 · 완제품 = 포장·출하 (출하 확정 전) → 재공과 더하면 두 번 세게 됩니다")


def page_wip():
    page_title("Stock & WIP", "재고 · 재공 현황 조회", "지금 어디에 몇 개 있나")
    wip_board()


def page_plan():
    page_title("Production Plan", "[생산관리] 생산계획 관리", "금요일 14시에 다음 주 계획 발행")
    d = query("select * from v_plan_day where plan_date >= current_date - 2 order by plan_date, model_id")
    if d.empty:
        st.info("아직 세운 계획이 없습니다.")
        return
    prod = query("select fn_prod_day(now()) d")["d"][0]
    t = d[d.plan_date == prod]
    if not t.empty:
        lots, cells, ship = int((t.lots + t.makeup_lots).sum()), int(t.plan_cells.sum()), int(t.shipped.sum())
        metric_row([("오늘 투입", f"{int(t.in_lots.sum())} / {lots} 박스"), ("출하 목표", f"{cells:,} 셀"),
                    ("출하 실적", f"{ship:,}"), ("달성률", f"{100 * ship / cells:.1f}%" if cells else "-")])
    section("날짜별 계획", "단위 박스 · 🔒 = 확정")
    g = d.assign(k=d.lots + d.makeup_lots, 날짜=[f"{x:%m-%d}" + (" 오늘" if x == prod else "") + (" 🔒" if z else "") for x, z in zip(d.plan_date, d.frozen)])
    pv = g.pivot_table(index="model_id", columns="날짜", values="k", aggfunc="sum", sort=False).fillna(0).astype(int)
    pv.index.name = "제품명"
    st.dataframe(dim_zero(with_total(pv)), width="stretch")
    st.expander("확정 구간 규칙").markdown("""| 구간 | 언제 | 누가 바꾸나 |
|---|---|---|
| 🔒 확정 | 오늘 · 내일 (원장과 지그를 이미 준비함) | [생산관리] 요청 + **[제조] 반장 승인** |
| 조정 | 모레부터 발행된 마지막 날까지 | [생산관리] · 사유 필수 |
| 발행 전 | 그 이후 | 매주 금요일 14시에 다음 주(월~일) 계획 발행 |""")
    if can_edit():
        section("계획 변경", "누가 · 언제 · 왜가 남음")
    else:
        section("날짜 선택", "")
    f = d[d.plan_date >= prod]
    fi = f.set_index(["plan_date", "model_id"])
    days = sorted(f.plan_date.unique())
    c1, c2 = st.columns(2)
    lock = lambda x: bool(f[f.plan_date == x].frozen.iloc[0])
    day = c1.selectbox("날짜", days, index=min(2, len(days) - 1), format_func=lambda x: f"{x:%m-%d}" + (" (오늘)" if x == prod else "") + (" 🔒 확정 구간" if lock(x) else ""), key="pl_day")
    model = c2.selectbox("제품", sorted(f.model_id.unique()), key="pl_model")
    now_ = fi.loc[(day, model)]
    if can_edit():
        with st.form("plan"):
            c1, c2 = st.columns(2)
            lots = c1.number_input(f"투입 박스 (지금 {int(now_.lots)} · 하루 최대 {int(now_.max_lots)})", 0, int(now_.max_lots), int(now_.lots), key=f"pl_{day}_{model}")
            pm = workers_of("생산관리")
            wk = c2.selectbox("담당자 (생산관리)", list(pm), format_func=lambda w: pm[w])
            ap = None
            if lock(day):
                bj = query("select worker_id, name from worker where active and dept = '제조' and role = '반장' order by 1")
                bj = dict(zip(bj.worker_id, bj.name))
                ap = st.selectbox("확정 구간 승인 ([제조] 반장)", [None] + list(bj), format_func=lambda w: bj.get(w, "승인자 선택"))
            why = st.text_input("변경 사유 (필수)", placeholder="예: 고객 납품 일정 변경")
            if st.form_submit_button("계획 변경", type="primary"):
                run("select fn_plan_set(%s, %s, %s, %s, %s, %s)", (day, model, int(lots), wk, why, ap), "{result} · 시간당 목표를 다시 계산했습니다")
    section("박스별 예정 시각", f"{day:%m-%d} · 끝나야 하는 시각")
    sl = query("""select no, model_id, kind, process, end_at from prod_plan_slot where plan_date = %s order by no, end_at""", (day,))
    if sl.empty:
        st.info("이 날짜에는 투입 계획이 없습니다.")
    else:
        sl["end_at"] = pd.to_datetime(sl.end_at, utc=True).dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M")
        tb = sl.pivot(index=["no", "model_id", "kind"], columns="process", values="end_at")[[p for p in LOT_PROCESSES if p != "세정"]].reset_index()
        tb.columns.name = None
        show_df(tb.rename(columns={"no": "순번", "model_id": "제품명", "kind": "구분"}))
    explain("투입 시각 + 공정 표준시간 + 설비 대수로 계산합니다 · 열처리기 1대가 하루 3박스라 그날 배정된 호기 수 × 3박스가 최대입니다 (배정은 [잡체인지 관리]) · 폐기 LOT 보충은 자동으로 더해집니다")
    st.divider()
    makeup_section()
    st.divider()
    ch = query("""select count(*)::int n, count(*) filter (where frozen)::int f from prod_plan_log where at >= date_trunc('week', now())""").iloc[0]
    section("계획 변경 이력", f"이번 주 변경 {int(ch.n)}번 · 그중 확정 구간 {int(ch.f)}번")
    show_df(query("""select to_char(l.at, 'MM-DD HH24:MI') as 시각, l.plan_date as 날짜, l.model_id as 제품명, l.old_lots as 이전, l.new_lots as 변경,
                            case when l.frozen then '확정' else '조정' end as 구간, w.name as 담당자, a.name as 승인, l.reason as 사유
                     from prod_plan_log l left join worker w on w.worker_id = l.set_by left join worker a on a.worker_id = l.approved_by order by l.id desc limit 30"""), "아직 바꾼 계획이 없습니다.")


def page_delay():
    page_title("Delay", "[생산관리] 생산 지연 관리", "전달 → 현장 조절 → 따라잡으면 자동 해제")
    dl = query("select * from v_delay where status <> '해제' order by late_min desc nulls last")
    if dl.empty:
        st.success("지금 늦은 박스가 없습니다.")
    else:
        section("진행 중인 생산 지연")
        show_df(dl.assign(next_dept=dl.next_dept.fillna("-"), at=pd.to_datetime(dl.occurred_at, utc=True).dt.tz_convert("Asia/Seoul").dt.strftime("%H:%M"))
                [["lot_id", "process", "late_min", "step", "next_dept", "passed_by", "acted_by", "action", "at"]]
                .rename(columns={"lot_id": "원장 박스", "process": "지금 공정", "late_min": "늦은 시간(분)", "step": "단계", "next_dept": "다음 담당", "passed_by": "전달", "acted_by": "조절", "action": "조절 내용", "at": "발생"}))
        todo = dl[dl.next_dept.notna()]
        if can_edit() and not todo.empty:
            ti = todo.set_index("alarm_id")
            aid = st.selectbox("처리할 지연", todo.alarm_id, format_func=lambda x: f"{ti.loc[x, 'lot_id']} | {ti.loc[x, 'step']} | 다음 {ti.loc[x, 'next_dept']}", key="delay_pick")
            with st.form("delay"):
                if ti.loc[aid, "step"] == "전달 대기":
                    pm = workers_of("생산관리")
                    who = st.selectbox("담당자 (생산관리)", list(pm), format_func=lambda w: pm[w])
                    if st.form_submit_button(f"{ti.loc[aid, 'process'] or '공정'} 파트장에게 전달", type="primary"):
                        run("select fn_delay_pass(%s, %s)", (int(aid), who), "{result}")
                else:
                    bj = query("select worker_id, name from worker where active and dept = '제조' and role = '반장' order by 1")
                    bj = dict(zip(bj.worker_id, bj.name))
                    c1, c2 = st.columns([1, 2])
                    who = c1.selectbox("반장 (제조)", list(bj), format_func=lambda w: bj[w])
                    act = c2.text_input("조절 내용 (필수)", placeholder="예: 다음 순번보다 먼저 투입, 작업자 1명 지원")
                    if st.form_submit_button("현장 조절 기록", type="primary"):
                        run("select fn_delay_act(%s, %s, %s)", (int(aid), who, act), "{result}")
    section("해제된 생산 지연")
    show_df(query("""select to_char(occurred_at, 'MM-DD HH24:MI') as 발생, lot_id as "원장 박스", round(extract(epoch from cleared_at - occurred_at) / 60)::int as "해제까지(분)", message as 내용,
                            passed_by as 전달, acted_by as 조절, action as "조절 내용" from v_delay where status = '해제' order by occurred_at desc limit 30"""), "지난 생산 지연이 없습니다.")


def page_hourly():
    page_title("Hourly Output", "시간대별 생산량 조회", "시간마다 목표와 실적")
    ov = soft("select lot_id, process, run_min, std_min, cause, next_dept from v_work_time where state = '초과' order by run_min::numeric / greatest(std_min, 1) desc")
    if len(ov):
        st.warning("⌛ 표준시간을 넘겨 아직 실적에 안 올라온 작업이 있습니다  \n" + "  \n".join(f"**{r.process}** {r.lot_id} · {r.run_min}분째 (표준 {r.std_min}분) · {r.cause} [{r.next_dept}]" for r in ov.head(5).itertuples()))
        go_link("worktime", "hr")
    now = datetime.now(ZoneInfo("Asia/Seoul"))
    c1, c2, c3 = st.columns([1, 1, 1])
    day = c1.date_input("생산일 (08시 ~ 다음 날 08시)", value=(now - timedelta(hours=8)).date(), key="hr_day")
    proc = c2.selectbox("공정", [p for p in LOT_PROCESSES if p != "세정"], index=5, key="hr_proc")
    models = list(model_ids())
    model = model_pick("hr", c3) or "전체"
    df = query("select process as 공정, model_id as 제품, h, target as 목표, actual as 생산량 from v_plan_hourly where day = %s", (day,))
    if model != "전체":
        df = df[df["제품"] == model]
    hours = [f"{(8 + i) % 24:02d}시" for i in range(24)]
    start = datetime(day.year, day.month, day.day, 8, tzinfo=ZoneInfo("Asia/Seoul"))
    gone = (now - start).total_seconds() / 3600
    passed = max(0, min(24, int(gone) + 1))                                             # 아직 안 온 시간은 0이 아니라 빈칸
    df["시간대"] = df.h.map(lambda i: hours[i])
    one = df[df["공정"] == proc]
    goal, total = int(one["목표"].sum()), int(one["생산량"].sum())
    by_h = one.groupby("h")[["목표", "생산량"]].sum().reindex(range(24)).fillna(0)
    due = int(by_h["목표"][:max(0, min(24, int(gone)))].sum())                               # 이미 끝난 시간대까지의 목표
    diff = total - due
    if goal:
        metric_row([(f"오늘 계획 · {proc}" if gone < 24 else f"계획 · {proc}", f"{goal:,} 셀"), ("지금까지 목표" if 0 <= gone < 24 else "목표", f"{due:,}"), ("실적", f"{total:,}"),
                    ("목표 대비", f"{'+' if diff > 0 else ''}{diff:,}"), ("하루 달성률", f"{100 * total / goal:.1f}%")])
    else:
        dayq = int(by_h["생산량"][:12].sum())
        metric_row([(f"{proc} 실적", f"{total:,} 셀"), ("주간 (08~20시)", f"{dayq:,}"), ("야간 (20~08시)", f"{total - dayq:,}")])
        st.caption("이 날짜에는 생산계획이 없어 실적만 표시합니다")
    section(f"{proc} 시간당 목표와 실적", f"{day} 08시부터 · 주황 선 = 목표")
    x = alt.X("시간대:N", sort=hours, scale=alt.Scale(domain=hours, paddingInner=.22, paddingOuter=.1), title=None, axis=alt.Axis(labelAngle=0, labelOverlap=True))
    act, tgt = one.groupby(["시간대", "제품"], as_index=False)["생산량"].sum(), by_h[by_h["목표"] > 0].reset_index().assign(시간대=lambda t: t.h.map(lambda i: hours[i]))
    line = alt.Chart(tgt).mark_tick(color="#F0954A", thickness=3, width={"band": 1}).encode(x=x, y="목표:Q", tooltip=["시간대", alt.Tooltip("목표:Q", format=",")])
    if act["생산량"].sum():
        bars = stacked_bars(act, "시간대", "생산량", "제품", hours, dict(zip(models, STACK_COLORS)), ytitle="생산량 (셀)", height=300, under=line)
        st.altair_chart(bars, width="stretch")
    elif len(tgt):
        st.altair_chart(line.properties(height=300), width="stretch")
    else:
        st.info("이 날짜에는 목표와 실적이 없습니다.")
    # 누적: 시간마다 앞서는지 밀리는지
    cum = by_h.cumsum()
    procs = [p for p in LOT_PROCESSES if p != "세정"]
    num = lambda v: f"{int(v):,}"
    head = "".join(f'<th class="{"n" if i == 12 else ""}">{h[:2]}</th>' for i, h in enumerate(hours))
    line_ = lambda name, vals, cls="": f'<tr class="{cls}"><th>{name}</th>' + "".join(f'<td class="{"n" if i == 12 else ""} {c}">{v}</td>' for i, (v, c) in enumerate(vals)) + "</tr>"
    dif = cum["생산량"] - cum["목표"]
    css = """<style>table.hr{border-collapse:collapse;width:100%;font-size:12px;font-variant-numeric:tabular-nums}
        table.hr th,table.hr td{border:1px solid #22303d;padding:6px 3px;text-align:right;white-space:nowrap;line-height:1.35}
        table.hr th{color:#8fa1b2;font-weight:500;background:#13202c} table.hr tr>th:first-child{text-align:left;padding-left:8px}
        table.hr td.z{color:#4d5b69} table.hr td.t{font-weight:700;padding-right:6px} table.hr .n{border-left:2px solid #F0954A}
        table.hr small{color:#F0954A;font-size:10.5px;display:block} table.hr td.lo{color:#FF8A7A;font-weight:700} table.hr td.hi{color:#5CC8A1}
        table.hr tr.on th:first-child{color:#F0954A}</style>"""
    section("누적 실적", f"{proc} · 빨강 = 500셀 넘게 밀림" if goal else proc)
    st.markdown(css + f'<div style="overflow-x:auto"><table class="hr"><tr><th>시간대</th>{head}</tr>'
                + (line_("목표 누적", [(num(v), "z" if v == 0 else "") for v in cum["목표"]]) if goal else "")
                + line_("실적 누적", [(num(v) if i < passed else "", "z" if v == 0 else "") for i, v in enumerate(cum["생산량"])])
                + (line_("차이", [((f"{int(v):+,}" if v else "0") if i < passed else "", "lo" if v < -500 else "hi" if v >= 0 else "") for i, v in enumerate(dif)]) if goal else "") + "</table></div>", unsafe_allow_html=True)
    section("공정별 시간대 실적", "큰 숫자 = 실적 · 주황 = 목표")
    body = ""
    for p in procs:
        g = df[df["공정"] == p].groupby("h")[["목표", "생산량"]].sum().reindex(range(24)).fillna(0)
        body += f'<tr class="{"on" if p == proc else ""}"><th>{p}</th><td class="t">{num(g["생산량"].sum())}<small>{num(g["목표"].sum())}</small></td>' + "".join(
            f'<td class="{"n" if i == 12 else ""} {"z" if a == 0 else ""}">{num(a) if i < passed else "&nbsp;"}<small>{num(t) if t else "&nbsp;"}</small></td>' for i, (t, a) in enumerate(g.itertuples(index=False))) + "</tr>"
    st.markdown(f'<div style="overflow-x:auto"><table class="hr"><tr><th>공정</th><th>합계</th>{head}</tr>{body}</table></div>', unsafe_allow_html=True)
    explain("시간당 목표 = 생산계획의 투입 시각에 공정 표준시간을 더해, 그 시간에 끝나야 할 LOT의 셀 수입니다 (하루 물량 ÷ 24가 아닙니다)")
    explain("생산량 = 그 시간에 끝난 작업의 양품(Out) · LOT(지그 1개) 단위로 끝나므로 약 100셀씩 올라갑니다")


def box_history(box, n):
    """원장 박스 하나: 공정이 세로로, 지그 5개를 모아서"""
    b = query("""select b.cust_box_no, b.model_id, b.sheet_count, o.due_date, (select count(*) from cell c join lot l using (lot_id) where l.box_id = b.box_id and c.status in ('출하', '반품'))::int as shipped
                 from raw_box b left join sales_order o using (order_no) where b.box_id = %s""", (box,)).iloc[0]
    h = query("""select p.process as 공정, count(*) filter (where p.ended_at is not null)::int as done, count(*)::int as cnt, min(p.started_at) as a,
                        case when count(*) = count(p.ended_at) then max(p.ended_at) end as b, sum(p.out_qty)::int as 생산량, string_agg(distinct w.name, ', ') as 작업자,
                        string_agg(distinct e.name, ', ') as 설비명, sum(p.in_qty)::int as 투입, sum(p.loss_qty)::int as 불량, sum(p.bgrade_qty)::int as "B급"
                 from process_history p join lot l using (lot_id) left join worker w using (worker_id) left join equipment e using (equipment_id)
                 where l.box_id = %s group by 1 order by 4""", (box,))
    off = canceled_lots(box)
    if off:
        at, who, why = next(iter(off.values()))
        st.warning(f"입고 취소한 LOT {len(off)}개 · {', '.join(sorted(off))} · {pd.to_datetime(at).tz_convert('Asia/Seoul'):%m-%d %H:%M} {who} · {why}")
    n -= len(off)
    metric_row([("고객 박스 번호", b.cust_box_no), ("제품명", b.model_id), ("원장", f"{int(b.sheet_count) - 10 * len(off)}장 · LOT {n}개"), ("납기", str(b.due_date or "-")), ("출하", f"{int(b.shipped):,} 셀")])
    if off and n == 0:
        return
    route = [p for p in WIP_COLS if p != "세정"]
    rows = pd.concat([h, pd.DataFrame({"공정": [p for p in route if p not in set(h["공정"])]})], ignore_index=True)
    rows = rows.sort_values("공정", key=lambda c: c.map(WIP_COLS.index)).reset_index(drop=True)
    rows["끝난 LOT"] = [f"{int(d)} / {n}" if pd.notna(d) else "" for d in rows["done"]]
    for a, t in (("a", "첫 시작"), ("b", "마지막 종료")):
        rows[t] = pd.to_datetime(rows[a], utc=True).dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M")
    num, cols = ["생산량", "투입", "불량", "B급"], ["공정", "끝난 LOT", "첫 시작", "마지막 종료", "생산량", "작업자", "설비명", "투입", "불량", "B급"]
    rows[num] = rows[num].astype("Float64")
    text = [c for c in cols if c not in num]
    rows[text] = rows[text].astype(object).where(rows[text].notna(), "")
    section(f"{box} 공정 이력", f"LOT {n}개 합계")
    st.dataframe(rows[cols].style.format("{:,.0f}", subset=num, na_rep=""), width="stretch", hide_index=True, placeholder="", height=38 + 35 * len(rows))
    j = query("""select l.lot_id as "LOT", l.status as "지금 위치", x.equipment_id as 열처리기, x.seq as 순차, x.slot_no as "로 자리", x.carrier_id as "지그 번호",
                        (select count(*) from cell c where c.lot_id = l.lot_id)::int as 셀, coalesce(x.breaks, 0) as 파손, coalesce(x.defects, 0) as "외관 불량",
                        (select count(*) from cell c where c.lot_id = l.lot_id and c.status in ('출하', '반품'))::int as 출하
                 from lot l left join v_heat_run_load x on x.lot_id = l.lot_id where l.box_id = %s order by 1""", (box,))
    j["지금 위치"] = j["지금 위치"].mask(j["LOT"].isin(list(off)), "입고 취소")
    j.insert(j.columns.get_loc("출하"), "불량(%)", (100 * (j["파손"] + j["외관 불량"]) / j["셀"].where(j["셀"] > 0)).astype(float).round(1))
    section("LOT별 비교", "한 LOT만 불량이 많은지")
    bad = j["파손"] + j["외관 불량"]
    i, rest = int(bad.idxmax()), (bad.sum() - bad.max()) / max(1, len(j) - 1)
    if len(j) > 1 and bad[i] >= 8 and bad[i] >= 3 * max(rest, 1):
        where = f"{j['열처리기'][i]} 로 자리 {int(j['로 자리'][i])}" if pd.notna(j["로 자리"][i]) else "로 자리"
        st.warning(f"**발견** {j['LOT'][i]}만 불량 {int(bad[i])}셀 · 나머지 LOT 평균 {rest:.0f}셀 → {where}와 이 LOT의 지그 번호부터 확인하세요")
    show_df(j)
    explain("원장 박스 1개를 지그 5개에 나눠 담고, 지그 1개가 LOT 1개입니다 · LOT -1은 이 박스의 첫 번째 LOT이고, 가공부터 포장·출하까지 같은 번호로 갑니다")


def page_lot_history():
    page_title("LOT History", "LOT 이력 조회", "박스나 LOT 번호로 전 공정 이력")
    m = model_pick("lh")
    c1, c2 = st.columns([2, 3])
    kw = c1.text_input("LOT", placeholder="고객 박스 번호 · 우리 박스 번호 · LOT 번호 (일부만 쳐도 됩니다)", key="lh_kw").strip().upper()
    hit = query("""select coalesce(l.box_id, l.lot_id) as id, min(l.model_id) as model_id, bool_or(l.jig_no is not null) as box, count(*)::int as n,
                          string_agg(distinct l.status, ' · ') as status
                   from lot l left join lateral (select max(started_at) as t from process_history p where p.lot_id = l.lot_id) m on true
                     left join raw_box rb on rb.box_id = l.box_id
                   where (l.lot_id like %s or rb.cust_box_no like %s) and (%s::text is null or l.model_id = %s) group by 1 order by (coalesce(l.box_id, l.lot_id) = %s) desc, max(m.t) desc nulls last, 1 desc limit 30""", (f"%{kw}%", f"%{kw}%", m, m, kw))
    if hit.empty:
        st.warning(f"'{kw}'에 맞는 {m + ' ' if m else ''}LOT이 없습니다.")
        return
    gone = canceled_lots()
    if gone:
        whole = pd.Series(list(gone)).str.rsplit("-", n=1).str[0].value_counts()
        hit["status"] = [("입고 취소" if whole.get(r.id, 0) >= r.n else r.status) for r in hit.itertuples()]
    hi = hit.set_index("id")
    lot = hit.id[0] if len(hit) == 1 or hit.id[0] == kw else c2.selectbox(
        f"맞는 것 {len(hit)}개{' (최근 30개)' if len(hit) == 30 else ''}", hit.id, format_func=lambda l: f"{l} | {hi.loc[l, 'model_id']} | {hi.loc[l, 'status']}", key="lh_pick")
    if hi.loc[lot, "box"]:
        nos = query("select jig_no from lot where box_id = %s order by 1", (lot,)).jig_no.astype(int).tolist()
        tail = kw.rsplit("-", 1)[-1]
        first = f"LOT -{tail}" if kw.startswith(lot + "-") and tail.isdigit() and int(tail) in nos else "박스 전체"
        view = st.segmented_control("보기", ["박스 전체"] + [f"LOT -{n}" for n in nos], default=first, key=f"lh_view_{lot}_{first}") or "박스 전체"
        if view == "박스 전체":
            box_history(lot, len(nos))
            return
        lot = f"{lot}{view.split()[-1]}"
    l = query("""select l.lot_id, l.model_id, l.lot_type, l.status, l.order_no, o.due_date,
                        (select count(*) from cell c where c.current_lot_id = l.lot_id and c.status in ('정상', '리워크', '출하'))::int good
                 from lot l left join sales_order o using (order_no) where l.lot_id = %s""", (lot,)).iloc[0]
    if lot in gone:
        at, who, why = gone[lot]
        st.warning(f"**입고 취소** · {pd.to_datetime(at).tz_convert('Asia/Seoul'):%m-%d %H:%M} · {who} · {why}")
        return
    h = query("""select p.process as 공정, p.status as 상태, p.started_at, p.ended_at, p.in_qty as 투입, p.loss_qty as 불량, p.bgrade_qty as "B급", p.out_qty as 생산량,
                        w.name as 작업자, e.name as 설비명, p.note as 비고,
                        round(extract(epoch from coalesce(p.ended_at, now()) - p.started_at) / 60 - p.hold_min)::int as "작업(분)"
                 from process_history p left join worker w using (worker_id) left join equipment e using (equipment_id)
                 where p.lot_id = %s order by p.started_at, p.id""", (lot,))
    metric_row([("제품명", l.model_id), ("지금 위치", l.status), ("납기", str(l.due_date or "-")), ("양품", f"{int(l.good):,} 셀" if l.good else "-")])
    route = WIP_COLS[3:] if l.lot_type == "REWORK" else [p for p in WIP_COLS if p != "세정"]
    left = [] if l.status == "완료" else (route if l.status not in route + ["세정"] else (["세정"] + WIP_COLS[4:] if l.status == "세정" else route[route.index(l.status):]))
    if len(h) and h.ended_at.isna().any() and left:
        left = left[1:]                                                                     # 지금 작업 중인 공정은 이미 줄이 있다
    rows = pd.concat([h, pd.DataFrame({"공정": left, "상태": ["대기" if i == 0 and not (len(h) and h.ended_at.isna().any()) else "예정" for i in range(len(left))]})], ignore_index=True)
    for a, b in (("started_at", "작업시작"), ("ended_at", "작업종료")):
        rows[b] = pd.to_datetime(rows[a], utc=True).dt.tz_convert("Asia/Seoul").dt.strftime("%m-%d %H:%M")
    cols = ["공정", "상태", "작업시작", "작업종료", "생산량", "작업자", "설비명", "작업(분)", "투입", "불량", "B급"]
    if rows["비고"].fillna("").str.strip().any():
        cols.append("비고")
    num = ["생산량", "작업(분)", "투입", "불량", "B급"]
    rows[num] = rows[num].astype("Float64")
    section(f"{lot} 공정 이력", "REWORK LOT" if l.lot_type == "REWORK" else "")
    text = [c for c in cols if c not in num]
    rows[text] = rows[text].astype(object).where(rows[text].notna(), "")
    st.dataframe(rows[cols].style.format("{:,.0f}", subset=num, na_rep=""), width="stretch", hide_index=True, placeholder="", height=38 + 35 * len(rows),
                 column_config={"작업자": st.column_config.Column(width=130), "설비명": st.column_config.Column(width=125), **{c: st.column_config.Column(width=62) for c in ["상태"] + num}})
    explain("생산량 = 다음 공정으로 넘어간 양품 · 작업(분)은 HOLD 시간을 뺀 값 · 셀 하나하나의 이력은 [LOT 역추적 조회]에서 QR로 봅니다")


# 불량은 셀 하나에 한 줄로 저장되고, 조회할 때 개수로 모은다 (파손은 break_log)
DEFECT_ROWS = """
  with d as (
    select i.cell_id, i.process, i.defect_code, i.inspected_at as at, i.carrier_id, i.row_no, i.col_no, i.qr_code
    from inspection i where i.result = '불량' and i.inspected_at >= %s::date and i.inspected_at < %s::date + 1
    union all
    select b.cell_id, null, 'BRK', b.occurred_at, b.carrier_id, b.row_no, b.col_no, null
    from break_log b where b.cell_id is not null and b.occurred_at >= %s::date and b.occurred_at < %s::date + 1)
  select d.at, d.at::date as 일자, coalesce(d.process, p.process, '열처리') as 공정, dc.name as 불량, d.cell_id, coalesce(p.lot_id, c.lot_id) as "LOT",
         l.model_id as 모델, coalesce(p.equipment_id, '-') as 설비, coalesce(d.carrier_id, sh.carrier_id) as carrier_id,
         coalesce(d.row_no, sh.row_no) as row_no, coalesce(d.col_no, sh.col_no) as col_no, coalesce(d.qr_code, '-') as qr
  from d join cell c using (cell_id) join lot l on l.lot_id = c.lot_id join defect_code dc on dc.defect_code = d.defect_code
  left join lateral (
    select h.lot_id, h.process, h.equipment_id from process_history h
    where h.lot_id in (select c.lot_id union all select r.rlot_id from rework_lot_cell r where r.cell_id = d.cell_id)
      and (h.process = d.process or (d.process is null and d.at between h.started_at and h.ended_at))
    order by (d.at between h.started_at and coalesce(h.ended_at, now())) desc, abs(extract(epoch from d.at - h.started_at)) limit 1) p on true
  left join lateral (
    select s.carrier_id, s.row_no, s.col_no from slot_history s
    where d.carrier_id is null and d.process = '외관검사' and s.cell_id = d.cell_id and s.valid_from <= d.at order by s.valid_from desc limit 1) sh on true"""


def defect_summary(d_from, d_to):
    """불량 집계: 공정을 고르고 보는 기준(일자 · LOT · 모델 · 설비)별로 불량 이름마다 개수를 센다."""
    m = model_pick("ds")
    c1, c2, c3 = st.columns([1, 2, 2])
    proc = c1.selectbox("공정", ["외관검사", "포장검사", "열처리", "전체"], key="ds_proc")
    by = c2.segmented_control("보는 기준", ["일자", "LOT", "모델", "설비"], default="일자", key="ds_by") or "일자"
    kw = c3.text_input("LOT 검색", placeholder="예: L-2612", key="ds_kw").strip().upper()
    rows = query(DEFECT_ROWS, (d_from, d_to, d_from, d_to))
    work = query("""select ended_at::date as 일자, process as 공정, lot_id as "LOT", model_id as 모델, equipment_id as 설비, in_qty
                    from v_work_done where ended_at >= %s::date and ended_at < %s::date + 1""", (d_from, d_to))
    if m:
        rows, work = rows[rows["모델"] == m], work[work["모델"] == m]
    heat = work[work["공정"] == "열처리"]
    if kw:
        heat = heat[heat["LOT"].str.contains(kw, regex=False)]
    if proc != "전체":
        rows, work = rows[rows["공정"] == proc], work[work["공정"] == proc]
    if kw:
        rows, work = rows[rows["LOT"].str.contains(kw, regex=False)], work[work["LOT"].str.contains(kw, regex=False)]
    if rows.empty and (work.empty or proc == "전체"):
        st.info("조건에 해당하는 불량이 없습니다.")
        return
    cnt = pd.crosstab(rows[by], rows["불량"]) if not rows.empty else pd.DataFrame(index=pd.Index([], name=by))
    cnt = cnt[cnt.sum().sort_values(ascending=False).index] if len(cnt.columns) else cnt              # 많은 불량이 왼쪽
    names = list(cnt.columns)
    if proc != "전체":                                                                                  # 불량이 0개인 날 · LOT도 줄로 보인다
        ins = work.groupby(by)["in_qty"].sum()
        cnt = cnt.reindex(cnt.index.union(ins.index)).fillna(0).astype(int)
    cnt["합계"] = cnt[names].sum(axis=1).astype(int) if names else 0
    metrics = [("불량 합계", f"{int(cnt['합계'].sum()):,} 셀")]
    if proc != "전체":
        cnt.insert(0, "투입", ins.reindex(cnt.index).fillna(0).astype(int))
        cnt["불량률(%)"] = (100 * cnt["합계"] / cnt["투입"].where(cnt["투입"] > 0)).astype(float).round(2)
        total = int(cnt["투입"].sum())
        metrics = [("투입", f"{total:,} 셀")] + metrics + [("불량률", f"{100 * cnt['합계'].sum() / total:.2f}%" if total else "-")]
    if names:
        metrics.append(("가장 많은 불량", f"{names[0]} {int(cnt[names[0]].sum()):,}"))
    cnt = cnt.sort_index(ascending=by not in ("일자", "LOT"))
    metric_row(metrics)
    base = heat if proc == "전체" else work
    rate = cnt[names].div(base.groupby(by)["in_qty"].sum().reindex(cnt.index), axis=0).mul(100).dropna() if names and not (proc == "전체" and by == "설비") else pd.DataFrame()
    if len(rate):
        if by == "LOT":
            rate = rate.loc[rate.sum(axis=1).sort_values(ascending=False).index[:12]]
        elif by == "일자":
            rate = rate.sort_index()
        lab = [f"{k:%m-%d}" if by == "일자" else str(k).removeprefix("L-") for k in rate.index]
        long = rate.set_axis(pd.Index(lab, name=by)).rename_axis(columns="불량").stack().rename("비율").reset_index()
        section({"일자": "그날", "LOT": "LOT", "모델": "모델별", "설비": "설비별"}[by] + " 투입 대비 불량률 (%)", ("불량률 높은 12개 · " if by == "LOT" else "") + f"불량 이름마다 · 분모 = {'열처리' if proc == '전체' else proc}에 넣은 셀 · 맨 위 숫자 = 합계")
        st.altair_chart(stacked_bars(long, by, "비율", "불량", lab, DEFECT_COLORS, pct=True, ytitle="불량률 (%)", height=340), width="stretch")
    section("불량 개수")
    table = cnt.reset_index().rename(columns={"index": by})
    table.columns.name = None
    explain("숫자는 셀 개수입니다 · 줄을 누르면 그 줄의 불량 셀이 아래에 나옵니다 · B급으로 살린 셀도 불량 발생으로 세므로 Loss와 다를 수 있습니다")
    pick = st.dataframe(table, hide_index=True, width="stretch", on_select="rerun", selection_mode="single-row", key=f"ds_{proc}_{by}",
                        column_config={**{c: st.column_config.NumberColumn(format="localized") for c in table.columns if c not in (by, "불량률(%)")},
                                       "불량률(%)": st.column_config.NumberColumn(format="%.2f")})
    sel = pick.selection.rows
    if sel and sel[0] < len(table):
        key = table.iloc[sel[0]][by]
        cells = rows[rows[by] == key].sort_values(["불량", "at"])
        section(f"{key} 불량 셀 {len(cells):,}개", "위에서 고른 줄")
        show_df(cells.assign(좌석=[f"{c} {int(r)}-{int(k)}" if pd.notna(r) else "-" for c, r, k in zip(cells.carrier_id, cells.row_no, cells.col_no)])
                [["불량", "cell_id", "LOT", "공정", "설비", "좌석", "qr", "at"]].rename(columns={"cell_id": "셀", "qr": "QR", "at": "시각"}).assign(시각=lambda x: x["시각"].dt.strftime("%m-%d %H:%M")), "이 줄에는 불량이 없습니다.")


def page_defect():
    page_title("Defect summary", "불량 집계 조회", "줄을 누르면 셀까지")
    defect_summary(*date_range("defect"))


def page_history():
    page_title("Production History", "작업 실적 조회", "작업 시작 · 종료 · 수량")
    m = model_pick("hist")
    d_from, d_to = date_range("hist")
    c1, c2 = st.columns([2, 3])
    p = c1.selectbox("공정", ["전체"] + LOT_PROCESSES)
    kw = c2.text_input("LOT 검색", placeholder="예: L-261116")
    where, params = ["ended_at::date between %s and %s"], [d_from, d_to]
    if p != "전체":
        where.append("process = %s"); params.append(p)
    if m:
        where.append("model_id = %s"); params.append(m)
    if kw:
        where.append("lot_id ilike %s"); params.append(f"%{kw.strip()}%")
    df = query(f"""select lot_id as "LOT", model_id as 모델, process as 공정, equipment_id as 설비, worker_name as 작업자,
                          started_at as 시작시각, ended_at as 종료시각, work_min as "작업(분)", hold_min as "HOLD(분)",
                          in_qty as "In", loss_qty as "Loss", out_qty as "Out", note as 비고
                   from v_work_done where {' and '.join(where)} order by ended_at desc limit 500""", params)
    section("작업 실적 현황")
    if df.empty:
        st.warning("조건에 해당하는 작업 실적이 없습니다.")
        return
    metric_row([("작업 건수", f"{len(df):,} 건"), ("In", f"{int(df['In'].sum()):,}"), ("Loss", f"{int(df['Loss'].sum()):,}"),
                ("평균 작업 시간", f"{df['작업(분)'].mean():.0f} 분")])
    show_df(df)


# =========================================================
# 6. LOT 역추적
# =========================================================
CELL_TRACE = """
  with k as (select x.v, x.o::int as o from unnest(%s::text[]) with ordinality x(v, o)),
  f as (select k.o, k.v, coalesce((select q.cell_id from qr_history q where q.qr_code = k.v), (select c.cell_id from cell c where c.cell_id = k.v)) as cell_id from k)
  select f.o, f.v as "입력값", b.cust_box_no as "고객 박스 번호", l.box_id as "원장 박스", c.sheet_no::int as "원장(번째 장)", l.model_id as 모델, c.lot_id as "LOT", c.cell_id as "셀 ID",
         s.carrier_id as 지그, s.row_no::int as 행, s.col_no::int as 열, h.equipment_id as 열처리기, h.run_date as 열처리일, h.seq::int as 순차, x.slot_no::int as "로 자리", h.heat_run_id as "열처리 회차",
         (select min(q.issued_at at time zone 'Asia/Seoul')::date from qr_history q where q.cell_id = c.cell_id) as 필름포장일,
         (select string_agg(rc.rlot_id, ' → ' order by rc.assigned_at) from rework_lot_cell rc where rc.cell_id = c.cell_id) as "REWORK LOT",
         case when c.status in ('출하', '반품') then sh.d end as 출하일, case when c.status in ('출하', '반품') then coalesce(sh.order_no, l.order_no) end as 수주,
         case when c.status in ('출하', '반품') then sb.box_no end as "출하 박스",
         c.status as 상태, (b.received_at at time zone 'Asia/Seoul')::date as 입고일
  from f left join cell c on c.cell_id = f.cell_id left join lot l on l.lot_id = c.lot_id left join raw_box b on b.box_id = l.box_id
  left join heat_run h on h.heat_run_id = c.heat_run_id left join heat_run_lot x on x.heat_run_id = c.heat_run_id and x.lot_id = c.lot_id
  left join lateral (select * from slot_history z where z.cell_id = c.cell_id order by z.valid_from, z.id limit 1) s on true
  left join lateral (select (v.confirmed_at at time zone 'Asia/Seoul')::date as d, v.order_no from v_shipment v where v.lot_id = c.current_lot_id and v.state <> '취소됨' order by v.confirmed_at desc limit 1) sh on true
  left join lateral (select b2.box_no from ship_box_lot y join ship_box b2 using (ship_box_id) where y.lot_id = c.current_lot_id and c.cell_id = any(y.cells) and b2.status <> '해체됨' limit 1) sb on true
  order by f.o"""
SEND_COLS = ["입력값", "고객 박스 번호", "원장 박스", "원장(번째 장)", "모델", "LOT", "셀 ID", "지그", "행", "열", "열처리기", "열처리일", "순차", "로 자리", "필름포장일", "REWORK LOT", "출하일", "수주", "출하 박스"]      # 고객에게 보내는 칸 (작업자 · 사내 상태는 뺀다)


def cells_by_process(ok):
    """셀은 세로, 공정은 가로: 셀마다 공정별 (시작, 종료, 설비명, 특이사항)"""
    cells = ok["셀 ID"].drop_duplicates().tolist()
    c = query("select cell_id, lot_id, status, current_process from cell where cell_id = any(%s)", (cells,)).set_index("cell_id")
    rw = query("select cell_id, rlot_id from rework_lot_cell where cell_id = any(%s) order by assigned_at", (cells,)).groupby("cell_id")["rlot_id"].agg(list).to_dict()
    bad = {}
    for x in query("""select i.cell_id, i.process, dc.name, i.inspected_at as at from inspection i join defect_code dc using (defect_code) where i.result = '불량' and i.cell_id = any(%s)
                      union all select b.cell_id, coalesce(e.process, '열처리'), '파손', b.occurred_at from break_log b left join equipment e using (equipment_id) where b.cell_id = any(%s) order by 4""", (cells, cells)).itertuples():
        bad.setdefault(x.cell_id, []).append((x.process, x.name))
    lots = sorted(set(c.lot_id) | {l for v in rw.values() for l in v})
    ph = {}
    for x in query("""select p.lot_id, p.process, to_char(p.started_at at time zone 'Asia/Seoul', 'YYYY-MM-DD HH24:MI') as a, to_char(p.ended_at at time zone 'Asia/Seoul', 'YYYY-MM-DD HH24:MI') as b, e.name as eq, p.note, p.hold_min
                      from process_history p left join equipment e using (equipment_id) where p.lot_id = any(%s) order by p.started_at, p.id""", (lots,)).itertuples():
        ph.setdefault(x.lot_id, []).append(x)
    out = {}
    for cid in cells:
        row, seq, bads = {}, [c.lot_id[cid]] + rw.get(cid, []), bad.get(cid, [])
        for n, lot in enumerate(seq):
            last = n == len(seq) - 1
            stop = None                                       # 이 셀이 LOT에서 빠진 공정 (그 뒤 공정은 이 셀의 이력이 아니다)
            if not last:
                stop = "포장검사"
            elif c.status[cid] in ("파손", "불량", "폐기", "B급 대기") and bads:
                stop = bads[-1][0]
            for x in ph.get(lot, []):
                if stop and WIP_COLS.index(x.process) > WIP_COLS.index(stop) and x.process != "세정":
                    continue
                note = [f"재작업 {lot}"] if n else []
                note += [nm for pr, nm in ([b for b in bads if b[0] == x.process][n:n + 1] if x.process == "포장검사" else [b for b in bads if b[0] == x.process] if not n else [])]
                if x.hold_min and x.hold_min > 0:
                    note.append(f"HOLD {int(x.hold_min)}분")
                if isinstance(x.note, str) and x.note.strip():
                    note.append(x.note.replace("HOLD: ", "").strip())
                if x.process == "세정" and not n:
                    note.append("대기시간 초과 재세정")
                row[x.process] = (x.a or "", x.b or "작업 중", x.eq or "", " · ".join(note))
        out[cid] = row
    used = [p for p in WIP_COLS if p != "세정" or any("세정" in v for v in out.values())]
    return out, used


SUB = ["작업시작", "작업종료", "설비명", "특이사항"]


def process_grid(ok, hist, procs):
    e = lambda v: html.escape(str(v))
    head = "".join(f'<th colspan="4" class="g">{p}</th>' for p in procs)
    sub = "".join("".join(f'<th class="{"g" if i == 0 else ""}">{x}</th>' for i, x in enumerate(SUB)) for _ in procs)
    body = []
    for x in ok.to_dict("records"):
        tds = []
        for p in procs:
            a, b, q, n = hist[x["셀 ID"]].get(p, ("", "", "", ""))
            tds.append(f'<td class="g">{a[5:]}</td><td>{b[5:] if b[:2] == "20" else b}</td><td>{e(q)}</td><td class="n" title="{e(n)}">{e(n)}</td>')
        body.append(f'<tr><th>{e(x["입력값"])}</th><td><b>{e(x["고객 박스 번호"])}</b></td><td>{e(x["원장 박스"])}</td><td>{e(x["LOT"])}</td><td>{int(x["행"])}행 {int(x["열"])}열</td>{"".join(tds)}</tr>')
    st.markdown("""<style>.pg{overflow:auto;max-height:620px;border:1px solid #22303d;border-radius:10px} .pg table{border-collapse:separate;border-spacing:0;font-size:12px;white-space:nowrap;margin:0}
        .pg th,.pg td{padding:5px 9px;border:0;border-bottom:1px solid #1b2834;font-variant-numeric:tabular-nums;background:#0f1a25} .pg thead th{position:sticky;top:0;background:#16232f;color:#9fb1c2;font-weight:600;z-index:2;height:28px;text-align:left}
        .pg thead tr:nth-child(2) th{top:28px;font-weight:500} .pg thead th[colspan]{color:#F0954A;text-align:center} .pg .g{border-left:1px solid #2c3d4d}
        .pg tbody th,.pg thead th.k{position:sticky;left:0;z-index:1;background:#16232f;font-weight:600;text-align:left} .pg thead th.k{z-index:3} .pg .n{max-width:210px;overflow:hidden;text-overflow:ellipsis;color:#F0C24A}</style>"""
                + f'<div class="pg"><table><thead><tr><th rowspan="2" class="k">셀 (입력값)</th><th rowspan="2">고객 박스 번호</th><th rowspan="2">우리 박스 번호</th><th rowspan="2">LOT</th><th rowspan="2">지그 자리</th>{head}</tr><tr>{sub}</tr></thead><tbody>{"".join(body)}</tbody></table></div>',
                unsafe_allow_html=True)


def process_sheet(wb, ok, hist, procs, notes):
    from openpyxl.styles import Alignment, Font, PatternFill
    from openpyxl.utils import get_column_letter
    ws, sub = wb.create_sheet("공정 이력"), SUB if notes else SUB[:3]
    base = ["셀 (입력값)", "고객 박스 번호", "우리 박스 번호", "LOT", "지그 자리"]
    ws.append(base + [p if i == 0 else None for p in procs for i in range(len(sub))])
    ws.append([None] * len(base) + sub * len(procs))
    for i in range(len(base)):
        ws.merge_cells(start_row=1, end_row=2, start_column=i + 1, end_column=i + 1)
    for k in range(len(procs)):
        a = len(base) + 1 + k * len(sub)
        ws.merge_cells(start_row=1, end_row=1, start_column=a, end_column=a + len(sub) - 1)
    safe = lambda v: "'" + v if isinstance(v, str) and v[:1] in ("=", "+", "-", "@") else v               # 엑셀이 글자를 수식으로 읽지 않게
    for x in ok.to_dict("records"):
        ws.append([safe(v) for v in [x["입력값"], x["고객 박스 번호"], x["원장 박스"], x["LOT"], f'{int(x["행"])}행 {int(x["열"])}열'] + [v for p in procs for v in hist[x["셀 ID"]].get(p, ("",) * 4)[:len(sub)]]])
    for row in ws.iter_rows(min_row=1, max_row=2):
        for cell in row:
            cell.font, cell.fill, cell.alignment = Font(bold=True), PatternFill("solid", fgColor="E8EEF4"), Alignment(horizontal="center", vertical="center")
    for i in range(1, ws.max_column + 1):
        kind = sub[(i - len(base) - 1) % len(sub)] if i > len(base) else ""
        ws.column_dimensions[get_column_letter(i)].width = 17 if kind.startswith("작업") else 16 if kind == "설비명" else 26 if kind else [20, 16, 16, 17, 12][i - 1]
    ws.freeze_panes = "B3"


def trace_many():
    """불량 셀 여러 개를 한 번에: 원장 박스 번호부터"""
    raw = st.text_area("QR 여러 개", height=150, placeholder="엑셀에서 QR 칸을 복사해 그대로 붙여 넣으세요 (줄바꿈 · 쉼표 · 띄어쓰기 모두 됩니다). 대체된 이전 QR, 셀 ID도 됩니다.", key="tr_many")
    got = [x.upper() for x in re.split(r"[\s,;]+", raw.strip()) if x]
    keys = list(dict.fromkeys(got))
    if not keys:
        st.info("QR을 붙여 넣으면 원장 박스별로 묶어서 보여 줍니다.")
        return
    if len(keys) > 1000:
        st.warning(f"한 번에 1,000개까지 조회합니다 · 입력 {len(keys):,}개 중 앞의 1,000개만 조회했습니다.")
        keys = keys[:1000]
    d = query(CELL_TRACE, (keys,))
    ok, no = d[d["셀 ID"].notna()], d[d["셀 ID"].isna()]
    metric_row([("입력", f"{len(got):,} 개" + (f" (중복 {len(got) - len(set(got)):,})" if len(got) != len(set(got)) else "")), ("찾음", f"{len(ok):,}"), ("못 찾음", f"{len(no):,}"), ("원장 박스", f"{ok['원장 박스'].nunique():,} 개")])
    if len(no):
        st.warning("찾지 못한 값: " + ", ".join(html.escape(v) for v in no["입력값"].head(20)) + (f" 외 {len(no) - 20}개" if len(no) > 20 else ""))
    if ok.empty:
        return
    ok = ok.astype({"행": int, "열": int}, errors="ignore")
    hist, procs = cells_by_process(ok)
    section("셀별 공정 이력", "옆으로 밀어서 보기")
    process_grid(ok, hist, procs)
    from openpyxl import Workbook
    c1, c2, c3 = st.columns([1, 1, 2])
    send = c2.toggle("고객 제출용 (특이사항 빼기)", key="tr_send")
    wb = Workbook(); wb.remove(wb.active)
    process_sheet(wb, ok, hist, procs, not send)
    ws = wb.create_sheet("원장 박스 · 자리")
    ws.append(SEND_COLS)
    for x in ok[SEND_COLS].astype(object).where(ok[SEND_COLS].notna(), None).values.tolist():
        ws.append(["'" + v if isinstance(v, str) and v[:1] in ("=", "+", "-", "@") else int(v) if isinstance(v, float) else v for v in x])
    ws.freeze_panes = "B2"
    for k, w in enumerate([20, 16, 16, 12, 11, 17, 22, 10, 6, 6, 10, 12, 7, 8, 12, 18, 12, 13, 16]):
        ws.column_dimensions[chr(65 + k)].width = w
    if len(no):
        ws = wb.create_sheet("찾지 못한 값")
        for v in no["입력값"]:
            ws.append(["'" + v if v[:1] in ("=", "+", "-", "@") else v])
    out = io.BytesIO(); wb.save(out)
    c1.download_button("엑셀로 받기", out.getvalue(), f"trace_{today_kst():%y%m%d}_{ok['셀 ID'].nunique()}cells.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", type="primary", width="stretch")
    c3.caption("고객에게 보낼 때는 켜세요")
    explain("엑셀에는 작업자 이름과 사내 셀 상태를 넣지 않습니다. 특이사항에는 불량명과 HOLD 사유가 들어 있습니다")
    one = ok.drop_duplicates("셀 ID")                     # 이전 QR과 새 QR을 같이 넣어도 셀은 한 번만 센다
    box = one.groupby("원장 박스").agg(고객_박스_번호=("고객 박스 번호", "first"), 모델=("모델", "first"), 입고일=("입고일", "first"), 조회한_셀=("셀 ID", "size"), 지그=("지그", "nunique"), 열처리_회차=("열처리 회차", "nunique")).reset_index()
    tot = query("select l.box_id, count(*)::int as n, count(*) filter (where c.status in ('출하', '반품'))::int as s from cell c join lot l using (lot_id) where l.box_id = any(%s) group by 1", (box["원장 박스"].tolist(),)).set_index("box_id")
    box["박스 전체 셀"], box["출하한 셀"] = box["원장 박스"].map(tot.n), box["원장 박스"].map(tot.s)
    box = box[["고객_박스_번호"] + [c for c in box.columns if c != "고객_박스_번호"]].rename(columns={"고객_박스_번호": "고객 박스 번호", "원장 박스": "우리 박스 번호", "조회한_셀": "조회한 셀", "열처리_회차": "열처리 회차"}).sort_values(["조회한 셀", "우리 박스 번호"], ascending=[False, True])
    section("원장 박스별", "조회한 셀이 많은 박스부터")
    show_df(box)
    if len(one) > 1:
        rows = []
        for name, key in (("원장 박스", one["원장 박스"]), ("열처리 회차", one["열처리 회차"]), ("열처리기", one["열처리기"]), ("지그", one["지그"]), ("필름포장일", one["필름포장일"].astype("string"))):
            v = key.dropna().value_counts()
            if len(v):
                rows.append({"기준": name, "가장 많이 겹친 값": str(v.index[0]), "셀": int(v.iloc[0]), "비율(%)": round(100 * v.iloc[0] / len(one), 1), "나온 종류": int(len(v))})
        section("공통 요인", f"조회한 셀 {len(one):,}개 중 몇 개가 같은 곳을 지났나")
        show_df(pd.DataFrame(rows))
        explain("많이 겹친다고 바로 원인은 아닙니다. 박스와 열처리 회차가 같이 높으면 둘 중 어느 쪽인지 이 표만으로는 알 수 없습니다 (기본은 한 회차에 한 박스)")
    with st.expander("원장 장수 · 로 자리까지 한 줄로 보기"):
        show_df(ok.drop(columns=["o", "열처리 회차", "입고일"]))


def page_trace():
    page_title("Traceability", "LOT 역추적 조회", "QR → 박스 → 지그 자리 → 열처리 회차")
    how = st.segmented_control("조회 방법", ["1개 자세히", "여러 개 한 번에"], default="1개 자세히", key="tr_how", label_visibility="collapsed") or "1개 자세히"
    if how == "여러 개 한 번에":
        trace_many()
        return
    section("QR 조회")
    qr = st.text_input("QR 코드", placeholder="아래 최근 발번 QR에서 복사하세요. 대체된 이전 QR로도 조회됩니다.")
    if qr:
        t = query("select * from v_trace where qr_code = %s", (qr.strip(),))
        if t.empty:
            st.warning("해당 QR을 찾을 수 없습니다.")
        else:
            r = t.iloc[0]
            seat = query("select carrier_id, row_no, col_no from slot_history where cell_id = %s order by valid_from, id limit 1", (r.cell_id,))
            at = seat.iloc[0] if len(seat) else None
            metric_row([("고객 박스 번호", r.cust_box_no), ("우리 박스 번호", r.box_id)])
            metric_row([("원장", f"{int(r.sheet_no)}번째 장 · {int(r.pos)}번째 셀"), ("가상 셀 ID", r.cell_id)])
            metric_row([
                        ("지그 · 자리", f"{at.carrier_id} · {int(at.row_no)}행 {int(at.col_no)}열" if at is not None else "-"),
                        ("열처리", (f"{r.furnace} · {int(r.seq)}순차" + (f" · 로 {int(r.furnace_slot)}번 자리" if pd.notna(r.furnace_slot) else "")) if r.furnace else "-")])
            metric_row([("REWORK LOT", r.rework_lots if r.rework_lots else "거치지 않음"), ("모델 · 고객사", f"{r.model_id} · {r.customer_id}")])
            st.caption(f"셀 상태 **{r.cell_status}** · 현재 LOT **{r.current_lot_id}** · 원래 LOT은 바뀌지 않고, 재작업 중 작업 · 출하는 현재 LOT 기준으로 셉니다")
            hr = query("""select h.clean_age, h.clean_cycle, d.reason, w.name from heat_run h left join clean_delay d on d.id = h.clean_delay_id
                          left join worker w on w.worker_id = d.approved_by where h.heat_run_id = %s""", (r.heat_run_id,))
            if not hr.empty and pd.notna(hr.clean_age.iloc[0]):
                h = hr.iloc[0]
                txt = f"열처리 투입 때 청소 후 **{int(h.clean_age)}일째** (주기 {int(h.clean_cycle)}일)"
                if h.clean_age > h.clean_cycle:
                    st.warning("🧹 청소 지연 투입 · " + txt + (f" · 미루기 승인 {h['name']}: {h.reason}" if h.reason else " · 승인 기록 없음"))
                else:
                    st.caption("🧹 " + txt)
            bx = query("select * from fn_cell_boxes(%s)", ([r.cell_id],))
            if len(bx):
                section("출하 박스", "재포장해도 이전 번호가 남음")
                show_df(bx.rename(columns={"box_no": "출하 박스", "status": "상태", "packed_at": "포장", "loaded_at": "상차", "opened_at": "해체", "open_reason": "해체 이유"}).drop(columns="cell_id"))
            section("QR 이력")
            show_df(query("""select qr_code as QR, status as 상태, issued_at as 발번, replaced_at as 대체, replaced_by as "새 QR"
                             from qr_history where cell_id = %s order by issued_at""", (r.cell_id,)))
            lots = [r.lot_id] + ([x.strip() for x in r.rework_lots.split("→")] if r.rework_lots else [])
            section("공정 이력 (원래 LOT → REWORK LOT)")
            show_df(query("""select lot_id as "LOT", process as 공정, equipment_id as 설비, worker_name as 작업자,
                                    started_at as 시작시각, ended_at as 종료시각, in_qty as "In", loss_qty as "Loss", out_qty as "Out"
                             from v_work_done where lot_id = any(%s) order by started_at""", (lots,)),
                    "공정 작업 이력이 없습니다.")
            section("셀 검사 · 재작업 이력")
            show_df(query("""select inspected_at as 시각, process as 공정, result as 결과, defect_code as 코드 from inspection
                             where cell_id = %s order by inspected_at""", (r.cell_id,)), "검사 불량 기록 없음")
            section("동일 회차 투입 지그", f"원장 박스 {int(r.run_boxes or 0)}개")
            g = query("""select slot_no as "로 자리", box_id as "원장 박스", lot_id as "LOT", carrier_id as "지그 번호", cells as 셀, breaks as 파손, defects as "외관 불량"
                         from v_heat_run_load where heat_run_id = %s order by 1, 3""", (r.heat_run_id,))
            show_df(g)
            if len(g) and g["원장 박스"].nunique() > 1:                 # 섞은 회차: 박스끼리 견줘 원장 탓인지 로 탓인지 좁힌다
                v = g.groupby("원장 박스")[["셀", "외관 불량"]].sum()
                rate = (v["외관 불량"] / v["셀"] * 100).sort_values(ascending=False)
                txt = " · ".join(f"{k} {x:.1f}%" for k, x in rate.items())
                hi_, lo_ = rate.iloc[0], rate.iloc[-1]
                if hi_ >= 3 and hi_ >= 3 * max(lo_, 0.5):
                    st.warning(f"외관 불량률 {txt} → 같은 로에서 **{rate.index[0]}**만 높습니다. 원장부터 확인하세요.")
                elif lo_ >= 3:
                    st.warning(f"외관 불량률 {txt} → 박스가 달라도 같이 높습니다. 열처리기부터 확인하세요.")
                else:
                    st.caption(f"외관 불량률 {txt} · 박스 사이에 뚜렷한 차이가 없습니다")
            section("동일 열처리 회차 셀 · 영향 범위")
            show_df(query('select cell_id as "가상 셀 ID", status as 상태, current_qr as QR, current_lot_id as "현재 LOT" from cell where heat_run_id = %s order by cell_id',
                          (r.heat_run_id,)))
    st.divider()
    section("최근 발번 QR")
    m = model_pick("tr")
    show_df(query("""select qr_code as QR, qr_status as 상태, cell_id as "가상 셀 ID", lot_id as "원래 LOT", model_id as 제품, rework_lots as "REWORK LOT",
                            furnace as 호기, seq as 순차
                     from v_trace where %s::text is null or model_id = %s order by qr_code desc limit 20""", (m, m)))


# =========================================================
# 6-2. 클레임 · 백쉽 (간이 QMS)
# =========================================================
CAUSE_HELP = {
    "원장": "같은 원장 박스의 셀 전부 (지그 5개)",
    "열처리": "같은 열처리기 · 같은 날 돌린 회차 셀 전부 (다른 LOT 포함)",
    "포장": "같은 날 필름포장(QR 발번)한 셀 전부",
    "기타": "반품된 셀 하나",
}


def page_claim():
    page_title("Backship · QMS", "[품질] 클레임 조사 관리", "반품 QR → 의심 범위 → 접수 → 종결")
    section("백쉽 조회", "같이 의심할 셀 찾기")
    qr = st.text_input("반품 QR", key="bs_qr", placeholder="LOT 역추적 화면의 최근 발번 QR을 복사해 넣으세요")
    if qr.strip():
        an = query("select * from fn_backship_anchor(%s)", (qr.strip(),))
        if an.empty or pd.isna(an.cell_id.iloc[0]):
            st.warning("해당 QR을 찾을 수 없습니다.")
        else:
            a = an.iloc[0]
            metric_row([("반품 셀", a.cell_id), ("LOT · 모델", f"{a.lot_id} · {a.model_id}"),
                        ("열처리 회차", f"{a.furnace} · {a.heat_date} · {int(a.heat_seq)}순차" if pd.notna(a.furnace) else "-"),
                        ("필름포장일", str(a.pack_date) if pd.notna(a.pack_date) else "-")])
            BASIS = {"원장 박스": ("lot_date", f"같은 원장 박스({a.lot_id.rsplit('-', 1)[0] if a.lot_id.count('-') == 3 else a.lot_id})에서 나온 셀 · 가장 좁은 범위"),
                     "원장": ("lot_date", "기간 안에 입고된 같은 모델 원장 박스 전부"),
                     "열처리 회차": ("heat_date", f"같은 열처리 회차({a.furnace} {int(a.heat_seq) if pd.notna(a.heat_seq) else '-'}순차)의 셀 · 기간을 넓히면 그 순차를 며칠치"),
                     "열처리기": ("heat_date", "기간 안에 같은 열처리기에서 돌린 셀 전부 (넓게)"),
                     "포장": ("pack_date", "기간 안에 필름포장한 셀"),
                     "지그": ("lot_date", f"기간 안에 같은 지그({a.jigs})에 앉았던 셀")}
            if pd.notna(a.rework_lots):
                BASIS["REWORK LOT"] = ("rework_date", f"같은 REWORK LOT({a.rework_lots})에서 재작업한 셀")
            c1, c2, c3 = st.columns([2, 1, 1])
            basis = c1.radio("기준", list(BASIS), horizontal=True, key="bs_basis")
            ref = a[BASIS[basis][0]]
            ref = pd.to_datetime(ref).date() if pd.notna(ref) else today_kst()
            pad = 0 if basis in ("원장 박스", "열처리 회차", "REWORK LOT") else 1          # 회차 · REWORK LOT은 그날 하루가 기본
            d_from = c2.date_input("시작일", value=ref - timedelta(days=pad), key=f"bs_from_{basis}")
            d_to = c3.date_input("종료일", value=ref + timedelta(days=pad), key=f"bs_to_{basis}")
            st.caption(f"**{basis}** 기준: {BASIS[basis][1]}" + ("" if basis == "원장 박스" else " · 기간을 넓히면 범위가 커집니다"))
            try:
                sc = query("select * from fn_backship_scope(%s, %s, %s, %s)", (qr.strip(), basis, d_from, d_to))
            except DbError as e:
                st.error(f"🔒 {e}")
                sc = pd.DataFrame()
            if not sc.empty:
                shipped = int((sc.cell_status == "출하").sum())
                in_house = int(sc.cell_status.isin(["정상", "불량", "리워크", "B급 대기"]).sum())
                metric_row([("의심 셀", f"{len(sc):,}"), ("의심 LOT", f"{sc.lot_id.nunique()}"),
                            ("이미 출하 (고객 확인)", f"{shipped:,}"), ("사내 재공 (접수하면 자동 HOLD)", f"{in_house:,}")])
                c1, c2 = st.columns([3, 2])
                with c1:
                    by_lot = (sc.assign(출하=sc.cell_status.eq("출하"), 재공=sc.cell_status.isin(["정상", "불량", "리워크", "B급 대기"]))
                                .groupby(["lot_id", "furnace"], dropna=False)
                                .agg(셀=("cell_id", "count"), 출하=("출하", "sum"), 재공=("재공", "sum"), 기준일=("basis_date", "min"))
                                .reset_index().rename(columns={"lot_id": "LOT", "furnace": "열처리기"}).sort_values("기준일"))
                    show_df(by_lot)
                with c2:
                    st.bar_chart(sc.groupby("basis_date").size().rename("의심 셀"), height=260)
                with st.form("claim_scoped"):
                    c1, c2 = st.columns([1, 2])
                    defects = query("select defect_code, name from defect_code order by defect_code")
                    di = defects.set_index("defect_code")
                    d = c1.selectbox("불량 내용", defects.defect_code, format_func=lambda x: f"{x} | {di.loc[x, 'name']}", disabled=locked())
                    desc = c2.text_input("고객 내용 (선택)", placeholder="예: 고객 입고검사에서 모서리 크랙 발견", disabled=locked())
                    if st.form_submit_button(f"이 조건으로 클레임 접수 ({basis} · {d_from} ~ {d_to} · {len(sc):,}셀)", type="primary", disabled=locked()):
                        run("select fn_claim_open_scoped(%s, %s, %s, %s, %s, %s)",
                            (qr.strip(), d, basis, d_from, d_to, desc.strip() or None), "클레임 {result}번 접수 · 사내 재공 자동 HOLD")
            else:
                st.info("이 기준 · 기간에 해당하는 셀이 없습니다. 기간을 넓혀보세요.")

    st.divider()
    section("클레임 목록")
    cl = query("select * from v_claim_summary order by claim_id desc limit 50")
    if cl.empty:
        st.info("접수된 클레임이 없습니다.")
        return
    show_df(cl.rename(columns={"claim_id": "번호", "qr_code": "반품 QR", "lot_id": "LOT", "defect_name": "불량",
                               "cause_type": "원인 추정", "status": "상태", "suspect_lots": "의심 LOT",
                               "suspect_cells": "의심 셀", "shipped": "출하됨", "in_house": "사내 재공",
                               "scrapped": "폐기·파손", "open_holds": "HOLD 중"})
              [["번호", "상태", "반품 QR", "LOT", "불량", "원인 추정", "의심 LOT", "의심 셀", "출하됨", "사내 재공", "폐기·파손", "HOLD 중"]])

    section("클레임 상세 · 조사")
    ci = cl.set_index("claim_id")
    pick = st.selectbox("클레임 선택", cl.claim_id,
                        format_func=lambda x: f"#{x} | {ci.loc[x, 'status']} | {ci.loc[x, 'cause_type']} 이상 | {ci.loc[x, 'qr_code']}")
    r = ci.loc[pick]
    metric_row([("의심 셀", f"{int(r.suspect_cells):,}"), ("의심 LOT", f"{int(r.suspect_lots)}"),
                ("이미 출하 (고객 확인 필요)", f"{int(r.shipped):,}"), ("사내 재공 (접수 때)", f"{int(r.in_house):,}"),
                ("폐기 · 파손 (조치 불필요)", f"{int(r.scrapped):,}")])
    show_df(query("""select cc.lot_id as "LOT", cc.heat_run_id as 열처리회차,
                            count(*) as 셀, count(*) filter (where cc.status_at_claim = '출하') as 출하됨,
                            count(*) filter (where cc.status_at_claim in ('정상','불량','리워크','B급 대기')) as 사내재공,
                            count(*) filter (where cc.status_at_claim in ('폐기','파손')) as "폐기·파손"
                     from claim_cell cc where cc.claim_id = %s group by 1, 2 order by 1""", (int(pick),)))
    # 품질 HOLD
    section("품질 HOLD", "해제는 [품질] 승인 + 사유")
    hd = query("select * from v_quality_hold where claim_id = %s order by released_at nulls first, lot_id", (int(pick),))
    if hd.empty:
        st.info("이 클레임으로 묶인 사내 재공이 없습니다.")
    else:
        show_df(hd.assign(released_at=pd.to_datetime(hd.released_at))
                  .rename(columns={"lot_id": "LOT", "lot_type": "LOT 구분", "kind": "HOLD 단위", "lot_status": "지금 공정", "cells": "셀",
                                   "held_at": "HOLD 시각", "released_at": "해제 시각", "released_by": "해제 승인자", "release_reason": "해제 사유"})
                [["LOT", "LOT 구분", "HOLD 단위", "지금 공정", "셀", "HOLD 시각", "해제 시각", "해제 승인자", "해제 사유"]])
        op = hd[hd.released_at.isna()]
        if not op.empty:
            hi = op.set_index("hold_id")
            with st.form("qhold_release", clear_on_submit=True):
                c1, c2 = st.columns(2)
                h = c1.selectbox("해제할 HOLD", op.hold_id, format_func=lambda x: f"{hi.loc[x, 'lot_id']} · {hi.loc[x, 'kind']} · {int(hi.loc[x, 'cells']):,}셀", disabled=locked())
                qs = workers_of("품질")
                who = c2.selectbox("승인자 (품질)", list(qs), index=None, placeholder="선택하세요", format_func=lambda w: qs[w], disabled=locked())
                why = st.text_input("해제 사유 (필수)", placeholder="예: 전수 재검사 · 이상 없음", disabled=locked())
                if st.form_submit_button("HOLD 해제", type="primary", disabled=locked()):
                    if not who or not why.strip():
                        st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_qhold_release(%s, %s, %s)", (int(h), who, why), "{result}")

    section("조사 · 종결", "남은 HOLD가 없어야 종결")
    with st.form("claim_update"):
        c1, c2 = st.columns([1, 3])
        status = c1.selectbox("상태", ["접수", "조사 중", "종결"], index=["접수", "조사 중", "종결"].index(r.status), disabled=locked())
        root = c2.text_input("원인", value="" if pd.isna(r.root_cause) else str(r.root_cause), placeholder="예: 열처리 2호기 3순차 온도 편차", disabled=locked())
        action = st.text_input("조치", value="" if pd.isna(r.action) else str(r.action), placeholder="예: 동일 회차 재공 전수 재검사, 고객 출하분 교체", disabled=locked())
        if st.form_submit_button("저장", disabled=locked()):
            run("select fn_claim_update(%s, %s, %s, %s)", (int(pick), status, root, action), "클레임 상태: {result}")


def page_ready():
    page_title("Before work", "작업 전 확인 입력", "둘 다 끝나야 작업 시작")
    q = query("select (select count(*) from v_safety_equipment where state <> '정상')::int as left_eq").iloc[0]
    hub("ready", {"gate": ("① 안전복 확인", 0, page_gate), "check": ("② 설비 점검", int(q.left_eq), page_check)})


def page_trouble():
    page_title("Exceptions", "작업 이상 처리 입력", "숫자 = 지금 기다리는 건수")
    q = query("""select (select count(*) from v_shard where cleaned_at is null)::int + (select count(distinct process_id) from v_recheck where result is null)::int as robot,
                        (select count(*) from v_port where done_at is null)::int + (select count(*) from v_move where arrived_at is null and issue_at is not null and status = '못 읽음')::int as port,
                        (select count(*) from v_reject where status in ('실패', '오배출'))::int as reject,
                        (select count(*) from v_over where reason is null and found_at > now() - interval '7 days')::int as worktime""").iloc[0]
    if not int(q.robot + q.port + q.reject + q.worktime):
        st.success("지금 처리할 이상이 없습니다.")
    hub("trouble", {"robot": ("🧹 파편 · 인접 셀", int(q.robot), page_robot), "port": ("🚚 바코드", int(q.port), page_port), "reject": ("🦾 미배출 셀", int(q.reject), page_reject),
                    "worktime": ("⌛ 시간 초과", int(q.worktime), page_worktime), "breaks": ("🔨 파손 등록", 0, page_breaks)})


def page_claim_all():
    page_title("Claim & return", "[품질] 클레임 · 반품 관리", "반품 입고 → 접수 → HOLD → 종결")
    n = int(query("select count(*)::int n from claim where status <> '종결'")["n"][0])
    hub("claim", {"claim": ("클레임 조사", n, page_claim), "return": ("반품 입고", 0, page_return)})


# =========================================================
# 라인 사양 · 리드타임
# =========================================================
def span(m) -> str:
    return "-" if pd.isna(m) else f"{int(m) // 60}시간 {int(m) % 60}분" if m >= 60 else f"{int(m)}분"


def lane_html(sp, now) -> str:
    """제품 하나의 라인: 공정마다 설비, LOT당 시간, 부하. 부하가 가장 높은 공정이 병목"""
    top = sp.load_pct.max()
    box = ""
    for x in sp.itertuples():
        a, n = now.get(x.process, 0), x.equipments.replace(f"{x.process}기 ", "").replace(f"{x.process}대 ", "").replace("열처리 ", "")
        box += (f'<div class="ln{" top" if x.load_pct == top else ""}"><div class="lh"><b>{x.process}</b><em class="{"sh" if x.shared else ""}">{"공용" if x.shared else "전용"}</em></div>'
                f'<div class="lt">{x.lot_min:g}<small>분 / {"회차" if x.process == "열처리" else "LOT"}</small></div><div class="le">{n}</div>'
                f'<div class="lb"><i style="width:{min(100, float(x.load_pct)):.0f}%"></i></div><div class="lp"><span>부하 {float(x.load_pct):.0f}%</span><span>{"병목" if x.load_pct == top else ""}</span></div>'
                f'<div class="lw">지금 {a} LOT</div></div>')
    return f'<div class="lane">{box}</div>'


LANE_CSS = """<style>.lane{display:grid;grid-template-columns:repeat(6,minmax(132px,1fr));gap:16px;overflow-x:auto;padding:2px 0 8px}.ln{position:relative;border:1px solid #22303d;border-radius:12px;background:#101c27;padding:11px 12px}
    .ln+.ln::before{content:"▶";position:absolute;left:-15px;top:44%;color:#4d5b69;font-size:12px}.ln.top{border-color:#F0954A}.lh{display:flex;justify-content:space-between;align-items:center}.lh em{font-style:normal;font-size:11px;padding:1px 7px;border-radius:9px;background:rgba(127,179,240,.16);color:#9cc4f5}
    .lh em.sh{background:rgba(143,161,178,.18);color:#a9b8c6}.lt{font-size:25px;font-weight:700;margin-top:4px;font-variant-numeric:tabular-nums}.lt small{font-size:12px;color:#8fa1b2;font-weight:400;margin-left:3px}.le{font-size:12px;color:#8fa1b2;min-height:18px}
    .lb{height:7px;border-radius:4px;background:rgba(143,161,178,.2);overflow:hidden;margin-top:7px}.lb i{display:block;height:100%;background:#4C8DD6}.ln.top .lb i{background:#F0954A}.lp{display:flex;justify-content:space-between;font-size:12px;margin-top:3px;color:#dbe4ec}.lp span+span{color:#F0954A;font-weight:700}
    .lw{font-size:12px;color:#8fa1b2;border-top:1px solid #22303d;margin-top:7px;padding-top:5px}</style>"""


def page_spec():
    page_title("Line spec & lead time", "라인 사양 · 리드타임 조회", "안 멈추면 몇 시간, 실제로는 몇 시간")
    m = model_pick("spec")
    sp, ld, lp = soft("select * from v_line_spec order by model_id, ord"), soft("select * from v_lead_time order by model_id"), soft("select * from v_lead_process")
    if sp.empty or ld.empty:
        st.info("준비 중입니다.")
        return
    q = query("select model_id, process, count(*)::int n from v_work_queue group by 1, 2")
    procs = [p for p in LOT_PROCESSES if p != "세정"]
    st.markdown(LANE_CSS, unsafe_allow_html=True)
    for r in ld[ld.model_id == m].itertuples() if m else ld.itertuples():
        mine = sp[sp.model_id == r.model_id]
        section(f"{r.model_id} 라인", f"하루 계획 {int(mine.plan_lots.iloc[0])} LOT ({int(mine.plan_lots.iloc[0]) // 5}박스)")
        st.markdown(lane_html(mine, dict(q[q.model_id == r.model_id][["process", "n"]].values)), unsafe_allow_html=True)
        has = pd.notna(r.avg_min)
        metric_row([("무정지 · LOT 1개", span(r.ideal_lot)), ("무정지 · 박스 1개", span(r.ideal_box)), ("실제 평균 (7일)", span(r.avg_min)), ("실제가 무정지의", f"{r.avg_min / r.ideal_box:.1f} 배" if has else "-"),
                    ("그중 작업한 시간", f"{100 * r.work_min / r.avg_min:.0f} %" if has else "-")])
    if len(lp):
        section("리드타임은 어디서 길어지나", "최근 7일 출하 LOT 평균")
        z = (lp[lp.model_id == m] if m else lp).melt(["model_id", "process", "lots"], ["work_min", "wait_min"], "구분", "분").replace({"work_min": "작업", "wait_min": "대기"})
        base = alt.Chart(z).mark_bar(size=18, stroke="#0d1721", strokeWidth=2).encode(y=alt.Y("process:N", sort=procs, title=None), x=alt.X("분:Q", title="분 (LOT 평균)"), order=alt.Order("구분:N", sort="descending"),
            color=alt.Color("구분:N", scale=alt.Scale(domain=["작업", "대기"], range=["#4C8DD6", "#F0954A"]), legend=alt.Legend(orient="top", title=None)), tooltip=[alt.Tooltip("model_id:N", title="제품"), alt.Tooltip("process:N", title="공정"), "구분", "분", alt.Tooltip("lots:Q", title="LOT 수")])
        ms = [m] if m else list(ld.model_id)
        for c, x in zip(st.columns(len(ms)), ms):
            c.markdown(f"**{x}**")
            c.altair_chart(base.transform_filter(alt.datum.model_id == x).properties(height=alt.Step(34)), width="stretch")
        for x in ms:
            g = lp[lp.model_id == x]
            if len(g):
                w = g.sort_values("wait_min").iloc[-1]
                st.info(f"**{x}** 가장 오래 기다리는 곳은 **{w.process}** 앞입니다 · 평균 {span(w.wait_min)}, 전체 대기의 {100 * w.wait_min / max(1, g.wait_min.sum()):.0f}%")
    section("설비별 설정 작업시간", "LOT 1개 기준 · 열처리는 회차 1번")
    e = soft("select * from v_line_equipment order by ord, equipment_id")
    if m:
        e = e[e.models.isna() | (e.models == m)]
    show_df(e.assign(전용=e.models.fillna("공용"), 상태=[("예비" if s and not a else x) for x, a, s in zip(e.status, e.active, e.spare)], lot_min=e.lot_min.astype(float), 잡체인지=[f"{int(x)}분" if x else "-" for x in e.jc_min])
            .rename(columns={"process": "공정", "name": "설비", "lot_min": "작업시간(분)", "cap_lots": "하루 능력(LOT)"})[["공정", "설비", "전용", "상태", "작업시간(분)", "잡체인지", "하루 능력(LOT)"]])
    section("리드타임이 길었던 LOT", "최근 7일 · 가공 시작 → 포장·출하 종료")
    w = soft("""select lot_id as "LOT", model_id as 제품, started_at as "가공 시작", ended_at as "출하", lead_min, work_min from v_lead_lot where ended_at > now() - interval '7 days' and (%s::text is null or model_id = %s) order by lead_min desc limit 15""", (m, m))
    show_df(w.assign(**{"리드타임": w.lead_min.map(span), "작업": w.work_min.map(span), "대기": (w.lead_min - w.work_min).clip(lower=0).map(span)}).drop(columns=["lead_min", "work_min"]) if len(w) else w)
    explain("부하 = 하루 계획 ÷ 하루 능력. 공용 설비는 두 제품을 더한 값이고, 열처리는 한 회차에 LOT 5개입니다")
    explain("무정지 리드타임 = 대기 없이 설비만 거쳤을 때의 시간입니다. 박스는 LOT 5개가 줄지어 흐르고, 열처리에서 다 모일 때까지 기다리는 시간을 포함합니다")


# =========================================================
# 설비 대수: 소요시간을 정하면 LOT 을 흘려 보고 가장 적은 대수를 찾는다
# =========================================================
@st.cache_data(ttl=3600, show_spinner="30일치 공장을 여러 구성으로 돌려 보는 중...")
def _line_opt(times: tuple, jcs: tuple, lots: int, target: int):
    import line_sim as L
    t, jc = dict(zip(L.PROCS, times)), dict(zip(L.PROCS, jcs))
    ded, rd = L.optimize(t, jc, lots, target, dedicated=True)
    com = {p: L.total(ded[p]) for p in L.PROCS}                    # 같은 대수를 전부 공용으로 쓰면
    few, rf = L.optimize(t, jc, lots, target, dedicated=False)
    out = [("모델 전용", ded, rd), ("같은 대수 · 전부 공용", com, L.avg(t, jc, com, lots))]
    if few != com:
        out.append(("전부 공용 · 가장 적은 대수", few, rf))
    if all(L.load(t, p, lots) / 3 <= 0.95 for p in L.PROCS):
        three = {p: 3 for p in L.PROCS}
        out.append(("공정마다 3대 · 공용", three, L.avg(t, jc, three, lots)))
    return out


def page_line():
    import line_sim as L
    page_title("Line balance", "설비 소요 대수 조회", "줄이 안 길어지는 가장 적은 대수")
    std = query("select process, std_min, jc_min from process_std").set_index("process")
    section("산정 조건", "가정값")
    cols = st.columns(6)
    times = tuple(c.number_input(f"{p} (분)", 10, 1440, int(std.std_min.get(p, L.DEFAULT_MIN[p])), 10, help="원장 박스 1개(500셀)를 처리하는 시간") for c, p in zip(cols, L.PROCS))
    cols = st.columns(6)
    jcs = tuple(c.number_input("잡체인지 (분)", 0, 240, int(std.jc_min.get(p, L.DEFAULT_JC[p])), 10, key=f"jc_{p}", help=f"{p} · 모델이 바뀔 때 기구를 바꾸는 시간") for c, p in zip(cols, L.PROCS))
    c1, c2 = st.columns(2)
    lots = c1.slider("하루 LOT", 3, 18, 9, 3, help="순차(8시간)마다 똑같이 나눠 들어옵니다 · A100 2 : B200 1")
    target = c2.slider("평균 대기 목표 (분 이하)", 10, 120, 30, 10, help="어느 공정에서도 LOT이 평균 이 시간보다 오래 줄 서지 않게 · 가동률도 80% 이하로 여유를 둡니다")
    plans = _line_opt(times, jcs, lots, target)
    _, best, r = plans[0]

    st.divider()
    section("추천 구성", "")
    for c, p in zip(st.columns(6), L.PROCS):
        k = best[p]
        c.metric(p, f"{L.total(k)}대")
        c.caption(f"A100 {k[0]} · B200 {k[1]}" if isinstance(k, tuple) else "공용")
    n = sum(L.total(best[p]) for p in L.PROCS)
    neck, line = max(L.PROCS, key=lambda p: r["util"][p]), max(L.PROCS, key=lambda p: r["wait"][p])
    com = plans[1][2]
    if max(r["wait"].values()) > target:
        st.warning("공정당 15대까지 늘려도 목표 대기를 맞추지 못했습니다. 소요시간을 줄이거나 목표를 늘려 보세요.")
    st.info(f"**결과** 모두 {n}대 · 입고부터 출하까지 평균 {r['lead'] / 60:.1f}시간 · 납기 지연 {r['late']:.0f}%  \n"
            f"**왜 전용인가** 같은 {n}대를 공용으로 쓰면 잡체인지가 하루 {sum(com['jc'].values()):.0f}번, 전용이면 0번 (출하까지 {com['lead'] / 60:.1f} → {r['lead'] / 60:.1f}시간)  \n"
            f"**가장 바쁜 곳** {neck} (가동률 {100 * r['util'][neck]:.0f}%) · **줄이 가장 긴 곳** {line} (평균 {r['wait'][line]:.0f}분)")
    df = pd.DataFrame([{"공정": p, "대수": L.total(best[p]), "가동률(%)": round(100 * r["util"][p]), "평균 대기(분)": round(r["wait"][p]), "최장 대기(분)": round(r["wait_max"][p])} for p in L.PROCS])
    c1, c2 = st.columns(2)
    with c1:
        st.caption("공정 앞 평균 대기 (분)")
        st.bar_chart(df, x="공정", y="평균 대기(분)", sort=False, color="#F0954A", height=240)
    with c2:
        st.caption("가동률 (%)")
        st.bar_chart(df, x="공정", y="가동률(%)", sort=False, color="#6F9FD0", height=240)
    show_df(df)

    st.divider()
    section("구성별 비교", "늘리기 vs 나눠 쓰기")
    txt = lambda k: f"{k[0]}+{k[1]}" if isinstance(k, tuple) else str(k)
    show_df(pd.DataFrame([{"구성": name, "설비": f"{sum(L.total(c[p]) for p in L.PROCS)}대", **{p: txt(c[p]) for p in L.PROCS}, "하루 잡체인지": round(sum(x["jc"].values())),
                           "가장 긴 평균 대기(분)": round(max(x["wait"].values())), "입고→출하(시간)": f"{x['lead'] / 60:.1f}"} for name, c, x in plans]))
    st.caption("2+1 = A100 전용 2대 + B200 전용 1대")

    section("실적 대조", "최근 7일 실적")
    act = query("""with p as (select process, equipment_id, lot_id, started_at, ended_at,
                                    extract(epoch from started_at - lag(ended_at) over (partition by lot_id order by started_at)) / 60 as wait
                             from process_history where started_at > now() - interval '9 days')
                   select p.process, count(distinct p.equipment_id)::int eq, count(*)::int lots, round(avg(extract(epoch from ended_at - started_at) / 60))::int mins,
                          round(avg(greatest(wait, 0)))::int wait
                   from p join v_equipment e using (equipment_id)
                   where p.ended_at > greatest(now() - interval '7 days', (select value::timestamptz from app_config where key = 'line_layout_at'))
                     and p.started_at > (select value::timestamptz from app_config where key = 'line_layout_at')
                     and e.active and p.process = any(%s) group by 1""", (list(L.PROCS),)).set_index("process")
    show_df(pd.DataFrame([{"공정": p, "쓴 설비": f"{int(act["eq"].get(p, 0))}대", "끝낸 LOT": int(act["lots"].get(p, 0)), "실제 시간(분)": int(act["mins"].get(p, 0)), "실제 평균 대기(분)": "-" if p == "가공" or p not in act.index or pd.isna(act["wait"][p]) else str(int(act["wait"][p])),
                           "계산한 대기(분)": round(r["wait"][p])} for p in L.PROCS]))
    explain("열처리는 정해진 순차 시각에 투입하므로 실제 대기가 계산보다 깁니다 (앞 공정에 1시간 여유를 둠)")
    with st.expander("어떻게 계산했나"):
        st.markdown("""
- LOT은 순차마다 한꺼번에 들어오고, 비어 있는 설비로 갑니다. 줄이 서면 납기 급한 LOT부터, 같으면 먼저 온 LOT부터입니다.
- 공용 설비는 모델이 바뀔 때마다 잡체인지 시간이 듭니다. 전용 설비는 없습니다.
- 소요시간은 ±15% 흔들리고, 설비는 평균 5일에 한 번 49분 멈춥니다. 앞 5일은 빼고 30일을 재서, 6번 돌린 평균입니다.
- 최소 대수에서 시작해 대기 목표나 가동률 80%를 못 맞춘 공정에 1대씩 더합니다.
- 설비값 · 인원 · 공간은 넣지 않았습니다. 소요시간과 잡체인지는 가정값이며 현장 값으로 바꿔야 의미가 있습니다.""")


# =========================================================
# 설비 정지 대응: 멈춘 설비 안의 LOT (생산기술 의견 → 품질 승인) + 예비 설비 (생산관리 승인 → 보전 PM → 품질 승인 → 투입 → 예비 대기)
# =========================================================
def page_stoplot():
    page_title("Stopped lot", "[품질] 정지 설비 LOT 판정 관리", "폐기 · 계속 · 다른 설비로 다시 투입")
    explain("설비가 복구된 뒤에도 의견이 있어야 작업을 끝낼 수 있습니다")
    sl = query("select * from v_stop_lot order by stop_at")
    can_move = "ok" in (x := soft("select to_regproc('fn_stop_reassign') is not null as ok")).columns and bool(x.ok[0])
    if sl.empty:
        st.success("판단을 기다리는 LOT이 없습니다.")
    for r in sl.itertuples():
        with st.container(border=True):
            stop = f"{(pd.Timestamp.now(tz='UTC') - pd.to_datetime(r.stop_at)).total_seconds() / 60:.0f}분째" if not pd.isna(r.stop_at) else "-"
            st.markdown(f"**{r.lot_id}** · {r.equipment_name}")
            metric_row([("모델", r.model_id), ("공정", r.process), ("안에 있는 셀", f"{int(r.cells):,} 셀"), ("멈춘 지", stop), ("상태", r.state)])
            if r.state == "승인 대기":
                st.warning(f"**[생산기술] 폐기 의견** · {r.reason}")
                qs = workers_of("품질")
                with st.form(f"stop_ap_{r.process_id}"):
                    c1, c2 = st.columns([1, 2])
                    w = c1.selectbox("승인자 (품질)", list(qs), index=None, placeholder="선택하세요", format_func=lambda x: qs[x], disabled=locked())
                    note = c2.text_input("확인 내용 (필수)", placeholder="예: 표본 20셀 확인 · 의견대로 폐기", disabled=locked())
                    ok = st.radio("판정", ["폐기 승인", "반려 (이어서 작업)"], horizontal=True, disabled=locked()) == "폐기 승인"
                    st.caption(f"폐기를 승인하면 {int(r.cells):,}셀이 폐기되고, 지그는 버리지 않고 세척 대기로 갑니다. 같은 수주에 보충 투입이 자동으로 올라갑니다. 되돌릴 수 없습니다.")
                    if st.form_submit_button("판정 저장", type="primary", disabled=locked()):
                        if not w or not note.strip():
                            st.error("🔒 승인자와 확인 내용을 모두 입력해야 합니다")
                        else:
                            run("select fn_stop_approve(%s, %s, %s, %s)", (r.lot_id, w, ok, note), "{result}")
                continue
            if r.state == "설비 배정 대기":
                st.warning(f"**[생산기술] 다른 설비로 다시 투입** · {r.reason}")
                tg = query("select * from fn_stop_targets(%s)", (r.lot_id,))
                good = tg[tg.ok.astype(bool)].set_index("equipment_id").name.to_dict() if len(tg) else {}
                for x in (tg[~tg.ok.astype(bool)] if len(tg) else tg).itertuples():
                    st.caption(f"🔒 {x.name} · {x.why}")
                if good:
                    pm = query("select worker_id, name from worker where active and (dept = '생산관리' or role = '반장') order by (worker_id = fn_on('반장', now())) desc, worker_id").set_index("worker_id").name.to_dict()
                    with st.form(f"stop_mv_{r.process_id}"):
                        c1, c2 = st.columns(2)
                        eq = c1.selectbox("보낼 설비", list(good), index=None, placeholder="선택하세요", format_func=lambda k: good[k], disabled=locked())
                        w = c2.selectbox("배정하는 사람 [생산관리] · [반장]", list(pm), index=None, placeholder="선택하세요", format_func=lambda k: pm[k], disabled=locked())
                        if st.form_submit_button("설비 배정 · 다시 투입", type="primary", disabled=locked()):
                            if not eq or not w:
                                st.error("🔒 보낼 설비와 배정하는 사람을 모두 골라야 합니다")
                            else:
                                run("select fn_stop_reassign(%s, %s, %s)", (r.lot_id, eq, w), "{result}")
                else:
                    st.info("지금 보낼 수 있는 설비가 없습니다 → 예비 설비를 먼저 투입하거나, 아래에서 의견을 바꾸세요")
                    go_link("spare", f"st{r.process_id}")
            with st.expander("의견 바꾸기 [생산기술]") if r.state == "설비 배정 대기" else st.container():
                if r.state == "계속 진행":
                    st.info(f"계속 진행으로 판단했습니다 · {r.reason} · 이제 작업을 끝낼 수 있습니다. 상황이 바뀌면 다시 판단할 수 있습니다.")
                ts = workers_of("생산기술")
                with st.form(f"stop_op_{r.process_id}"):
                    c1, c2 = st.columns([1, 2])
                    w = c1.selectbox("의견 (생산기술)", list(ts), index=None, placeholder="선택하세요", format_func=lambda x: ts[x], disabled=locked())
                    why = c2.text_input("근거 (필수)", placeholder="예: 이송 중 멈춰 셀 손상 우려 · 정상과 구분 어려움", disabled=locked())
                    ops = {"폐기": "[품질] 승인으로 넘어갑니다", "계속": "복구되면 그 설비에서 이어서 작업합니다"}
                    if can_move and r.process != "열처리":
                        ops["재투입"] = "다른 설비로 옮깁니다 · [생산관리] 또는 [반장]이 설비 배정"
                    op = st.radio("판단", list(ops), horizontal=True, captions=list(ops.values()), disabled=locked())
                    if st.form_submit_button("의견 올리기", type="primary", disabled=locked()):
                        if not w or not why.strip():
                            st.error("🔒 의견을 낸 사람과 근거를 모두 입력해야 합니다")
                        else:
                            run("select fn_stop_opinion(%s, %s, %s, %s)", (r.lot_id, w, op, why), "{result}")
    with st.expander("처리 이력"):
        show_df(query("""select s.opinion_at as 의견시각, s.lot_id as "LOT", s.equipment_id as 설비, s.opinion as 의견, o.name as "의견 낸 사람", s.reason as 근거,
                                s.status as 결과, a.name as "승인 · 배정", s.approve_note as "확인 내용", s.scrapped as "폐기 셀"
                         from stop_lot s join worker o on o.worker_id = s.opinion_by left join worker a on a.worker_id = s.approved_by order by s.id desc limit 40"""), "아직 처리한 LOT이 없습니다.")


CREW_COLORS = {"A": "rgba(127,179,240,.20)", "B": "rgba(111,211,160,.18)", "C": "rgba(240,194,74,.18)"}
JCS_CSS = """<style>table.jcs{border-collapse:separate;border-spacing:2px;font-size:12px;white-space:nowrap}table.jcs th,table.jcs td{padding:5px 7px;border:0;border-radius:4px}
table.jcs th{font-weight:600;opacity:.85;text-align:left}table.jcs th small{opacity:.7;font-weight:400}table.jcs td{text-align:center}table.jcs td.jc{outline:2px solid #F0954A;outline-offset:-2px;font-weight:700}table.jcs td.jc small{display:block;color:#F0954A;font-weight:600}</style>"""


def jc_board(e, hp, plan):
    """설비 × (날짜 · 주간/야간): 칸 색 = 그때 돌리는 제품, 주황 테두리 = 잡체인지"""
    cr = soft("select * from v_crew_calendar order by day")
    d0 = pd.Timestamp(cr.day.iloc[0]).tz_localize("Asia/Seoul")
    last = pd.Timestamp(max(plan.plan_date)).tz_localize("Asia/Seoul") if len(plan) else d0
    days = [d0 + pd.Timedelta(days=i) for i in range(min(8, max(2, (last - d0).days + 1)))]
    cr = cr.astype({"day": str}).set_index("day")
    head = "<tr><th rowspan=2>설비</th>" + "".join(f"<th colspan=2 style='text-align:center'>{d:%m-%d} {'월화수목금토일'[d.weekday()]}</th>" for d in days) + "</tr><tr>"
    for d in days:
        k = f"{d:%Y-%m-%d}"
        for name, col in [("주간", "day_crew"), ("야간", "night_crew")]:
            head += f"<th style='text-align:center'>{name}<br><small>{cr.loc[k, col] + '조' if k in cr.index else ''}</small></th>"
    rows, run = "", hp[hp.status.isin(["예정", "교체 대기", "교체 완료"])].copy()
    run["at"] = pd.to_datetime(run.done_at.where(run.status == "교체 완료", run.plan_at.fillna(run.ordered_at)), utc=True).dt.tz_convert("Asia/Seoul")
    for x in e.itertuples():
        mine = run[run.equipment_id == x.equipment_id].sort_values("at")
        cells, cur = "", mine[mine["at"] < days[0] + pd.Timedelta(hours=8)].to_model.iloc[-1] if (mine["at"] < days[0] + pd.Timedelta(hours=8)).any() else (mine.from_model.iloc[0] if len(mine) else x.model_id)
        for d in days:
            for h in (8, 20):
                a = d + pd.Timedelta(hours=h)
                hit = mine[(mine["at"] >= a) & (mine["at"] < a + pd.Timedelta(hours=12))]
                if len(hit):
                    cur = hit.to_model.iloc[-1]
                    tip = " / ".join(f"{r.from_model} → {r.to_model} · {r.status}" for r in hit.itertuples())
                    cells += f"<td class='jc' title='{tip}' style='background:{MODEL_COLORS[cur][1]}'>⇄ {cur.replace('DP-', '')}<small>{'✓ ' if hit.status.iloc[-1] == '교체 완료' else ''}{hit['at'].iloc[-1]:%H:%M}</small></td>"
                else:
                    cells += f"<td style='background:{MODEL_COLORS[cur][1]}'>{cur.replace('DP-', '')}</td>"
        rows += f"<tr><th>{x.name}</th>{cells}</tr>"
    if len(plan):
        pv = plan.pivot_table(index="plan_date", columns="model_id", values="lots", aggfunc="sum")
        pv.index = pv.index.astype(str)
        rows = "<tr><th>열처리 계획(박스)</th>" + "".join(f"<td colspan=2>{' · '.join(f'{m[3:]} <b>{int(v)}</b>' for m, v in pv.loc[f'{d:%Y-%m-%d}'].dropna().items()) if f'{d:%Y-%m-%d}' in pv.index else '발행 전'}</td>" for d in days) + "</tr>" + rows
    st.markdown(f'<div style="overflow-x:auto"><table class="sm jcs">{head}</tr>{rows}</table></div>' + JCS_CSS, unsafe_allow_html=True)


def page_jobchange():
    page_title("Job change", "[생산관리] 잡체인지 관리", "생산계획 → 스케줄표 → 교체 [보전] · 조건 변경 [제조] → 바꾼 제품 투입")
    explain("생산계획의 날짜별 박스 수로 설비가 몇 대 필요한지 계산해, 모자란 제품으로 바꿀 설비와 시각을 정합니다. 계획이 바뀌면 아직 안 한 예정만 다시 짭니다")
    explain("예정 시각이 되면 그 설비의 투입이 막히고 할 일이 뜹니다. 하던 LOT은 마저 끝냅니다")
    explain("열처리기는 기구가 아니라 조건(온도 · 유지 시간)을 바꿉니다. 로에 걸린 조건과 다른 모델은 투입이 막힙니다")
    explain("표의 날짜는 08시부터 다음 날 08시까지입니다. 밤 12시부터 들어가는 물량을 준비해야 해서 교체는 대개 전날 야간에 합니다")
    e, hp = soft("select * from v_job_equipment order by equipment_id"), soft("select * from v_job_change order by coalesce(plan_at, ordered_at)")
    rc = soft("select * from v_furnace_recipe order by equipment_id")
    if e.empty or rc.empty:
        st.info("준비 중입니다.")
        return
    wait = hp[hp.status == "교체 대기"] if len(hp) else hp
    todo = hp[hp.status == "예정"] if len(hp) else hp
    done = hp[(hp.status == "교체 완료") & (pd.to_datetime(hp.done_at, utc=True) > pd.Timestamp.now(tz="UTC") - pd.Timedelta(days=7))] if len(hp) else hp
    late = done.late_min.dropna() if len(done) else []
    metric_row([("지금 할 일", f"{len(wait)}건"), ("예정", f"{len(todo)}건"), ("최근 7일 교체", f"{len(done)}건 · {int(done.jc_min.sum()) if len(done) else 0}분"), ("계획보다 늦은 시간 (평균)", f"{max(0, round(sum(late) / len(late)))}분" if len(late) else "-")])
    for j in wait.itertuples():
        heat = j.process == "열처리"
        with st.container(border=True):
            st.markdown(f"**{j.name}** · {j.from_model} → **{j.to_model}** · {int(j.took_min)}분째" + ("" if j.kind == "계획" else " · 🚨 비상"))
            st.caption(f"{j.reason} · {'조건 변경' if heat else '기구 교체'} 약 {int(j.jc_min or 0)}분")
            if isinstance(j.in_lot, str):
                st.info(f"하던 LOT {j.in_lot} 작업이 끝나면 바꿀 수 있습니다")
            c1, c2 = st.columns([2, 1])
            bj, pc = workers_of("제조" if heat else "보전"), workers_of("생산관리")
            with c1, st.form(f"jc_done_{j.id}"):
                w = st.selectbox(f"바꾼 사람 ({'제조' if heat else '보전'})", list(bj), index=None, placeholder="선택하세요", format_func=lambda x: bj[x], disabled=locked())
                note = st.text_input("바꾼 내용", placeholder="예: 조건 불러오기 · 온도 도달 확인" if heat else "예: 지그 가이드 · 흡착 패드 교체, 시운전 확인", disabled=locked())
                if st.form_submit_button("조건 변경 완료" if heat else "기구 교체 완료", type="primary", disabled=locked() or isinstance(j.in_lot, str)):
                    run("select fn_job_change_done(%s, %s, %s)", (int(j.id), w, note), "{result}")
            with c2, st.form(f"jc_cancel_{j.id}"):
                w = st.selectbox("담당자 (생산관리)", list(pc), format_func=lambda x: pc[x], disabled=locked())
                note = st.text_input("취소 사유", disabled=locked())
                if st.form_submit_button("지시 취소", disabled=locked()):
                    run("select fn_job_change_cancel(%s, %s, %s)", (int(j.id), w, note), "{result}")
    section("잡체인지 스케줄표", "칸 색 = 그때 돌리는 제품 · 주황 테두리 = 바꾸는 시각")
    plan = soft("select plan_date, model_id, lots, frozen from v_plan_day where plan_date >= fn_prod_day(now()) order by 1, 2")
    jc_board(pd.concat([e[["equipment_id", "name", "model_id"]], rc[["equipment_id", "name", "model_id"]]]).sort_values("equipment_id"), hp if len(hp) else pd.DataFrame(columns=["equipment_id", "status", "done_at", "plan_at", "ordered_at", "from_model", "to_model"]), plan)
    if len(todo):
        show_df(todo.assign(바꿀제품=todo.from_model.str[3:] + " → " + todo.to_model.str[3:], 근무=todo["shift"] + " " + todo.crew + "조", 담당=["[제조] 조건 변경" if p == "열처리" else "[보전] 기구 교체" for p in todo.process], 겹침=[f"⚠ {x}" if isinstance(x, str) else "-" for x in todo.overlap])
                .rename(columns={"plan_at": "예정 시각", "name": "설비", "jc_min": "소요(분)", "reason": "이유 (계획 변화)", "바꿀제품": "바꿀 제품"})[["예정 시각", "근무", "설비", "바꿀 제품", "담당", "소요(분)", "겹침", "이유 (계획 변화)"]])
    section("모델별 열처리 조건")
    hr = soft("select * from heat_recipe order by model_id")
    on = rc.groupby("model_id").name.agg(lambda x: ", ".join(n.replace("열처리 ", "") for n in x))
    show_df(pd.DataFrame({"제품": hr.model_id, "온도": [f"{t:.0f}℃" for t in hr.temp_set.astype(float)], "올리기": [f"{x}분" for x in hr.up_min], "유지": [f"{x}분" for x in hr.hold_min], "식히기": [f"{x}분" for x in hr.cool_min], "지금 이 조건인 로": hr.model_id.map(on).fillna("-")}))
    explain("열처리 조건의 숫자는 가정값입니다. 합은 표준시간 360분으로 같습니다")
    pc = workers_of("생산관리")
    with st.expander("날짜별 배분 바꾸기 [생산관리]"):
        days = sorted({d for d, f in zip(plan.plan_date, plan.frozen) if not f}) if len(plan) else []
        if not days:
            st.info("확정 구간(오늘 · 내일) 뒤로 발행된 계획이 없습니다. 다음 주 계획은 금요일 14시에 발행합니다.")
        else:
            st.caption("열처리기 1대가 하루 3박스입니다. 그날 돌릴 제품을 바꾸면 생산계획과 스케줄표가 같이 바뀝니다")
            with st.form("jc_mix"):
                c1, c2, c3, c4 = st.columns(4)
                d = c1.selectbox("날짜", days, format_func=lambda x: f"{x:%m-%d}", disabled=locked())
                f = c2.selectbox("열처리기", list(rc.equipment_id), format_func=lambda x: dict(zip(rc.equipment_id, rc.name))[x], index=min(1, len(rc) - 1), disabled=locked())
                m = c3.selectbox("돌릴 제품", list(hr.model_id), disabled=locked())
                w = c4.selectbox("담당자 (생산관리)", list(pc), format_func=lambda x: pc[x], disabled=locked())
                why = st.text_input("사유 (필수)", placeholder="예: B200 수주 증가", disabled=locked())
                if st.form_submit_button("배분 바꾸고 스케줄 다시 짜기", type="primary", disabled=locked()):
                    run("select fn_plan_furnace_set(%s, %s, %s, %s, %s)", (d, f, m, w, why), "{result}")
    with st.expander("비상 잡체인지 지시 [생산관리]"):
        st.caption("고장처럼 계획에 없던 일로 바로 바꿔야 할 때만 씁니다. 지시한 순간부터 투입이 막힙니다")
        al = pd.concat([e[["equipment_id", "name", "status", "model_id", "changing"]], rc[["equipment_id", "name", "status", "model_id", "changing"]]])
        ok = al[~al.changing & (al.status != "정지")].set_index("equipment_id")
        eq = st.selectbox("설비", list(ok.index), format_func=lambda x: f"{ok.loc[x, 'name']} (지금 {ok.loc[x, 'model_id']})", disabled=locked(), key="jc_eq")
        if eq:
            with st.form("jc_order"):
                c1, c2, c3 = st.columns([1, 1, 2])
                to = c1.selectbox("바꿀 제품", [m for m in model_ids() if m != ok.loc[eq, "model_id"]], disabled=locked())
                w = c2.selectbox("지시한 사람 (생산관리)", list(pc), index=None, placeholder="선택하세요", format_func=lambda x: pc[x], disabled=locked())
                why = c3.text_input("사유 (필수)", placeholder="예: 가공기 3호기 부품 교체 · 반나절 정지 예상", disabled=locked())
                if st.form_submit_button("비상 잡체인지 지시", type="primary", disabled=locked()):
                    run("select fn_job_change_order(%s, %s, %s, %s)", (eq, to, w, why), "{result}")
    section("잡체인지 이력")
    show_df(soft("""select coalesce(j.plan_at, j.ordered_at) as 예정시각, j.done_at as 완료시각, j.name as 설비, j.from_model as 이전, j.to_model as 이후, j.kind as 구분, b.name as "바꾼 사람", j.late_min as "계획보다 늦은(분)", j.reason as 이유, j.status as 상태
                    from v_job_change j left join worker b on b.worker_id = j.done_by where j.status in ('교체 완료', '취소') order by j.id desc limit 30"""), "아직 잡체인지한 적이 없습니다.")


def page_spare():
    page_title("Standby machine", "[보전] 예비 설비 투입 관리", "[생산관리] 승인 → [보전] PM → [품질] 승인")
    sp = query("select * from v_spare order by equipment_id")
    if sp.empty:
        st.info("예비 설비가 없습니다.")
        return
    kst = lambda v: "" if pd.isna(v) else f"{pd.to_datetime(v).tz_convert('Asia/Seoul'):%m-%d %H:%M}"
    for r in sp.itertuples():
        section(f"{r.name} · {r.state}", f"{r.process} 예비기 · 주 설비 {r.main_name} ({r.main_status})")
        step = {"예비 대기": 0, "PM 대기": 1, "품질 대기": 2, "투입 중": 3}[r.state]
        for i, (col, (name, dept, at)) in enumerate(zip(st.columns(4), [("투입 승인", "생산관리", r.approved_at), ("PM", "보전", r.pm_at if step >= 2 else None),
                                                                      ("시료 확인 · 승인", "품질", r.qa_at), ("투입 → 예비 대기", "생산관리", None)])):
            with col, st.container(border=True):
                st.markdown(f"**{i + 1}. {name}**")
                st.caption(f"[{dept}] {kst(at)}")
                (st.success if i < step else st.warning if i == step else st.info)("완료" if i < step else "가동 중 · 주 설비 복구 대기" if i == step == 3 and r.main_status == "정지" else "지금 할 일" if i == step and step else "진행 가능" if i == step else "앞 단계 먼저")
        if r.reason and step:
            st.caption(f"투입 사유 · {r.reason}")
        if step == 0:
            stop = f" · 지금 {(pd.Timestamp.now(tz='UTC') - pd.to_datetime(r.main_stop_at)).total_seconds() / 60:.0f}분째 정지" if r.main_status == "정지" and not pd.isna(r.main_stop_at) else ""
            st.info(f"**판단 기준** 준비(PM + 품질)에 약 {int(r.prep_min)}분 걸립니다 · 그보다 빨리 고칠 고장이면 켜지 않는 편이 낫습니다{stop}")
        ws = workers_of({0: "생산관리", 1: "보전", 2: "품질", 3: "생산관리"}[step])
        with st.form(f"spare_{r.equipment_id}_{step}"):
            c1, c2 = st.columns([1, 2])
            w = c1.selectbox("담당자", list(ws), index=None, placeholder="선택하세요", format_func=lambda x: ws[x], disabled=locked())
            label, hint = {0: ("투입 사유 (필수)", "예: 1호기 부품 교체 · 반나절 정지 예상"), 1: ("PM 점검 내용 (필수)", "예: 렌즈 청소 · 조명 밝기 · 이송부 점검"),
                           2: ("시료 확인 결과 (필수)", "예: 표준 시료 20셀 판정 일치"), 3: ("비고", "예: 1호기 복구")}[step]
            note = c2.text_input(label, placeholder=hint, disabled=locked())
            ok = st.radio("판정", ["합격", "불합격 (PM부터 다시)"], horizontal=True, disabled=locked()) == "합격" if step == 2 else True
            if st.form_submit_button(["투입 승인", "PM 완료", "품질 판정 저장", "예비 대기로 전환"][step], type="primary", disabled=locked()):
                if not w or (step < 3 and not note.strip()):
                    st.error("🔒 담당자와 내용을 모두 입력해야 합니다")
                elif step == 2:
                    run("select fn_spare_qa(%s, %s, %s, %s)", (r.equipment_id, w, ok, note), "{result}")
                else:
                    run(f"select {['fn_spare_approve', 'fn_spare_pm', '', 'fn_spare_close'][step]}(%s, %s, %s)", (r.equipment_id, w, note), "{result}")
        if step in (1, 2):
            with st.expander("투입 취소 [생산관리]"), st.form(f"spare_cancel_{r.equipment_id}"):
                pc = workers_of("생산관리")
                w = st.selectbox("담당자", list(pc), format_func=lambda x: pc[x], disabled=locked())
                note = st.text_input("취소 사유", placeholder="예: 1호기가 먼저 복구됨", disabled=locked())
                if st.form_submit_button("투입 취소", disabled=locked()):
                    run("select fn_spare_close(%s, %s, %s)", (r.equipment_id, w, note), "{result}")

    st.divider()
    section("투입 이력", "")
    show_df(query("""select r.approved_at as 승인시각, r.equipment_id as 설비, r.reason as 사유, a.name as 승인자,
                            round(extract(epoch from r.qa_at - r.approved_at) / 60)::int as "준비 시간(분)",
                            (select count(*) from spare_log l where l.run_id = r.id and l.step = '품질 불합격')::int as "품질 불합격",
                            (select count(*) from process_history p where p.equipment_id = r.equipment_id and p.started_at >= r.qa_at and p.started_at <= coalesce(r.closed_at, now()))::int as "처리 LOT",
                            r.status as 상태, r.closed_at as 종료시각
                     from spare_run r join worker a on a.worker_id = r.approved_by order by r.id desc limit 30"""), "아직 예비 설비를 투입한 적이 없습니다.")
    with st.expander("단계별 기록"):
        show_df(query("""select l.at as 시각, r.equipment_id as 설비, l.step as 단계, w.name as 담당, l.note as 내용
                         from spare_log l join spare_run r on r.id = l.run_id join worker w using (worker_id) order by l.id desc limit 60"""), "기록이 없습니다.")


# =========================================================
# 청소 주기 · 이물 (근거 없는 주기 → 데이터로 정하고, 밀리면 막고, 미룬 결과까지 확인)
# =========================================================
def page_clean():
    page_title("Clean cycle", "[품질] 청소 주기 · 이물 관리", "주기가 지나면 투입이 막힘")
    cs = query("select * from v_clean_status order by equipment_id")
    if cs.empty:
        st.info("청소 기록이 없습니다.")
        return

    # ① 지금 상태
    section("현재 상태", "")
    for col, r in zip(st.columns(len(cs)), cs.itertuples()):
        with col, st.container(border=True):
            st.markdown(f"**{r.name}**")
            st.metric("청소 후", f"{int(r.age_days)}일째", help=f"마지막 청소 {pd.to_datetime(r.last_cleaned).tz_convert('Asia/Seoul'):%m-%d %H:%M}")
            st.progress(min(1.0, r.age_days / r.cycle_days), text=f"주기 {r.cycle_days}일")
            if r.state == "투입 막힘":
                st.error(f"🔒 투입 막힘 · {r.age_days - r.cycle_days:.1f}일 밀림")
            elif r.state == "미루기 승인됨":
                st.warning(f"미루기 승인 {r.delay_by} · {pd.to_datetime(r.delay_until).tz_convert('Asia/Seoul'):%m-%d %H:%M}까지")
            elif r.state == "하루 안에 청소":
                st.warning("하루 안에 청소해야 합니다")
            else:
                st.success("정상")

    # ② 근거: 청소 후 며칠째 × 이물, 권장 주기
    st.divider()
    section("청소 주기 산정 근거", "청소 후 며칠째 × 이물률")
    c1, c2 = st.columns([1, 1])
    who = c1.selectbox("설비", ["전체"] + list(cs.equipment_id))
    mins = c2.number_input("청소하느라 생산을 세운 시간 (분)", 0, 480, 30, 10,
                           help="회차 사이 빈 시간에 청소하면 0에 가깝고, 설비를 세우고 하면 그 시간만큼. 열처리는 8시간에 500셀이라 1시간에 약 63셀을 못 만듭니다")
    loss = round(mins / 60 * 500 / 8)
    eq = None if who == "전체" else who
    dd = query("""select day_no, sum(runs)::int runs, sum(cells)::int cells, sum(dots)::int dots, round(100.0 * sum(dots) / nullif(sum(cells), 0), 2) pct
                  from v_dot_by_clean_age where %s::text is null or equipment_id = %s group by 1 order by 1""", (eq, eq))
    rec = query("select * from fn_clean_recommend(%s, %s)", (eq, loss))
    c1, c2 = st.columns(2)
    with c1:
        st.caption("청소 후 며칠째 × 이물률 (%)")
        st.bar_chart(dd, x="day_no", y="pct", x_label="청소 후 며칠째", y_label="이물률 (%)", color="#F0954A", height=260)
    with c2:
        st.caption("주기를 며칠로 하면 하루에 몇 셀 손해인가 (낮을수록 좋음)")
        st.line_chart(rec, x="cycle_days", y="loss_per_day", x_label="청소 주기 (일)", y_label="하루 손실 (셀)", color="#5FD39A", height=260)
    best = rec[rec.best] if not rec.empty else rec
    early, late = dd[dd.day_no < 3], dd[dd.day_no >= 7]
    if not best.empty and early.cells.sum() and late.cells.sum():
        b, a, z = best.iloc[0], 100 * early.dots.sum() / early.cells.sum(), 100 * late.dots.sum() / late.cells.sum()
        now = ", ".join(sorted({f"{int(x)}일" for x in (cs.cycle_days if eq is None else cs[cs.equipment_id == eq].cycle_days)}))
        few, edge = int(late.runs.sum()) < 10, int(b.cycle_days) == int(rec.cycle_days.max())
        st.info(f"**발견** 이물률이 청소 직후(0~2일째) {a:.2f}%인데 7일째부터는 {z:.2f}% · **{z / a:.1f}배**  \n"
                f"**제안** 한 번에 {int(mins)}분(약 {loss}셀) 세운다면, 하루 손실이 가장 작은 주기는 **{int(b.cycle_days)}일{' 이상' if edge else ''}** (지금 {now})  \n"
                + (f"**한계** {int(b.cycle_days)}일보다 길게 둔 적이 거의 없어서 그 뒤는 판단할 수 없습니다  \n" if edge else "")
                + ("**주의** 7일째 이후 자료가 10회차도 안 돼서 아직 확실하지 않습니다" if few else
                   "**주의** 같이 움직인다고 꼭 원인은 아닙니다 · 주기를 바꾼 뒤 이물이 줄었는지 확인하세요"))
    with st.expander("숫자로 보기"):
        show_df(dd.rename(columns={"day_no": "청소 후 며칠째", "runs": "회차", "cells": "셀", "dots": "이물", "pct": "이물률(%)"}))

    # ③ 하는 일
    st.divider()
    section("청소 · 미루기 · 주기 변경", "미루기와 변경은 [품질] 승인")
    t1, t2, t3 = st.tabs(["청소 완료", "미루기 승인 [품질]", "주기 변경 [품질]"])
    ci = cs.set_index("equipment_id")
    lab = lambda e: f"{ci.loc[e, 'name']} | 청소 후 {int(ci.loc[e, 'age_days'])}일째 | {ci.loc[e, 'state']}"
    qs = workers_of("품질")
    with t1, st.form("clean_done"):
        c1, c2 = st.columns(2)
        e = c1.selectbox("설비", list(ci.index), format_func=lab, disabled=locked())
        ws = workers_of("제조", "보전")
        w = c2.selectbox("청소한 사람", list(ws), format_func=lambda x: ws[x], disabled=locked())
        note = st.text_input("비고", placeholder="예: 챔버 안쪽까지 청소", disabled=locked())
        if st.form_submit_button("청소 완료", type="primary", disabled=locked()):
            run("select fn_clean_done(%s, %s, %s)", (e, w, note), "{result}")
    with t2:
        od = [e for e in ci.index if ci.loc[e, "state"] == "투입 막힘"]
        explain("하루만 미룰 수 있고, 연속 2번까지입니다. 미룬 채 들어간 회차에는 '청소 지연 투입' 표시가 남습니다. 승인하지 않으면 계속 막힙니다.")
        if not od:
            st.info("지금 막힌 설비가 없습니다.")
        else:
            with st.form("clean_delay"):
                e = st.selectbox("설비", od, format_func=lab, disabled=locked())
                c1, c2 = st.columns(2)
                rs = workers_of("제조", "생산관리")
                rq = c1.selectbox("요청자 (제조 · 생산관리)", list(rs), format_func=lambda x: rs[x], disabled=locked())
                ap = c2.selectbox("승인자 (품질)", list(qs), index=None, placeholder="선택하세요", format_func=lambda x: qs[x], disabled=locked())
                why = st.text_input("미루는 사유 (필수)", placeholder="예: 고객 긴급 납기", disabled=locked())
                if st.form_submit_button("하루 미루기 승인", type="primary", disabled=locked()):
                    if not ap or not why.strip():
                        st.error("🔒 승인자와 사유를 모두 입력해야 합니다")
                    else:
                        run("select fn_clean_delay(%s, %s, %s, %s)", (e, rq, ap, why), "{result}")
    with t3, st.form("clean_cycle"):
        c1, c2, c3 = st.columns(3)
        e = c1.selectbox("설비", list(ci.index), format_func=lambda x: f"{ci.loc[x, 'name']} | 지금 {ci.loc[x, 'cycle_days']}일", disabled=locked())
        d = c2.number_input("새 주기 (일)", 1, 30, int(best.iloc[0].cycle_days) if not best.empty else 7, disabled=locked())
        ap = c3.selectbox("승인자 (품질)", list(qs), format_func=lambda x: qs[x], disabled=locked())
        why = st.text_input("근거 (필수)", placeholder="예: 5일째부터 이물 증가 · 하루 손실이 가장 작음", disabled=locked())
        if st.form_submit_button("주기 변경", type="primary", disabled=locked()):
            run("select fn_clean_cycle_set(%s, %s, %s, %s)", (e, int(d), ap, why), "{result}")

    # ④ 미룬 결과
    st.divider()
    section("청소 지연 운전 결과", "주기 안 vs 밀린 채")
    lt = query("""select case when late then '밀린 채 투입' else '주기 안에 투입' end as 구분, count(*)::int as 회차, sum(cells)::int as 셀,
                         sum(dots)::int as 이물, round(100.0 * sum(dots) / nullif(sum(cells), 0), 2) as "이물률(%)" from v_heat_run_dot group by late order by late""")
    show_df(lt)
    show_df(query("""select d.approved_at as 승인시각, d.equipment_id as 설비, d.overdue_days as "밀린 일수", r.name as 요청자, a.name as 승인자, d.reason as 사유,
                            count(h.heat_run_id)::int as "투입 회차", sum(h.cells)::int as 셀, sum(h.dots)::int as 이물,
                            round(100.0 * sum(h.dots) / nullif(sum(h.cells), 0), 2) as "이물률(%)"
                     from clean_delay d join worker r on r.worker_id = d.requested_by join worker a on a.worker_id = d.approved_by
                     left join v_heat_run_dot h on h.clean_delay_id = d.id group by d.id, r.name, a.name order by d.id desc limit 30"""), "미루기 승인 이력이 없습니다.")
    with st.expander("청소 기록 · 주기 변경 이력"):
        show_df(query("""select c.cleaned_at as 청소시각, c.equipment_id as 설비, c.gap_days as "며칠 만에", c.cycle_days as "그때 주기", w.name as 담당, c.note as 비고
                         from clean_log c left join worker w using (worker_id) order by c.cleaned_at desc limit 60"""))
        show_df(query("""select l.changed_at as 시각, l.equipment_id as 설비, l.old_days as 이전, l.new_days as 변경, w.name as 승인자, l.reason as 근거
                         from clean_plan_log l left join worker w on w.worker_id = l.approved_by order by l.id desc"""), "주기를 바꾼 적이 없습니다.")


# =========================================================
# 설비 보전 · 지그 관리 (판정 [품질] → 처리 결정 [생산기술] → 수리 [보전] / 폐기 승인 [생산관리])
# =========================================================
def page_jig():
    page_title("Jig", "[생산기술] 지그 관리", "판정 → 수리 · 폐기 결정 → 완료 · 승인")
    st.expander("처리 순서").markdown("""
```
세척 [제조] → 틀어짐 검사 [품질] ─┬ 합격 → 투입 가능 (판정으로 끝)
                                └ 불합격 → 사용 금지 · 격리 (즉시)
                                     → 처리 결정 [생산기술] ─┬ 수리 → 수리 완료 [보전] → 재검사 [품질]
                                                           └ 폐기 요청 → 최종 승인 [생산관리] → 폐기 · 새 지그 입고
```""")
    js = query("select * from v_jig_status")
    cnt = lambda st_: int((js.disp_status == st_).sum())
    metric_row([("검사 대기", f"{int((js.status == '검사 대기').sum())}"), ("처리 결정 대기", f"{cnt('처리 결정 대기')}"),
                ("수리 중", f"{cnt('수리 중')}"), ("폐기 승인 대기", f"{cnt('폐기 승인 대기')}"),
                ("사용 가능", f"{int((js.status == '사용 가능').sum())}"), ("폐기 누적", f"{int((js.status == '폐기').sum())}")])
    tabs = st.tabs(["① 틀어짐 검사 [품질]", "② 처리 결정 [생산기술]", "③ 수리 완료 [보전]", "④ 폐기 승인 [생산관리]", "이력"])

    with tabs[0]:
        jig_inspect()

    with tabs[1]:
        wait = js[js.disp_status == "처리 결정 대기"].sort_values("status_since")
        if wait.empty:
            st.info("처리 결정 대기 지그가 없습니다.")
        else:
            show_df(wait[["carrier_id", "last_model", "skew_mm", "use_count", "status_since", "inspector", "last_lot"]].rename(columns={
                "carrier_id": "지그", "last_model": "마지막 적용 모델", "skew_mm": "틀어짐(mm)", "use_count": "사용 횟수",
                "status_since": "격리 시각", "inspector": "판정", "last_lot": "마지막 LOT"}))
            wi = wait.set_index("carrier_id")
            pt = workers_of("생산기술")
            with st.form("jig_decide"):
                c1, c2, c3 = st.columns([2, 1, 2])
                j = c1.selectbox("▼ 지그", wait.carrier_id, format_func=lambda x: f"{x} | {wi.loc[x, 'skew_mm']}mm | 사용 {wi.loc[x, 'use_count']}회", disabled=locked())
                dec = c2.radio("결정", ["수리", "폐기"], horizontal=True, disabled=locked())
                who = c3.selectbox("결정자 (생산기술)", list(pt), format_func=lambda w: pt[w], disabled=locked())
                reason = st.text_input("사유", placeholder="예: 프레임 교정으로 복구 가능 / 사용 175회 이상 · 재발 위험", disabled=locked())
                if st.form_submit_button("결정", type="primary", disabled=locked()):
                    run("select fn_jig_decide(%s, %s, %s, %s)", (j, dec, who, reason or None), "{result}")

    with tabs[2]:
        rep_ = js[js.disp_status == "수리 중"].sort_values("decided_at")
        if rep_.empty:
            st.info("수리 중인 지그가 없습니다.")
        else:
            show_df(rep_[["carrier_id", "last_model", "skew_mm", "disp_reason", "decided_by", "decided_at"]].rename(columns={
                "carrier_id": "지그", "last_model": "모델", "skew_mm": "틀어짐(mm)", "disp_reason": "사유", "decided_by": "결정", "decided_at": "결정 시각"}))
            mt = workers_of("보전", "생산기술")
            with st.form("jig_repair"):
                c1, c2 = st.columns(2)
                j = c1.selectbox("▼ 수리 끝난 지그", rep_.carrier_id, disabled=locked())
                who = c2.selectbox("수리자 (보전)", list(mt), format_func=lambda w: mt[w], disabled=locked())
                if st.form_submit_button("수리 완료 → 재검사 대기", type="primary", disabled=locked()):
                    run("select fn_jig_repair_done(%s, %s)", (j, who), "{result}")

    with tabs[3]:
        ap = js[js.disp_status == "폐기 승인 대기"].sort_values("decided_at")
        if ap.empty:
            st.info("폐기 승인 대기 건이 없습니다.")
        else:
            show_df(ap[["carrier_id", "last_model", "skew_mm", "use_count", "disp_reason", "decided_by", "decided_at"]].rename(columns={
                "carrier_id": "지그", "last_model": "마지막 적용 모델", "skew_mm": "틀어짐(mm)", "use_count": "사용 횟수",
                "disp_reason": "폐기 사유", "decided_by": "요청 (생산기술)", "decided_at": "요청 시각"}))
            ai = ap.set_index("carrier_id")
            pm = workers_of("생산관리")
            with st.form("jig_scrap"):
                c1, c2 = st.columns(2)
                j = c1.selectbox("▼ 지그", ap.carrier_id, disabled=locked())
                who = c2.selectbox("승인자 (생산관리)", list(pm), format_func=lambda w: pm[w], disabled=locked())
                note = st.text_input("반려 사유 (반려할 때만)", disabled=locked())
                b1, b2 = st.columns(2)
                ok = b1.form_submit_button("폐기 승인 · 새 지그 입고", type="primary", width="stretch", disabled=locked())
                no = b2.form_submit_button("반려 → 다시 처리 결정", width="stretch", disabled=locked())
                if ok:
                    run("select fn_jig_scrap_approve(%s, %s, true)", (int(ai.loc[j, "disp_id"]), who), "{result}")
                if no:
                    run("select fn_jig_scrap_approve(%s, %s, false, %s)", (int(ai.loc[j, "disp_id"]), who, note or None), "{result}")
        explain("다른 부서 사람을 고르면 DB 함수가 막습니다 (권한 확인은 화면이 아니라 DB에서)")

    with tabs[4]:
        show_df(query("""select d.decided_at as 결정시각, d.carrier_id as 지그, j.model_id as 모델, j.skew_mm as "틀어짐(mm)",
                                wi.name as 판정, d.decision as 결정, wd.name as 결정자, d.status as 상태,
                                coalesce(wr.name, wa.name) as "수리 · 승인", coalesce(d.done_at, d.approved_at) as 처리시각, d.reason as 사유
                         from jig_disposition d left join jig_inspection j on j.id = d.inspection_id
                         left join worker wi on wi.worker_id = j.inspector_id left join worker wd on wd.worker_id = d.decided_by
                         left join worker wr on wr.worker_id = d.done_by left join worker wa on wa.worker_id = d.approved_by
                         order by d.id desc limit 100"""), "처리 이력이 없습니다.")

# =========================================================
# 7. 분석
# =========================================================

@st.cache_data(ttl=3600, show_spinner="결정트리 학습 중...")
def _defect_tree(m=None):
    from defect_tree import evaluate, importance, rules, train
    df = query("""select furnace, seq, model_id, jig_use, row_no, col_no, defect from v_defect_features
                  where run_date >= current_date - 30 and (%s::text is null or model_id = %s)""", (m, m))   # 데이터가 매일 쌓이므로 최근 30일로 학습
    if df.empty or df.defect.sum() == 0:
        return None
    model, X, y, test = train(df)
    return rules(model, X, y), importance(model, X), evaluate(model, test)


def page_analysis():
    page_title("Analysis", "품질 · 설비 분석 조회", "데이터로 찾은 문제와 결정")
    md = model_pick("an")
    both = "두 제품이 같이 쓰는 것이라 제품을 골라도 그대로입니다" if md else ""
    only = dict(query("select equipment_id, model_id from model_equipment").values)
    tabs = st.tabs(["열처리 호기 × 순차", "설비 보전 · MTTR", "지그 수명 × 파손", "일별 실적", "불량 예측 (결정트리)", "습도 × 필름 불량"])

    with tabs[0]:
        section("열처리 회차별 외관 불량률", "고른 제품을 돌린 회차만" if md else "")
        df = query("select furnace, seq, cells, defects, defect_pct from v_defect_by_furnace_model where model_id = %s order by 1, 2", (md,)) if md else query("select furnace, seq, cells, defects, defect_pct from v_defect_by_furnace_seq")
        if not df.empty:
            df["회차"] = df.furnace + " · " + df.seq.astype(str) + "순차"
            st.bar_chart(df, x="회차", y="defect_pct", y_label="외관 불량률 (%)", color="#F0954A")
            worst = df.sort_values("defect_pct", ascending=False).iloc[0]
            base = df[df.index != worst.name].defect_pct.mean()
            st.info(f"**발견** {worst.furnace} {worst.seq}순차 외관 불량률 {worst.defect_pct:.2f}% · 나머지 회차 평균 {base:.2f}%의 "
                    f"{worst.defect_pct / base:.1f}배  \n**결정 (공정 엔지니어)** {worst.furnace}는 하루 {worst.seq - 1}순차까지만 투입하고, "
                    f"{worst.seq}순차 물량은 다른 호기로 배정 → 원인(온도 안정성) 점검")
            show_df(df[["회차", "cells", "defects", "defect_pct"]].rename(columns={"cells": "셀", "defects": "불량", "defect_pct": "불량률(%)"}))

    with tabs[1]:
        section("설비 정지 · 복구", both)
        ar = query("""select shift, count(*) as alarms, round(percentile_cont(0.5) within group (order by ack_minutes))::int as avg_ack_min,
                             round(100.0 * avg((reached_level >= 2)::int))::int as escalated_pct
                      from v_alarm_response where grade = '상' and acked_at is not null group by 1 order by 1""")
        sl = query("select shift, sum(lost_cells) as lost_cells, round(avg(stop_minutes))::int as avg_stop_min from v_stop_loss group by 1")
        mt = query("""select count(*) as stops, round(avg(stop_minutes))::int as mttr,
                             round(avg(stop_minutes) filter (where shift = '주간'))::int as mttr_day,
                             round(avg(stop_minutes) filter (where shift = '야간'))::int as mttr_night,
                             sum(lost_cells) as lost
                      from v_stop_loss where run_at is not null""")
        if not mt.empty and mt.stops[0]:
            k = st.columns(4)
            k[0].metric("MTTR (평균 복구 시간)", f"{mt.mttr[0]}분", help="설비 정지 → 재가동까지 평균. 응답 시간 + 조치 시간")
            k[1].metric("주간 MTTR", f"{mt.mttr_day[0]}분")
            k[2].metric("야간 MTTR", f"{mt.mttr_night[0]}분", delta=f"{mt.mttr_night[0] - mt.mttr_day[0]:+d}분 vs 주간", delta_color="inverse")
            k[3].metric("정지 손실 합계", f"{int(mt.lost[0]):,}셀", help=f"정지 {int(mt.stops[0])}회")
        if not ar.empty:
            m = ar.merge(sl, on="shift", how="left")
            c1, c2 = st.columns(2)
            c1.bar_chart(m, x="shift", y="avg_ack_min", y_label="응답 중앙값 (분)", color="#6F9FD0")
            c2.bar_chart(m, x="shift", y="lost_cells", y_label="정지 손실 (셀)", color="#F0954A")
            d = m.set_index("shift")
            if {"주간", "야간"} <= set(d.index):
                st.info(f"**발견** 야간 응답 중앙값 {d.loc['야간','avg_ack_min']}분 · 주간 {d.loc['주간','avg_ack_min']}분, "
                        f"야간 상 알람의 {d.loc['야간','escalated_pct']}%가 2차 호출까지 감 · 야간 정지 손실 {int(d.loc['야간','lost_cells']):,}셀  \n"
                        f"**결정 (생산 관리자)** 야간 1차 무응답 10분 → 2차 자동 호출을 텔레그램으로 강제, 응답 시간을 주간 수준으로")
            show_df(m.rename(columns={"shift": "근무", "alarms": "상 알람", "avg_ack_min": "응답 중앙값(분)", "escalated_pct": "2차 이상 호출(%)",
                                      "lost_cells": "정지 손실(셀)", "avg_stop_min": "평균 정지(분)"}))

    with tabs[2]:
        section("지그 사용 횟수별 파손", both)
        jb = query("""select use_band, jigs, cells, breaks,
                             round(10000.0 * breaks / nullif(cells, 0))::int as per_10k
                      from v_jig_life_break""")
        if not jb.empty:
            st.bar_chart(jb, x="use_band", y="per_10k", y_label="셀 1만 개당 파손 (개)", color="#F0954A")
            hi = jb.iloc[-1]; lo = jb.iloc[:-1].per_10k.mean()
            st.info(f"**발견** 사용 {hi.use_band}회 지그는 셀 1만 개당 {hi.per_10k}개 파손 · 그 이하는 평균 {lo:.0f}개 → {hi.per_10k / lo:.0f}배  \n"
                    f"**결정 (설비·지그 담당)** 사용 150회를 교체 기준으로, 140회부터 틀어짐 검사 주기 단축")
            show_df(jb.rename(columns={"use_band": "사용 횟수", "jigs": "지그 수", "cells": "셀", "breaks": "파손", "per_10k": "1만 셀당 파손"}))

    with tabs[3]:
        section("일별 수율", md or "전체 제품")
        dy = query(f"""select day, lots, input_cells, shipped, b_grade, defects, breaks, scrapped, yield_pct
                      from v_daily_{"model" if md else "output"} where day < current_date {"and model_id = %s" if md else ""} order by day""", (md,) if md else None)   # 오늘은 아직 진행 중이라 제외
        if not dy.empty:
            st.line_chart(dy, x="day", y="yield_pct", y_label="수율 (%)", color="#5FD39A")
            show_df(dy.sort_values("day", ascending=False).rename(columns={
                "day": "일자", "lots": "LOT", "input_cells": "투입", "shipped": "출하", "b_grade": "B급 살림", "defects": "외관 불량",
                "breaks": "파손", "scrapped": "폐기", "yield_pct": "수율(%)"}))

    with tabs[5]:
        section("필름포장실 습도 × 필름 불량", "가상 데이터" + (" · " + both if both else ""))
        ev = query("select day, humidity, temp_c, film_pct from v_env_daily where film_pct is not null order by day")
        if len(ev) >= 5:
            c1, c2 = st.columns(2)
            with c1:
                st.caption("일별 습도 (%)")
                st.line_chart(ev, x="day", y="humidity", x_label="날짜", y_label="습도 (%)", color="#6F9FD0", height=220)
            with c2:
                st.caption("일별 필름 불량률 (%) · 기포 · 들뜸 · 주름 · 기타")
                st.line_chart(ev, x="day", y="film_pct", x_label="날짜", y_label="필름 불량률 (%)", color="#F0954A", height=220)
            hi, lo = ev[ev.humidity >= 55], ev[ev.humidity < 50]
            if len(hi) and len(lo) and lo.film_pct.mean():
                st.info(f"**발견** 습도 55% 이상인 날({len(hi)}일) 필름 불량률 {hi.film_pct.mean():.2f}% · 50% 미만인 날({len(lo)}일) {lo.film_pct.mean():.2f}%  \n"
                        "**제안** 습도가 55%를 넘으면 제습기부터 확인 · 필름 불량은 B급 대기로 가서 REWORK LOT이 빨리 찹니다")


    with tabs[4]:
        section("불량 예측 · 결정트리", "불량이 많은 조건 찾기")
        explain(f"scikit-learn DecisionTreeClassifier (깊이 3) · 최근 30일 가상 운전 기록으로 학습 · {md or "전체 제품"} · 25%는 시험용으로 떼어둠")
        tr = _defect_tree(md)
        if tr is None:
            st.info("학습할 데이터가 없습니다.")
        else:
            rl, imp, ev = tr
            top = rl.iloc[0]
            base = rl["불량"].sum() / rl["셀"].sum() * 100
            st.info(f"**모델이 찾은 가장 위험한 조건** {top['조건']} → 불량률 {top['불량률(%)']:.2f}% "
                    f"(전체 평균 {base:.2f}%의 {top['불량률(%)'] / base:.1f}배)  \n"
                    f"**현장에서 쓰면** 위험도 상위 20% 셀만 골라 검사해도 시험 데이터 불량의 {ev['상위 20% 위험 셀이 잡은 불량']}%를 잡습니다")
            c1, c2 = st.columns([3, 2])
            with c1:
                st.markdown("**트리가 나눈 조건 (불량률 높은 순)**")
                st.dataframe(rl, width="stretch", hide_index=True,
                             column_config={"불량률(%)": st.column_config.ProgressColumn("불량률(%)", min_value=0,
                                                                                     max_value=float(rl["불량률(%)"].max()), format="%.2f%%")})
            with c2:
                st.markdown("**변수 중요도** (트리가 많이 쓴 기준)")
                st.bar_chart(imp.set_index("변수"), height=260, color="#F0954A")
            explain(f"시험 셀 {ev['시험 셀']:,}개 · 시험 불량 {ev['시험 불량']}개 · 데이터가 쌓일수록 다시 학습합니다")

# =========================================================
# 8. 알람 · 텔레그램 호출
# =========================================================
def page_fault():
    page_title("Fault report", "[보전] 고장 접수 · 조치 관리", "접수 → 자동 분류 → 조치 → 완료")
    section("고장 접수 · 자동 분류", "쓴 문장으로 담당 팀과 긴급도 판단")
    st.caption("🚨 **사람 다침 · 끼임 · 감전 · 쓰러짐**, **타는 냄새 · 가스 냄새 · 연기 · 불꽃 · 누출**이라고 쓰면 바로 **당직 텔레그램 호출**")
    feqs = query("select equipment_id, name from equipment where active order by 1")
    fi = feqs.set_index("equipment_id")
    with st.form("fault"):
        c1, c2 = st.columns([1, 2])
        feq = c1.selectbox("설비", feqs.equipment_id, format_func=lambda e: f"{e} | {fi.loc[e, 'name']}", disabled=locked())
        fmsg = c2.text_input("고장 내용", placeholder="예: 로봇이 무언정지했어요 / 팝업창 떴어요 / 데이터가 안 올라가요", disabled=locked())
        if st.form_submit_button("접수 · 분류", disabled=locked()):
            u = round(urgency(fmsg), 3) if fmsg.strip() else None
            run("select fn_fault_report(%s, %s, %s::numeric)", (feq, fmsg, u), "분류 결과: {result}")
    mi = model_info()
    explain(f"긴급도 = 글자 단위 LSTM 감성분석 (가상 문장 {mi.get('train_rows', 0):,}개로 학습 · "
               f"처음 보는 표현 시험 정확도 {mi.get('unseen_acc', 0) * 100:.0f}%) · 0.7 이상 긴급")
    fs = query("select final_category as 분류, team as 담당, reports as 건수, accuracy_pct as \"자동 분류 정확도(%)\" from v_fault_stats order by 3 desc")
    fr = query("""select report_id, reported_at, equipment_id, comment, category, corrected_category, team,
                         array_to_string(matched, ', ') kws, urgency, fn_urgency_label(urgency) ulabel,
                         status, safety, human, array_to_string(safety_words, ', ') sw, alarm_id
                  from fault_report where status <> '완료' order by human desc, safety desc, urgency desc nulls last, report_id desc limit 30""")
    if fr.empty:
        st.info("남은 고장 접수가 없습니다.")
    if not fr.empty:
        c1, c2 = st.columns([2, 3])
        with c1:
            show_df(fs)
        with c2:
            st.dataframe(fr.assign(urgency=(fr.urgency.astype(float) * 100).round())
                           .assign(sw=fr.sw.map(lambda x: f"🚨 {x}" if x else ""))
                           .rename(columns={"report_id": "번호", "status": "상태", "sw": "위험 신호", "equipment_id": "설비", "comment": "내용", "category": "자동 분류",
                                            "corrected_category": "수정", "team": "담당", "kws": "근거 키워드",
                                            "urgency": "긴급도", "ulabel": "판정"})
                           [["번호", "상태", "위험 신호", "판정", "긴급도", "설비", "내용", "자동 분류", "수정", "담당", "근거 키워드"]],
                         width="stretch", hide_index=True,
                         column_config={"긴급도": st.column_config.ProgressColumn("긴급도", min_value=0, max_value=100, format="%d%%")})
        ri = fr.set_index("report_id")
        section("조치", "접수 → 조치 중 → 완료")
        fid = st.selectbox("▼ 접수 선택", fr.report_id, key="fault_pick",
                           format_func=lambda x: f"#{x} | {ri.loc[x, 'status']} | {ri.loc[x, 'equipment_id']} | {ri.loc[x, 'comment']}")
        ws = workers_of("보전", "제조", "생산기술", "생산관리", "품질")
        if ri.loc[fid, "status"] == "접수":
            with st.form("fault_start"):
                who = st.selectbox("조치할 사람", list(ws), format_func=lambda w: ws[w], disabled=locked())
                if st.form_submit_button("조치 시작", type="primary", disabled=locked()):
                    run("select fn_fault_start(%s, %s)", (int(fid), who), f"#{fid} " + "{result}")
        else:
            with st.form("fault_close"):
                c1, c2 = st.columns([1, 2])
                who = c1.selectbox("완료한 사람", list(ws), format_func=lambda w: ws[w], disabled=locked())
                act = c2.text_input("조치 내용 (필수)", placeholder="예: 흡착 패드 교체 후 재가동", disabled=locked())
                if st.form_submit_button("완료", type="primary", disabled=locked()):
                    run("select fn_fault_close(%s, %s, %s)", (int(fid), who, act), f"#{fid} " + "{result}")
        with st.expander("분류가 틀렸으면 고치기"):
            c1, c2, c3 = st.columns([3, 1, 1])
            rid = c1.selectbox("접수 선택", fr.report_id, format_func=lambda x: f"#{x} | {ri.loc[x, 'comment']} → {ri.loc[x, 'category']}")
            cat = c2.selectbox("맞는 분류", ["설비", "MES", "네트워크"])
            if c3.button("수정 저장", width="stretch", disabled=locked()):
                run("select fn_fault_correct(%s, %s)", (int(rid), cat), "분류 수정: {result}")

    with st.expander("완료된 고장 접수"):
        show_df(query("""select f.report_id as 번호, f.reported_at as 접수시각, f.equipment_id as 설비, f.comment as 내용, f.team as 담당,
                                w.name as "완료한 사람", f.closed_at as 완료시각, f.action as "조치 내용"
                         from fault_report f left join worker w on w.worker_id = f.closed_by
                         where f.status = '완료' order by f.closed_at desc, f.report_id desc limit 50"""), "완료된 접수가 없습니다.")


def page_alarm():
    page_title("Alarm & Escalation", "[보전] 알람 · 호출 관리", "상 알람은 당직에게 텔레그램 호출")
    cfg = query("select key, value from app_config where key in ('telegram_chat_id','escalate_min')")
    cfg = dict(zip(cfg.key, cfg.value))
    tok = int(query("select count(*) n from app_config where key = 'telegram_token'")["n"][0])
    opened = query("""select a.alarm_id, a.grade, a.status, a.equipment_id, a.message, a.call_level, a.occurred_at, a.acked_at,
                             round(extract(epoch from now() - a.occurred_at)/60.0)::int elapsed
                      from alarm a where a.status <> '해제' order by a.occurred_at desc""")
    metric_row([("텔레그램", "연결됨" if tok and cfg.get("telegram_chat_id") else "설정 전"),
                ("상향 기준", f"{cfg.get('escalate_min', '10')} 분 무응답"),
                ("열린 알람", f"{len(opened)} 건"),
                ("확인 대기 (상)", f"{int(((opened.grade == '상') & opened.acked_at.isna()).sum()) if not opened.empty else 0} 건")])

    section("열린 알람", "텔레그램 ✅ 버튼으로도 확인")
    if opened.empty:
        st.info("현재 열린 알람이 없습니다.")
    else:
        show_df(opened.rename(columns={"alarm_id": "번호", "grade": "등급", "status": "상태", "equipment_id": "설비", "message": "내용",
                                       "call_level": "호출 단계", "occurred_at": "발생시각", "acked_at": "확인시각", "elapsed": "경과(분)"}))
        oi = opened.set_index("alarm_id")
        aid = st.selectbox("▼ 알람 선택", opened.alarm_id, format_func=lambda x: f"#{x} | {oi.loc[x, 'grade']} | {oi.loc[x, 'message']} | {oi.loc[x, 'status']}")
        b1, b2, b3 = st.columns(3)
        if b1.button("✅ 확인 (ACK)", width="stretch", disabled=locked() or pd.notna(oi.loc[aid, "acked_at"])):
            run("select fn_alarm_ack(%s)", (int(aid),), "알람 #" + str(aid) + " {result}")
        if b2.button("⏫ 지금 다음 단계 호출", width="stretch", disabled=locked() or pd.notna(oi.loc[aid, "acked_at"]) or int(oi.loc[aid, "call_level"]) >= 3):
            run("select fn_alarm_call(%s, %s)", (int(aid), int(oi.loc[aid, "call_level"]) + 1), "{result}")
        if b3.button("🟢 조치 완료 · 해제", type="primary", width="stretch", disabled=locked()):
            run("select fn_alarm_clear(%s)", (int(aid),), "알람 #" + str(aid) + " {result}")
        section("호출 이력", "누가 언제 호출됐고 언제 응답했는지")
        show_df(query("""select c.call_level as 단계, w.name as 당직자, w.role as 역할, c.sent_at as 호출시각, c.responded_at as 응답시각,
                                round(extract(epoch from coalesce(c.responded_at, now()) - c.sent_at)/60.0, 1) as "대기(분)"
                         from alarm_call c join worker w using (worker_id) where c.alarm_id = %s order by 1""", (int(aid),)),
                "아직 호출 기록이 없습니다. (상 알람만 텔레그램 호출)")

    st.divider()
    duty = soft("select * from v_duty_now order by call_level")
    section("지금 당직", f"{duty['shift'][0]} · {duty['crew'][0]}조" if len(duty) else "")
    show_df(duty.rename(columns={"call_level": "단계", "name": "당직자", "role": "역할"})[["단계", "당직자", "역할"]] if len(duty) else duty)
    section("교대 편성", "주야 2교대 · 3개 조 · 주간 4일 → 휴무 2일 → 야간 4일 → 휴무 2일")
    cal = soft("select * from v_crew_calendar order by day")
    if len(cal):
        cell = lambda c: f'<td style="background:{CREW_COLORS[c]};text-align:center;font-weight:600">{c}조</td>'
        st.markdown('<div style="overflow-x:auto"><table class="sm jcs"><tr><th></th>' + "".join(f"<th>{d:%m-%d}<br><small>{'월화수목금토일'[d.weekday()]}</small></th>" for d in pd.to_datetime(cal.day)) + "</tr>"
                    + "".join(f"<tr><th>{k}</th>{''.join(cell(c) for c in cal[col])}</tr>" for k, col in [("주간", "day_crew"), ("야간", "night_crew"), ("휴무", "off_crew")]) + "</table></div>" + JCS_CSS, unsafe_allow_html=True)

    st.divider()
    with st.expander("알람 시험 (텔레그램이 실제로 발송됩니다)"):
        st.caption("설비를 정지시키고 상 알람을 일으킵니다 → 1차 당직에게 텔레그램 발송")
        eqs = query("select equipment_id, name, status from equipment where active and process in ('가공','열처리','외관검사','필름포장','포장검사') order by 1")
        ei = eqs.set_index("equipment_id")
        with st.form("alarm_test"):
            c1, c2 = st.columns([1, 2])
            eq = c1.selectbox("설비", eqs.equipment_id, format_func=lambda e: f"{ei.loc[e, 'name']} ({ei.loc[e, 'status']})", disabled=locked())
            msg = c2.text_input("내용", value="히터 온도 이탈 · 설비 정지", disabled=locked())
            if st.form_submit_button("🚨 상 알람 발생", type="primary", disabled=locked()):
                run("select fn_alarm_test(%s, %s)", (eq, msg), "알람 #{result} 발생 · 1차 당직 호출")


# =========================================================
# AI 조회 (Ollama 로컬 LLM)
# =========================================================
def page_ai():
    import llm_query as L
    page_title("AI Query · Ollama", "AI 조회", "말로 물어보면 → 데이터는 SQL로 찾아서, 사용법은 문서에서 찾아서 답합니다 (로컬 LLM)")
    ok, msg = L.ollama_ok()
    (st.success if ok else st.warning)(f"{'🟢' if ok else '🟠'} {msg}")
    if not ok:
        st.markdown("""**내 PC에서 쓰는 방법**
1. [ollama.com](https://ollama.com) 에서 Ollama 설치
2. PowerShell에서 `ollama pull qwen2.5:3b` 와 `ollama pull nomic-embed-text`
3. `run_streamlit.bat` 더블클릭 → 이 화면으로 오기""")
        st.caption("배포 사이트(Streamlit Cloud)에서는 내 PC의 Ollama에 닿을 수 없어서 이 화면만 로컬 전용입니다.")
        return

    mode = st.radio("질문 종류", ["📊 데이터 질문 (SQL)", "📘 사용법 질문 (문서 RAG)"], horizontal=True)
    examples = (["열처리기별 외관 불량률을 비교해줘", "납기 지연된 수주가 있어?", "긴급도가 높은 고장 접수 보여줘"]
                if mode.startswith("📊") else ["A급 B급 판정 기준이 뭐야?", "백쉽 조회는 어떻게 써?", "긴급도 모델은 어떻게 만들었어?"])
    st.caption("예시: " + " · ".join(examples))
    q = st.text_input("질문", key="ai_q", placeholder=examples[0])
    if not q.strip():
        return

    if mode.startswith("📊"):
        with st.spinner("SQL 만드는 중..."):
            sql = L.make_sql(q)
        st.code(sql, language="sql")
        why = L.check_sql(sql)
        if why:
            st.error(f"🔒 실행하지 않았습니다: {why}")
            return
        try:
            df = query_readonly(sql)
        except DbError as e:
            st.error(f"SQL 실행 오류: {e} · 질문을 조금 바꿔보세요")
            return
        with st.spinner("결과 읽는 중..."):
            st.info(L.answer_from_rows(q, sql, df))
        show_df(df, "조회 결과가 없습니다.")
        st.caption("근거: 위 SQL을 읽기 전용으로 실행한 결과 (데이터를 바꾸는 명령 · 허용 안 된 표는 실행 전에 막음)")
    else:
        idx = _doc_index()
        with st.spinner("문서에서 찾는 중..."):
            hits = idx.search(q, k=3)
            st.info(L.rag_answer(q, hits))
        with st.expander("근거로 쓴 문서 조각"):
            for src, txt, sim in hits:
                st.markdown(f"**{src}** · 유사도 {sim:.2f}")
                st.text(txt[:600])


@st.cache_resource(show_spinner="문서 임베딩 만드는 중...")
def _doc_index():
    import llm_query as L
    return L.DocIndex(L.load_docs(Path(__file__).resolve().parent.parent))


# =========================================================
# 실행
# =========================================================
try:
    query("select 1")
except DbError as e:
    st.error(f"🔌 DB 연결 실패 · {e}")
    st.caption("수정한 뒤 이 페이지를 새로고침(F5) 하세요.")
    st.stop()

st.markdown(CSS, unsafe_allow_html=True)

if "flash" in st.session_state:
    _kind, _msg = st.session_state.pop("flash")
    st.toast(_msg, icon="✅" if _kind == "success" else "⚠️")
    _show(_kind, _msg)

_ASSETS = Path(__file__).resolve().parent / "assets"
st.logo(str(_ASSETS / "logo.png"), size="large", icon_image=str(_ASSETS / "icon.png"))

_role = st.session_state.get("role_pick", "전체")


def _need(k: str, role: str) -> bool:
    """이 사람에게 필요한 화면인가: 직접 입력 · 승인하는 화면 + 보기만 하는 화면은 주로 보는 사람(LOOK)에게만"""
    return k == "guide" or any(a == role for a, _, _ in USE[k][1]) or (not USE[k][1] and ("모두" in LOOK[k] or role in LOOK[k]))


def _pg(fn, **kw):                                     # 숨긴 화면도 [화면으로 가기] 버튼으로는 열 수 있게, 메뉴에서만 뺀다
    return st.Page(fn, visibility="visible" if _role == "전체" or _need(kw["url_path"], _role) else "hidden", **kw)


_P = {x.url_path or "overview": x for x in [
    _pg(page_overview, title="생산 현황 조회", icon="📈", url_path="overview", default=True),
    _pg(page_wip, title="재고 · 재공 현황 조회", icon="🗂️", url_path="wip"),
    _pg(page_hourly, title="시간대별 생산량 조회", icon="⏱️", url_path="hourly"),
    _pg(page_lot_history, title="LOT 이력 조회", icon="🧬", url_path="lot"),
    _pg(page_history, title="작업 실적 조회", icon="📋", url_path="history"),
    _pg(page_defect, title="불량 집계 조회", icon="🔻", url_path="defect"),
    _pg(page_trace, title="LOT 역추적 조회", icon="🔍", url_path="trace"),
    _pg(page_seats, title="지그 셀 배치 조회", icon="🔲", url_path="seats"),
    _pg(page_spec, title="라인 사양 · 리드타임 조회", icon="🛤️", url_path="spec"),
    _pg(page_analysis, title="품질 · 설비 분석 조회", icon="📊", url_path="analysis"),
    _pg(page_guide, title="화면 안내", icon="🧭", url_path="guide"),
    _pg(page_ready, title="작업 전 확인 입력", icon="🥽", url_path="ready"),
    _pg(page_receive, title="원장 입고 입력", icon="📥", url_path="receive"),
    _pg(page_work, title="공정 작업 입력", icon="🛠️", url_path="work"),
    _pg(page_trouble, title="작업 이상 처리 입력", icon="🧹", url_path="trouble"),
    _pg(page_rework, title="B급 · REWORK LOT 입력", icon="🏷️", url_path="rework"),
    _pg(page_box, title="출하 작업 입력", icon="🚛", url_path="box"),
    _pg(page_wash, title="지그 세척 입력", icon="🫧", url_path="wash"),
    _pg(page_plan, title="[생산관리] 생산계획 관리", icon="🗓️", url_path="plan"),
    _pg(page_delay, title="[생산관리] 생산 지연 관리", icon="⏰", url_path="delay"),
    _pg(page_jobchange, title="[생산관리] 잡체인지 관리", icon="🔁", url_path="jobchange"),
    _pg(page_order, title="[생산관리] 수주 관리", icon="🧾", url_path="order"),
    _pg(page_ship, title="[생산관리] 출하 관리", icon="📤", url_path="ship"),
    _pg(page_claim_all, title="[품질] 클레임 · 반품 관리", icon="📮", url_path="claim"),
    _pg(page_match, title="[품질] 정합성 관리", icon="⚖️", url_path="match"),
    _pg(page_stoplot, title="[품질] 정지 설비 LOT 판정 관리", icon="🛑", url_path="stoplot"),
    _pg(page_mix, title="[품질] 열처리 회차 혼적 예외 관리", icon="🔀", url_path="mix"),
    _pg(page_clean, title="[품질] 청소 주기 · 이물 관리", icon="🧽", url_path="clean"),
    _pg(page_stdtime, title="[생산기술] 표준시간 관리", icon="📐", url_path="stdtime"),
    _pg(page_jig, title="[생산기술] 지그 관리", icon="🧰", url_path="jig"),
    _pg(page_line, title="설비 소요 대수 조회", icon="🏭", url_path="line"),
    _pg(page_fault, title="[보전] 고장 접수 · 조치 관리", icon="🔧", url_path="fault"),
    _pg(page_alarm, title="[보전] 알람 · 호출 관리", icon="🚨", url_path="alarm"),
    _pg(page_spare, title="[보전] 예비 설비 투입 관리", icon="🔌", url_path="spare"),
    _pg(page_furnace, title="[보전] 열처리 온도 관리", icon="🌡️", url_path="furnace"),
    _pg(page_pad, title="[보전] 흡착 패드 교체 관리", icon="🫳", url_path="pad"),
    _pg(page_amr, title="[보전] AMR 운영 · 고장 관리", icon="🔋", url_path="amr"),
    _pg(page_safety, title="[안전] 아차사고 · 개선 조치 관리", icon="⚠️", url_path="safety"),
    _pg(page_walk, title="[안전] 보행자 안전 관리", icon="🚸", url_path="walk"),
    _pg(page_stock, title="[MES 담당자] 재고 · ERP 대조 관리", icon="🔁", url_path="stock"),
    _pg(page_practice, title="[MES 담당자] 공정 모의 작업", icon="✍️", url_path="practice"),
    _pg(page_ai, title="AI 조회 (Ollama)", icon="🤖", url_path="ai"),
]}
if locked():
    _P.pop("ai")                                      # 내 PC의 Ollama를 쓰는 화면이라 배포 사이트에서는 뺀다
_G = {"조회": "공통 조회", "작업자": "제조 · 작업 입력", "생산관리": "생산관리", "품질": "품질관리", "생산기술": "생산기술", "보전": "설비보전", "안전": "안전관리", "MES 담당자": "MES 운영"}
PAGES = {t: [_P[k] for k in USE if USE[k][0] == g and k in _P] for g, t in _G.items()}      # 쓰는 사람 기준
if _role == "전체":
    MENU = {**PAGES, "공통 조회": [_P["guide"]] + PAGES["공통 조회"]}
else:                                                 # 고른 사람에게 필요한 화면만 (할 일 먼저, 그다음 보는 화면)
    _do = sorted([k for k in USE if k in _P and any(a == _role for a, _, _ in USE[k][1])], key=lambda k: not _P[k].title.startswith(f"[{_role}]"))      # 우리 팀이 맡은 화면을 맨 위로
    MENU = {f"{_role} 업무": [_P[k] for k in _do], "업무 참고 조회": [_P["guide"]] + [_P[k] for k in USE if k in _P and k not in _do]}
nav = st.navigation(MENU, expanded=True)
NOW_PAGE = nav.url_path or "overview"
with st.sidebar:
    st.selectbox("부서별 화면", ["전체"] + ROLES, key="role_pick", format_func=lambda r: "전체 부서" if r == "전체" else r)
    _eq = query("select count(*) filter (where status = '가동')::int run, count(*)::int total from equipment where active and process not in ('원장 입고','세정')").iloc[0]
    _al = int(query("select count(*) n from alarm where status <> '해제'")["n"][0])
    _wip = int(query("select count(*) n from v_work_queue where work_status <> '대기'")["n"][0])
    st.markdown(f"""<div class="sbstat"><div><b>{_eq.run}/{_eq.total}</b><span>가동 설비</span></div>
<div class="{'warn' if _al else ''}"><b>{_al}</b><span>열린 알람</span></div><div><b>{_wip}</b><span>작업 중 LOT</span></div></div>""",
                unsafe_allow_html=True)
    st.caption("원장 입고 → 가공 → 열처리 → 외관검사 → 필름포장 → 포장검사 → 포장·출하")
    if edit_key() and can_edit():
        if st.button("🔒 보기 전용으로 돌아가기", width="stretch"):
            st.session_state.pop("edit_ok", None)
            st.rerun()
    elif not can_edit():
        st.caption("👀 보기 전용 · 현황과 조회는 자유롭게, 입력 화면은 보기만 됩니다")
        if edit_key():
            with st.expander("🔑 편집 열기"), st.form("edit_open", border=False):
                _k = st.text_input("편집 키", type="password")
                if st.form_submit_button("열기", width="stretch"):
                    if hmac.compare_digest(_k.encode(), edit_key().encode()):
                        st.session_state["edit_ok"] = True
                        st.rerun()
                    time.sleep(1.5)
                    st.error("편집 키가 다릅니다")
if NOW_PAGE != "practice":
    _pz = soft("select until_at from v_sim_pause where active")
    if len(_pz):
        st.info(f"⏸ 가상 공장이 멈춰 있습니다 · {pd.to_datetime(_pz.until_at[0]).tz_convert('Asia/Seoul'):%H:%M}에 다시 돕니다 · 다음에 찍을 번호는 [공정 모의 작업]에서 볼 수 있습니다")
nav.run()
if NOTES:
    with st.expander("ℹ️ 설명 보기"):
        st.markdown("\n".join(f"- {x}" for x in NOTES))
