-- =====================================================================
-- Display MES · 039 · 생산 지연, 누가 다음인가
--   알람 → [생산관리]가 그 공정 파트장에게 전달 → [제조] 반장이 현장 조절(내용 기록) → 따라잡으면 자동 해제
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';
create table if not exists delay_action (
  alarm_id bigint primary key references alarm(alarm_id), lot_id text not null, process text not null,        -- 전달할 때 LOT이 있던 공정
  passed_by text not null references worker(worker_id), passed_at timestamptz not null default now(),
  acted_by text references worker(worker_id), acted_at timestamptz, action text
);

create or replace function fn_delay_pass(p_alarm bigint, p_worker text) returns text language plpgsql as $$
declare a alarm%rowtype; v_proc text;
begin
  perform fn_need_dept(p_worker, array['생산관리'], '생산 지연 전달');
  select * into a from alarm where alarm_id = p_alarm and source_module = '생산계획' for update;
  if a.alarm_id is null then raise exception '생산 지연 알람이 아닙니다'; end if;
  if a.status = '해제' then raise exception '이미 따라잡아 해제된 지연입니다'; end if;
  if exists (select 1 from delay_action where alarm_id = p_alarm) then raise exception '이미 전달했습니다'; end if;
  v_proc := coalesce((select process from v_plan_late where lot_id = a.lot_id order by late_min desc limit 1), (select status from lot where lot_id = a.lot_id));
  insert into delay_action(alarm_id, lot_id, process, passed_by) values (p_alarm, a.lot_id, v_proc, p_worker);
  update alarm set status = '조치 중', acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, p_worker) where alarm_id = p_alarm;
  return format('%s · %s 파트장에게 전달 · 다음은 [제조] 반장 현장 조절', a.lot_id, v_proc);
end $$;

create or replace function fn_delay_act(p_alarm bigint, p_worker text, p_action text) returns text language plpgsql as $$
declare d delay_action%rowtype;
begin
  perform fn_need_dept(p_worker, array['제조'], '현장 조절');
  if (select role from worker where worker_id = p_worker) <> '반장' then raise exception '현장 조절은 [제조] 반장이 합니다'; end if;
  if coalesce(btrim(p_action), '') = '' then raise exception '무엇을 조절했는지 적으세요'; end if;
  select * into d from delay_action where alarm_id = p_alarm for update;
  if d.alarm_id is null then raise exception '[생산관리]가 먼저 파트장에게 전달해야 합니다'; end if;
  if d.acted_at is not null then raise exception '이미 조절 내용을 기록했습니다'; end if;
  update delay_action set acted_by = p_worker, acted_at = now(), action = btrim(p_action) where alarm_id = p_alarm;
  return format('%s 현장 조절 기록 · 예정을 따라잡으면 알람이 자동으로 해제됩니다', d.lot_id);
end $$;

create or replace view v_delay with (security_invoker = true) as
select a.alarm_id, a.lot_id, a.message, a.status, a.occurred_at, a.cleared_at, v.process, v.late_min, d.process as passed_process,
       p.name as passed_by, d.passed_at, w.name as acted_by, d.acted_at, d.action,
       case when a.status = '해제' then '해제' when d.alarm_id is null then '전달 대기' when d.acted_at is null then '조절 대기' else '따라잡는 중' end as step,
       case when a.status = '해제' then null when d.alarm_id is null then '[생산관리]' when d.acted_at is null then '[제조] 반장' end as next_dept
from alarm a left join delay_action d using (alarm_id) left join worker p on p.worker_id = d.passed_by left join worker w on w.worker_id = d.acted_by
left join lateral (select x.process, x.late_min from v_plan_late x where x.lot_id = a.lot_id order by x.late_min desc limit 1) v on a.status <> '해제'
where a.source_module = '생산계획';

grant select on delay_action, v_delay to anon;
do $$
begin
  alter table delay_action enable row level security;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'delay_action' and policyname = 'dashboard_read') then
    create policy dashboard_read on delay_action for select to anon using (true);
  end if;
end $$;
