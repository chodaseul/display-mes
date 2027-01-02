-- =========================================================
-- 065. 3개 조 교대 · 모델별 열처리 조건 · 잡체인지 스케줄표
--   · 교대: 주야 2교대를 A · B · C 3개 조가 돈다 (4일 일하고 2일 쉰다: 주간 4일 → 휴무 2일 → 야간 4일 → 휴무 2일). 생산관리 · 생산기술 · 안전은 주간 고정
--   · 열처리: 로는 전용이 아니다. 모델마다 조건(온도 · 유지 시간)이 다르고, 로에 걸린 조건과 다른 모델은 투입이 막힌다
--   · 잡체인지: 생산계획(날짜별 모델 박스 수) → 설비별 필요 대수 → 바꿀 설비와 시각. 시각이 되면 [보전]의 할 일이 된다
--     고장으로 바로 지시하는 잡체인지(064)는 '비상'으로 그대로 쓴다
-- =========================================================

-- 1. 조 편성 -----------------------------------------------------------------------------------------
alter table worker add column if not exists crew text check (crew in ('A', 'B', 'C'));
comment on column worker.crew is '교대조. 비어 있으면 주간 고정';
insert into worker(worker_id, name, role, dept) values ('W-003', '[제조] 임도현 프로', '작업자', '제조'), ('W-103', '[보전] 송재민 프로', '정비', '보전'), ('W-203', '[제조] 배성우 반장', '반장', '제조'), ('W-403', '[품질] 김나래 프로', '품질', '품질')
on conflict (worker_id) do nothing;
update worker set crew = case right(worker_id, 1) when '1' then 'A' when '2' then 'B' else 'C' end
where worker_id in ('W-001', 'W-002', 'W-003', 'W-101', 'W-102', 'W-103', 'W-201', 'W-202', 'W-203', 'W-401', 'W-402', 'W-403') and crew is null;

create or replace function fn_crew(p_at timestamptz) returns text language sql stable as $$          -- 그 시각에 일하는 조
  select (case fn_shift_of(p_at) when '주간' then array['A', 'A', 'B', 'B', 'C', 'C'] else array['B', 'C', 'C', 'A', 'A', 'B'] end)[1 + (((fn_prod_day(p_at) - date '2027-01-02') % 12 + 12) % 12) / 2] $$;
create or replace function fn_on(p_role text, p_at timestamptz default now()) returns text language sql stable as $$      -- 그 시각에 일하는 사람
  select worker_id from worker where active and role = p_role and (crew is null or crew = fn_crew(p_at)) order by crew nulls last, worker_id limit 1 $$;
-- 알람 당직: 1차 보전 · 2차 반장 · 3차 생산관리. 당직표(duty_roster)에 그날 사람을 따로 적으면 그쪽이 먼저
create or replace function fn_duty_worker(p_level int) returns text language sql stable as $$
  select coalesce((select worker_id from duty_roster where duty_date = fn_prod_day(now()) and shift = fn_shift_now() and call_level = p_level),
                  fn_on(case p_level when 1 then '정비' when 2 then '반장' else '관리자' end)) $$;

create or replace view v_duty_now with (security_invoker = true) as
select g.call_level, fn_shift_now() as shift, fn_crew(now()) as crew, w.worker_id, w.name, w.role
from generate_series(1, 3) g(call_level) join worker w on w.worker_id = fn_duty_worker(g.call_level);
create or replace view v_crew_calendar with (security_invoker = true) as
select day, fn_crew(at + interval '12 hours') as day_crew, fn_crew(at + interval '23 hours') as night_crew,
       (select c from unnest(array['A', 'B', 'C']) c where c <> fn_crew(at + interval '12 hours') and c <> fn_crew(at + interval '23 hours')) as off_crew
from (select fn_prod_day(now()) + n as day, (fn_prod_day(now()) + n)::timestamp at time zone 'Asia/Seoul' as at from generate_series(0, 13) n) x;

-- 가상 공장이 쓰던 고정 사번을 그 시각 조의 사람으로 바꾼다
do $$ declare f record; src text; r text[]; begin
  for f in select p.oid, p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prosrc ~ 'W-[0124]0[12]' and p.proname <> 'fn_sim_process_history' loop
    src := replace(pg_get_functiondef(f.oid), chr(13), '');
    foreach r slice 1 in array array[['0', '작업자'], ['1', '정비'], ['2', '반장'], ['4', '품질']] loop
      src := regexp_replace(src, 'case fn_shift_of\(((?:[^()]|\(\))*)\) when ''주간'' then ''W-' || r[1] || '01'' else ''W-' || r[1] || '02'' end', 'fn_on(''' || r[2] || ''', \1)', 'g');
      src := replace(src, 'case when v_night then ''W-' || r[1] || '02'' else ''W-' || r[1] || '01'' end', 'fn_on(''' || r[2] || ''', v_occ)');
      src := replace(src, 'case when v_day then ''W-' || r[1] || '01'' else ''W-' || r[1] || '02'' end', 'fn_on(''' || r[2] || ''')');
      src := replace(src, 'case when extract(hour from now()) between 8 and 19 then ''W-' || r[1] || '01'' else ''W-' || r[1] || '02'' end', 'fn_on(''' || r[2] || ''')');
      src := regexp_replace(src, '''W-' || r[1] || '01''', 'fn_on(''' || r[2] || ''')', 'g');
    end loop;
    if src ~ 'W-[0124]0[12]' then raise exception '065: % 에 고정 사번이 남았습니다', f.proname; end if;
    execute src;
  end loop;
end $$;

-- 2. 열처리 조건 --------------------------------------------------------------------------------------
create table if not exists heat_recipe (
  model_id text primary key references model(model_id), temp_set numeric(5,1) not null, up_min int not null, hold_min int not null, cool_min int not null, note text,
  check (up_min > 0 and hold_min > 0 and cool_min > 0));
comment on table heat_recipe is '모델별 열처리 조건 (가정값). 합은 표준시간 360분으로 같다';
insert into heat_recipe values ('DP-A100', 450, 80, 160, 120, '가정값'), ('DP-B200', 470, 90, 130, 140, '가정값') on conflict do nothing;
create table if not exists furnace_recipe (equipment_id text primary key references equipment(equipment_id), model_id text not null references heat_recipe(model_id), since timestamptz not null default now());
insert into furnace_recipe(equipment_id, model_id)
select e.equipment_id, coalesce((select m.model_id from model_equipment m where m.equipment_id = e.equipment_id limit 1), 'DP-A100') from equipment e where e.process = '열처리' on conflict do nothing;
create or replace function fn_recipe_now(p_equipment text) returns text language sql stable as $$ select model_id from furnace_recipe where equipment_id = p_equipment $$;

alter table heat_run add column if not exists hold_min int;
create or replace function trg_heat_run_recipe() returns trigger language plpgsql as $$            -- 회차마다 실제로 건 조건을 남긴다
declare r heat_recipe%rowtype;
begin
  select * into r from heat_recipe where model_id = coalesce((select model_id from raw_box where box_id = new.lot_id), (select model_id from lot where lot_id = new.lot_id));
  if r.model_id is not null then new.temp_set := r.temp_set; new.hold_min := r.hold_min; end if;
  return new;
end $$;
drop trigger if exists heat_run_recipe on heat_run;
create trigger heat_run_recipe before insert on heat_run for each row execute function trg_heat_run_recipe();

-- 3. 로마다 그날 돌릴 모델 (생산계획) ------------------------------------------------------------------------
alter table model_equipment add column if not exists base_model text references model(model_id);
update model_equipment set base_model = coalesce(home_model, model_id) where base_model is null;
comment on column model_equipment.base_model is '계획을 짤 때 먼저 돌려보낼 제품';
alter table sim_slot add column if not exists model_id text references model(model_id);

create or replace function fn_plan_mix_model(p_day date, p_furnace text) returns text language sql immutable as $$      -- 주간 배분: 월~수 · 주말 6:3, 목 · 금은 B200을 늘려 3:6
  select case when p_furnace = 'HT-03' or (p_furnace = 'HT-02' and extract(isodow from p_day) in (4, 5)) then 'DP-B200' else 'DP-A100' end $$;
create or replace function trg_sim_slot_model() returns trigger language plpgsql as $$
begin
  new.model_id := coalesce(new.model_id, (select model_id from raw_box where box_id = new.lot_id), fn_plan_mix_model(new.day, new.furnace));
  return new;
end $$;
drop trigger if exists sim_slot_model on sim_slot;
update sim_slot x set model_id = coalesce((select model_id from raw_box where box_id = x.lot_id), case when furnace = 'HT-03' then 'DP-B200' else 'DP-A100' end) where model_id is null;
create trigger sim_slot_model before insert on sim_slot for each row execute function trg_sim_slot_model();

create or replace view v_plan_slot_seat as
select x.day, x.seq, x.furnace, x.lot_id, x.start_at, x.model_id, row_number() over (partition by x.day, x.model_id order by x.start_at, x.furnace)::int as rn from sim_slot x where x.seq <= 3;
create or replace function fn_plan_seat_at(p_day date, p_seq int, p_furnace text) returns timestamptz language sql stable as $$      -- 로마다 8시간 간격, 로끼리 2시간씩 어긋나게
  select (p_day::timestamp at time zone 'Asia/Seoul') + ((p_seq - 1) * 8 + case p_furnace when 'HT-01' then 0 when 'HT-03' then 2 else 4 end) * interval '1 hour'
         + (abs(hashtext(p_day::text || p_seq || p_furnace)) % 15) * interval '1 minute' $$;
create or replace function fn_furnace_for(p_model text, p_day date) returns text language sql stable as $$      -- 그날 그 모델을 돌리는 로
  select coalesce((select min(furnace) from v_plan_slot_seat where day = p_day and model_id = p_model), (select min(equipment_id) from furnace_recipe where model_id = p_model), 'HT-01') $$;

-- 로는 이제 전용 설비가 아니다 (조건으로 가린다)
delete from model_equipment m using equipment e where e.equipment_id = m.equipment_id and e.process = '열처리';

-- 4. 잡체인지 스케줄표 -----------------------------------------------------------------------------------
alter table job_change add column if not exists kind text not null default '비상', add column if not exists plan_day date, add column if not exists plan_at timestamptz;
alter table job_change drop constraint if exists job_change_kind_check, drop constraint if exists job_change_status_check;
alter table job_change add constraint job_change_kind_check check (kind in ('계획', '비상')), add constraint job_change_status_check check (status in ('예정', '교체 대기', '교체 완료', '취소'));
create index if not exists ix_job_change_plan on job_change (status, plan_at);

-- 생산계획을 읽어 바꿀 설비와 시각을 정한다. 계획이 바뀌면 '예정'만 다시 짠다
create or replace function fn_job_plan() returns int language plpgsql as $$
declare d date; r record; v_st jsonb; v_from text; v_to text; v_eq text; v_at timestamptz; n int := 0; v_want bigint[] := '{}'; v_id bigint; v_why text; v_d0 date; v_i int;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  select jsonb_object_agg(x.equipment_id, coalesce((select j.to_model from job_change j where j.equipment_id = x.equipment_id and j.status = '교체 대기'), x.model_id)) into v_st
  from (select equipment_id, model_id from model_equipment union all select equipment_id, model_id from furnace_recipe) x join equipment e using (equipment_id) where e.active;
  v_d0 := greatest(current_date, coalesce((select max(plan_day) from job_change where kind = '계획' and status in ('교체 대기', '교체 완료')), current_date));      -- 이미 바꾼 날부터 본다
  for d in select g::date from generate_series(v_d0, fn_plan_until(), interval '1 day') g loop
    continue when not exists (select 1 from prod_plan where plan_date = d);
    for r in select e.equipment_id, e.process, s.model_id as want, min(s.start_at) as at, p.jc_min from v_plan_slot_seat s join equipment e on e.equipment_id = s.furnace join process_std p on p.process = e.process
             where s.day = d and s.rn <= (select z.lots from prod_plan z where z.plan_date = d and z.model_id = s.model_id) group by 1, 2, 3, 5 order by 4 loop                    -- 열처리 조건
      continue when v_st ->> r.equipment_id = r.want;
      v_from := v_st ->> r.equipment_id; v_to := r.want; v_eq := r.equipment_id; v_at := r.at - (r.jc_min + 10) * interval '1 minute';
      v_want := v_want || fn_job_plan_put(v_eq, v_from, v_to, d, v_at); v_st := v_st || jsonb_build_object(v_eq, v_to); n := n + 1;
    end loop;
    for v_i in 1..20 loop                                                                       -- 기구를 바꾸는 설비: 모자란 모델이 없을 때까지
      select nd.process, nd.model_id as want, gv.model_id as give, p.jc_min into r
      from (select e.process, m.model_id, (select count(*) from equipment q where q.process = e.process and q.active and v_st ->> q.equipment_id = m.model_id) as have,
                   greatest(1, ceil(coalesce(z.lots, 0) * 5 * fn_work_std(e.process, 100) / (1440 * 0.85)))::int as need
            from (select distinct q.process from model_equipment x join equipment q using (equipment_id) where q.active) e cross join model m left join prod_plan z on z.plan_date = d and z.model_id = m.model_id) nd
      join (select e.process, m.model_id, (select count(*) from equipment q where q.process = e.process and q.active and v_st ->> q.equipment_id = m.model_id) as have,
                   greatest(1, ceil(coalesce(z.lots, 0) * 5 * fn_work_std(e.process, 100) / (1440 * 0.85)))::int as need
            from (select distinct q.process from model_equipment x join equipment q using (equipment_id) where q.active) e cross join model m left join prod_plan z on z.plan_date = d and z.model_id = m.model_id) gv
        on gv.process = nd.process and gv.model_id <> nd.model_id and gv.have > gv.need
      join process_std p on p.process = nd.process
      where nd.have < nd.need order by 1, 2 limit 1;
      exit when not found;
      select m.equipment_id into v_eq from model_equipment m join equipment q using (equipment_id) where q.process = r.process and q.active and v_st ->> m.equipment_id = r.give
      order by (m.base_model = r.want) desc, m.equipment_id desc limit 1;
      select coalesce(min(s.start_at) filter (where not exists (select 1 from v_plan_slot_seat y where y.day = d - 1 and y.furnace = s.furnace and y.model_id = r.want)), min(s.start_at)) into v_at
      from v_plan_slot_seat s where s.day = d and s.model_id = r.want;
      v_at := v_at - r.jc_min * interval '1 minute' + case r.process when '가공' then -interval '184 minutes' when '필름포장' then interval '370 minutes' else interval '390 minutes' end;
      v_want := v_want || fn_job_plan_put(v_eq, r.give, r.want, d, v_at); v_st := v_st || jsonb_build_object(v_eq, r.want); n := n + 1;
    end loop;
  end loop;
  delete from job_change where status = '예정' and not (id = any(v_want));
  return n;
end $$;
create or replace function fn_job_plan_put(p_eq text, p_from text, p_to text, p_day date, p_at timestamptz) returns bigint language plpgsql as $$
declare v_id bigint; v_why text;
begin
  select id into v_id from job_change where kind = '계획' and equipment_id = p_eq and plan_day = p_day and to_model = p_to and status in ('예정', '취소') order by status desc limit 1;
  select string_agg(format('%s %s → %s박스', z.model_id, coalesce((select y.lots from prod_plan y where y.plan_date = p_day - 1 and y.model_id = z.model_id), 0), z.lots), ' · ' order by z.model_id) into v_why from prod_plan z where z.plan_date = p_day;
  if v_id is not null then
    update job_change set plan_at = p_at, from_model = p_from, reason = v_why where id = v_id and status = '예정' and (plan_at, from_model, reason) is distinct from (p_at, p_from, v_why);
  else
    insert into job_change(equipment_id, from_model, to_model, reason, ordered_by, status, kind, plan_day, plan_at) values (p_eq, p_from, p_to, v_why, 'W-301', '예정', '계획', p_day, p_at) returning id into v_id;
  end if;
  return v_id;
end $$;

-- 예정 시각이 되면 투입을 막고 [보전](열처리는 [제조])의 할 일로 올린다
create or replace function fn_job_plan_open() returns int language plpgsql as $$
declare n int;
begin
  update job_change j set status = '교체 대기', ordered_at = now()
  from equipment e where e.equipment_id = j.equipment_id and j.status = '예정' and j.plan_at <= now() and e.status <> '정지' and not fn_job_changing(j.equipment_id)
    and not (e.process = '열처리' and exists (select 1 from sim_slot x join lot l on l.box_id = x.lot_id                 -- 이 로에서 돌릴 이전 모델이 남아 있으면 기다린다
                                              where x.furnace = j.equipment_id and x.model_id = j.from_model and x.day < j.plan_day and l.status in ('가공', '열처리')));
  get diagnostics n = row_count;
  return n;
end $$;

-- 날짜별 로 배정 바꾸기 → 생산계획 박스 수와 스케줄표가 같이 바뀐다
create or replace function fn_plan_furnace_set(p_day date, p_furnace text, p_model text, p_worker text, p_reason text) returns text language plpgsql as $$
declare v_old text; n int; v_name text;
begin
  perform fn_need_dept(p_worker, array['생산관리'], '모델 배분 변경');
  if coalesce(btrim(p_reason), '') = '' then raise exception '바꾸는 사유를 입력하세요'; end if;
  select name into v_name from equipment where equipment_id = p_furnace and process = '열처리';
  if v_name is null or not exists (select 1 from heat_recipe where model_id = p_model) then raise exception '열처리기와 제품을 선택하세요'; end if;
  if fn_plan_frozen(p_day) then raise exception '확정 구간(오늘 · 내일)은 배분을 바꿀 수 없습니다 · 잡체인지 준비 시간이 필요합니다'; end if;
  if p_day > fn_plan_until() or not exists (select 1 from prod_plan where plan_date = p_day) then raise exception '% 계획은 아직 발행 전입니다 (매주 금요일 14시에 다음 주 계획 발행)', p_day; end if;
  select min(model_id), count(*) into v_old, n from sim_slot where day = p_day and furnace = p_furnace and seq <= 3;
  if v_old = p_model then raise exception '%은(는) 이미 그날 % 배정입니다', v_name, p_model; end if;
  if (select count(distinct furnace) from sim_slot where day = p_day and seq <= 3 and model_id = v_old) < 2 then raise exception '%을(를) 바꾸면 그날 %을(를) 돌릴 로가 남지 않습니다', v_name, v_old; end if;
  if exists (select 1 from sim_slot where day = p_day and furnace = p_furnace and seq <= 3 and lot_id is not null and not fn_box_waiting(lot_id)) then raise exception '이미 가공을 시작한 박스가 있습니다'; end if;
  update sim_slot set lot_id = null, model_id = p_model where day = p_day and furnace = p_furnace and seq <= 3;                      -- 안 쓰는 원장은 창고에 남는다
  insert into prod_plan_log(plan_date, model_id, old_lots, new_lots, set_by, reason, frozen)
  select plan_date, model_id, lots, case when model_id = p_model then lots + n else greatest(0, lots - n) end, p_worker, btrim(p_reason), false from prod_plan where plan_date = p_day and model_id in (p_model, v_old);
  update prod_plan set lots = case when model_id = p_model then lots + n else greatest(0, lots - n) end, set_by = p_worker, set_at = now(), note = btrim(p_reason) where plan_date = p_day and model_id in (p_model, v_old);
  perform fn_plan_build(p_day); perform fn_job_plan();
  return format('%s %s · %s → %s · 잡체인지 스케줄표를 다시 짰습니다', p_day, v_name, v_old, p_model);
end $$;

-- 지시 · 완료 · 취소: 열처리기는 기구가 아니라 조건을 바꾼다
create or replace function fn_job_change_order(p_equipment text, p_model text, p_worker text, p_reason text) returns text language plpgsql as $$
declare e equipment%rowtype; m model_equipment%rowtype; v_heat boolean; v_left boolean;
begin
  select * into e from equipment where equipment_id = p_equipment for update;
  v_heat := e.process = '열처리';
  select * into m from model_equipment where equipment_id = p_equipment;
  if v_heat then select equipment_id, model_id into m.equipment_id, m.model_id from furnace_recipe where equipment_id = p_equipment; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '지시한 사람을 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '잡체인지 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '잡체인지 지시');
  if e.equipment_id is null or m.equipment_id is null then raise exception '%은(는) 전용 설비가 아니라 잡체인지가 필요 없습니다', p_equipment; end if;
  if not exists (select 1 from model where model_id = p_model) then raise exception '제품 %이(가) 없습니다', p_model; end if;
  if m.model_id = p_model then raise exception '%은(는) 이미 % %입니다', e.name, p_model, case when v_heat then '조건' else '설비' end; end if;
  if not e.active or e.status = '정지' then raise exception '%은(는) 지금 쓸 수 없는 설비입니다', e.name; end if;
  if fn_job_changing(p_equipment) then raise exception '%은(는) 이미 잡체인지 중입니다 · 교체 완료를 기다리는 중', e.name; end if;
  if v_heat then v_left := exists (select 1 from furnace_recipe x join equipment y using (equipment_id) where x.model_id = m.model_id and y.active and y.status <> '정지' and y.equipment_id <> p_equipment and not fn_job_changing(y.equipment_id));
  else v_left := m.home_model is not distinct from p_model or exists (select 1 from model_equipment x join equipment y using (equipment_id) where x.model_id = m.model_id and y.process = e.process and y.active and y.status <> '정지'
                                                                     and y.equipment_id <> p_equipment and not fn_job_changing(y.equipment_id)); end if;
  if not v_left then raise exception '%을(를) 바꾸면 % % 설비가 하나도 남지 않습니다', e.name, m.model_id, e.process; end if;
  insert into job_change(equipment_id, from_model, to_model, reason, ordered_by) values (p_equipment, m.model_id, p_model, btrim(p_reason), p_worker);
  return e.name || ' · ' || m.model_id || ' → ' || p_model || ' 잡체인지 지시 · 다음: 하던 LOT이 끝나면 ' || case when v_heat then '[제조] 조건 변경' else '[보전] 기구 교체' end;
end $$;

create or replace function fn_job_change_done(p_id bigint, p_worker text, p_note text) returns text language plpgsql as $$
declare j job_change%rowtype; v_lot text; v_name text; v_heat boolean;
begin
  select * into j from job_change where id = p_id for update;
  if j.id is null or j.status <> '교체 대기' then raise exception '교체를 기다리는 잡체인지가 아닙니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '교체한 사람을 선택하세요'; end if;
  select name, process = '열처리' into v_name, v_heat from equipment where equipment_id = j.equipment_id for update;
  perform fn_need_dept(p_worker, case when v_heat then array['제조'] else array['보전'] end, case when v_heat then '열처리 조건 변경' else '기구 교체' end);
  select lot_id into v_lot from process_history where equipment_id = j.equipment_id and ended_at is null and started_at > now() - interval '24 hours' limit 1;
  if v_lot is not null then raise exception '% 안에 LOT %이(가) 있습니다 · 작업이 끝난 뒤 교체하세요', v_name, v_lot; end if;
  if v_heat then update furnace_recipe set model_id = j.to_model, since = now() where equipment_id = j.equipment_id;
  else update model_equipment set model_id = j.to_model, home_model = case when j.kind = '비상' then nullif(coalesce(home_model, j.from_model), j.to_model) end where equipment_id = j.equipment_id; end if;      -- 계획으로 바꾼 것은 되돌릴 제품이 없다
  update equipment set updated_at = now() where equipment_id = j.equipment_id;
  update job_change set status = '교체 완료', done_by = p_worker, done_at = now(), note = nullif(btrim(coalesce(p_note, '')), '') where id = p_id;
  return v_name || case when v_heat then ' 조건 변경 완료 (' || (select round(temp_set) || '℃' from heat_recipe where model_id = j.to_model) || ')' else ' 기구 교체 완료' end || ' · 지금부터 ' || j.to_model || ' 투입';
end $$;

create or replace function fn_job_change_cancel(p_id bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare j job_change%rowtype;
begin
  select * into j from job_change where id = p_id for update;
  if j.id is null or j.status not in ('예정', '교체 대기') then raise exception '취소할 수 있는 잡체인지가 아닙니다'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '잡체인지 취소');
  if (select process from equipment where equipment_id = j.equipment_id) = '열처리' and j.kind = '계획' then raise exception '그날 생산계획이 % 배정이라 조건 변경만 취소할 수 없습니다 · 날짜별 배분을 먼저 바꾸세요', j.to_model; end if;
  update job_change set status = '취소', done_by = p_worker, done_at = now(), note = btrim(p_reason) where id = p_id;
  return j.equipment_id || ' 잡체인지 취소 · 그대로 ' || j.from_model || ' 투입';
end $$;

drop view if exists v_job_change;
create view v_job_change with (security_invoker = true) as
select j.id, j.equipment_id, e.name, e.process, j.from_model, j.to_model, j.reason, j.ordered_by, j.ordered_at, j.status, j.done_by, j.done_at, j.note, s.jc_min,
       (select p.lot_id from process_history p where p.equipment_id = j.equipment_id and p.ended_at is null and p.started_at > now() - interval '24 hours' limit 1) as in_lot,
       round(extract(epoch from coalesce(j.done_at, now()) - j.ordered_at) / 60)::int as took_min, j.kind, j.plan_day, j.plan_at, fn_prod_day(coalesce(j.plan_at, j.ordered_at)) as work_day, fn_shift_of(coalesce(j.plan_at, j.ordered_at)) as shift,
       fn_crew(coalesce(j.plan_at, j.ordered_at)) as crew, case when j.status = '교체 완료' and j.plan_at is not null then round(extract(epoch from j.done_at - j.plan_at) / 60 - s.jc_min)::int end as late_min,
       case when j.status in ('예정', '교체 대기') and e.process <> '열처리' then                                                         -- 보전은 한 조에 한 명이라 겹치면 하나는 기다린다
         (select string_agg(q.name, ', ') from job_change k join equipment q using (equipment_id) join process_std t on t.process = q.process where k.id <> j.id and k.status in ('예정', '교체 대기') and q.process <> '열처리'
            and coalesce(k.plan_at, k.ordered_at) < coalesce(j.plan_at, j.ordered_at) + s.jc_min * interval '1 minute' and coalesce(j.plan_at, j.ordered_at) < coalesce(k.plan_at, k.ordered_at) + t.jc_min * interval '1 minute') end as overlap
from job_change j join equipment e using (equipment_id) left join process_std s on s.process = e.process;
create or replace view v_furnace_recipe with (security_invoker = true) as
select e.equipment_id, e.name, e.status, f.model_id, r.temp_set, r.up_min, r.hold_min, r.cool_min, f.since, fn_job_changing(e.equipment_id) as changing
from equipment e join furnace_recipe f using (equipment_id) join heat_recipe r using (model_id) where e.active;
create or replace view v_equipment as
select e.equipment_id, e.name, e.process, e.status, e.active, m.models, s.std_min, s.jc_min,
       case when m.models is not null then '전용' when e.process = '열처리' then '공용 (조건 변경)' when coalesce(s.jc_min, 0) > 0 then '공용 (잡체인지)' else '공용' end as kind, e.spare,
       f.model_id as recipe_model, r.temp_set as recipe_temp
from equipment e left join process_std s on s.process = e.process
left join (select equipment_id, string_agg(model_id, ', ' order by model_id) as models from model_equipment group by 1) m using (equipment_id)
left join furnace_recipe f using (equipment_id) left join heat_recipe r on r.model_id = f.model_id;

-- 호기 × 순차 불량률을 모델별로 (로가 전용이 아니므로 회차의 모델로 나눈다)
create or replace view v_defect_by_furnace_model with (security_invoker = true) as
select b.model_id, h.equipment_id as furnace, h.seq, sum(a.cells - a.breaks)::int as cells, sum(a.defects_live)::int as defects, round(100.0 * sum(a.defects_live) / nullif(sum(a.cells - a.breaks), 0), 2) as defect_pct, max(a.refreshed_at) as refreshed_at
from agg_heat_run a join heat_run h using (heat_run_id) join lateral (select coalesce((select model_id from raw_box where box_id = h.lot_id), (select model_id from lot where lot_id = h.lot_id)) as model_id) b on true
where h.run_date >= current_date - 30 and not exists (select 1 from heat_run_lot x join lot l using (lot_id) where x.heat_run_id = h.heat_run_id and l.status <> '완료')
group by 1, 2, 3;

-- 5. 투입 막기 · 가상 공장 ----------------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_check_equipment(text,text)', '  select lot_id into v_busy from process_history', '  if v_proc = ''열처리'' and fn_recipe_now(p_equipment) is distinct from v_model then
    raise exception ''인터락: %은(는) 지금 % 조건입니다 · 모델 %은(는) 조건을 바꾼 뒤 투입'', p_equipment, coalesce(fn_recipe_now(p_equipment), ''없음''), v_model; end if;
  select lot_id into v_busy from process_history', 'fn_recipe_now'],
    ['fn_start_heat_run(text,text,numeric)', 'if not exists (select 1 from model_equipment where model_id = v_model and equipment_id = p_equipment) then', 'if fn_recipe_now(p_equipment) is distinct from v_model then', 'fn_recipe_now'],
    ['fn_amr_order(text,text,bigint,text,timestamptz)', '  if fn_lot_qhold(p_lot) then raise', '  if e.process = ''열처리'' and fn_recipe_now(p_equipment) is distinct from l.model_id then raise exception ''%은(는) 지금 % 조건이라 % LOT을 보낼 수 없습니다'', p_equipment, fn_recipe_now(p_equipment), l.model_id; end if;
  if fn_lot_qhold(p_lot) then raise', 'fn_recipe_now'],
    ['fn_scan(text,text,text)', '        and not exists (select 1 from v_clean_status c', '        and (l.status <> ''열처리'' or fn_recipe_now(e.equipment_id) = l.model_id) and not fn_job_changing(e.equipment_id)
        and not exists (select 1 from v_clean_status c', 'fn_recipe_now'],
    ['fn_sim_handover()', 'from equipment e join model_equipment m using (equipment_id) where e.process = ''열처리'' and e.active and m.model_id = b.model_id', 'from equipment e where e.process = ''열처리'' and e.active and fn_recipe_now(e.equipment_id) = b.model_id', 'fn_recipe_now'],
    ['fn_sim_handover()', 'e.equipment_id limit 1)) into v_f', 'e.equipment_id limit 1), fn_furnace_for(b.model_id, current_date)) into v_f', 'fn_furnace_for'],
    ['fn_sim_makeup()', 'case when m.model_id = ''DP-B200'' then ''HT-03'' else ''HT-01'' end', 'fn_furnace_for(m.model_id, m.plan_date)', 'fn_furnace_for'],
    ['fn_plan_build(date)', '(select min(m.equipment_id) from model_equipment m join equipment q using (equipment_id) where m.model_id = k.model_id and q.process = ''열처리'')', 'fn_furnace_for(k.model_id, p_date)', 'fn_furnace_for'],
    ['fn_plan_set(date,text,integer,text,text,text)', '(전용 열처리기 × 3순차)', '(그날 배정된 열처리기 × 3순차)', '그날 배정된'],
    ['fn_plan_set(date,text,integer,text,text,text)', '  perform fn_plan_build(p_date);', '  perform fn_plan_build(p_date); perform fn_job_plan();', 'fn_job_plan'],
    ['fn_sim_flow()', '(w.furnace is null or w.furnace = m.equipment_id)', '(w.process <> ''열처리'' or (fn_recipe_now(m.equipment_id) = w.model_id and (w.furnace is null or w.furnace = m.equipment_id or fn_recipe_now(w.furnace) is distinct from w.model_id)))', 'fn_recipe_now'],
    ['fn_sim_tick()', 'case when sl.furnace = ''HT-03'' then ''DP-B200'' else ''DP-A100'' end', 'sl.model_id', 'v_model := sl.model_id'],
    ['fn_sim_tick()', 'case when sl.furnace = ''HT-03'' then ''-B'' else ''-A'' end', 'case when sl.model_id = ''DP-B200'' then ''-B'' else ''-A'' end', 'sl.model_id = ''DP-B200'''],
    ['fn_sim_tick()', 'v_qty_a := 2850 +', 'v_qty_a := 475 * greatest(1, (select count(*) from v_plan_slot_seat z where z.day = sl.day and z.model_id = ''DP-A100'')::int) +', 'v_qty_a := 475'],
    ['fn_sim_tick()', 'v_qty_b := 1425 +', 'v_qty_b := 475 * greatest(1, (select count(*) from v_plan_slot_seat z where z.day = sl.day and z.model_id = ''DP-B200'')::int) +', 'v_qty_b := 475'],
    ['fn_sim_tick()', '  perform fn_sim_job_change(); ', '  if extract(minute from now()) < 10 then perform fn_job_plan(); end if; perform fn_job_plan_open();      -- 생산계획 → 잡체인지 스케줄표
  perform fn_sim_job_change(); ', 'fn_job_plan_open'],
    ['fn_sim_job_change()', '''지그 가이드 · 흡착 패드 교체 · 시운전 확인''', 'case when j.process = ''열처리'' then ''조건 불러오기 · 온도 도달 확인'' else ''지그 가이드 · 흡착 패드 교체 · 시운전 확인'' end', '온도 도달'],
    ['fn_sim_job_change()', 'perform fn_job_change_done(j.id, fn_on(''정비'', now())', 'perform fn_job_change_done(j.id, fn_on(case when j.process = ''열처리'' then ''작업자'' else ''정비'' end)', 'fn_on(case when j.process'],
    ['fn_sim_job_change()', 'where to_model = s.model_id and status = ''교체 대기'')', 'where to_model = s.model_id and status = ''교체 대기'' and equipment_id like ''CUT-%'')', 'equipment_id like ''CUT-%''']
  ] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '065: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 6. 이미 발행한 계획에도 목 · 금 B200 증가분을 넣고 스케줄표를 짠다 ---------------------------------------------------
do $$ declare d date; begin
  for d in select distinct day from sim_slot where seq <= 3 and not fn_plan_frozen(day) and day <= fn_plan_until() and extract(isodow from day) in (4, 5) order by 1 loop
    continue when not exists (select 1 from prod_plan where plan_date = d) or exists (select 1 from sim_slot where day = d and furnace = 'HT-02' and model_id = 'DP-B200');
    perform fn_plan_furnace_set(d, 'HT-02', 'DP-B200', 'W-301', '목 · 금 B200 수주 증가분 반영');
  end loop;
  update sim_slot set model_id = fn_plan_mix_model(day, furnace) where day > fn_plan_until() and lot_id is null and seq <= 3;
  perform fn_job_plan();
end $$;

-- 7. 권한 ---------------------------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['heat_recipe', 'furnace_recipe'] loop
    execute format('alter table %I enable row level security', t); execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
  end loop;
end $$;
grant select (worker_id, name, role, dept, crew, active) on worker to anon;
grant select on heat_recipe, furnace_recipe, v_job_change, v_furnace_recipe, v_duty_now, v_crew_calendar, v_equipment, v_defect_by_furnace_model to anon;
