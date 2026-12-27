-- 056 한 박스를 여러 회차로 나눠 열처리: 지그 5개를 한 번에 못 넣어도, 남은 지그를 다음 회차에 넣을 수 있게 한다.
--   전에는 "박스 하나 = 회차 하나"로 묶여 있어, 지그 1개만 먼저 돌리면 나머지 지그가 열처리에 들어가지 못했다.
--   어느 셀이 어느 회차였는지는 전과 같이 셀마다(cell.heat_run_id), 지그마다(heat_run_lot) 남는다. 섞기 규칙도 그대로다.
--   선행: 001 ~ 055. 다시 실행해도 안전하다.
set local lock_timeout = '20s';
alter table heat_run drop constraint if exists heat_run_lot_id_key;
create index if not exists ix_heat_run_box on heat_run(lot_id);
