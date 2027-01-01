-- =========================================================
-- 064. 잡체인지와 가공 투입 시각
--   · 잡체인지: [생산관리] 지시 → 하던 LOT 마무리 → [보전] 기구 교체 완료 → 바꾼 제품 투입. 지시부터 완료까지는 투입이 막힌다
--   · 가공 투입: 가공기가 2대 이상이면 한 박스를 나눠 가공하고, 로에 넣기 30분 전에 끝나게 시작한다. 한 대가 멈추면 5시간 전부터 시작한다
--   · 부품을 바꿀 만큼 큰 고장이면 설비 안에 있던 LOT은 폐기하고, 남은 LOT은 기다리지 않고 진행한다
-- =========================================================

-- 1. 잡체인지 ------------------------------------------------------------------------------------
alter table model_equipment add column if not exists home_model text references model(model_id);      -- 빌려준 설비의 원래 제품 (비어 있으면 원래대로)
comment on column model_equipment.home_model is '잡체인지로 다른 제품을 맡은 동안만 원래 제품이 남는다';
create table if not exists job_change (
  id bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  from_model text not null references model(model_id), to_model text not null references model(model_id),
  reason text not null, ordered_by text not null references worker(worker_id), ordered_at timestamptz not null default now(),
  status text not null default '교체 대기' check (status in ('교체 대기', '교체 완료', '취소')),
  done_by text references worker(worker_id), done_at timestamptz, note text, check (from_model <> to_model));
create unique index if not exists ux_job_change_open on job_change (equipment_id) where status = '교체 대기';

create or replace function fn_job_changing(p_equipment text) returns boolean language sql stable as $$
  select exists (select 1 from job_change where equipment_id = p_equipment and status = '교체 대기') $$;

create or replace function fn_job_change_order(p_equipment text, p_model text, p_worker text, p_reason text) returns text language plpgsql as $$
declare e equipment%rowtype; m model_equipment%rowtype;
begin
  select * into e from equipment where equipment_id = p_equipment for update;
  select * into m from model_equipment where equipment_id = p_equipment;
  if nullif(btrim(p_worker), '') is null then raise exception '지시한 사람을 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '잡체인지 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '잡체인지 지시');
  if e.equipment_id is null or m.equipment_id is null then raise exception '%은(는) 전용 설비가 아니라 잡체인지가 필요 없습니다', p_equipment; end if;
  if e.process = '열처리' then raise exception '열처리기는 투입 계획이 로마다 정해져 있어 잡체인지하지 않습니다'; end if;
  if not exists (select 1 from model where model_id = p_model) then raise exception '제품 %이(가) 없습니다', p_model; end if;
  if m.model_id = p_model then raise exception '%은(는) 이미 % 설비입니다', e.name, p_model; end if;
  if not e.active or e.status = '정지' then raise exception '%은(는) 지금 쓸 수 없는 설비입니다', e.name; end if;
  if fn_job_changing(p_equipment) then raise exception '%은(는) 이미 잡체인지 중입니다 · [보전] 교체 완료를 기다리는 중', e.name; end if;
  if m.home_model is distinct from p_model and not exists (select 1 from model_equipment x join equipment y using (equipment_id) where x.model_id = m.model_id and y.process = e.process and y.active and y.status <> '정지'
                                                           and y.equipment_id <> p_equipment and not fn_job_changing(y.equipment_id)) then
    raise exception '%을(를) 바꾸면 % % 설비가 하나도 남지 않습니다', e.name, m.model_id, e.process; end if;
  insert into job_change(equipment_id, from_model, to_model, reason, ordered_by) values (p_equipment, m.model_id, p_model, btrim(p_reason), p_worker);
  return e.name || ' · ' || m.model_id || ' → ' || p_model || ' 잡체인지 지시 · 다음: 하던 LOT이 끝나면 [보전] 기구 교체';
end $$;

create or replace function fn_job_change_done(p_id bigint, p_worker text, p_note text) returns text language plpgsql as $$
declare j job_change%rowtype; v_lot text; v_name text;
begin
  select * into j from job_change where id = p_id for update;
  if j.id is null or j.status <> '교체 대기' then raise exception '교체를 기다리는 잡체인지가 아닙니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '교체한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], '기구 교체');
  select name into v_name from equipment where equipment_id = j.equipment_id for update;
  select lot_id into v_lot from process_history where equipment_id = j.equipment_id and ended_at is null and started_at > now() - interval '24 hours' limit 1;
  if v_lot is not null then raise exception '% 안에 LOT %이(가) 있습니다 · 작업이 끝난 뒤 교체하세요', v_name, v_lot; end if;
  update model_equipment set model_id = j.to_model, home_model = nullif(coalesce(home_model, j.from_model), j.to_model) where equipment_id = j.equipment_id;
  update equipment set updated_at = now() where equipment_id = j.equipment_id;
  update job_change set status = '교체 완료', done_by = p_worker, done_at = now(), note = nullif(btrim(coalesce(p_note, '')), '') where id = p_id;
  return v_name || ' 기구 교체 완료 · 지금부터 ' || j.to_model || ' 투입';
end $$;

create or replace function fn_job_change_cancel(p_id bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare j job_change%rowtype;
begin
  select * into j from job_change where id = p_id for update;
  if j.id is null or j.status <> '교체 대기' then raise exception '교체를 기다리는 잡체인지가 아닙니다'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '잡체인지 취소');
  update job_change set status = '취소', done_by = p_worker, done_at = now(), note = btrim(p_reason) where id = p_id;
  return j.equipment_id || ' 잡체인지 취소 · 그대로 ' || j.from_model || ' 투입';
end $$;

create or replace view v_job_change with (security_invoker = true) as
select j.id, j.equipment_id, e.name, e.process, j.from_model, j.to_model, j.reason, j.ordered_by, j.ordered_at, j.status, j.done_by, j.done_at, j.note, s.jc_min,
       (select p.lot_id from process_history p where p.equipment_id = j.equipment_id and p.ended_at is null and p.started_at > now() - interval '24 hours' limit 1) as in_lot,
       round(extract(epoch from coalesce(j.done_at, now()) - j.ordered_at) / 60)::int as took_min
from job_change j join equipment e using (equipment_id) left join process_std s on s.process = e.process;
-- 전용 설비와 지금 맡은 제품
create or replace view v_job_equipment with (security_invoker = true) as
select e.equipment_id, e.name, e.process, e.status, m.model_id, m.home_model, s.jc_min, fn_job_changing(e.equipment_id) as changing,
       (select count(*) from model_equipment x join equipment y using (equipment_id) where x.model_id = m.model_id and y.process = e.process and y.active and y.status <> '정지')::int as same_running
from model_equipment m join equipment e using (equipment_id) left join process_std s on s.process = e.process where e.active and e.process <> '열처리';

-- 2. 가공을 시작할 시각 ------------------------------------------------------------------------------
create or replace function fn_cut_at(p_model text, p_start timestamptz, p_jig int) returns timestamptz language sql stable as $$
  with n as (select count(*) filter (where e.status <> '정지' and not fn_job_changing(e.equipment_id)) as run, count(*) filter (where m.home_model is null) as own, count(*) filter (where e.status = '정지') as down
             from model_equipment m join equipment e using (equipment_id) where m.model_id = p_model and e.process = '가공' and e.active),
       w as (select (select count(*) from model_equipment m join equipment e using (equipment_id) where coalesce(m.home_model, m.model_id) = p_model and e.process = '가공' and e.active) as base)
  select case when n.run >= 2 then p_start - interval '174 minutes' + (coalesce(p_jig, 1) - 1) / 2 * interval '48 minutes'                      -- 나눠서 (2시간 24분 + 여유 30분)
              when n.run = 1 and w.base = 1 and n.down = 0 then p_start - interval '270 minutes' + (coalesce(p_jig, 1) - 1) * interval '48 minutes'      -- 원래 1대 (4시간 + 여유 30분)
              else p_start - interval '5 hours' + (coalesce(p_jig, 1) - 1) * interval '48 minutes' end from n, w $$;                             -- 한 대가 빠지면 여유를 늘린다
comment on function fn_cut_at is '가공 투입 시각: 여러 대가 나눠 하고 30분 전에 끝나게. 설비가 멈추거나 빌려주면 5시간 전부터';

-- 3. 투입 막기 · 가상 공장 ----------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_check_equipment(text,text)', '  if exists (select 1 from model_equipment where equipment_id = p_equipment)' || chr(10), '  if fn_job_changing(p_equipment) then raise exception ''인터락: % 잡체인지 중 · [보전] 기구 교체 완료 뒤 투입'', p_equipment; end if;' || chr(10)
       || '  if exists (select 1 from model_equipment where equipment_id = p_equipment)' || chr(10), 'fn_job_changing'],
    ['fn_sim_flow()', 'x.start_at - interval ''5 hours'' + (coalesce(l.jig_no, 1) - 1) * interval ''48 minutes''', 'fn_cut_at(l.model_id, x.start_at, l.jig_no)', 'fn_cut_at'],
    ['fn_sim_flow()', 'where e.active and e.status <> ''정지'' and not (e.equipment_id = any(v_block))', 'where e.active and e.status <> ''정지'' and not fn_job_changing(e.equipment_id) and not (e.equipment_id = any(v_block))', 'not fn_job_changing(e.equipment_id)'],
    ['fn_sim_stop_lot()', 'if h % 3 < 2 then perform fn_stop_opinion', 'if true then perform fn_stop_opinion', 'if true then perform fn_stop_opinion'],
    ['fn_sim_tick()', '  perform fn_sim_stop_lot();' || chr(10), '  perform fn_sim_stop_lot();' || chr(10) || '  perform fn_sim_job_change();                            -- 전용 설비가 크게 고장 나면 잡체인지' || chr(10), 'fn_sim_job_change']
  ] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '064: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 가상 공장: 그 제품 가공기가 모두 큰 고장이면 30분 뒤 생산관리가 지시, 하던 LOT이 끝나고 교체 시간이 지나면 보전이 완료, 복구되면 되돌린다
create or replace function fn_sim_job_change() returns int language plpgsql as $$
declare s record; j record; v_eq text; v_last timestamptz; n int := 0;
begin
  if random() < 0.00025 and exists (select 1 from equipment where equipment_id = 'CUT-03' and status = '가동') then                       -- 평균 2주에 한 번
    insert into alarm(grade, source_module, equipment_id, message, status, occurred_at) select '중', '설비 보전', equipment_id, name || ' 정지 · 로봇 감속기 고장 (부품 교체)', '발생', now() from equipment where equipment_id = 'CUT-03';
    update equipment set status = '정지', updated_at = now() where equipment_id = 'CUT-03';
    insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) values ('CUT-03', '가동', '정지', '로봇 감속기 고장 (부품 교체)', now());
  end if;
  for s in select m.model_id, e.process, string_agg(e.name, ', ') as names from model_equipment m join equipment e using (equipment_id) where e.active and e.process = '가공' group by 1, 2
           having bool_and(e.status = '정지') and bool_or(exists (select 1 from alarm a where a.equipment_id = e.equipment_id and a.status <> '해제' and a.message like '%부품 교체%' and a.occurred_at < now() - interval '30 minutes')) loop
    continue when exists (select 1 from job_change where to_model = s.model_id and status = '교체 대기');
    select v.equipment_id into v_eq from v_job_equipment v where v.process = s.process and v.model_id <> s.model_id and v.home_model is null and v.status <> '정지' and not v.changing and v.same_running >= 2
    order by exists (select 1 from process_history p where p.equipment_id = v.equipment_id and p.ended_at is null), v.equipment_id limit 1;      -- 비어 있는 설비 먼저
    continue when v_eq is null;
    begin perform fn_job_change_order(v_eq, s.model_id, 'W-301', s.names || ' 부품 교체로 반나절 정지 예상'); n := n + 1;
    exception when others then raise warning '잡체인지 지시 실패 %: %', v_eq, sqlerrm; end;
  end loop;
  for s in select v.* from v_job_equipment v where v.home_model is not null and not v.changing and v.status <> '정지'
             and exists (select 1 from model_equipment m join equipment e using (equipment_id) where m.model_id = v.model_id and m.home_model is null and e.process = v.process and e.active and e.status <> '정지') loop
    begin perform fn_job_change_order(s.equipment_id, s.home_model, 'W-301', s.model_id || ' 설비 복구 · 원래대로'); n := n + 1;
    exception when others then raise warning '잡체인지 되돌리기 실패 %: %', s.equipment_id, sqlerrm; end;
  end loop;
  for j in select * from v_job_change where status = '교체 대기' and in_lot is null loop
    select max(p.ended_at) into v_last from process_history p where p.equipment_id = j.equipment_id;
    continue when greatest(j.ordered_at, v_last) + coalesce(j.jc_min, 30) * interval '1 minute' > now();
    begin perform fn_job_change_done(j.id, case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end, '지그 가이드 · 흡착 패드 교체 · 시운전 확인'); n := n + 1;
    exception when others then raise warning '기구 교체 실패 %: %', j.equipment_id, sqlerrm; end;
  end loop;
  return n;
end $$;

-- 4. 권한 -------------------------------------------------------------------------------------------
alter table job_change enable row level security;
revoke insert, update, delete, truncate on job_change from anon, authenticated;
do $$ begin if not exists (select 1 from pg_policies where tablename = 'job_change' and policyname = 'dashboard_read') then create policy dashboard_read on job_change for select to anon using (true); end if; end $$;
grant select on job_change, v_job_change, v_job_equipment to anon;
