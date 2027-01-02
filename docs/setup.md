# 실행 방법

내 컴퓨터에서 켜는 방법과 폴더 구조, 기술 스택입니다. [← README](../README.md)

## 실행 방법

### 1. 데이터베이스 (Supabase)
SQL Editor에서 순서대로 실행합니다. 모두 다시 실행해도 안전합니다.
```
001 → 002 → 003 → 004 → 005 → select fn_simulate(); → 006 → 007 → 008 → 009 → 010 → 011 → 012 → 013 → 014 → 015 → 016 → 017 → select fn_sim_catchup(); → 018 → 019 → 020 → 021 → 022 → 023 → 024 → 025 → 026 → 027 → 028 → 029 → 030 → 031 → 032 → 033 → 034 → 035 → 036 → 037 → 038 → 039 → … → 064 → 065 → 066 → 067 (018부터는 번호 순서대로)
```

### 2. 현장 작업 화면 (내 PC)
```powershell
copy .env.example .env      # DATABASE_URL 에 Supabase Session pooler 주소
py -3.12 -m venv .venv
.venv\Scripts\pip install -r streamlit\requirements.txt
```
그다음 `run_streamlit.bat`을 더블클릭합니다.

**Docker로 켜기 (선택)**: 파이썬을 따로 깔지 않아도 현장 화면과 관제 화면이 한 번에 켜집니다. Docker Desktop을 켜고 `.env`를 채운 뒤 `run_docker.bat`을 더블클릭하거나 아래를 실행합니다.

```bash
docker compose up --build                                                      # 현장 http://localhost:8501 · 관제 http://localhost:8080
docker compose -f docker-compose.yml -f docker-compose.ai.yml up --build       # AI 조회용 Ollama까지 (모델 약 2.2GB)
```

- 비밀값은 이미지에 넣지 않고, 실행할 때 `.env`를 읽기 전용으로 붙입니다. `.env`가 없으면 이유를 말하고 멈춥니다.
- 내 PC에서 켠 현장 화면은 바로 입력할 수 있으므로, 이 PC에서만 열리게(127.0.0.1) 했습니다.

### 3. 관제 화면
`web/dashboard/config.example.js` 를 `config.js` 로 복사해서 Supabase 주소와 공개 키(publishable)를 넣고 `index.html` 을 엽니다.

### 배포
| 대상 | 서비스 | 설정 |
|---|---|---|
| 현장 작업 화면 | Streamlit Community Cloud | Main file `streamlit/app.py` · Secrets 에 `DATABASE_URL`, `EDIT_KEY`(편집 키, 없으면 보기 전용) |
| 관제 화면 | Vercel | Root Directory `web/dashboard` |

GitHub에 push하면 두 곳 모두 자동으로 다시 배포됩니다.

## 폴더 구조

| 경로 | 내용 |
|---|---|
| `db/` | PostgreSQL 스키마 · 함수 · 뷰 · 시뮬레이션 |
| `streamlit/` | 현장 작업 · 분석 화면 |
| `web/dashboard/` | 관제 화면 |
| `docs/` | 구성도 · 매뉴얼 · 화면 캡처 |
| `Dockerfile` · `docker-compose.yml` | 현장 화면과 관제 화면을 한 번에 켜기 (`docker-compose.ai.yml`은 Ollama까지) |

## 기술 스택

| 구분 | 기술 |
|---|---|
| Database | Supabase (PostgreSQL 16, Row Level Security) |
| 현장 화면 | Python 3.12 · Streamlit · pandas · psycopg 3 |
| 관제 화면 | HTML · CSS · JavaScript (Supabase REST) · Vercel |
| 알람 | Telegram Bot API · pg_net · pg_cron |
| 감성분석 | PyTorch로 LSTM 학습 → numpy로 추론 (배포 서버에 PyTorch 없이) |
| 머신러닝 | scikit-learn 결정트리 (불량 조건 찾기) |
| 비전 | OpenCV (ArUco 표식 · 체커보드 교차점 · 원근 보정) |
| 생성형 AI | Ollama (qwen2.5 · nomic-embed-text) · Text-to-SQL · RAG (임베딩 + 코사인 유사도 검색) |
