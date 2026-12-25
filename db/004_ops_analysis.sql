-- =====================================================================
-- Display MES · 004 남은 공정 · 지그 한 바퀴 · 분석 뷰
-- 선행: 001, 002, 003
-- 다시 돌려도 안전
-- =====================================================================

-- 날짜·시간을 한국 기준으로 (새 접속부터 적용)
alter database postgres set timezone to 'Asia/Seoul';

-- ---------------------------------------------------------------
-- 1. 지그 틀어짐 검사 이력
-- ---------------------------------------------------------------
create table if not exists jig_inspection (
  id             bigint generated always as identity primary key,
  carrier_id     text not null references carrier(carrier_id),
  skew_mm        numeric(5,2) not null,               -- OpenCV로 잰 틀어짐 (가상)
  limit_mm       numeric(5,2) not null default 1.00,
  result         text not null check (result in ('합격','불합격')),
  inspected_at   timestamptz not null default now()
);
create index if not exists ix_jig_inspection_carrier on jig_inspection(carrier_id, inspected_at desc);

-- ---------------------------------------------------------------
-- 2. 남은 공정 함수
-- ---------------------------------------------------------------

-- 외관검사: 정상 셀 중 일부를 불량 판정 (시연용 비율)
create or replace function fn_visual_inspect(p_lot text, p_rate numeric default 0.015)
returns integer language plpgsql as $$
declare v_n int;
begin
  with bad as (
    select cell_id from cell where lot_id = p_lot and status = '정상' and random() < p_rate
  ), upd as (
    update cell c set status = '불량' from bad where c.cell_id = bad.cell_id returning c.cell_id
  )
  insert into inspection(cell_id, process, result, defect_code)
  select cell_id, '외관검사', '불량', (array['SCR','DOT'])[1 + floor(random() * 2)::int] from upd;
  get diagnostics v_n = row_count;
  update cell set current_process = '외관검사' where lot_id = p_lot and status = '정상';
  update lot set status = '외관검사' where lot_id = p_lot;
  return v_n;
end $$;

-- 필름포장: LOT의 정상 셀 전체에 실물 셀 QR 발번 → 지그에서 하차 → 빈 지그는 세척 대기
create or replace function fn_film_pack_lot(p_lot text)
returns integer language plpgsql as $$
declare v_n int := 0; r record; v_carriers text[];
begin
  select array_agg(distinct carrier_id) into v_carriers
  from slot_history h join cell c using (cell_id) where c.lot_id = p_lot and h.valid_to is null;

  for r in select cell_id from cell where lot_id = p_lot and status = '정상' and current_qr is null order by sheet_no, pos loop
    perform fn_issue_qr(r.cell_id);
    v_n := v_n + 1;
  end loop;
  update slot_history h set valid_to = now()
  from cell c where c.cell_id = h.cell_id and c.lot_id = p_lot and h.valid_to is null;   -- 불량 셀도 하차
  update carrier set status = '세척 대기', updated_at = now() where carrier_id = any(v_carriers);
  update lot set status = '필름포장' where lot_id = p_lot;
  return v_n;
end $$;

-- 포장·출하
create or replace function fn_ship_lot(p_lot text)
returns integer language plpgsql as $$
declare v_n int;
begin
  update cell set status = '출하', current_process = '포장·출하' where lot_id = p_lot and status = '정상' and current_qr is not null;
  get diagnostics v_n = row_count;
  update lot set status = '완료' where lot_id = p_lot;
  return v_n;
end $$;

-- 지그 세척 완료 → 검사 대기
create or replace function fn_clean_carrier(p_carrier text)
returns text language plpgsql as $$
begin
  update carrier set status = '검사 대기', last_cleaned_at = now(), updated_at = now()
  where carrier_id = p_carrier and status = '세척 대기';
  if not found then return '세척 대기 상태가 아니다'; end if;
  return '검사 대기';
end $$;

-- 지그 틀어짐 검사 (OpenCV 측정값을 받는다) → 사용 가능 / 사용 금지
create or replace function fn_inspect_carrier(p_carrier text, p_skew numeric, p_limit numeric default 1.00)
returns text language plpgsql as $$
declare v_result text := case when p_skew <= p_limit then '합격' else '불합격' end;
begin
  insert into jig_inspection(carrier_id, skew_mm, limit_mm, result) values (p_carrier, p_skew, p_limit, v_result);
  update carrier set status = case when v_result = '합격' then '사용 가능' else '사용 금지' end, updated_at = now()
  where carrier_id = p_carrier;
  if v_result = '불합격' then
    insert into alarm(grade, source_module, carrier_id, message)
    values ('중', '지그 관리', p_carrier, p_carrier || ' 틀어짐 ' || p_skew || 'mm · 기준 초과 · 사용 금지');
  end if;
  return v_result;
end $$;

-- ---------------------------------------------------------------
-- 3. 관제·분석 뷰
-- ---------------------------------------------------------------

-- 지그 전체 현황
create or replace view v_jig_fleet with (security_invoker = true) as
select status, count(*)::int as jigs,
       round(avg(use_count))::int as avg_use,
       count(*) filter (where use_count >= 150)::int as worn
from carrier group by status;

-- 사용 중 지그가 지금 어느 공정에 있나
create or replace view v_jig_location with (security_invoker = true) as
select l.status as process, count(distinct h.carrier_id)::int as jigs, count(distinct l.lot_id)::int as lots
from slot_history h join cell c using (cell_id) join lot l using (lot_id)
where h.valid_to is null group by l.status;

-- 지그 사용 횟수 구간별 파손률 (1,000셀당)
create or replace view v_jig_life_break with (security_invoker = true) as
with seat as (
  select h.carrier_id, count(*) as cells from slot_history h group by h.carrier_id
), brk as (
  select carrier_id, count(*) as breaks from break_log group by carrier_id
)
select case when c.use_count < 50 then '0~49' when c.use_count < 100 then '50~99'
            when c.use_count < 150 then '100~149' else '150+' end as use_band,
       count(*)::int as jigs,
       coalesce(sum(s.cells),0)::int as cells,
       coalesce(sum(b.breaks),0)::int as breaks,
       round(1000.0 * coalesce(sum(b.breaks),0) / nullif(sum(s.cells),0), 2) as breaks_per_1k
from carrier c left join seat s using (carrier_id) left join brk b using (carrier_id)
group by 1 order by min(c.use_count);

-- 열처리 호기 × 순차별 외관 불량률
create or replace view v_defect_by_furnace_seq with (security_invoker = true) as
select h.equipment_id as furnace, h.seq,
       count(*)::int as cells,
       count(*) filter (where c.status = '불량')::int as defects,
       round(100.0 * count(*) filter (where c.status = '불량') / nullif(count(*),0), 2) as defect_pct
from cell c join heat_run h on h.heat_run_id = c.heat_run_id
where c.status <> '파손'
group by 1, 2 order by 1, 2;

-- 일별 실적
create or replace view v_daily_output with (security_invoker = true) as
select h.run_date as day,
       count(distinct h.lot_id)::int as lots,
       count(c.*)::int as input_cells,
       count(*) filter (where c.status = '출하')::int as shipped,
       count(*) filter (where c.status = '불량')::int as defects,
       count(*) filter (where c.status = '파손')::int as breaks,
       count(*) filter (where c.status = '폐기')::int as scrapped,
       round(100.0 * count(*) filter (where c.status = '출하') / nullif(count(c.*),0), 2) as yield_pct
from heat_run h join cell c on c.heat_run_id = h.heat_run_id
group by 1 order by 1;

-- 설비 정지 손실 (정지 → 가동 구간)
create or replace view v_stop_loss with (security_invoker = true) as
with s as (
  select e.equipment_id, e.occurred_at as stop_at,
         (select min(e2.occurred_at) from equipment_event e2
           where e2.equipment_id = e.equipment_id and e2.to_status = '가동' and e2.occurred_at > e.occurred_at) as run_at
  from equipment_event e where e.to_status = '정지'
)
select s.equipment_id, s.stop_at, s.run_at,
       case when extract(hour from s.stop_at at time zone 'Asia/Seoul') between 8 and 19 then '주간' else '야간' end as shift,
       round(extract(epoch from (coalesce(s.run_at, now()) - s.stop_at)) / 60.0, 1) as stop_minutes,
       round(extract(epoch from (coalesce(s.run_at, now()) - s.stop_at)) / 3600.0 * coalesce(eq.std_cells_per_hour, 0))::int as lost_cells
from s join equipment eq using (equipment_id);

-- 관제 화면 읽기 권한 (003과 같은 방식)
do $$
declare t text;
begin
  foreach t in array array['jig_inspection','inspection','qr_history','rework','equipment_event','alarm_call','defect_code']
  loop
    execute format('grant select on public.%I to anon', t);
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_jig_fleet, v_jig_location, v_jig_life_break, v_defect_by_furnace_seq, v_daily_output, v_stop_loss, v_alarm_response to anon;
alter view v_alarm_response set (security_invoker = true);
