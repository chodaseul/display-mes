# Display MES

가상의 디스플레이 공장을 위한 **MES(제조 실행 시스템)** 포트폴리오.
원장 입고부터 출하까지 셀 하나하나를 끝까지 추적하고, 지그 600개의 한 바퀴를 관리하고, 2주치 운전 기록에서 문제를 찾아 **결정**까지 이어지게 만들었다.

> 공장 · 고객사 · 수치는 모두 가상이다.

| 화면 | 주소 |
|---|---|
| 현장 작업 · 분석 (Streamlit) | https://display-mes.streamlit.app |
| 관제 화면 (Vercel) | https://display-mes.vercel.app |
| 설비 알람 (Telegram 봇) | `@display_mes_alarm_bot` |
| 시스템 구성도 · 사용 매뉴얼 (PDF 6쪽) | [docs/Display_MES_구성도_매뉴얼.pdf](docs/Display_MES_구성도_매뉴얼.pdf) |

![생산 현황](docs/screens/overview.png)

---

## 이 프로젝트에서 보여주는 것

| # | 주제 | 내용 |
|---|---|---|
| 1 | **셀 단위 추적** | 실물 ID가 없는 공정 구간에서는 지그 좌석(행·열)으로 셀을 알아보고, 필름포장 후에는 고객사 규칙의 QR로 넘겨받는다. QR 하나로 LOT · 열처리 호기 · 순차 · 영향 범위까지 역추적 |
| 2 | **규칙은 DB가 지킨다** | 모델별 허용 호기, 세척·검사 안 된 지그 투입 금지, 파손 시 좌석 당김, 리워크 2회 초과 폐기를 PostgreSQL 함수로 구현. 어느 화면에서 들어와도 같은 규칙 |
| 3 | **지그 한 바퀴** | 사용 가능 → 사용 중 → 세척 대기 → 세척 중 → 검사 대기 → 틀어짐 검사. 공정이 끝날 때 지그 상태가 자동으로 바뀐다 |
| 4 | **데이터 → 발견 → 결정** | 2주 가상 운전 기록(LOT 132개 · 셀 66,000개 · 지그 600개)에서 불량 · 설비 복구 시간 · 지그 수명 문제를 찾고, 누가 무엇을 결정할지까지 화면에 적는다 |

## 시스템 구성도

![시스템 구성도](docs/screens/architecture.png)

| No | 구성 요소 | 기술 | 역할 | 상태 |
|---|---|---|---|---|
| 1 | 사용자 | 웹 브라우저 | 작업자 · 반장: 공정 작업 입력 / 관리자: 분석 · 결정 | - |
| 2 | 현장 작업 · 분석 화면 | Python · Streamlit | 공정 작업, 지그 세척 · 검사, QR 리워크, 실적 조회, 역추적, 분석 | ✅ |
| 3 | 관제 화면 | HTML · JS · Vercel | LOT · 열처리 · 재공 · 지그 상태를 5초마다 표시 (읽기 전용) | 🔧 개편 중 |
| 4 | 데이터 저장소 | Supabase · PostgreSQL | 테이블 · 인터락 함수 · 분석 뷰 · 행 단위 보안 | ✅ |
| 5 | 텔레그램 알람 | Telegram Bot API | 상 알람 → 1차 당직, 10분 무응답 → 2차 · 3차 | ✅ |
| 6 | 설비 · 센서 | OpenCV · Arduino · PLC | 지그 틀어짐 측정, 열처리 온도, 포장검사 리젝트 | ⏳ 확장 |

## LOT 하나가 흘러가는 길

```
원장 입고 ─▶ 가공 ─▶ 열처리 ─▶ 외관검사 ─▶ 필름포장 ─▶ 포장검사 ─▶ 포장·출하
 LOT 생성    셀 500개   인터락 검사   불량 입력    QR 발번      불량 → 리워크   출하
             지그 5개   열처리 태그               지그 → 세척 대기
```

| 단계 | 셀을 알아보는 방법 |
|---|---|
| 원장 입고 | LOT 번호 (원장 박스) |
| 가공 ~ 필름포장 | 가상 셀 ID + **지그 좌석 (행 · 열)** |
| 열처리 후 | + 열처리 태그 (호기-날짜-순차) |
| 필름포장 후 | **실물 셀 QR** (고객사 규칙) · 리워크하면 새 QR, 이전 QR은 '대체됨' |

## 화면

### 현장 작업 · 분석 (Streamlit)

| 메뉴 | 하는 일 |
|---|---|
| 생산 현황 | 기간별 투입 · 출하 · Loss Rate, 모델 · 열처리 호기별 카드, 일자별 Trend, 공정별 재공 |
| 원장 입고 | 원장 박스 → LOT 생성 |
| 공정 작업 | 공정 선택 → **작업 시작 → HOLD / 재개 → 작업 종료** (불량 입력 · In/Loss/Out · 확인 팝업). 지그 세척 · 검사도 여기서 |
| 지그 좌석판 | 지그 10×10 좌석에 앉은 셀, 설비 파손 좌표 등록 |
| QR · 리워크 | 포장검사 불량 셀 재작업 → 새 QR |
| 작업 실적 조회 | 공정 · 기간 · LOT 검색, 작업 시간(HOLD 제외) |
| LOT 역추적 | QR → 셀 → LOT → 열처리 호기 · 순차 → 같은 회차 셀 |
| 분석 | 아래 표 |

![공정 작업](docs/screens/work.png)

### 분석: 데이터로 찾은 것과 결정

| 탭 | 발견 | 결정 |
|---|---|---|
| 열처리 호기 × 순차 | HT-02 3순차만 외관 불량률 약 4% (다른 회차 약 1%) | 3순차 물량을 다른 호기로, 온도 안정성 점검 |
| 설비 보전 · MTTR | 평균 복구 48.9분 · 야간이 주간보다 약 14분 김 | 야간 1차 무응답 10분 → 2차 자동 호출 (텔레그램) |
| 지그 수명 × 파손 | 사용 150회 이상 지그만 파손이 약 10배 | 150회를 교체 기준으로, 140회부터 검사 주기 단축 |
| 일별 실적 | 투입 · 출하 · 불량 · 파손 · 수율 추이 | - |

![분석](docs/screens/analysis.png)

## 데이터베이스

| 파일 | 내용 |
|---|---|
| `db/001_common.sql` | 고객사 · 설비 · 모델 · 불량 코드 · 작업자 · 지그 · 당직표 · 알람 |
| `db/002_mes_core.sql` | LOT · 셀 · 지그 좌석 이력 · 열처리 회차 · QR · 리워크, 인터락 함수 |
| `db/003_dashboard_read.sql` | 관제 화면용 읽기 전용 권한 (공개 키 + 행 단위 보안) |
| `db/004_ops_analysis.sql` | 외관검사 · 필름포장 · 출하 · 지그 세척/검사 함수, 분석 뷰 |
| `db/005_simulate.sql` | `fn_simulate()` — 2주 가상 운전 기록 생성 (문제를 일부러 심어둠) |
| `db/006_work.sql` | 작업 시작 / HOLD / 재개 / 종료, 지그 세척 작업, 작업 실적 뷰 |
| `db/007_telegram.sql` | 텔레그램 알람 · 10분 에스컬레이션 (pg_net · pg_cron), 발송 기록 |
| `db/demo_scenario.sql` | 시연용 한 줄씩 실행 시나리오 |

주요 함수

| 함수 | 하는 일 |
|---|---|
| `fn_work_start` / `fn_work_end` | 공정 작업 시작 · 종료. 종료 시 공정별 후속 처리 (셀 생성, QR 발번, 지그 세척 대기, 출하) |
| `fn_start_heat_run` | 열처리 인터락 (모델-호기, 지그 상태) → 열처리 태그 |
| `fn_break` | 파손 좌표 → 셀 파손 + 뒤 셀 좌석 한 칸씩 당김 |
| `fn_issue_qr` | 고객사 규칙 QR 발번, 리워크 2회 초과 시 폐기 |
| `fn_wash_start` / `fn_wash_end` / `fn_inspect_carrier` | 지그 세척 · 틀어짐 검사 |

## 실행 방법

### 1. 데이터베이스 (Supabase)
SQL Editor에서 순서대로 실행한다. 모두 다시 실행해도 안전하다.
```
001 → 002 → 003 → 004 → 005 → select fn_simulate(); → 006 → 007
```

### 2. 현장 작업 화면 (내 PC)
```powershell
copy .env.example .env      # DATABASE_URL 에 Supabase Session pooler 주소
py -3.12 -m venv .venv
.venv\Scripts\pip install -r streamlit\requirements.txt
```
그다음 `run_streamlit.bat` 더블클릭.

### 3. 관제 화면
`web/dashboard/config.example.js` 를 `config.js` 로 복사해서 Supabase 주소와 공개 키(publishable)를 넣고 `index.html` 을 연다.

### 배포
| 대상 | 서비스 | 설정 |
|---|---|---|
| 현장 작업 화면 | Streamlit Community Cloud | Main file `streamlit/app.py` · Secrets 에 `DATABASE_URL` |
| 관제 화면 | Vercel | Root Directory `web/dashboard` |

GitHub에 push하면 두 곳 모두 자동으로 다시 배포된다.

## 폴더 구조

| 경로 | 내용 |
|---|---|
| `db/` | PostgreSQL 스키마 · 함수 · 뷰 · 시뮬레이션 |
| `streamlit/` | 현장 작업 · 분석 화면 |
| `web/dashboard/` | 관제 화면 |
| `edge/` | 설비 · 센서 연결 (확장 예정) |
| `docs/` | 구성도 · 매뉴얼 · 화면 캡처 |

## 기술 스택

| 구분 | 기술 |
|---|---|
| Database | Supabase (PostgreSQL 16, Row Level Security) |
| 현장 화면 | Python 3.12 · Streamlit · pandas · psycopg 3 |
| 관제 화면 | HTML · CSS · JavaScript (Supabase REST) · Vercel |
| 알람 | Telegram Bot API · pg_net · pg_cron |
| 확장 (예정) | OpenCV · Arduino · PLC |

## 진행 현황

| 구분 | 상태 |
|---|---|
| DB 스키마 · 인터락 함수 · 분석 뷰 · 2주 시뮬레이션 | ✅ |
| 현장 작업 화면 (공정 작업 · 지그 · QR · 역추적 · 분석) | ✅ |
| 관제 화면 v1 (Supabase 실시간 연결) | ✅ |
| 관제 화면 개편 (지그 600개 현황 · 클릭 상세 · MTTR) | 🔧 진행 중 |
| 텔레그램 알람 · 에스컬레이션 | ⏳ |
| OpenCV 지그 틀어짐 · Arduino 온도 · PLC 리젝트 | ⏳ 확장 |

## 참고

설비 정비 티켓 · 알람 구조는 같은 교육과정 다른 팀 프로젝트(SMART LINE)를 참고했다. 코드는 가져오지 않았다.
