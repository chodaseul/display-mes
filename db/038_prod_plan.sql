-- =====================================================================
-- Display MES · 038 · 생산계획과 시간당 목표
--   ① [생산관리]가 매주 금요일 14시에 다음 주(월~일) 계획을 발행한다 (제품별 투입 LOT 수)
--      확정 구간(오늘 · 내일)은 [제조] 반장 승인이 있어야 바꾼다 · 그 뒤는 [생산관리]가 바꾼다 · 사유 필수, 기록이 남는다
--   ② 계획한 투입 시각 + 공정 표준시간으로 LOT마다 공정별 종료 예정 시각을 미리 계산한다
--      → 시간당 목표 = 그 시간에 끝나야 할 LOT의 셀 수 (하루 물량 ÷ 24 가 아니다)
--   ③ 생산일 = 08시 ~ 다음 날 08시 · 시간대별 목표와 실적을 같은 칸에서 비교한다
--   ④ LOT이 자기 예정 시각보다 많이 늦으면 '생산 지연' 알람(중) · 따라잡거나 출하하면 자동 해제
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

create table if not exists prod_plan (
  plan_date date not null, model_id text not null references model(model_id),
  lots int not null check (lots >= 0), set_by text references worker(worker_id), set_at timestamptz not null default now(), note text,
  primary key (plan_date, model_id)
);
create table if not exists prod_plan_log (
  id bigint generated always as identity primary key, plan_date date not null, model_id text not null,
  old_lots int, new_lots int not null, set_by text not null references worker(worker_id), reason text not null check (btrim(reason) <> ''), at timestamptz not null default now()
);
alter table prod_plan_log add column if not exists frozen boolean not null default false;        -- 확정 구간 안에서 바꿨나
alter table prod_plan_log add column if not exists approved_by text references worker(worker_id);
create table if not exists prod_plan_slot (              -- LOT 하나 × 공정 하나 = 언제 끝나야 하나
  plan_date date not null, no int not null, model_id text not null, kind text not null default '계획' check (kind in ('계획', '보충')),
  process text not null, equipment_id text, start_at timestamptz not null, end_at timestamptz not null, cells int not null,
  primary key (plan_date, no, process)
);
alter table prod_plan_slot add column if not exists lot_id text;                                -- 실제로 투입된 LOT
create index if not exists ix_plan_slot_end on prod_plan_slot(end_at);
insert into app_config(key, value) values
  ('plan_lot_cells', '492'),          -- LOT 1개(500셀)에서 나올 양품 목표
  ('plan_frozen_days', '2'),          -- 확정 구간: 오늘 · 내일
  ('plan_late_min', '120')            -- LOT이 예정 시각보다 이만큼 늦으면 지연
on conflict do nothing;

create or replace function fn_prod_day(t timestamptz) returns date language sql stable as $$
  select ((t at time zone 'Asia/Seoul') - interval '8 hours')::date
$$;

-- 1. 투입 자리: 열처리 호기 × 순차 (하루 최대 LOT 수) ----------------------------------------------
create or replace view v_plan_slot_seat with (security_invoker = true) as
select x.day, x.seq, x.furnace, x.lot_id, x.start_at, m.model_id,
       row_number() over (partition by x.day, m.model_id order by x.start_at, x.furnace)::int as rn
from sim_slot x join model_equipment m on m.equipment_id = x.furnace where x.seq <= 3;

create or replace function fn_plan_slot_ok(p_day date, p_seq int, p_furnace text) returns boolean language sql stable as $$   -- 계획 안에 드는 자리인가
  select coalesce((select s.rn <= p.lots from v_plan_slot_seat s join prod_plan p on p.plan_date = s.day and p.model_id = s.model_id
                   where s.day = p_day and s.seq = p_seq and s.furnace = p_furnace), true)
$$;

create or replace function fn_plan_link(p_date date) returns void language sql as $$                   -- 계획 순번 ↔ 실제 LOT
  update prod_plan_slot t set lot_id = x.lot_id
  from (select s.no, v.lot_id from prod_plan_slot s join v_plan_slot_seat v on v.day = s.plan_date and v.furnace = s.equipment_id and v.start_at = s.start_at
        where s.plan_date = p_date and s.process = '열처리' and s.kind = '계획' and v.lot_id is not null
        union all
        select s.no, k.new_lot_id from (select no, row_number() over (order by no) rn from prod_plan_slot where plan_date = p_date and process = '열처리' and kind = '보충') s
        join (select new_lot_id, row_number() over (order by id) rn from makeup where plan_date = p_date and status in ('계획됨', '투입 완료')) k using (rn) where k.new_lot_id is not null) x
  where t.plan_date = p_date and t.no = x.no and t.lot_id is distinct from x.lot_id
$$;

-- 2. 공정별 종료 예정 시각 계산 (설비 대수 · 전용 설비 · 표준시간) -------------------------------------
create or replace function fn_plan_build(p_date date) returns int language plpgsql as $$
declare v_yield int := coalesce(fn_cfg('plan_lot_cells'), '492')::int; v_proc text; v_min int; r record; e record; v_s timestamptz; v_e timestamptz; n int;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  delete from prod_plan_slot where plan_date = p_date;
  -- 가공 · 열처리: 투입 자리의 시각 그대로 (가공은 열처리 1시간 전까지)
  with seat as (
    select s.model_id, s.furnace, s.start_at, '계획' as kind from v_plan_slot_seat s join prod_plan p on p.plan_date = s.day and p.model_id = s.model_id
    where s.day = p_date and s.rn <= p.lots
    union all
    select k.model_id, (select min(m.equipment_id) from model_equipment m join equipment q using (equipment_id) where m.model_id = k.model_id and q.process = '열처리'),
           k.plan_date + time '07:00', '보충' from makeup k where k.plan_date = p_date and k.status in ('계획됨', '투입 완료')
  ), num as (select seat.*, row_number() over (order by start_at, furnace)::int as no from seat)
  insert into prod_plan_slot(plan_date, no, model_id, kind, process, equipment_id, start_at, end_at, cells)
  select p_date, no, model_id, kind, '가공', null, start_at - interval '5 hours', start_at - interval '1 hour', 500 from num
  union all
  select p_date, no, model_id, kind, '열처리', furnace, start_at, start_at + (select std_min from process_std where process = '열처리') * interval '1 minute', 500 from num;
  -- 그 뒤 공정: 먼저 온 LOT부터, 비는 설비에
  foreach v_proc in array array['외관검사', '필름포장', '포장검사', '포장·출하'] loop
    select std_min into v_min from process_std where process = v_proc;
    for r in select s.no, s.model_id, s.kind, s.end_at from prod_plan_slot s
             where s.plan_date = p_date and s.process = case v_proc when '외관검사' then '열처리' when '필름포장' then '외관검사' when '포장검사' then '필름포장' else '포장검사' end
             order by s.end_at, s.no loop
      select q.equipment_id, (select max(x.end_at) from prod_plan_slot x where x.equipment_id = q.equipment_id and x.plan_date between p_date - 1 and p_date) as free_at into e
      from v_equipment q
      where q.process = v_proc and q.active and not q.spare
        and (not exists (select 1 from model_equipment m where m.equipment_id = q.equipment_id)
             or exists (select 1 from model_equipment m where m.equipment_id = q.equipment_id and m.model_id = r.model_id))
      order by 2 nulls first, 1 limit 1;
      v_s := greatest(r.end_at, e.free_at); v_e := v_s + v_min * interval '1 minute';
      if v_proc = '포장·출하' then v_e := least(v_e, p_date + 1 + time '07:59'); v_s := least(v_s, v_e); end if;     -- 그 생산일 안에 출하하는 것이 계획
      insert into prod_plan_slot(plan_date, no, model_id, kind, process, equipment_id, start_at, end_at, cells) values (p_date, r.no, r.model_id, r.kind, v_proc, e.equipment_id, v_s, v_e, v_yield);
    end loop;
  end loop;
  perform fn_plan_link(p_date);
  select count(distinct no) into n from prod_plan_slot where plan_date = p_date;
  return n;
end $$;

-- 3. 계획 세우기 · 바꾸기 ([생산관리]) ----------------------------------------------------------
create or replace function fn_plan_late_min() returns int language sql stable security definer set search_path = public as $$   -- 설정 표(app_config)는 공개하지 않고 숫자만 준다
  select coalesce((select value from app_config where key = 'plan_late_min'), '120')::int
$$;
create or replace function fn_plan_frozen(p_date date) returns boolean language sql stable security definer set search_path = public as $$       -- 확정 구간인가
  select p_date < fn_prod_day(now()) + coalesce((select value from app_config where key = 'plan_frozen_days'), '2')::int
$$;
create or replace function fn_plan_until() returns date language sql stable as $$                       -- 발행된 마지막 날: 금요일 14시부터 다음 주 일요일
  select date_trunc('week', now() at time zone 'Asia/Seoul')::date + 6
         + case when now() at time zone 'Asia/Seoul' >= date_trunc('week', now() at time zone 'Asia/Seoul') + interval '4 days 14 hours' then 7 else 0 end
$$;
drop function if exists fn_plan_set(date, text, int, text, text);
create or replace function fn_plan_set(p_date date, p_model text, p_lots int, p_worker text, p_reason text, p_approver text default null) returns text language plpgsql as $$
declare v_old int; v_in int; v_left int; v_cap int; v_frozen boolean := fn_plan_frozen(p_date);
begin
  perform fn_need_dept(p_worker, array['생산관리'], '생산계획 변경');
  if coalesce(btrim(p_reason), '') = '' then raise exception '계획을 바꾸는 사유를 적으세요'; end if;
  if p_date < fn_prod_day(now()) then raise exception '지난 날짜의 계획은 바꿀 수 없습니다'; end if;
  select count(*), count(lot_id), count(*) filter (where lot_id is null and start_at - interval '5 hours' > now()) into v_cap, v_in, v_left
  from v_plan_slot_seat where day = p_date and model_id = p_model;
  if v_cap = 0 or p_date > fn_plan_until() then raise exception '% 계획은 아직 발행 전입니다 (매주 금요일 14시에 다음 주 계획 발행)', p_date; end if;
  if p_lots > v_cap then raise exception '% 하루 최대 % LOT입니다 (전용 열처리기 × 3순차)', p_model, v_cap; end if;
  if p_lots < v_in then raise exception '이미 % LOT을 투입했습니다 · 그보다 적게 바꿀 수 없습니다', v_in; end if;
  if p_lots > v_in + v_left then raise exception '남은 투입 자리가 %개입니다 · 최대 % LOT까지 가능합니다', v_left, v_in + v_left; end if;
  select lots into v_old from prod_plan where plan_date = p_date and model_id = p_model for update;
  if v_old = p_lots then raise exception '지금 계획과 같습니다 (% LOT)', p_lots; end if;
  if v_frozen then
    if nullif(btrim(p_approver), '') is null then raise exception '확정 구간(오늘 · 내일)입니다 · [제조] 반장 승인이 있어야 바꿀 수 있습니다'; end if;
    perform fn_need_dept(p_approver, array['제조'], '확정 구간 변경 승인');
    if (select role from worker where worker_id = p_approver) <> '반장' then raise exception '확정 구간 변경은 [제조] 반장이 승인합니다'; end if;
  end if;
  insert into prod_plan(plan_date, model_id, lots, set_by, note) values (p_date, p_model, p_lots, p_worker, btrim(p_reason))
  on conflict (plan_date, model_id) do update set lots = excluded.lots, set_by = excluded.set_by, set_at = now(), note = excluded.note;
  insert into prod_plan_log(plan_date, model_id, old_lots, new_lots, set_by, reason, frozen, approved_by)
  values (p_date, p_model, v_old, p_lots, p_worker, btrim(p_reason), v_frozen, case when v_frozen then p_approver end);
  perform fn_plan_build(p_date);
  return format('%s %s 계획 %s → %s LOT%s', p_date, p_model, coalesce(v_old::text, '-'), p_lots, case when v_frozen then ' (확정 구간 · 반장 승인)' else '' end);
end $$;

-- 4. 주간 계획 발행: 발행된 주의 날짜마다 기본 계획(자리 전부), 보충 투입이 잡히면 다시 계산 -------------------------
create or replace function fn_plan_daily(p_from date default current_date - 1) returns int language plpgsql as $$
declare d date; n int := 0; v_new int;
begin
  for d in select distinct day from sim_slot where day between p_from and fn_plan_until() order by 1 loop
    insert into prod_plan(plan_date, model_id, lots, set_by, note)
    select d, model_id, count(*), 'W-301', '주간 계획 (' || to_char(date_trunc('week', d), 'MM/DD') || ' 주)' from v_plan_slot_seat where day = d group by model_id on conflict do nothing;
    get diagnostics v_new = row_count;
    if v_new > 0 or not exists (select 1 from prod_plan_slot where plan_date = d)
       or (d >= fn_prod_day(now()) and (select count(*) from makeup where plan_date = d and status in ('계획됨', '투입 완료'))
           <> (select count(distinct no) from prod_plan_slot where plan_date = d and kind = '보충')) then
      if exists (select 1 from prod_plan where plan_date = d and lots > 0) then perform fn_plan_build(d); n := n + 1; end if;
    elsif d >= fn_prod_day(now()) - 1 then perform fn_plan_link(d);
    end if;
  end loop;
  return n;
end $$;

-- 5. 시간대별 목표 · 실적 ---------------------------------------------------------------
create or replace view v_plan_hourly with (security_invoker = true) as            -- h = 08시부터 몇 번째 시간 (0 = 08시)
select day, h, process, model_id, sum(target)::int as target, sum(actual)::int as actual
from (select fn_prod_day(end_at) as day, floor(extract(epoch from (end_at at time zone 'Asia/Seoul') - (fn_prod_day(end_at) + time '08:00')) / 3600)::int as h,
             process, model_id, cells as target, 0 as actual from prod_plan_slot
      union all
      select fn_prod_day(ended_at), floor(extract(epoch from (ended_at at time zone 'Asia/Seoul') - (fn_prod_day(ended_at) + time '08:00')) / 3600)::int,
             process, model_id, 0, out_qty from v_work_done where process <> '세정') x
group by 1, 2, 3, 4;

create or replace view v_plan_today with (security_invoker = true) as             -- 오늘 생산일: 계획 · 지금까지 목표 · 실적
select x.process, x.model_id, count(*) filter (where x.t > 0)::int as plan_lots, sum(x.t)::int as plan_cells,
       coalesce(sum(x.t) filter (where x.at <= now()), 0)::int as target_now,
       sum(x.a)::int as actual
from (select process, model_id, end_at as at, cells as t, 0 as a from prod_plan_slot where fn_prod_day(end_at) = fn_prod_day(now())
      union all
      select process, model_id, ended_at, 0, out_qty from v_work_done where process <> '세정' and ended_at >= (fn_prod_day(now()) + time '08:00') at time zone 'Asia/Seoul') x
group by 1, 2;

create or replace view v_plan_day with (security_invoker = true) as               -- 날짜별 계획과 출하 실적
select p.plan_date, p.model_id, p.lots, p.set_by, w.name as set_by_name, p.set_at, p.note,
       (select count(*) from makeup k where k.plan_date = p.plan_date and k.model_id = p.model_id and k.status in ('계획됨', '투입 완료'))::int as makeup_lots,
       (select count(s.lot_id) from v_plan_slot_seat s where s.day = p.plan_date and s.model_id = p.model_id)::int as in_lots,
       (select count(*) from v_plan_slot_seat s where s.day = p.plan_date and s.model_id = p.model_id)::int as max_lots,
       fn_plan_frozen(p.plan_date) and p.plan_date >= fn_prod_day(now()) as frozen,
       coalesce((select sum(s.cells) from prod_plan_slot s where s.plan_date = p.plan_date and s.model_id = p.model_id and s.process = '포장·출하'), 0)::int as plan_cells,
       coalesce((select sum(d.out_qty) from v_work_done d where d.process = '포장·출하' and d.model_id = p.model_id and fn_prod_day(d.ended_at) = p.plan_date), 0)::int as shipped
from prod_plan p left join worker w on w.worker_id = p.set_by;

-- 6. 생산 지연: LOT마다 예정 시각과 비교 · 알람은 '중' (텔레그램 호출 없음) ------------------------------
create or replace view v_plan_late with (security_invoker = true) as             -- 아직 못 끝낸 첫 공정이 예정보다 몇 분 늦었나
select distinct on (s.plan_date, s.no) s.plan_date, s.no, s.model_id, s.lot_id, s.process, s.end_at,
       floor(extract(epoch from now() - s.end_at) / 60)::int as late_min,
       extract(epoch from now() - s.end_at) / 60 >= fn_plan_late_min() as late
from prod_plan_slot s left join lot l on l.lot_id = s.lot_id
where s.plan_date >= fn_prod_day(now()) - 2 and s.end_at < now()
  and (s.lot_id is not null or s.plan_date >= fn_prod_day(now())) and coalesce(l.status, '') <> '완료'
  and not exists (select 1 from process_history h where h.lot_id = s.lot_id and h.process = s.process and h.ended_at is not null)
order by s.plan_date, s.no, s.end_at;
alter table alarm drop constraint if exists alarm_source_module_check;
alter table alarm add constraint alarm_source_module_check check (source_module in ('MES 코어', '설비 보전', '지그 관리', '품질·출하', '공통', '생산계획'));
create or replace function fn_plan_alarm() returns int language plpgsql as $$
declare r record; n int := 0; v_msg text;
begin
  -- 따라잡았거나(기준의 절반 아래) 끝난 LOT은 해제
  update alarm a set status = '해제', cleared_at = now()
  where a.source_module = '생산계획' and a.status <> '해제'
    and not exists (select 1 from v_plan_late v where v.lot_id = a.lot_id and v.late_min >= fn_plan_late_min() / 2);
  for r in select * from v_plan_late where late and lot_id is not null loop
    v_msg := format('생산 지연 · %s %s 예정보다 %s분 늦음', r.lot_id, r.process, r.late_min);
    update alarm set message = v_msg where source_module = '생산계획' and lot_id = r.lot_id and status <> '해제';
    if not found then
      insert into alarm(grade, source_module, lot_id, message, status, occurred_at) values ('중', '생산계획', r.lot_id, v_msg, '발생', now());
      n := n + 1;
    end if;
  end loop;
  return n;
exception when others then
  raise warning '생산 지연 알람 확인 실패: %', sqlerrm; return 0;            -- 알람 때문에 생산이 멈추면 안 된다
end $$;

-- 7. 가상 공장: 계획한 만큼만 투입 -----------------------------------------------------------
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_plan_slot_ok' in src) = 0 then
    src := regexp_replace(src, 'where lot_id is null and start_at - interval ''5 hours'' <= now\(\)', 'where lot_id is null and start_at - interval ''5 hours'' <= now() and fn_plan_slot_ok(day, seq, furnace)');
    src := replace(src, 'current_date - 1))), current_date + 1, interval ''1 day'')', 'current_date - 1))), current_date + 9, interval ''1 day'')');
    src := regexp_replace(src, '\n(\s*)for sl in select \* from sim_slot', E'\n\\1perform fn_plan_daily();\n\\1for sl in select * from sim_slot');
    src := regexp_replace(src, '\n(\s*)n_step := fn_sim_flow\(\);', E'\n\\1n_step := fn_sim_flow();\n\\1perform fn_plan_alarm();');
    if position('fn_plan_alarm' in src) = 0 or position('fn_plan_slot_ok' in src) = 0 or position('fn_plan_daily' in src) = 0 or position('current_date + 9' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
end $$;
select fn_plan_daily(current_date - 14);

grant select on sim_slot, model_equipment, prod_plan, prod_plan_log, prod_plan_slot, v_plan_slot_seat, v_plan_hourly, v_plan_today, v_plan_day, v_plan_late to anon;
do $$
declare t text;
begin
  foreach t in array array['prod_plan', 'prod_plan_log', 'prod_plan_slot', 'sim_slot', 'model_equipment'] loop
    execute format('alter table %I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
