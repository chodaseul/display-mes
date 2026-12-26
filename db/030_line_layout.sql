-- =====================================================================
-- Display MES · 030 · 생각하고 만든 라인: 공정별 설비 대수 · 모델 전용 설비 · 납기 우선
--   전: 공정마다 똑같이 3대, 1호기에서 나온 LOT 은 끝까지 1호기 → 줄도 고를 일도 없음
--   후: 소요시간 · 잡체인지로 계산한 12대 (설비 대수 화면의 추천값)
--       가공 A100 2 · B200 1 / 열처리 A100 2 · B200 1 / 외관검사 공용 1
--       필름포장 A100 1 · B200 1 / 포장검사 A100 1 · B200 1 / 포장·출하 공용 1
--   · 기구를 바꿔야 하는 공정은 모델 전용 설비로 나눈다 → 잡체인지 0번 (공용이면 하루 십여 번)
--   · 한 설비에는 LOT 하나만 · 전용이 아닌 모델은 투입 불가 (인터락)
--   · 줄이 서면 납기 급한 LOT 부터, 같으면 먼저 온 LOT 부터
--   · 가상 공장도 정해진 시간표가 아니라 '비어 있는 설비 + 납기 순서' 로 흐른다
--   ※ 안 쓰는 설비는 지우지 않고 active = false (과거 기록 유지)
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

-- 1. 설비 구성 -----------------------------------------------------------------
alter table equipment add column if not exists active boolean not null default true;

create table if not exists process_std (            -- 공정 기준: 소요시간 · 잡체인지 (가정값, 설비 대수 화면과 같은 값)
  process text primary key,
  std_min int not null check (std_min > 0),          -- LOT 1개(500셀)
  jc_min  int not null default 0                     -- 모델이 바뀔 때 기구 교체 시간
);
insert into process_std values ('가공', 240, 40), ('열처리', 360, 60), ('외관검사', 50, 0), ('필름포장', 100, 60),
                               ('포장검사', 150, 20), ('포장·출하', 60, 0), ('세정', 30, 0)
on conflict (process) do nothing;

do $$
begin
  if exists (select 1 from model_equipment where equipment_id = 'FP-01') then return; end if;     -- 이미 적용됨
  insert into model_equipment(model_id, equipment_id) values
    ('DP-A100', 'CUT-01'), ('DP-A100', 'CUT-02'), ('DP-B200', 'CUT-03'),
    ('DP-A100', 'FP-01'),  ('DP-B200', 'FP-02'),
    ('DP-A100', 'PI-01'),  ('DP-B200', 'PI-02');
  update equipment set active = false where equipment_id in ('VI-02', 'VI-03', 'FP-03', 'PI-03', 'PK-02', 'PK-03');
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now())
  where status <> '해제' and grade <> '상' and equipment_id in (select equipment_id from equipment where not active);
  update equipment set status = '가동' where not active and status <> '가동';
end $$;

insert into app_config(key, value) values ('line_layout_at', now()::text) on conflict (key) do nothing;    -- 이 구성으로 돌기 시작한 시각 (실적 비교용)

drop view if exists v_equipment;      -- 031 이 칸을 더하므로, 다시 실행할 때 충돌하지 않게
create view v_equipment with (security_invoker = true) as
select e.equipment_id, e.name, e.process, e.status, e.active,
       m.models,                                                 -- null = 공용
       s.std_min, s.jc_min,
       case when m.models is not null then '전용' when coalesce(s.jc_min, 0) > 0 then '공용 (잡체인지)' else '공용' end as kind
from equipment e
left join process_std s on s.process = e.process
left join (select equipment_id, string_agg(model_id, ', ' order by model_id) as models from model_equipment group by 1) m using (equipment_id);

-- 2. 인터락: 미사용 · 모델 전용 · 한 설비에 LOT 하나 ------------------------------------------
create or replace function fn_check_equipment(p_lot text, p_equipment text) returns void language plpgsql as $$
declare v_model text; v_proc text; v_ok text; v_busy text;
begin
  select model_id, status into v_model, v_proc from lot where lot_id = p_lot;
  if not (select active from equipment where equipment_id = p_equipment) then
    raise exception '인터락: % 은(는) 지금 쓰지 않는 설비', p_equipment;
  end if;
  if exists (select 1 from model_equipment where equipment_id = p_equipment)
     and not exists (select 1 from model_equipment where equipment_id = p_equipment and model_id = v_model) then
    select string_agg(m.equipment_id, ', ' order by m.equipment_id) into v_ok
    from model_equipment m join equipment e using (equipment_id) where m.model_id = v_model and e.process = v_proc and e.active;
    raise exception '인터락: 모델 %은(는) % 투입 불가 · 전용 설비 %', v_model, p_equipment, coalesce(v_ok, '없음');
  end if;
  select lot_id into v_busy from process_history                  -- 하루 넘게 열려 있는 작업은 방치로 보고 막지 않는다
  where equipment_id = p_equipment and ended_at is null and started_at > now() - interval '24 hours' limit 1;
  if v_busy is not null then raise exception '인터락: % 작업 중 (LOT %)', p_equipment, v_busy; end if;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_work_start(text,text,text)'::regprocedure), chr(13), '');
  if position('fn_check_equipment' in src) = 0 then
    src := replace(src, '  if v_type = ''REWORK'' and v_proc = ''세정'' then', E'  perform fn_check_equipment(p_lot, p_equipment);\n  if v_type = ''REWORK'' and v_proc = ''세정'' then');
    if position('fn_check_equipment' in src) = 0 then raise exception 'fn_work_start 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 3. 대기 순서: 납기 → 도착 ----------------------------------------------------------
create or replace function fn_lot_due(p_lot text) returns date language sql stable as $$
  select coalesce((select o.due_date from lot l join sales_order o on o.order_no = l.order_no where l.lot_id = p_lot),
                  (select min(o.due_date) from rework_lot_cell rc join cell c on c.cell_id = rc.cell_id     -- REWORK LOT 은 원래 LOT 의 가장 급한 납기
                   join lot l on l.lot_id = c.lot_id join sales_order o on o.order_no = l.order_no where rc.rlot_id = p_lot))
$$;
create or replace function fn_lot_ready(p_lot text) returns timestamptz language sql stable as $$
  select greatest(coalesce((select max(ended_at) from process_history where lot_id = p_lot), (select created_at from lot where lot_id = p_lot)),
                  (select max(released_at) from quality_hold where lot_id = p_lot and kind = 'LOT'))
$$;

create or replace view v_work_queue with (security_invoker = true) as
select l.lot_id, l.model_id, l.status as process,
       case when p.id is null then '대기' else p.status end as work_status,
       p.equipment_id, p.worker_id, w.name as worker_name, p.started_at, p.in_qty, p.hold_min,
       round(extract(epoch from now() - p.started_at) / 60.0)::int as elapsed_min,
       (select count(*) from cell c where c.current_lot_id = l.lot_id
          and (c.status in ('정상', '리워크') or (l.lot_type = 'REWORK' and c.status = 'B급 대기')))::int as good_cells,
       l.created_at, l.lot_type,
       q.claims is not null as qhold, q.claims as qhold_claims,
       d.due as due_date, case when p.id is null then d.ready end as ready_at,
       case when p.id is null then row_number() over (partition by l.status, l.model_id, p.id is null order by d.due nulls last, d.ready, l.lot_id) end::int as queue_no
from lot l
left join process_history p on p.lot_id = l.lot_id and p.ended_at is null
left join worker w on w.worker_id = p.worker_id
left join lateral (select string_agg('#' || h.claim_id, ', ' order by h.claim_id) as claims
                   from quality_hold h where h.lot_id = l.lot_id and h.kind = 'LOT' and h.released_at is null) q on true
left join lateral (select fn_lot_due(l.lot_id) as due, fn_lot_ready(l.lot_id) as ready) d on true
where l.status <> '완료';

-- 4. 가상 공장: 끝낼 것 / 시작할 것 중 시각이 빠른 것부터 하나씩 --------------------------------
create or replace function fn_sim_min(p_lot text, p_process text) returns interval language sql stable as $$
  select (s.std_min * (0.85 + (abs(hashtext(p_lot || p_process)) % 31) / 100.0)                              -- ±15%
          * case when l.lot_type = 'REWORK' and p_process <> '세정' then 0.25 else 1 end) * interval '1 minute'  -- 100셀
  from process_std s, lot l where s.process = p_process and l.lot_id = p_lot
$$;

create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
declare x sim_slot%rowtype; v_type text; v_good int; v_def jsonb := '{}'; v_n int; a int; b int; c int; v_code text;
begin
  select * into x from sim_slot where lot_id = p_lot;
  select lot_type into v_type from lot where lot_id = p_lot;
  select count(*) into v_good from cell where current_lot_id = p_lot and status = '정상';
  if p_process = '열처리' then                      -- 파손: 150회 넘은 지그에서 많다
    select round(sum(case when cr.use_count >= 150 then 0.012 else 0.0015 end) + random() - 0.5)::int into v_n
    from slot_history h join cell y using (cell_id) join carrier cr using (carrier_id)
    where y.current_lot_id = p_lot and h.valid_to is null and y.status = '정상';
    v_def := jsonb_build_object('BRK', greatest(coalesce(v_n, 0), 0));
  elsif p_process = '외관검사' then                  -- 외관 불량 1.0% (2호기 3순차 +3.2%) · 이물은 청소가 밀리면 늘어난다
    v_n := round(v_good * (0.010 + case when x.furnace = 'HT-02' and x.seq = 3 then 0.032 else 0 end) * (0.6 + random() * 0.8))::int;
    a := round(v_n * 0.45); b := round(v_n * 0.15); c := round(greatest(v_n - a - b, 0) * fn_sim_dot_factor(p_lot))::int;
    v_def := jsonb_build_object('SCR', a, 'CHP', b, 'DOT', c);
  elsif p_process = '포장검사' then                  -- 포장 불량 약 0.6% · 습도가 높으면 늘어난다
    v_n := greatest(0, round(v_good * 0.006 * fn_sim_film_factor() * (0.5 + random()) + case when v_type = 'REWORK' then random() - 0.5 else 0 end)::int);
    for i in 1..v_n loop
      v_code := (array['FBB','FLF','FWR','STN','FLM','DOT'])[1 + floor(random() * 6)::int];
      v_def := jsonb_set(v_def, array[v_code], to_jsonb(coalesce((v_def ->> v_code)::int, 0) + 1));
    end loop;
  end if;
  perform fn_work_end(p_lot, v_def);
end $$;

create or replace function fn_sim_flow() returns int language plpgsql as $$
declare f record; s record; q record; n int := 0; v_bad text[] := '{}'; v_block text[] := '{}'; v_id bigint; i int := 0;
begin
  -- REWORK LOT: 만들어지고 10분 뒤 이전 QR 을 전부 스캔
  for q in select c.current_lot_id as lot_id, c.current_qr from sim_rework r join lot l using (lot_id) join cell c on c.current_lot_id = l.lot_id
           where l.status = '세정' and r.created_at < now() - interval '10 minutes' and c.status = 'B급 대기' and c.current_qr is not null
             and not fn_lot_qhold(l.lot_id) loop
    begin perform fn_rework_scan(q.lot_id, q.current_qr); exception when others then v_bad := v_bad || q.lot_id; end;
  end loop;

  loop
    i := i + 1; exit when i > 600;
    -- 가장 먼저 끝날 작업 (설비가 멈춰 있으면 끝나지 않는다)
    select p.lot_id, p.process, p.id,
           greatest(p.started_at + fn_sim_min(p.lot_id, p.process) + coalesce(p.hold_min, 0) * interval '1 minute',
                    case when e.updated_at > p.started_at then e.updated_at end) as t
      into f
    from process_history p join lot l using (lot_id) join equipment e on e.equipment_id = p.equipment_id
    where p.ended_at is null and p.status = '진행' and e.status <> '정지' and not (p.lot_id = any(v_bad))
      and (exists (select 1 from sim_slot x where x.lot_id = p.lot_id) or exists (select 1 from sim_rework r where r.lot_id = p.lot_id))
    order by 4 limit 1;

    -- 가장 먼저 시작할 수 있는 (LOT, 설비). 같은 설비 앞에 줄이 섰으면 납기 → 도착 순서
    select w.lot_id, w.process, m.equipment_id, greatest(w.ready, m.free_at, w.plan_at) as t
      into s
    from (select l.lot_id, l.model_id, l.status as process, fn_lot_ready(l.lot_id) as ready, fn_lot_due(l.lot_id) as due,
                 case l.status when '열처리' then x.start_at when '세정' then l.created_at + interval '10 minutes' end as plan_at, case when l.status = '열처리' then x.furnace end as furnace
          from lot l left join sim_slot x on x.lot_id = l.lot_id
          where l.status <> '완료' and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id)
            and (x.lot_id is not null or exists (select 1 from sim_rework r where r.lot_id = l.lot_id))
            and not exists (select 1 from process_history p where p.lot_id = l.lot_id and p.ended_at is null)
            and not (l.lot_type = 'REWORK' and l.status = '세정'
                     and exists (select 1 from cell c where c.current_lot_id = l.lot_id and c.status = 'B급 대기'))) w
    join (select e.equipment_id, e.process, greatest(e.updated_at, (select max(p.ended_at) from process_history p where p.equipment_id = e.equipment_id),
                 (select max(c.cleaned_at) + interval '30 minutes' from clean_log c where c.equipment_id = e.equipment_id)) as free_at
          from equipment e
          where e.active and e.status <> '정지' and not (e.equipment_id = any(v_block))
            and not exists (select 1 from process_history p where p.equipment_id = e.equipment_id and p.ended_at is null
                              and p.started_at > now() - interval '24 hours')) m on m.process = w.process
    where (w.furnace is null or w.furnace = m.equipment_id)
      and (not exists (select 1 from model_equipment d where d.equipment_id = m.equipment_id)
           or exists (select 1 from model_equipment d where d.equipment_id = m.equipment_id and d.model_id = w.model_id))
    order by 4, w.due nulls last, w.ready, w.lot_id, m.free_at limit 1;

    if s.lot_id is not null and s.t <= now() and (f.lot_id is null or s.t < f.t) then
      begin
        perform fn_work_start(s.lot_id, s.equipment_id, case when extract(hour from s.t) between 8 and 19 then 'W-001' else 'W-002' end);
        update process_history set started_at = s.t where lot_id = s.lot_id and ended_at is null;
        if s.process = '열처리' then update heat_run set started_at = s.t where lot_id = s.lot_id; end if;
        n := n + 1;
      exception when others then
        if sqlerrm like '%청소가%' or sqlerrm like '%작업 중%' then v_block := v_block || s.equipment_id; else v_bad := v_bad || s.lot_id; end if;
        raise warning '가상 공장 시작 실패 % %: %', s.lot_id, s.equipment_id, sqlerrm;
      end;
    elsif f.lot_id is not null and f.t <= now() then
      begin
        v_id := f.id;
        perform fn_sim_finish(f.lot_id, f.process);
        update process_history set ended_at = f.t where id = v_id;
        if f.process = '열처리' then update heat_run set ended_at = f.t where lot_id = f.lot_id; end if;
        n := n + 1;
      exception when others then
        v_bad := v_bad || f.lot_id;
        raise warning '가상 공장 종료 실패 % %: %', f.lot_id, f.process, sqlerrm;
      end;
    else exit;
    end if;
  end loop;
  return n;
end $$;

-- REWORK LOT: 구성만 하고 흐름은 fn_sim_flow 가 정규 LOT 과 같은 설비에서 같이 진행한다
create or replace function fn_sim_rework() returns int language plpgsql as $$
declare m text; v text; n int := 0;
begin
  for m in select model_id from model order by 1 loop
    begin
      v := fn_rework_lot_build(m);
      if v is not null then insert into sim_rework(lot_id, created_at) values (v, now()) on conflict do nothing; n := n + 1; end if;
    exception when others then raise warning 'REWORK LOT 구성 실패 %: %', m, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  src := replace(src, 'interval ''7 hours''', 'interval ''5 hours''');      -- 원장 입고: 열처리 계획 5시간 전 (가공 4시간 + 여유 1시간)
  if position('fn_sim_flow' in src) = 0 then
    src := regexp_replace(src, '  for sl in select x\.\* from sim_slot x join lot l.*?\n  end loop;', '  n_step := fn_sim_flow();');
    src := replace(src, 'where status = ''가동'' and split_part(equipment_id', 'where status = ''가동'' and active and split_part(equipment_id');
    src := replace(src, 'where cardinality(fn_fault_safety(comment)) = 0 order by', 'where cardinality(fn_fault_safety(comment)) = 0 and equipment_id in (select equipment_id from equipment where active) order by');
    if position('n_step := fn_sim_flow()' in src) = 0 or position('and active and split_part' in src) = 0 or position('fn_sim_clean' in src) = 0
       or position('from equipment where active) order by' in src) = 0 then
      raise exception 'fn_sim_tick 패치 실패';
    end if;
  end if;
  if position('interval ''5 hours''' in src) = 0 then raise exception 'fn_sim_tick 입고 시각 패치 실패'; end if;
  execute src;
end $$;

grant select on process_std, v_equipment, v_work_queue to anon;
alter table process_std enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'process_std' and policyname = 'dashboard_read') then
    create policy dashboard_read on process_std for select to anon using (true);
  end if;
end $$;
