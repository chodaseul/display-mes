-- =====================================================================
-- Display MES · 019 · 공정마다 설비 3대 (1 · 2 · 3라인)
--   가공 · 외관검사 · 필름포장 · 포장검사 · 포장·출하 를 열처리처럼 3대로 늘린다
--   가상 공장은 열처리 n호기에 들어간 LOT 을 나머지 공정도 n호기로 흘린다 (라인 단위)
--   지난 작업 실적의 설비도 같은 규칙으로 맞춘다
-- 다시 실행해도 안전하다.
-- =====================================================================

-- 1. 설비 추가 (기존 01 호기 이름도 "n호기"로 통일)
update equipment set name = '외관검사기 1호기' where equipment_id = 'VI-01';
update equipment set name = '필름포장기 1호기' where equipment_id = 'FP-01';
update equipment set name = '포장검사기 1호기' where equipment_id = 'PI-01';
update equipment set name = '포장·출하대 1호기' where equipment_id = 'PK-01';
insert into equipment(equipment_id, name, process, status, std_cells_per_hour)
select left(e.equipment_id, length(e.equipment_id) - 1) || n,
       replace(e.name, '1호기', n || '호기'), e.process, '가동', e.std_cells_per_hour
from equipment e cross join (values ('2'), ('3')) v(n)
where e.equipment_id in ('CUT-01', 'VI-01', 'FP-01', 'PI-01', 'PK-01')
on conflict (equipment_id) do nothing;

-- 2. 가상 공장: 열처리 호기 번호 = 라인 번호
do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_advance(date,int,text,text,timestamptz)'::regprocedure);
  if position('v_eq := coalesce(st.eq_fixed, p_furnace);' in src) > 0 then
    execute replace(src, 'v_eq := coalesce(st.eq_fixed, p_furnace);',
      'v_eq := case when st.eq_fixed is null then p_furnace else left(st.eq_fixed, length(st.eq_fixed) - 1) || right(p_furnace, 1) end;');
  end if;

  src := pg_get_functiondef('fn_sim_process_history(date)'::regprocedure);
  if position('''CUT-01'',' in src) > 0 then
    src := replace(src, '''CUT-01'',', '''CUT-0'' || right(lots.furnace, 1),');
    src := replace(src, '''VI-01'',',  '''VI-0''  || right(lots.furnace, 1),');
    src := replace(src, '''FP-01'',',  '''FP-0''  || right(lots.furnace, 1),');
    src := replace(src, '''PI-01'',',  '''PI-0''  || right(lots.furnace, 1),');
    src := replace(src, '''PK-01'',',  '''PK-0''  || right(lots.furnace, 1),');
    execute src;
  end if;
end $$;

-- 3. 지난 작업 실적도 라인 번호로 (열처리 호기 기준)
update process_history p
set equipment_id = left(p.equipment_id, length(p.equipment_id) - 1) || right(h.equipment_id, 1)
from heat_run h
where h.lot_id = p.lot_id
  and p.equipment_id in ('CUT-01', 'VI-01', 'FP-01', 'PI-01', 'PK-01')
  and right(h.equipment_id, 1) <> '1';

-- 4. 지그 한 개씩: 지금 위치 · 이 상태가 된 때 · 마지막 사용 · 최근 틀어짐 (관제 화면 지그 순환 → 상태별 목록)
create index if not exists ix_slot_carrier_time on slot_history(carrier_id, valid_from desc);
create index if not exists ix_jig_insp_carrier on jig_inspection(carrier_id, inspected_at desc);

create or replace view v_jig_status with (security_invoker = true) as
select c.carrier_id, c.status, c.use_count,
       case when c.status = '사용 금지' then coalesce(ji.inspected_at, c.updated_at) else c.updated_at end as status_since,
       case c.status
         when '사용 중'   then '라인 위 · ' || coalesce(l.status, '') || coalesce(' (' || cur.equipment_id || ')', '')
         when '세척 대기' then '세척 대기존'
         when '세척 중'   then '세정기 (CL-01)'
         when '검사 대기' then '치수(틀어짐) 검사 대기존'
         when '사용 가능' then '투입 대기 랙'
         when '사용 금지' then '격리 랙 (수리 · 폐기 대기)'
       end as location,
       lu.lot_id as last_lot, lu.used_at as last_used_at, h.equipment_id as last_furnace,
       ji.skew_mm, ji.limit_mm, ji.result as last_result, ji.inspected_at as last_inspected_at
from carrier c
left join lateral (select x.lot_id, s.valid_from as used_at
                   from slot_history s join cell x using (cell_id)
                   where s.carrier_id = c.carrier_id order by s.valid_from desc limit 1) lu on true
left join lot l on l.lot_id = lu.lot_id
left join lateral (select equipment_id from heat_run where lot_id = lu.lot_id limit 1) h on true
left join lateral (select equipment_id from process_history where lot_id = lu.lot_id and ended_at is null limit 1) cur on c.status = '사용 중'
left join lateral (select skew_mm, limit_mm, result, inspected_at from jig_inspection j
                   where j.carrier_id = c.carrier_id order by inspected_at desc limit 1) ji on true;

grant select on v_jig_status to anon;

-- 5. 지그 상태를 실제 사용 이력에 맞추기 (빈 날짜를 채울 때 상태와 상관없이 돌려쓴 것 정리 · 한 번만)
--    마지막으로 지그에서 내린 시각(필름포장) 기준:
--      라인 위(좌석에 셀 있음) → 사용 중 / 2시간 안 → 세척 대기 / 2~2.5시간 → 세척 중
--      사용 168회 이상 → 세척 후 틀어짐 검사 불합격 → 사용 금지 (격리)
--      나머지 중 가장 최근에 세척 끝난 90개 → 검사 대기 (틀어짐 검사 병목) / 그 외 → 검사 합격 → 사용 가능
do $$
begin
  if exists (select 1 from pg_tables where tablename = 'sim_jig_fixed') then return; end if;
  create table sim_jig_fixed(done_at timestamptz default now());
  insert into sim_jig_fixed default values;

  create temp table j as
  select c.carrier_id, c.use_count,
         (select max(valid_to) from slot_history s where s.carrier_id = c.carrier_id) as off_at,
         exists (select 1 from slot_history s where s.carrier_id = c.carrier_id and s.valid_to is null) as on_line
  from carrier c;

  update carrier c set status = case when j.on_line then '사용 중' else '사용 가능' end from j where j.carrier_id = c.carrier_id;   -- 일단 초기화

  update carrier c set status = '사용 금지', updated_at = j.off_at + interval '2 hours 40 minutes'
  from j where j.carrier_id = c.carrier_id and not j.on_line and j.use_count >= 168 and j.off_at is not null;
  insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
  select j.carrier_id, round(greatest(1.01, 0.20 + j.use_count / 250.0 + random() * 0.30)::numeric, 2), 1.00, '불합격',
         j.off_at + interval '2 hours 40 minutes'
  from j where not j.on_line and j.use_count >= 168 and j.off_at is not null;

  update carrier c set status = '세척 대기', updated_at = j.off_at
  from j where j.carrier_id = c.carrier_id and not j.on_line and j.use_count < 168 and j.off_at > now() - interval '2 hours';
  update carrier c set status = '세척 중', updated_at = j.off_at + interval '2 hours'
  from j where j.carrier_id = c.carrier_id and not j.on_line and j.use_count < 168
    and j.off_at <= now() - interval '2 hours' and j.off_at > now() - interval '2 hours 30 minutes';

  with q as (
    select carrier_id, off_at from j
    where not on_line and use_count < 168 and off_at <= now() - interval '2 hours 30 minutes'
    order by off_at desc limit 90
  )
  update carrier c set status = '검사 대기', updated_at = q.off_at + interval '2 hours 30 minutes', last_cleaned_at = q.off_at + interval '2 hours 30 minutes'
  from q where q.carrier_id = c.carrier_id;

  with ok as (
    select j.carrier_id, j.use_count, coalesce(j.off_at, now() - interval '20 days') as off_at from j
    join carrier c using (carrier_id)
    where not j.on_line and j.use_count < 168 and c.status not in ('검사 대기', '세척 대기', '세척 중')
      and (j.off_at is null or j.off_at <= now() - interval '2 hours 30 minutes')
  ), ins as (
    insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
    select carrier_id, round(least(0.99, 0.20 + use_count / 250.0 + random() * 0.30)::numeric, 2), 1.00, '합격', off_at + interval '3 hours'
    from ok returning carrier_id
  )
  update carrier c set status = '사용 가능', updated_at = ok.off_at + interval '3 hours', last_cleaned_at = ok.off_at + interval '2 hours 30 minutes'
  from ok where ok.carrier_id = c.carrier_id;
end $$;

-- 6. 빈 날짜 채우기(하루치 생성)도 사용 금지 지그는 쓰지 않게
do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_day(date)'::regprocedure);
  if position('from carrier order by carrier_id offset' in src) > 0 then
    src := replace(src, 'from carrier order by carrier_id offset', 'from carrier where status <> ''사용 금지'' order by carrier_id offset');
    src := replace(src, 'select count(*) into n_jigs from carrier;', 'select count(*) into n_jigs from carrier where status <> ''사용 금지'';');
    execute src;
  end if;
end $$;
