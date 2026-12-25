-- =====================================================================
-- Display MES · 016 · 가상 공장의 공정 작업 실적
--   015 가 만든 하루치 LOT 에 공정별 작업 실적(시작 · 종료 · 설비 · 작업자 · In/Loss/Out)을 채운다
--   → [작업 실적 조회] 화면이 비지 않고, 공정별 수량이 셀 이력과 딱 맞는다
--     가공 500 → 열처리(파손) → 외관검사(스크래치·이 나감 폐기) → 필름포장 → 포장검사(재작업 3회째 폐기) → 출하
-- 다시 실행해도 안전하다 (이미 실적이 있는 LOT 은 건너뜀).
-- =====================================================================

create or replace function fn_sim_process_history(p_day date) returns int language plpgsql as $$
declare v_n int;
begin
  with lots as (
    select h.lot_id, h.equipment_id as furnace, h.seq, h.started_at as t,
           case h.seq when 2 then 'W-001' else 'W-002' end as worker,
           count(*) filter (where c.status = '파손') as brk,
           count(*) filter (where c.status = '폐기' and exists (
               select 1 from inspection i where i.cell_id = c.cell_id and i.process = '외관검사')) as vis_scrap,
           count(*) filter (where c.status = '폐기' and not exists (
               select 1 from inspection i where i.cell_id = c.cell_id and i.process = '외관검사')) as pack_scrap,
           count(*) filter (where c.status = '출하') as shipped
    from heat_run h
    join lot l on l.lot_id = h.lot_id and l.status = '완료'
    join cell c on c.heat_run_id = h.heat_run_id
    where h.run_date = p_day
      and not exists (select 1 from process_history p where p.lot_id = h.lot_id)
    group by 1, 2, 3, 4
  )
  insert into process_history(lot_id, process, equipment_id, worker_id, in_qty, out_qty, loss_qty,
                              started_at, ended_at, status)
  select lots.lot_id, v.process, v.eq, lots.worker, v.in_q, v.in_q - v.loss, v.loss,
         lots.t + v.s_off, lots.t + v.e_off, '완료'
  from lots
  cross join lateral (values
    ('가공',      'CUT-01',     500,                                   0,              interval '-5 hours',  interval '-4 hours'),
    ('열처리',    lots.furnace, 500,                                   lots.brk::int,  interval '0',         interval '6 hours'),
    ('외관검사',  'VI-01',      500 - lots.brk::int,                   lots.vis_scrap::int, interval '6 hours 10 minutes', interval '7 hours'),
    ('필름포장',  'FP-01',      500 - lots.brk::int - lots.vis_scrap::int, 0,           interval '8 hours 30 minutes', interval '9 hours'),
    ('포장검사',  'PI-01',      500 - lots.brk::int - lots.vis_scrap::int, lots.pack_scrap::int, interval '9 hours 30 minutes', interval '12 hours'),
    ('포장·출하', 'PK-01',      lots.shipped::int,                     0,              interval '12 hours',  interval '13 hours')
  ) v(process, eq, in_q, loss, s_off, e_off);
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- 밀린 날짜 채우기에 작업 실적도 같이
create or replace function fn_sim_catchup(p_max int default 400) returns text language plpgsql as $$
declare v_from date; v_day date; n int := 0;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  select coalesce(max(h.run_date) + 1, current_date - 14) into v_from
  from heat_run h join lot l using (lot_id) where l.status = '완료';
  perform fn_sim_clear_live();
  v_day := v_from;
  while v_day < current_date and n < p_max loop
    perform fn_sim_day(v_day);
    perform fn_sim_process_history(v_day);
    v_day := v_day + 1; n := n + 1;
  end loop;
  if v_day >= current_date then perform fn_sim_live(); end if;
  return format('%s일 채움 (%s ~ %s)%s', n, v_from, v_day - 1,
                case when v_day >= current_date then ' · 오늘 LOT 띄움' else ' · 남은 날짜 있음' end);
end $$;

-- 지금까지의 날짜 전부
select sum(fn_sim_process_history(d::date)) as rows_added
from generate_series((select min(run_date) from heat_run), current_date - 1, interval '1 day') d;

-- 예전 데모 수주(LOT 없음)는 취소 처리
update sales_order set canceled = true
where order_no = 'SO-TODAY' and not exists (select 1 from lot where order_no = 'SO-TODAY');
