-- 055 작업 시간 확인: 공정마다 셀 1개를 처리하는 표준시간이 있으므로, LOT의 셀 수를 곱해 "이 LOT이 끝나야 할 시간"을 구하고, 넘으면 찾아낸다.
--   표준시간 = 셀당 시간 × 셀 수  (셀당 시간 = process_std 의 원장 박스 500셀 기준 시간 ÷ 500 · 열처리는 셀 수와 상관없이 회차 1번의 시간)
--   기준시간 = 표준시간 + 여유(공정별 %, 기본 30%, 최소 5분)      HOLD 시간은 뺀다
--   넘으면 원인을 나눈다: 설비 정지 · 파편 · 옆 셀 · 못 뺀 셀 · 멈춘 LOT 의견 · 멈췄다 다시 돎 / 아무 이유도 없으면 "종료 확인 필요"(종료를 안 찍었을 수 있음)
--   '중' 알람은 이유를 모를 때만 띄운다 (나머지는 이미 자기 알림이 있다). 기록은 모두 남긴다
--   끝난 뒤 [제조]가 실제 이유를 고른다 → 공정별로 어떤 이유가 잦은지 모은다
--   선행: 001 ~ 054. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists over_rule (                                  -- 공정별 여유
  process    text primary key references process_std(process),
  margin_pct int not null default 30 check (margin_pct between 10 and 200),
  set_by     text references worker(worker_id), note text, set_at timestamptz not null default now()
);
insert into over_rule(process) select process from process_std on conflict do nothing;
create table if not exists over_log (
  over_id    bigint generated always as identity primary key,
  process_id bigint not null unique references process_history(id),     -- 열처리는 같은 회차 지그 중 첫 번째
  lot_id     text not null,                                             -- 열처리는 원장 박스 번호
  process    text not null, equipment_id text not null references equipment(equipment_id),
  cells      int not null, std_min int not null, limit_min int not null,
  found_at   timestamptz not null default now(), cause text not null,
  ended_at   timestamptz, total_min int,                                -- 끝난 뒤 실제 걸린 시간 (HOLD 제외)
  reason     text check (reason in ('종료를 늦게 찍음', '설비 정지', '파편 · 재확인', '자재 · 지그 대기', '작업이 오래 걸림')),
  reason_by  text references worker(worker_id), reason_at timestamptz,
  check ((reason is null) = (reason_by is null))
);
create index if not exists ix_over_found on over_log(found_at desc);

-- 2. 표준시간 · 기준시간 ---------------------------------------------------------------------------------
create or replace function fn_work_std(p_process text, p_cells int) returns numeric language sql stable as $$          -- 분
  select case when p_process = '열처리' then std_min else std_min / 500.0 * p_cells end from process_std where process = p_process
$$;
create or replace function fn_work_limit(p_process text, p_cells int) returns numeric language sql stable as $$        -- 분
  select fn_work_std(p_process, p_cells) + greatest(5, fn_work_std(p_process, p_cells) * margin_pct / 100.0) from over_rule where process = p_process
$$;
create or replace function fn_stopped_min(p_process bigint) returns numeric language sql stable as $$      -- 이 작업 동안 이유가 있어 멈춘 시간 (설비 정지 + 파편 · 옆 셀 + 못 뺀 셀)
  with p as (select id, equipment_id, started_at, coalesce(ended_at, now()) as till from process_history where id = p_process),
  span as (
    select e.occurred_at as a, coalesce(e.next_at, now()) as b
    from p, lateral (select occurred_at, to_status, lead(occurred_at) over (order by occurred_at, event_id) as next_at from equipment_event where equipment_id = p.equipment_id and occurred_at > p.started_at - interval '2 days') e where e.to_status = '정지'
    union all select s.opened_at, greatest(coalesce(s.cleaned_at, now()), (select max(coalesce(r.checked_at, now())) from recheck_cell r where r.process_id = s.process_id)) from p join shard_stop s on s.process_id = p.id
    union all select r.ordered_at, coalesce(r.done_at, now()) from p join reject_log r on r.process_id = p.id where r.status in ('실패', '오배출', '사람 처리'))
  select coalesce(sum(extract(epoch from upper(x) - lower(x)) / 60), 0)
  from (select unnest(range_agg(tstzrange(greatest(a, p.started_at), least(b, p.till)))) as x from span, p where greatest(a, p.started_at) < least(b, p.till)) z
$$;

create or replace view v_work_time with (security_invoker = true) as
with g as (
  select min(p.id) as process_id, case when p.process = '열처리' then l.box_id else p.lot_id end as lot_id, p.process, p.equipment_id, count(*)::int as lots, sum(p.in_qty)::int as cells,
         min(p.started_at) as started_at, min(w.name) as worker_name, bool_or(p.status = 'HOLD') as hold,
         max(coalesce(p.hold_min, 0) + case when p.status = 'HOLD' then extract(epoch from now() - p.hold_since) / 60 else 0 end) as hold_min
  from process_history p join lot l using (lot_id) left join worker w on w.worker_id = p.worker_id
  where p.ended_at is null and exists (select 1 from process_std s where s.process = p.process)
  group by case when p.process = '열처리' then l.box_id else p.lot_id end, p.process, p.equipment_id),
t as (
  select g.*, e.name as equipment_name, e.status as eq_status, round(fn_work_std(g.process, g.cells))::int as std_min, round(fn_work_limit(g.process, g.cells))::int as limit_min,
         greatest(0, round(extract(epoch from now() - g.started_at) / 60 - g.hold_min))::int as run_min
  from g join equipment e using (equipment_id))
select t.process_id, t.lot_id, t.process, t.equipment_id, t.equipment_name, t.worker_name, t.lots, t.cells, t.started_at, t.std_min, t.limit_min, t.run_min, greatest(0, t.run_min - t.std_min) as over_min,
       case when t.hold then 'HOLD' when t.run_min > t.limit_min then '초과' when t.run_min > t.std_min then '표준 넘음' else '정상' end as state,
       case when t.eq_status = '정지' then '설비 정지' when fn_shard_blocked(t.equipment_id) then '파편 치우기' when fn_recheck_open(t.process_id) > 0 then '옆 셀 확인' when fn_reject_open(t.process_id) > 0 then '못 뺀 셀'
            when fn_stop_since(t.process_id) is not null then '멈춘 LOT 의견' when fn_stopped_min(t.process_id) >= t.run_min - t.limit_min and fn_stopped_min(t.process_id) > 0 then '멈췄다 다시 돎' else '종료 확인 필요' end as cause,
       case when t.eq_status = '정지' then '보전' when fn_shard_blocked(t.equipment_id) then '제조' when fn_recheck_open(t.process_id) > 0 then '품질' when fn_reject_open(t.process_id) > 0 then '제조'
            when fn_stop_since(t.process_id) is not null then '생산기술' else '제조' end as next_dept
from t;

-- 3. 넘은 작업 찾기 · 알람 (끝나면 저절로 해제) -----------------------------------------------------------------
create or replace function fn_over_check() returns int language plpgsql as $$
declare r record; v_msg text; n int := 0;
begin
  update over_log o set ended_at = p.ended_at, total_min = greatest(0, round(extract(epoch from p.ended_at - p.started_at) / 60 - coalesce(p.hold_min, 0)))::int
  from process_history p where p.id = o.process_id and o.ended_at is null and p.ended_at is not null;
  update alarm a set status = '해제', cleared_at = now() where a.message like '표준시간 초과 ·%' and a.status <> '해제'
    and not exists (select 1 from v_work_time v where v.lot_id = split_part(a.message, ' ', 4) and v.process = split_part(a.message, ' ', 5) and v.state = '초과' and v.cause = '종료 확인 필요');
  for r in select * from v_work_time where state = '초과' loop
    insert into over_log(process_id, lot_id, process, equipment_id, cells, std_min, limit_min, cause) values (r.process_id, r.lot_id, r.process, r.equipment_id, r.cells, r.std_min, r.limit_min, r.cause)
    on conflict (process_id) do update set cause = excluded.cause where over_log.ended_at is null;
    continue when r.cause <> '종료 확인 필요';
    v_msg := format('표준시간 초과 · %s %s %s분째 (표준 %s분) · %s', r.lot_id, r.process, r.run_min, r.std_min, r.cause);
    update alarm set message = v_msg where message like format('표준시간 초과 · %s %s %%', r.lot_id, r.process) and status <> '해제';
    if not found then
      insert into alarm(grade, source_module, lot_id, message, status, occurred_at) values ('중', 'MES 코어', (select lot_id from process_history where id = r.process_id), v_msg, '발생', now());
      n := n + 1;
    end if;
  end loop;
  return n;
exception when others then
  raise warning '작업 시간 확인 실패: %', sqlerrm; return 0;                -- 알람 때문에 생산이 멈추면 안 된다
end $$;

-- 4. 이유 고르기 [제조] · 여유 바꾸기 [생산기술] ----------------------------------------------------------------
create or replace function fn_over_reason(p_over bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare o over_log%rowtype;
begin
  select * into o from over_log where over_id = p_over for update;
  if o.over_id is null then raise exception '시간 초과 기록 %이(가) 없습니다', p_over; end if;
  if o.reason is not null then raise exception '이미 이유를 고른 건입니다 (%)', o.reason; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '확인한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '시간 초과 이유');
  if nullif(btrim(p_reason), '') is null then raise exception '이유를 고르세요'; end if;
  update over_log set reason = p_reason, reason_by = p_worker, reason_at = now() where over_id = p_over;
  return o.lot_id || ' ' || o.process || ' · ' || p_reason;
end $$;
create or replace function fn_over_rule_set(p_process text, p_worker text, p_pct int, p_note text) returns text language plpgsql as $$
declare v_old int;
begin
  select margin_pct into v_old from over_rule where process = p_process for update;
  if v_old is null then raise exception '공정 %이(가) 없습니다', p_process; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '바꾸는 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['생산기술'], '시간 여유 변경');
  if p_pct is null or p_pct not between 10 and 200 then raise exception '여유는 10%%에서 200%% 사이로 정하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '바꾸는 이유를 적으세요'; end if;
  update over_rule set margin_pct = p_pct, set_by = p_worker, note = btrim(p_note), set_at = now() where process = p_process;
  return format('%s 여유 %s%% → %s%%', p_process, v_old, p_pct);
end $$;

-- 5. 가상 공장: 125번에 1번쯤 종료를 늦게 찍는다 · 이유는 반장이 고른다 ----------------------------------------------------
create or replace function fn_sim_late(p_lot text, p_process text) returns boolean language sql immutable as $$
  select p_process not in ('열처리', '세정') and abs(hashtext(p_lot || p_process || ':late')) % 1000 < 8
$$;
create or replace function fn_sim_min(p_lot text, p_process text) returns interval language sql stable as $$
  select (s.std_min * (0.85 + (abs(hashtext(case when p_process = '열처리' then coalesce(l.box_id, p_lot) else p_lot end || p_process)) % 31) / 100.0)                              -- ±15%
          * case when l.lot_type = 'REWORK' and p_process <> '세정' then 0.2                                                                             -- 100셀
                 when l.lot_type = '정규' and p_process <> '열처리' then l.sheet_count / 50.0 else 1 end
          + case when fn_sim_late(p_lot, p_process) then 25 + abs(hashtext(p_lot || p_process || ':m')) % 30 else 0 end) * interval '1 minute'          -- 종료를 늦게 찍음
  from process_std s, lot l where s.process = p_process and l.lot_id = p_lot
$$;
create or replace function fn_sim_over() returns void language plpgsql as $$
declare o record;
begin
  for o in select x.*, p.lot_id as real_lot from over_log x join process_history p on p.id = x.process_id join lot l on l.lot_id = p.lot_id
           where x.reason is null and x.ended_at < now() - interval '10 minutes' and (exists (select 1 from sim_slot s where s.lot_id = l.box_id) or exists (select 1 from sim_rework r where r.lot_id = l.lot_id)) loop
    perform fn_over_reason(o.over_id, case fn_shift_of(now()) when '주간' then 'W-201' else 'W-202' end,
      case when fn_sim_late(o.real_lot, o.process) then '종료를 늦게 찍음' when exists (select 1 from shard_stop s where s.process_id = o.process_id) or exists (select 1 from reject_log r where r.process_id = o.process_id and r.status = '사람 처리') then '파편 · 재확인'
           when fn_stopped_min(o.process_id) > 0 then '설비 정지' else '작업이 오래 걸림' end);
  end loop;
exception when others then raise warning '가상 시간 초과 이유 실패: %', sqlerrm;
end $$;
do $$ declare src text; begin
  src := replace(pg_get_functiondef('public.fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_over_check' in src) = 0 then
    if position('  perform fn_plan_alarm();' in src) = 0 then raise exception '055: fn_sim_tick 에서 고칠 자리를 찾지 못했습니다'; end if;
    execute replace(src, '  perform fn_plan_alarm();', '  perform fn_plan_alarm();' || chr(10) || '  perform fn_over_check();                                -- 표준시간을 넘긴 작업' || chr(10) || '  perform fn_sim_over();');
  end if;
end $$;

-- 6. 조회 -------------------------------------------------------------------------------------
create or replace view v_over with (security_invoker = true) as
select o.over_id, o.process_id, o.lot_id, o.process, o.equipment_id, e.name as equipment_name, o.cells, o.std_min, o.limit_min, o.found_at, o.cause, o.ended_at, o.total_min, o.total_min - o.std_min as over_min,
       o.reason, w.name as reason_by, o.reason_at
from over_log o join equipment e using (equipment_id) left join worker w on w.worker_id = o.reason_by;
create or replace view v_over_rule with (security_invoker = true) as
select s.process, s.std_min as box_min, case when s.process = '열처리' then null else round(s.std_min * 60 / 500.0, 1) end as sec_per_cell, round(fn_work_std(s.process, 100))::int as lot_min, r.margin_pct,
       round(fn_work_limit(s.process, 100))::int as lot_limit, w.name as set_by, r.note, r.set_at
from process_std s join over_rule r using (process) left join worker w on w.worker_id = r.set_by;

-- 7. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table over_rule enable row level security;
alter table over_log enable row level security;
revoke insert, update, delete, truncate on over_rule, over_log from anon, authenticated;
do $$ declare t text; begin
  foreach t in array array['over_rule', 'over_log'] loop
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
  end loop;
end $$;
grant select on over_rule, over_log, v_work_time, v_over, v_over_rule to anon;
notify pgrst, 'reload schema';
