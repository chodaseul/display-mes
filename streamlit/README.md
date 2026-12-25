# 현장 작업 화면 (Streamlit)

## 처음 한 번
```powershell
cd display-mes
copy .env.example .env          # 메모장으로 .env 열어서 DATABASE_URL 채우기
pip install -r streamlit/requirements.txt
```
DATABASE_URL: Supabase → Project Settings → Database → Connection string → **Session pooler** 주소. `[YOUR-PASSWORD]` 자리에 DB 비밀번호를 넣습니다.

## 실행
```powershell
streamlit run streamlit/app.py
```
브라우저가 열립니다 (http://localhost:8501).

## 메뉴
| 메뉴 | 하는 일 | DB 함수 |
|---|---|---|
| LOT 생성 | 원장 박스 → 셀 500개 → 지그 5개 좌석 | fn_create_lot |
| 열처리 투입 | 인터락 2개 → 열처리 태그 | fn_start_heat_run |
| 지그 좌석판 · 파손 | 10×10 좌석판, 파손 좌표 → 좌석 당김 | fn_break |
| 필름포장 · QR | 실물 셀 QR 발번, 리워크 2회 초과 시 폐기 | fn_issue_qr |
| 역추적 | QR → 셀 → LOT → 열처리 호기·순차 → 고객사 | v_trace |
