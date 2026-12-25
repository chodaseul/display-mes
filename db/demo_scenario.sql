-- Display MES · 시연 시나리오 (001, 002 실행 후 한 줄씩 Run 해보기)

-- 1) LOT 만들기 → 가상 셀 500개 + 지그 5개 좌석 배정
select fn_create_lot('DP-A100', 'SO-001');

-- 2) 인터락 확인: DP-A100은 3호기 금지 → 빨간 에러가 나야 정상
select fn_start_heat_run((select max(lot_id) from lot), 'HT-03');

-- 3) 열처리 1호기 투입 → 열처리 태그 생성
select fn_start_heat_run((select max(lot_id) from lot), 'HT-01');

-- 4) 지그 J-01 1행 3열 파손 → 뒤 셀들이 한 칸씩 당겨짐 (반환값 = 당겨진 셀 수)
select fn_break('J-01', 1, 3, 'HT-01');
select * from v_carrier_seats where carrier_id = 'J-01' and row_no = 1 order by col_no;

-- 5) 필름포장: 첫 셀에 실물 셀 QR 발번 → 리워크로 한 번 더 (이전 QR은 '대체됨')
select fn_issue_qr((select max(lot_id) from lot) || '-01-01');
select fn_issue_qr((select max(lot_id) from lot) || '-01-01', 'FLM');

-- 6) 역추적: QR 하나로 LOT · 열처리 호기·순차 · 모델 · 고객사
select * from v_trace;
