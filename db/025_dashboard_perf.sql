-- =====================================================================
-- Display MES · 025 · 관제 화면 속도 (무거운 집계는 미리 계산)
--   문제: 관제 화면(anon)은 조회 1건에 3초 제한인데 셀 24만 개를 매번 다시 세느라
--         회차별 불량률 17~20초 · 일별 실적 6~25초 → 500 오류 → 화면 전체 "연결 실패"
--   해결: 열처리 회차(LOT) 1개 = 1줄로 미리 세어 둔다 (agg_heat_run)
--         5분마다 최근 회차만 · 밤 00:40 에 전체를 다시 센다
--         회차별 불량률은 최근 30일만 본다
--   뷰 이름(v_defect_by_furnace_seq · v_daily_output)과 칸은 그대로 → 다른 화면 · AI 조회는 수정 없음
-- 다시 실행해도 안전하다.
-- =====================================================================

-- 1. 회차별로 미리 센 표 -------------------------------------------------------
create table if not exists agg_heat_run (
  heat_run_id  text primary key,
  cells        int not null,      -- 투입 셀
  shipped      int not null,
  breaks       int not null,
  scrapped     int not null,
  defects      int not null,      -- 외관 불량
  defects_live int not null,      -- 외관 불량 중 파손 셀 제외 (회차별 불량률의 분자)
  b_grade      int not null,      -- B급으로 살려 출하
  b_wait       int not null,
  refreshed_at timestamptz not null default now()
);

-- p_full = true : 전체 (밤 1번) / false : 최근 2일 회차 + 최근 REWORK LOT 에 들어간 셀의 회차 (5분마다)
create or replace function fn_refresh_dash_agg(p_full boolean default false)
returns text language plpgsql as $$
declare t timestamptz := clock_timestamp(); n int; v_runs text[];
begin
  if p_full then
    select array_agg(heat_run_id) into v_runs from heat_run;
  else
    select array_agg(heat_run_id) into v_runs from (
      select heat_run_id from heat_run where run_date >= current_date - 2
      union
      select heat_run_id from heat_run h where not exists (select 1 from agg_heat_run a where a.heat_run_id = h.heat_run_id)
      union
      select c.heat_run_id from rework_lot_cell rc join cell c on c.cell_id = rc.cell_id
      where rc.assigned_at >= now() - interval '2 days' and c.heat_run_id is not null
    ) x;
  end if;

  insert into agg_heat_run as a (heat_run_id, cells, shipped, breaks, scrapped, defects, defects_live, b_grade, b_wait, refreshed_at)
  select c.heat_run_id, count(*),
         count(*) filter (where c.status = '출하'),
         count(*) filter (where c.status = '파손'),
         count(*) filter (where c.status = '폐기'),
         count(vd.cell_id),
         count(vd.cell_id) filter (where c.status <> '파손'),
         count(*) filter (where c.status = '출하' and (pk.cell_id is not null or vd.code = 'DOT')),
         count(*) filter (where c.status = 'B급 대기'),
         now()
  from cell c
  left join (select cell_id, max(defect_code) as code from inspection
             where process = '외관검사' and result = '불량' group by cell_id) vd on vd.cell_id = c.cell_id
  left join (select distinct cell_id from inspection
             where process = '포장검사' and result = '불량') pk on pk.cell_id = c.cell_id
  where c.heat_run_id = any(v_runs)
  group by c.heat_run_id
  on conflict (heat_run_id) do update set
    cells = excluded.cells, shipped = excluded.shipped, breaks = excluded.breaks, scrapped = excluded.scrapped,
    defects = excluded.defects, defects_live = excluded.defects_live, b_grade = excluded.b_grade,
    b_wait = excluded.b_wait, refreshed_at = excluded.refreshed_at;
  get diagnostics n = row_count;
  return format('회차 %s개 · %sms', n, round(extract(epoch from clock_timestamp() - t) * 1000));
end $$;

select fn_refresh_dash_agg(true);

-- 2. 화면이 보는 뷰: 미리 센 표만 더한다 (칸 이름 · 순서 그대로, 맨 끝에 계산 시각) ----------------
create or replace view v_defect_by_furnace_seq with (security_invoker = true) as
select h.equipment_id as furnace, h.seq,
       sum(a.cells - a.breaks)::int as cells,
       sum(a.defects_live)::int as defects,
       round(100.0 * sum(a.defects_live) / nullif(sum(a.cells - a.breaks), 0), 2) as defect_pct,
       max(a.refreshed_at) as refreshed_at
from agg_heat_run a
join heat_run h on h.heat_run_id = a.heat_run_id
join lot l on l.lot_id = h.lot_id
where l.status = '완료' and h.run_date >= current_date - 30
group by h.equipment_id, h.seq
order by h.equipment_id, h.seq;

create or replace view v_daily_output with (security_invoker = true) as
select h.run_date as day,
       count(distinct h.lot_id)::int as lots,
       sum(a.cells)::int as input_cells,
       sum(a.shipped)::int as shipped,
       sum(a.defects)::int as defects,
       sum(a.breaks)::int as breaks,
       sum(a.scrapped)::int as scrapped,
       round(100.0 * sum(a.shipped) / nullif(sum(a.cells), 0), 2) as yield_pct,
       sum(a.b_grade)::int as b_grade,
       sum(a.b_wait)::int as b_wait,
       max(a.refreshed_at) as refreshed_at
from agg_heat_run a join heat_run h on h.heat_run_id = a.heat_run_id
group by h.run_date
order by h.run_date;

grant select on agg_heat_run, v_defect_by_furnace_seq, v_daily_output to anon;
alter table agg_heat_run enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'agg_heat_run' and policyname = 'dashboard_read') then
    create policy dashboard_read on agg_heat_run for select to anon using (true);
  end if;
end $$;

-- 3. 예약: 5분마다 최근 회차(가상 공장 tick 과 겹치지 않게 2분 뒤) · 밤 00:40 전체 (UTC 15:40)
select cron.schedule('display-mes-dash-agg', '2-57/5 * * * *', $$select fn_refresh_dash_agg(false)$$);
select cron.schedule('display-mes-dash-agg-full', '40 15 * * *', $$select fn_refresh_dash_agg(true)$$);
