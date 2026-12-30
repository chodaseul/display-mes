"""AI 조회 (Ollama 로컬 LLM)

① 데이터 질문: 질문 → LLM이 SELECT 문 작성 → 읽기 전용 검사 → 실행 → LLM이 숫자를 근거로 답
② 문서 질문 (RAG): README · 매뉴얼을 문단으로 나눠 임베딩 → 질문과 비슷한 문단 검색 → 그 문단만 근거로 답

Ollama는 내 PC에서 돌아가는 무료 LLM 서버 (기본 http://localhost:11434).
  ollama pull qwen2.5:3b          (대답 모델)
  ollama pull nomic-embed-text    (문단 임베딩 모델)
"""
from __future__ import annotations

import os
import re
from pathlib import Path

import numpy as np
import requests

OLLAMA_URL = os.getenv("OLLAMA_URL", "http://localhost:11434")
CHAT_MODEL = os.getenv("OLLAMA_MODEL", "qwen2.5:3b")
EMBED_MODEL = os.getenv("OLLAMA_EMBED_MODEL", "nomic-embed-text")

# LLM이 볼 수 있는 표 (읽기 전용 뷰만). 설명이 곧 LLM에게 주는 "스키마 설명서"
VIEWS = {
    "v_order_progress": "수주별 진행: order_no 수주번호, customer_id 고객사, model_id 모델, order_qty 수주수량, due_date 납기, "
                        "lots LOT수, shipped 출하셀, wip 재공셀, remaining 잔량, progress_pct 진행률, status 상태(접수/생산 중/출하 완료/지연/지연 완료)",
    "v_defect_by_furnace_seq": "열처리 회차별 외관 불량(최근 30일): furnace 열처리기(HT-01~03), seq 순차, cells 셀수, defects 불량수, defect_pct 불량률%",
    "v_defect_features": "셀 한 개씩: furnace 열처리기, seq 순차, model_id 모델, jig_use 그때 지그 사용횟수, run_date 열처리일, "
                         "status 상태, defect 불량또는파손(1/0), broken 파손(1/0), visual_defect 외관불량(1/0)",
    "v_daily_output": "일별 실적(열처리일 기준): day 날짜, lots 원장 박스 수, input_cells 투입셀, shipped 출하셀, "
                      "defects 외관불량, breaks 파손, scrapped 폐기, yield_pct 수율%, b_grade B급으로 살려 출하",
    "v_defect_disposition": "불량 코드별 처리: defect_code 코드, name 불량명, disposition 처리(B급 재작업/폐기), "
                            "rework_route 재작업 경로, found 발견 건수, scrapped_cells 폐기된 셀",
    "v_stop_loss": "설비 정지 한 건씩: equipment_id 설비, stop_at 정지시각, run_at 재가동시각, shift 주간/야간, "
                   "stop_minutes 정지분, lost_cells 손실셀(추정)",
    "v_claim_summary": "클레임: claim_id, received_at 접수시각, qr_code, lot_id, defect_name 불량, cause_type 원인추정, status 상태, "
                       "suspect_cells 의심셀, shipped 출하된 의심셀, in_house 접수 때 사내재공, open_holds 아직 HOLD 중인 건수",
    "v_fault_stats": "고장 접수 통계: final_category 분류(설비/MES/네트워크/미분류), team 담당, reports 건수, accuracy_pct 자동분류 정확도",
    "v_stock": "재고 대조: item 재고(원장/반제품/재작업 재공/완제품/반품), model_id 모델, mes_qty MES 수량, erp_qty ERP 수량, diff 차이",
    "v_yield_split": "일별 수율: day 날짜, cell_yield 셀 수율(%), pack_yield 포장 수율(%), cell_in 가공 투입, cell_ok 외관검사 합격, pack_in 필름포장 투입, pack_ok 포장검사 합격",
    "v_plan_day": "날짜별 생산계획: plan_date 날짜, model_id 모델, lots 계획 박스 수(1박스=지그 5개=500셀), in_lots 투입한 박스, plan_cells 출하 목표 셀, shipped 출하 실적 셀, note 사유",
    "v_delay": "생산 지연: lot_id 원장 박스 번호, process 지금 공정, late_min 늦은 시간(분), step 단계(전달 대기/조절 대기/따라잡는 중/해제), next_dept 다음 담당, action 조절 내용, occurred_at 발생 시각",
    "v_entry_ratio": "최근 7일 입력 방법: process 공정(전체 포함), entries 입력 건수, hand 손 입력 건수, hand_pct 손 입력 비율(%)",
    "v_makeup": "폐기한 LOT 보충 투입: order_no 수주, scrap_lot_id 폐기한 LOT, cells 폐기 셀, status 처리(계획 대기/계획됨/투입 완료/투입 안 함), plan_date 투입일, new_lot_id 채운 원장 박스, due_date 납기, remaining 수주 잔량",
    "v_stop_lot": "멈춘 설비 안에 있는 LOT: lot_id, model_id, process 공정, equipment_id 설비, stop_at 멈춘 시각, cells 셀 수, state 상태(의견 대기/승인 대기/계속 진행), next_dept 다음 담당 부서",
    "v_spare": "예비 설비 상태: equipment_id 설비, process 공정, state 단계(예비 대기/PM 대기/품질 대기/투입 중), next_dept 다음 담당 부서, reason 투입 사유, main_id 주 설비, main_status 주 설비 상태, prep_min 준비 시간(분)",
    "v_clean_status": "열처리기실 청소 상태: equipment_id 설비, cycle_days 주기(일), age_days 청소 후 며칠째, state 상태(정상/하루 안에 청소/투입 막힘/미루기 승인됨), delay_count 미룬 횟수",
    "v_dot_by_clean_age": "청소 후 며칠째별 이물: equipment_id 설비, day_no 청소 후 며칠째, runs 회차수, cells 셀, dots 이물, dot_pct 이물률%",
    "v_env_daily": "필름포장실 일별: day 날짜, humidity 습도%, temp_c 온도, cells 셀, film 필름불량, film_pct 필름불량률%",
    "v_ship_box": "출하 박스 한 개씩: box_no 박스번호, order_no 수주, model_id 모델, qty 셀 수, status 상태(포장됨=상차 대기/상차됨/해체됨), packed_at 포장시각, loaded_at 상차시각, lot_ids 담긴 LOT, block 상차 막힘 이유",
    "v_repack": "재포장 지시: repack_id, status 상태(지시/완료/취소), order_no 수주, new_qty 새 박스당 수량, reason 고객 요청, old_n 이전 박스 수, new_n 새 박스 수, cells 셀, requested_at 지시시각",
    "jig_inspection": "지그 틀어짐 검사: carrier_id 지그, skew_mm 최대 틀어짐(mm, 1.00 초과면 불합격), result 결과(합격/불합격), method 측정 방법, inspected_at 검사시각",
    "v_near_miss": "아차사고: nm_id 번호, status 단계(접수/조치 중/확인 대기/완료), at 발생, place 장소, kind 종류(베임/화상/끼임/넘어짐/부딪힘/떨어짐/기타), what 내용, risk 위험도, owner_dept 조치 부서, due_date 기한, overdue 기한 지남(true/false), action 개선 조치",
    "v_safety_equipment": "이번 교대 설비 작업 전 점검: equipment_id 설비, process 공정, state 상태(점검 전/정상/조치 대기/재점검 대기), at 점검시각, checked_by 점검자",
    "v_match": "정합성(최근 7일): kind 방법(실물=설비가 직접 센 것/전산끼리), name 곳(불량 배출/투입 수량/공정 안/공정 사이/출하 박스/ERP), rule 맞춰 보는 것, checked 맞춰 본 수, bad 어긋난 수, sample 어긋난 LOT",
    "v_count": "설비가 실물을 센 기록: lot_id, process 공정, method 방법(지그 사진/QR), expected 전산 수, counted 실물 수, result 결과(일치/다름), state 상태(일치/다시 세기 대기/품질 확인 대기/완료), recheck 다시 센 결과(찾음/없음), at 센 시각",
    "v_robot": "로봇이 놓친 셀 설비별(최근 7일): equipment_id 설비, name 설비명, picks 지금 흡착 패드로 집은 횟수, missed_7d 놓친 셀, dropped_7d 떨어뜨림, vacuum_7d 흡착 실패, per_10k 1만 번당 놓친 셀, need_pad 패드 점검 필요 여부, stopped 파편 때문에 세웠는지, stops_7d 세운 횟수, stop_min_7d 멈춘 시간(분)",
    "v_recheck": "로봇이 셀을 놓친 자리의 옆 셀 확인: lot_id, equipment_id 설비, process 공정, cell_id, jig_id 지그, row_no, col_no, missed_spot 깨진 자리, opened_at, result 결과(이상 없음/폐기/먼저 빠짐, 비어 있으면 확인 전), checked_by 확인한 사람",
    "v_work_time": "작업 중인 LOT의 시간: lot_id, process 공정, equipment_name 설비, cells 셀, std_min 표준(분), limit_min 기준(분), run_min 지난 시간(분, HOLD 제외), over_min 표준보다 넘은 분, state 정상/표준 넘음/초과/HOLD, cause 원인, next_dept 다음 부서",
    "v_over": "기준시간을 넘긴 작업 기록: found_at, lot_id, process 공정, equipment_name, std_min, limit_min, total_min 걸린 시간, over_min, cause 시스템 판단, reason 실제 이유(종료를 늦게 찍음/설비 정지/파편 · 재확인/자재 · 지그 대기/작업이 오래 걸림)",
    "v_port": "설비 배출구에서 읽은 지그와 AMR에 보낸 정보: opened_at, equipment_name 설비, process 공정, lot_id, jig_id 지그, wrong_jig 다르게 읽힌 번호, status 일치/못 읽음/다름/사람 확인, wait_min 멈춘 시간(분), worker_name, reason, to_process 옮길 곳, cells 셀, due_date 납기",
    "v_entry_way": "최근 7일 시작과 종료를 누가 찍었나: process 공정, action 시작/종료, n 건수, machine 설비, scan 사람 스캔, hand 손 입력",
    "v_move": "AMR 운반: assigned_at 출발, arrived_at 도착, amr_no, lot_id, code 바코드, cells 셀, from_name 어디서, to_name 어디로, to_process 공정, status 이동 중/도착/잘못 온 곳/못 읽음/사람 확인/취소, wrong_name 잘못 내려놓은 설비, move_min 걸린 분",
    "v_amr": "AMR 지금 상태: amr_no, battery 배터리(%), state 대기/운반/충전/고장, charger 충전기, full_in 80%까지 분, fault 고장 내용, trips 24시간 운반, charges 24시간 충전 횟수, charge_min 충전 분",
    "v_cross_review": "자주 멈추는 횡단보도 검토: place, state(검토 대기/다시 검토/예산 대기/보류/조치함), now_cnt 최근 7일 멈춤, other_avg 다른 곳 평균, note 한 일·이유, interim 임시 조치, next_at 다시 볼 날, before_cnt/after_cnt 조치 전후 7일",
    "v_amr_stop": "AMR이 사람 때문에 멈춘 기록: at 시각, amr_no, kind(횡단보도=양보 · 길에 사람=아차사고 접수), place 장소, sec 멈춘 초, lots 싣고 있던 LOT 배열, move_min 운반 분, nm_id 아차사고 번호, near_status",
    "v_amr_fault": "AMR 고장: at, amr_no, what 증상, lot_id 싣고 있던 LOT, taken_by 이어받은 AMR, stop_min 멈춘 분, fixed_by, action 조치",
    "v_amr_day": "AMR별 최근 24시간: amr_no, trips 운반 횟수, items 옮긴 개수, avg_min 평균 분",
    "v_robot_miss": "로봇이 놓친 셀 하나씩: at 시각, equipment_id 설비, process 공정, lot_id, cell_id, spot 자리 또는 QR, cause 원인(떨어뜨림/흡착 실패)",
    "v_reject": "포장검사 로봇 자동 배출 한 셀씩: lot_id, equipment_id 설비, qr_code, defect_name 불량, bin 배출함(B급함/폐기함), status 결과(지시/배출 확인/실패/오배출/사람 처리), tries 집은 횟수, ordered_at 지시시각, done_at 확인시각, worker_name 처리한 사람",
    "v_sensor_status": "열처리기 온도 센서 지금 값: equipment_id 설비, dev 설정 온도와의 차이(℃), read_at 측정시각, state 상태(정상/주의/이탈/조치 대기/값 없음), lots 로 안의 LOT 수",
    "v_sensor_event": "열처리 온도 이탈 한 건씩: event_id 번호, equipment_id 설비, opened_at 이탈 판정시각, peak_dev 최대 차이(℃), lots HOLD한 LOT 수, open_lots 아직 HOLD인 LOT 수, state 상태(이탈 중/조치 · 판정 대기/조치 대기/판정 대기/완료), fix_note 조치 내용",
    "fault_report": "고장 접수 한 건씩: equipment_id 설비, comment 내용, category 분류, team 담당, urgency 긴급도(0~1), status 상태(접수/조치 중/완료), safety 위험신호 여부, reported_at",
}


# ---------------------------------------------------------------- Ollama
def ollama_ok() -> tuple[bool, str]:
    try:
        r = requests.get(f"{OLLAMA_URL}/api/tags", timeout=1.5)
        names = [m["name"] for m in r.json().get("models", [])]
        if not any(n.startswith(CHAT_MODEL.split(":")[0]) for n in names):
            return False, f"Ollama는 켜져 있는데 {CHAT_MODEL} 모델이 없습니다 → ollama pull {CHAT_MODEL}"
        return True, f"{CHAT_MODEL} 연결됨"
    except Exception:
        return False, "Ollama가 꺼져 있거나 이 컴퓨터에 없습니다 (배포 사이트에서는 쓸 수 없고, 내 PC에서 Streamlit을 켜야 합니다)"


def chat(system: str, user: str, temperature: float = 0.0) -> str:
    r = requests.post(f"{OLLAMA_URL}/api/chat", timeout=180, json={
        "model": CHAT_MODEL, "stream": False, "options": {"temperature": temperature},
        "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]})
    r.raise_for_status()
    return r.json()["message"]["content"].strip()


def embed(texts: list[str]) -> np.ndarray:
    r = requests.post(f"{OLLAMA_URL}/api/embed", timeout=180, json={"model": EMBED_MODEL, "input": texts})
    r.raise_for_status()
    v = np.array(r.json()["embeddings"], dtype=np.float32)
    return v / np.linalg.norm(v, axis=1, keepdims=True)


# ---------------------------------------------------------------- ① 데이터 질문 (Text-to-SQL)
SQL_SYSTEM = """너는 제조 MES 데이터베이스(PostgreSQL)의 조회 담당이다.
사용자 질문에 답하는 SELECT 문 하나만 만든다. 설명 없이 SQL만 출력한다.
규칙: 아래 표만 쓴다. SELECT만 쓴다. 결과는 최대 50행(limit 50). 한국어 별칭을 붙여도 된다.
날짜: 한국 시간 기준. 오늘 = current_date, 어제 = current_date - 1, 이번 주 = date_trunc('week', current_date).
오늘 데이터는 아직 진행 중이라 '실적·수율'을 물으면 어제까지(마감된 날)로 답한다.
용어: 원장 박스 1개 = LOT 5개, LOT 1개 = 지그 1개 = 셀 100개. 모델은 DP-A100(고객 CUST-A), DP-B200(고객 CUST-B).
사용 가능한 표:
""" + "\n".join(f"- {k}: {v}" for k, v in VIEWS.items())

FORBIDDEN = re.compile(r"\b(insert|update|delete|drop|alter|create|grant|revoke|truncate|copy|call|do|execute|vacuum|set)\b", re.I)


def make_sql(question: str) -> str:
    raw = chat(SQL_SYSTEM, question)
    m = re.search(r"```(?:sql)?\s*(.*?)```", raw, re.S | re.I)
    sql = (m.group(1) if m else raw).strip().rstrip(";")
    return sql


def check_sql(sql: str) -> str | None:
    """안전 검사: 문제가 있으면 이유를, 없으면 None"""
    s = sql.strip().lower()
    if not (s.startswith("select") or s.startswith("with")):
        return "SELECT 문이 아닙니다"
    if ";" in s:
        return "여러 문장은 실행하지 않습니다"
    if FORBIDDEN.search(s):
        return "데이터를 바꾸는 명령이 들어 있습니다"
    used = set(re.findall(r"\b(?:from|join)\s+([a-z_][a-z0-9_]*)", s))
    ctes = set(re.findall(r"(?:\bwith|,)\s*([a-z_][a-z0-9_]*)\s+as\s*\(", s))   # with x as (...) 의 x
    bad = used - set(VIEWS) - ctes
    if bad:
        return f"허용하지 않은 표: {', '.join(sorted(bad))}"
    return None


ANSWER_SYSTEM = """너는 MES 데이터 분석 도우미다. 주어진 조회 결과의 숫자만 근거로 한국어로 3문장 이내로 답한다.
결과에 없는 숫자는 지어내지 않는다. 결과가 비어 있으면 '조회 결과가 없습니다'라고 말한다."""


def answer_from_rows(question: str, sql: str, df) -> str:
    table = df.head(30).to_csv(index=False)
    return chat(ANSWER_SYSTEM, f"질문: {question}\n실행한 SQL: {sql}\n조회 결과(CSV):\n{table}")


# ---------------------------------------------------------------- ② 문서 질문 (RAG)
def load_docs(root: Path) -> list[tuple[str, str]]:
    """README · docs · ml/README를 '## 제목' 단위 문단으로 나눈다 → [(출처, 문단)]"""
    out = []
    for p in [root / "README.md", *(root / "docs" / f"{n}.md" for n in ("features", "screens-guide", "database", "setup")), root / "ml" / "README.md", root / "streamlit" / "README.md"]:
        if not p.exists():
            continue
        text = p.read_text(encoding="utf-8")
        for part in re.split(r"\n(?=#{2,3} )", text):
            part = part.strip()
            if len(part) > 40:
                title = part.splitlines()[0].lstrip("# ").strip()
                out.append((f"{p.relative_to(root)} · {title}", part[:1800]))
    return out


class DocIndex:
    """문단 임베딩을 모아두고 코사인 유사도로 찾는 작은 벡터 검색"""

    def __init__(self, docs: list[tuple[str, str]]):
        self.docs = docs
        self.vec = embed([d[1] for d in docs]) if docs else np.zeros((0, 1))

    def search(self, question: str, k: int = 3):
        if not self.docs:
            return []
        q = embed([question])[0]
        sims = self.vec @ q
        idx = np.argsort(-sims)[:k]
        return [(self.docs[i][0], self.docs[i][1], float(sims[i])) for i in idx]


RAG_SYSTEM = """너는 Display MES 사용 설명 도우미다. 주어진 문서 조각만 근거로 한국어로 답한다.
문서에 없는 내용은 '문서에 없는 내용입니다'라고 말한다. 답 끝에 참고한 문서 제목을 [ ] 안에 적는다."""


def rag_answer(question: str, hits) -> str:
    ctx = "\n\n".join(f"[{src}]\n{txt}" for src, txt, _ in hits)
    return chat(RAG_SYSTEM, f"문서 조각:\n{ctx}\n\n질문: {question}")
