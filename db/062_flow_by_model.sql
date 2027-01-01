-- =========================================================
-- 062. 모델별 계획대로 끊기지 않게 투입 + 라인 사양 · 리드타임
--   · 지금까지는 세 호기에 한꺼번에 넣어서 가공이 하루 3번만 돌고 원장 재고가 0이었다
--   · 모델마다 투입 간격 = 24시간 ÷ 하루 박스 수 (A100 6박스 → 4시간, B200 3박스 → 8시간) 로 나눠 넣는다
--   · 원장은 하루 먼저 입고해 창고에 쌓아 두고, 계획 시각이 되면 LOT을 하나씩 가공에 넣는다
--   · 계획을 줄이면 안 쓴 원장은 창고에 남았다가 다음 자리에 쓴다
--   · 설비별 작업시간, 멈추지 않을 때의 리드타임, 실제 리드타임을 모델별로 조회
--   · 오래 쉰 AMR이 충전하지 않고 멈춰 있던 것 고침
-- =========================================================

-- 1. 투입 자리 시각 ----------------------------------------------------------------------------
create or replace function fn_plan_seat_at(p_day date, p_seq int, p_furnace text) returns timestamptz language sql stable as $$
  with f as (select m.model_id, m.equipment_id, row_number() over (partition by m.model_id order by m.equipment_id) as k, count(*) over (partition by m.model_id) as n,
                    dense_rank() over (order by m.model_id) as g
             from model_equipment m join equipment e using (equipment_id) where e.process = '열처리')
  select (p_day::timestamp at time zone 'Asia/Seoul') + (g - 1) * interval '2 hours' + ((p_seq - 1) * n + k - 1) * (interval '24 hours' / (3 * n))
         + (abs(hashtext(p_day::text || p_seq || p_furnace)) % 15) * interval '1 minute'
  from f where equipment_id = p_furnace
$$;
comment on function fn_plan_seat_at is '모델마다 24시간 ÷ 하루 박스 수 간격으로 로에 넣는 시각. 가공은 그 5시간 전부터';

-- 2. 가상 공장: 하루 먼저 입고, 계획 시각에 하나씩 투입 --------------------------------------------
create or replace function fn_box_waiting(p_box text) returns boolean language sql stable as $$          -- 창고에 그대로 있는 원장 박스인가
  select exists (select 1 from lot where box_id = p_box) and not exists (select 1 from lot l where l.box_id = p_box and (l.status <> '가공' or exists (select 1 from process_history h where h.lot_id = l.lot_id)))
$$;
create or replace function fn_sim_receive(p_model text, p_order text, p_start timestamptz) returns text language plpgsql as $$
declare v_box text;
begin
  select r.box_id into v_box from raw_box r                                                            -- 계획이 줄어 남은 원장을 먼저 쓴다
  where r.model_id = p_model and fn_box_waiting(r.box_id) and not exists (select 1 from sim_slot x where x.lot_id = r.box_id)
    and not exists (select 1 from makeup k where k.new_lot_id = r.box_id) and r.received_at < now() - interval '1 hour' order by r.received_at limit 1;
  if v_box is not null then
    update raw_box set order_no = p_order where box_id = v_box; update lot set order_no = p_order where box_id = v_box;
    return v_box;
  end if;
  v_box := fn_receive_lot(p_model, p_order);
  update lot set created_at = least(now(), p_start - interval '29 hours') where box_id = v_box;
  return v_box;
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_sim_tick()', '        v_start := d + time ''01:00'' + (s - 1) * interval ''8 hours''' || chr(10) || '                   + ((abs(hashtext(d::text || s || f)) % 50) * interval ''1 minute'');',
                      '        v_start := fn_plan_seat_at(d, s, ''HT-0'' || f);                     -- 모델별 간격 (062)', 'fn_plan_seat_at'],
    ['fn_sim_tick()', 'start_at - interval ''5 hours'' <= now() and fn_plan_slot_ok', 'start_at - interval ''29 hours'' <= now() and fn_plan_slot_ok', 'interval ''29 hours'' <= now()'],
    ['fn_sim_tick()', '      v_lot := fn_receive_lot(v_model, v_order);' || chr(10) || '      update lot set created_at = sl.start_at - interval ''5 hours'' where box_id = v_lot;',
                      '      v_lot := fn_sim_receive(v_model, v_order, sl.start_at);                -- 하루 먼저 입고 → 원장 재고', 'fn_sim_receive'],
    ['fn_sim_tick()', '원장 입고: 가공 2시간 전 (가공 대기로 쌓임)', '원장 입고: 가공 하루 전 (원장 재고로 쌓임)', '가공 하루 전'],
    ['fn_sim_flow()', 'case l.status when ''열처리'' then x.start_at ', 'case l.status when ''가공'' then x.start_at - interval ''5 hours'' + (coalesce(l.jig_no, 1) - 1) * interval ''48 minutes'' when ''열처리'' then x.start_at ', 'interval ''48 minutes'''],
    ['fn_plan_set(date,text,int,text,text,text)', 'select count(*), count(lot_id), count(*) filter (where lot_id is null and start_at - interval ''5 hours'' > now()) into',
                      'select count(*), count(*) filter (where lot_id is not null and not fn_box_waiting(lot_id)), count(*) filter (where (lot_id is null or fn_box_waiting(lot_id)) and start_at - interval ''5 hours'' > now()) into', 'fn_box_waiting'],
    ['fn_plan_set(date,text,int,text,text,text)', '  perform fn_plan_build(p_date);', '  update sim_slot x set lot_id = null where x.day = p_date and x.lot_id is not null and fn_box_waiting(x.lot_id) and not fn_plan_slot_ok(x.day, x.seq, x.furnace);      -- 안 쓰는 원장은 창고에 남긴다' || chr(10) || '  perform fn_plan_build(p_date);', '창고에 남긴다'],
    -- 오래 쉰 AMR: 저장된 배터리만 보고 충전하지 않아서, 공장이 하루 넘게 꺼졌다 켜지면 세 대 모두 멈춰 있던 것
    ['fn_amr_settle(timestamptz)', '  for i in 1..4 loop ', '  update amr_unit set battery = fn_amr_pct(amr_no, p_at), as_of = p_at where state = ''대기'' and as_of < p_at and battery >= fn_amr_rule(''top'') and fn_amr_pct(amr_no, p_at) < fn_amr_rule(''top'');      -- 쉬는 동안 줄어든 만큼' || chr(10) || '  for i in 1..4 loop ', '쉬는 동안 줄어든 만큼'],
    -- 다음 공정은 박스가 다 끝나길 기다리지 않고 첫 LOT이 오면 시작한다
    ['fn_plan_build(date)', 'select s.no, s.model_id, s.kind, s.end_at from prod_plan_slot s', 'select s.no, s.model_id, s.kind, s.end_at, case when s.process = ''열처리'' then s.end_at else s.start_at + (s.end_at - s.start_at) / 5 end as first_at from prod_plan_slot s', 'first_at'],
    ['fn_plan_build(date)', 'v_s := greatest(r.end_at, e.free_at); v_e := v_s + v_min * interval ''1 minute'';', 'v_s := greatest(r.first_at, e.free_at); v_e := greatest(v_s + v_min * interval ''1 minute'', r.end_at + v_min / 5.0 * interval ''1 minute'');', 'greatest(r.first_at']
  ] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '062: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 투입한 박스 = 가공에 들어간 박스 (창고에 있는 원장은 세지 않는다)
do $$ declare src text; begin
  src := pg_get_viewdef('v_plan_day'::regclass, true);
  if position('fn_box_waiting' in src) = 0 then
    if position('SELECT count(s.lot_id) AS count' in src) = 0 then raise exception '062: v_plan_day 에서 고칠 자리를 찾지 못했습니다'; end if;
    execute 'create or replace view v_plan_day with (security_invoker = true) as ' || replace(src, 'SELECT count(s.lot_id) AS count', 'SELECT count(*) FILTER (WHERE s.lot_id IS NOT NULL AND NOT fn_box_waiting(s.lot_id)) AS count');
  end if;
end $$;

-- 시간당 목표: 박스 단위로 뭉치지 않게 LOT(지그) 5개로 나눈다. 합계와 생산일은 그대로
create or replace view v_plan_piece with (security_invoker = true) as
select s.plan_date, s.no, s.process, s.model_id, k, s.cells / 5.0 as cells, s.end_at,
       greatest(case when s.process = '열처리' then s.end_at else s.start_at + (s.end_at - s.start_at) * k / 5 end,
                (fn_prod_day(s.end_at) + time '08:00') at time zone 'Asia/Seoul') as at
from prod_plan_slot s cross join generate_series(1, 5) k;
create or replace view v_plan_hourly with (security_invoker = true) as
select day, h, process, model_id, round(sum(target))::int as target, sum(actual)::int as actual
from (select fn_prod_day(p.end_at) as day, floor(extract(epoch from (p.at at time zone 'Asia/Seoul') - (fn_prod_day(p.end_at) + time '08:00')) / 3600)::int as h, p.process, p.model_id, p.cells as target, 0 as actual from v_plan_piece p
      union all
      select fn_prod_day(d.ended_at), floor(extract(epoch from (d.ended_at at time zone 'Asia/Seoul') - (fn_prod_day(d.ended_at) + time '08:00')) / 3600)::int, d.process, d.model_id, 0, d.out_qty
      from v_work_done d where d.process <> '세정') x group by day, h, process, model_id;
create or replace view v_plan_today with (security_invoker = true) as
select process, model_id, count(*) filter (where k = 5)::int as plan_lots, round(sum(t))::int as plan_cells, coalesce(round(sum(t) filter (where at <= now())), 0)::int as target_now, sum(a)::int as actual
from (select p.process, p.model_id, p.at, p.cells as t, 0 as a, p.k from v_plan_piece p where fn_prod_day(p.end_at) = fn_prod_day(now())
      union all
      select d.process, d.model_id, d.ended_at, 0, d.out_qty, 0 from v_work_done d
      where d.process <> '세정' and d.ended_at >= (fn_prod_day(now()) + time '08:00') at time zone 'Asia/Seoul') x group by process, model_id;

-- 아직 안 넣은 자리는 새 시각으로 옮기고 계획을 다시 만든다
do $$ declare d date; begin
  perform set_config('timezone', 'Asia/Seoul', true);
  update sim_slot set start_at = fn_plan_seat_at(day, seq, furnace) where lot_id is null and seq <= 3 and start_at - interval '5 hours' > now() and fn_plan_seat_at(day, seq, furnace) - interval '5 hours' > now();
  for d in select distinct day from sim_slot where day >= fn_prod_day(now()) and day <= fn_plan_until() order by 1 loop
    if exists (select 1 from prod_plan where plan_date = d and lots > 0) then perform fn_plan_build(d); end if;
  end loop;
end $$;

-- 3. 라인 사양: 모델이 지나가는 공정마다 설비, 작업시간, 하루 능력, 계획 대비 부하 --------------------
create or replace view v_line_spec with (security_invoker = true) as
with o(ord, process) as (values (1, '가공'), (2, '열처리'), (3, '외관검사'), (4, '필름포장'), (5, '포장검사'), (6, '포장·출하')),
eq as (select e.equipment_id, e.name, e.process, m.model_id as only_model from equipment e left join model_equipment m using (equipment_id) where e.active),
pl as (select model_id, lots from (select model_id, lots, row_number() over (partition by model_id order by plan_date desc) rn from prod_plan where plan_date <= fn_prod_day(now())) z where rn = 1),
mc as (select o.ord, o.process, m.model_id, count(e.*)::int as machines, bool_or(e.only_model is null) as shared, string_agg(e.name, ', ' order by e.equipment_id) as equipments
       from o cross join model m join eq e on e.process = o.process and (e.only_model is null or e.only_model = m.model_id) group by 1, 2, 3),
c as (select mc.*, s.std_min, s.jc_min, fn_work_std(mc.process, 100) as lot_min, case when mc.process = '열처리' then 5 else 1 end as load_lots, coalesce(pl.lots, 0) * 5 as plan_lots,
             (select coalesce(sum(x.lots), 0) * 5 from pl x) as all_lots
      from mc join process_std s using (process) left join pl using (model_id))
select ord, process, model_id, machines, shared, equipments, round(lot_min, 1) as lot_min, case when shared then jc_min else 0 end as jc_min,
       floor(machines * 1440 / lot_min * load_lots)::int as cap_lots, plan_lots,
       round(100.0 * (case when shared then all_lots else plan_lots end) * lot_min / load_lots / (machines * 1440), 1) as load_pct
from c;
comment on view v_line_spec is '모델별 공정 설비와 작업시간. lot_min = LOT 1개(100셀), 열처리는 회차 1번(LOT 5개까지)';

create or replace view v_line_equipment with (security_invoker = true) as
select o.ord, e.process, e.equipment_id, e.name, e.status, e.active, e.spare, e.models, e.kind, round(fn_work_std(e.process, 100), 1) as lot_min, case when e.models is null then e.jc_min else 0 end as jc_min,
       floor(1440 / fn_work_std(e.process, 100) * case when e.process = '열처리' then 5 else 1 end)::int as cap_lots
from v_equipment e join (values (1, '가공'), (2, '열처리'), (3, '외관검사'), (4, '필름포장'), (5, '포장검사'), (6, '포장·출하')) o(ord, process) using (process)
where e.active or e.spare;

-- 멈추지 않고 갔을 때: LOT 1개는 공정 시간의 합, 박스(LOT 5개)는 LOT이 줄지어 흐를 때
create or replace function fn_lead_ideal(p_model text, p_lots int) returns int language plpgsql stable as $$
declare p record; v_free numeric[]; v_in numeric[] := array_fill(0::numeric, array[p_lots]); v_out numeric[]; i int; j int; b int;
begin
  for p in select process, machines, lot_min from v_line_spec where model_id = p_model order by ord loop
    if p.process = '열처리' then
      v_out := array_fill((select max(x) from unnest(v_in) x) + p.lot_min, array[p_lots]);           -- 박스가 다 모이면 한 번에
    else
      v_free := array_fill(0::numeric, array[p.machines]); v_out := v_in;
      for i in 1..p_lots loop
        b := 1; for j in 2..p.machines loop if v_free[j] < v_free[b] then b := j; end if; end loop;
        v_out[i] := greatest(v_in[i], v_free[b]) + p.lot_min; v_free[b] := v_out[i];
      end loop;
    end if;
    v_in := v_out;
  end loop;
  return ceil((select max(x) from unnest(v_in) x));
end $$;

-- 실제: 최근 7일에 출하까지 끝난 LOT (가공 시작 → 포장·출하 종료)
create or replace view v_lead_lot with (security_invoker = true) as
select l.lot_id, l.box_id, l.model_id, h.started_at, h.ended_at, round(extract(epoch from h.ended_at - h.started_at) / 60)::int as lead_min, round(h.work_min)::int as work_min
from lot l join lateral (select min(p.started_at) as started_at, max(p.ended_at) filter (where p.process = '포장·출하') as ended_at, sum(extract(epoch from p.ended_at - p.started_at) / 60) as work_min, bool_and(p.ended_at is not null) as done
                         from process_history p where p.lot_id = l.lot_id) h on h.done and h.ended_at is not null
where l.lot_type = '정규' and l.status = '완료' and l.jig_no is not null and h.ended_at > now() - interval '30 days';
create or replace view v_lead_process with (security_invoker = true) as
with p as (select h.lot_id, h.process, h.started_at, h.ended_at, lag(h.ended_at) over (partition by h.lot_id order by h.started_at) as prev_end from process_history h
           where h.lot_id in (select lot_id from v_lead_lot where ended_at > now() - interval '7 days'))
select l.model_id, p.process, count(*)::int as lots, round(avg(extract(epoch from p.ended_at - p.started_at) / 60))::int as work_min, round(avg(greatest(0, extract(epoch from p.started_at - p.prev_end) / 60)))::int as wait_min
from p join lot l using (lot_id) where p.process <> '세정' group by 1, 2;
create or replace view v_lead_time with (security_invoker = true) as
select m.model_id, fn_lead_ideal(m.model_id, 1) as ideal_lot, fn_lead_ideal(m.model_id, 5) as ideal_box, a.lots, a.avg_min, a.min_min, a.max_min, a.work_min
from model m left join lateral (select count(*)::int as lots, round(avg(lead_min))::int as avg_min, min(lead_min) as min_min, max(lead_min) as max_min, round(avg(work_min))::int as work_min
                                from v_lead_lot l where l.model_id = m.model_id and l.ended_at > now() - interval '7 days') a on true;

-- 4. 모델별 집계 (조회 화면에서 제품을 골라 본다) ------------------------------------------------
create or replace view v_daily_model with (security_invoker = true) as
select h.run_date as day, l.model_id, count(distinct h.lot_id)::int as lots, sum(a.cells)::int as input_cells, sum(a.shipped)::int as shipped, sum(a.defects)::int as defects, sum(a.breaks)::int as breaks,
       sum(a.scrapped)::int as scrapped, round(100.0 * sum(a.shipped) / nullif(sum(a.cells), 0), 2) as yield_pct, sum(a.b_grade)::int as b_grade, sum(a.b_wait)::int as b_wait
from agg_heat_run a join heat_run h using (heat_run_id)
  join lateral (select model_id from heat_run_lot x join lot using (lot_id) where x.heat_run_id = h.heat_run_id limit 1) l on true      -- 한 회차에는 한 모델만 들어간다
group by 1, 2;
create or replace view v_yield_model with (security_invoker = true) as
with c as (select max(p.ended_at)::date as day, p.lot_id, l.model_id, max(l.sheet_count) * 10 as in_cells, coalesce(max(p.out_qty) filter (where p.process = '외관검사'), 0) as ok
           from process_history p join lot l using (lot_id) where l.lot_type = '정규' and p.process in ('가공', '열처리', '외관검사') and p.ended_at is not null
           group by 2, 3 having bool_or(p.process = '외관검사') or bool_or(p.out_qty = 0)),
bad as (select c.lot_id, count(distinct i.cell_id)::int as n from inspection i join cell c using (cell_id) where i.process = '포장검사' and i.result = '불량' group by 1),
f as (select max(p.ended_at)::date as day, p.lot_id, l.model_id, max(p.in_qty) filter (where p.process = '필름포장') as in_cells,
             coalesce(max(p.out_qty + p.bgrade_qty) filter (where p.process = '포장검사' and p.out_qty > 0), 0) as passed
      from process_history p join lot l using (lot_id) where l.lot_type = '정규' and p.process in ('필름포장', '포장검사') and p.ended_at is not null
      group by 2, 3 having bool_or(p.process = '포장검사') or bool_or(p.out_qty = 0)),
a as (select day, model_id, sum(in_cells)::int as in_cells, sum(ok)::int as ok from c group by 1, 2),
b as (select f.day, f.model_id, sum(f.in_cells)::int as in_cells, sum(case when f.passed = 0 then 0 else f.in_cells - coalesce(bad.n, 0) end)::int as ok from f left join bad using (lot_id) group by 1, 2)
select day, model_id, a.in_cells as cell_in, a.ok as cell_ok, round(100.0 * a.ok / nullif(a.in_cells, 0), 2) as cell_yield,
       b.in_cells as pack_in, b.ok as pack_ok, round(100.0 * b.ok / nullif(b.in_cells, 0), 2) as pack_yield
from a full join b using (day, model_id);
create or replace view v_defect_kind with (security_invoker = true) as
select (i.inspected_at at time zone 'Asia/Seoul')::date as day, l.model_id, i.process, i.defect_code, count(*)::int as n
from inspection i join cell c using (cell_id) join lot l on l.lot_id = c.lot_id where i.defect_code is not null group by 1, 2, 3, 4;

grant select on v_plan_day, v_plan_piece, v_plan_hourly, v_plan_today, v_line_spec, v_line_equipment, v_lead_lot, v_lead_process, v_lead_time, v_daily_model, v_yield_model, v_defect_kind to anon;
