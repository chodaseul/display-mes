-- =====================================================================
-- Display MES · 006 공정 작업 (작업 시작 → HOLD/재개 → 작업 종료)
-- 선행: 001 ~ 005  (fn_simulate()를 다시 돌렸으면 맨 아래 sync만 다시 실행)
-- 다시 돌려도 안전
--
--   LOT 흐름 : 원장 입고 → 가공 → 열처리 → 외관검사 → 필름포장 → 포장검사 → 포장·출하 → 완료
--   lot.status = LOT이 지금 있는 공정 (대기 또는 진행 중). 진행 중 = 열린 작업(process_history.ended_at null)
--   지그는 공정이 끝날 때 자동으로 바뀐다
--     가공 종료     → 가상 셀 500개 생성 + 사용 가능 지그 5개에 좌석 배정 → 지그 '사용 중'
--     열처리 시작   → 인터락 (모델-호기, 지그 상태) → 열처리 태그
--     필름포장 종료 → QR 발번 + 지그 하차 → 지그 '세척 대기'
--     지그 세척     → 세척 대기 → 세척 중 → 검사 대기 → 틀어짐 검사 → 사용 가능 / 사용 금지
-- =====================================================================

-- ---------------------------------------------------------------
-- 1. 작업 실적 테이블 확장 (포켓몬빵 MES의 production 과 같은 역할)
-- ---------------------------------------------------------------
alter table process_history add column if not exists status     text not null default '완료';
alter table process_history add column if not exists loss_qty   integer;
alter table process_history add column if not exists hold_min   numeric(8,1) not null default 0;
alter table process_history add column if not exists hold_since timestamptz;
alter table process_history add column if not exists note       text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'process_history_status_check') then
    alter table process_history add constraint process_history_status_check check (status in ('진행','HOLD','완료'));
  end if;
end $$;
create unique index if not exists ux_process_open on process_history(lot_id) where ended_at is null;  -- LOT 하나에 열린 작업 1개

-- 지그 상태에 '세척 중' 추가
alter table carrier drop constraint if exists carrier_status_check;
alter table carrier add constraint carrier_status_check check (status in
  ('사용 중','세척 대기','세척 중','검사 대기','사용 가능','사용 금지'));

-- 지그 세척 작업 (지그 여러 개를 한 번에 세척기에 넣는다)
create table if not exists jig_wash (
  wash_id        bigint generated always as identity primary key,
  carriers       text[] not null,
  equipment_id   text references equipment(equipment_id),
  worker_id      text references worker(worker_id),
  started_at     timestamptz not null default now(),
  ended_at       timestamptz
);

-- 라우팅
create or replace function fn_next_process(p text) returns text language sql immutable as $$
  select case p when '원장 입고' then '가공' when '가공' then '열처리' when '열처리' then '외관검사'
                when '외관검사' then '필름포장' when '필름포장' then '포장검사' when '포장검사' then '포장·출하'
                when '포장·출하' then '완료' end
$$;

-- ---------------------------------------------------------------
-- 2. 원장 입고 (LOT 생성) — 셀은 아직 없다. 가공이 끝나야 생긴다
-- ---------------------------------------------------------------
create or replace function fn_receive_lot(p_model text, p_order text default null)
returns text language plpgsql as $$
declare v_n int; v_lot text;
begin
  select count(*) + 1 into v_n from lot where created_at::date = current_date;
  v_lot := 'L-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
  while exists (select 1 from lot where lot_id = v_lot) loop
    v_n := v_n + 1; v_lot := 'L-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
  end loop;
  insert into lot(lot_id, model_id, order_no, status) values (v_lot, p_model, p_order, '가공');
  return v_lot;
end $$;

-- 가공 종료: 가상 셀 생성 + 지그 5개 좌석 배정 (이미 셀이 있으면 건너뜀)
create or replace function fn_load_cells(p_lot text)
returns integer language plpgsql as $$
declare v_carriers text[]; s int; p int; v_cell text;
begin
  if exists (select 1 from cell where lot_id = p_lot) then return 0; end if;
  select array_agg(carrier_id order by carrier_id) into v_carriers
  from (select carrier_id from carrier where status = '사용 가능' order by use_count, carrier_id limit 5) c;
  if coalesce(array_length(v_carriers, 1), 0) < 5 then
    raise exception '인터락: 사용 가능한 지그가 5개 미만 (LOT 1개 = 지그 5개). 지그 세척·검사를 먼저';
  end if;
  for s in 1..50 loop
    insert into sheet values (p_lot, s) on conflict do nothing;
    for p in 1..10 loop
      v_cell := p_lot || '-' || lpad(s::text, 2, '0') || '-' || lpad(p::text, 2, '0');
      insert into cell(cell_id, lot_id, sheet_no, pos) values (v_cell, p_lot, s, p);
      insert into slot_history(cell_id, carrier_id, row_no, col_no)
      values (v_cell, v_carriers[(s - 1) / 10 + 1], (s - 1) % 10 + 1, p);
    end loop;
  end loop;
  update carrier set status = '사용 중', use_count = use_count + 1, updated_at = now()
  where carrier_id = any(v_carriers);
  return 500;
end $$;

-- 불량은 어느 공정에서든 등록할 수 있게
alter table inspection drop constraint if exists inspection_process_check;
alter table inspection add constraint inspection_process_check check (process in ('가공','열처리','외관검사','필름포장','포장검사','포장·출하'));

-- 작업자가 입력한 불량 수량만큼 정상 셀을 불량 처리 (어느 셀인지는 시연용으로 무작위)
-- 파손(BRK)은 지그 좌석에서 깨진 것 → fn_break 로 좌석 당김까지
create or replace function fn_mark_defects(p_lot text, p_process text, p_code text, p_qty int)
returns integer language plpgsql as $$
declare v_n int := 0; r record;
begin
  if coalesce(p_qty, 0) <= 0 then return 0; end if;
  if p_code = 'BRK' then
    for i in 1..p_qty loop
      select h.carrier_id, h.row_no, h.col_no into r
      from slot_history h join cell c using (cell_id)
      where c.lot_id = p_lot and h.valid_to is null and c.status = '정상' order by random() limit 1;
      exit when r.carrier_id is null;
      perform fn_break(r.carrier_id, r.row_no, r.col_no,
                       (select equipment_id from process_history where lot_id = p_lot and ended_at is null));
      v_n := v_n + 1;
    end loop;
    return v_n;
  end if;
  with pick as (
    select cell_id from cell where lot_id = p_lot and status = '정상' order by random() limit p_qty
  ), upd as (
    update cell c set status = '불량' from pick where c.cell_id = pick.cell_id returning c.cell_id
  )
  insert into inspection(cell_id, process, result, defect_code) select cell_id, p_process, '불량', p_code from upd;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- ---------------------------------------------------------------
-- 3. 작업 시작 / HOLD / 재개 / 종료
-- ---------------------------------------------------------------
create or replace function fn_work_start(p_lot text, p_equipment text, p_worker text)
returns text language plpgsql as $$
declare v_proc text; v_in int; v_tag text;
begin
  select status into v_proc from lot where lot_id = p_lot;
  if v_proc is null then raise exception 'LOT % 없음', p_lot; end if;
  if v_proc = '완료' then raise exception 'LOT %은(는) 이미 완료', p_lot; end if;
  if exists (select 1 from process_history where lot_id = p_lot and ended_at is null) then
    raise exception 'LOT %은(는) 이미 작업 중', p_lot;
  end if;
  if not exists (select 1 from equipment where equipment_id = p_equipment and process = v_proc) then
    raise exception '인터락: % 은(는) % 설비가 아니다', p_equipment, v_proc;
  end if;
  if (select status from equipment where equipment_id = p_equipment) = '정지' then
    raise exception '인터락: % 정지 중', p_equipment;
  end if;

  if v_proc = '가공' then
    v_in := 500;
    if not exists (select 1 from cell where lot_id = p_lot)
       and (select count(*) from carrier where status = '사용 가능') < 5 then
      raise exception '인터락: 사용 가능한 지그가 5개 미만. 가공을 끝내도 실을 지그가 없다';
    end if;
  else
    select count(*) into v_in from cell where lot_id = p_lot and status = '정상';
  end if;

  if v_proc = '열처리' and not exists (select 1 from heat_run where lot_id = p_lot) then
    v_tag := fn_start_heat_run(p_lot, p_equipment);           -- 인터락 2개 + 열처리 태그
  end if;

  insert into process_history(lot_id, process, equipment_id, in_qty, worker_id, status)
  values (p_lot, v_proc, p_equipment, v_in, p_worker, '진행');
  update cell set current_process = v_proc where lot_id = p_lot and status = '정상';
  return v_proc || ' 시작' || coalesce(' · 열처리 태그 ' || v_tag, '');
end $$;

create or replace function fn_work_hold(p_lot text, p_reason text default null)
returns text language plpgsql as $$
begin
  update process_history set status = 'HOLD', hold_since = now(),
         note = concat_ws(' / ', note, 'HOLD: ' || coalesce(p_reason, '사유 없음'))
  where lot_id = p_lot and ended_at is null and status = '진행';
  if not found then raise exception '진행 중인 작업이 아니다'; end if;
  update lot set hold = true, hold_reason = p_reason where lot_id = p_lot;
  return 'HOLD';
end $$;

create or replace function fn_work_resume(p_lot text)
returns text language plpgsql as $$
begin
  update process_history
     set status = '진행', hold_min = hold_min + round(extract(epoch from now() - hold_since) / 60.0, 1), hold_since = null
  where lot_id = p_lot and ended_at is null and status = 'HOLD';
  if not found then raise exception 'HOLD 상태가 아니다'; end if;
  update lot set hold = false, hold_reason = null where lot_id = p_lot;
  return '재개';
end $$;

-- 종료: p_defects = {"SCR": 3, "DOT": 1}  → 불량 처리 → 공정별 후속 처리 → 다음 공정으로
create or replace function fn_work_end(p_lot text, p_defects jsonb default '{}'::jsonb, p_note text default null)
returns text language plpgsql as $$
declare
  v_id bigint; v_proc text; v_in int; v_out int; v_loss int; k text; v_extra text := '';
begin
  select id, process, in_qty into v_id, v_proc, v_in
  from process_history where lot_id = p_lot and ended_at is null;
  if v_id is null then raise exception '작업 중이 아니다. 먼저 작업 시작'; end if;
  if (select status from process_history where id = v_id) = 'HOLD' then raise exception 'HOLD 중. 재개 후 종료'; end if;

  if v_proc = '가공' then
    perform fn_load_cells(p_lot);
    v_extra := ' · 셀 500개 생성 · 지그 5개 배정';
  end if;

  for k in select jsonb_object_keys(coalesce(p_defects, '{}'::jsonb)) loop
    perform fn_mark_defects(p_lot, v_proc, k, (p_defects ->> k)::int);
  end loop;

  if v_proc = '열처리' then
    update heat_run set ended_at = now() where lot_id = p_lot and ended_at is null;
  elsif v_proc = '필름포장' then
    v_extra := ' · QR ' || fn_film_pack_lot(p_lot) || '개 발번 · 지그 세척 대기로';
  elsif v_proc = '포장·출하' then
    v_extra := ' · 출하 ' || fn_ship_lot(p_lot) || '셀';
  end if;

  select count(*) into v_out from cell where lot_id = p_lot and status in ('정상','출하');
  v_loss := greatest(v_in - v_out, 0);
  update process_history set ended_at = now(), status = '완료', out_qty = v_out, loss_qty = v_loss,
         note = concat_ws(' / ', note, p_note)
  where id = v_id;

  update lot set status = fn_next_process(v_proc) where lot_id = p_lot;
  update cell set current_process = fn_next_process(v_proc) where lot_id = p_lot and status = '정상';
  return v_proc || ' 종료 · In ' || v_in || ' / Loss ' || v_loss || ' / Out ' || v_out || v_extra;
end $$;

-- ---------------------------------------------------------------
-- 4. 지그 세척 작업 · 틀어짐 검사
-- ---------------------------------------------------------------
create or replace function fn_wash_start(p_count int, p_worker text, p_equipment text default 'CL-01')
returns text language plpgsql as $$
declare v_jigs text[]; v_id bigint;
begin
  select array_agg(carrier_id order by updated_at) into v_jigs
  from (select carrier_id, updated_at from carrier where status = '세척 대기' order by updated_at limit p_count) c;
  if v_jigs is null then raise exception '세척 대기 지그가 없다'; end if;
  insert into jig_wash(carriers, equipment_id, worker_id) values (v_jigs, p_equipment, p_worker) returning wash_id into v_id;
  update carrier set status = '세척 중', updated_at = now() where carrier_id = any(v_jigs);
  return '세척 #' || v_id || ' 시작 · 지그 ' || array_length(v_jigs, 1) || '개';
end $$;

create or replace function fn_wash_end(p_wash bigint)
returns text language plpgsql as $$
declare v_jigs text[];
begin
  update jig_wash set ended_at = now() where wash_id = p_wash and ended_at is null returning carriers into v_jigs;
  if v_jigs is null then raise exception '진행 중인 세척이 아니다'; end if;
  update carrier set status = '검사 대기', last_cleaned_at = now(), updated_at = now() where carrier_id = any(v_jigs);
  return '세척 #' || p_wash || ' 종료 · 지그 ' || array_length(v_jigs, 1) || '개 검사 대기로';
end $$;

-- ---------------------------------------------------------------
-- 5. 조회 뷰
-- ---------------------------------------------------------------
-- 공정별 대기/진행 LOT (작업 화면 목록)
create or replace view v_work_queue with (security_invoker = true) as
select l.lot_id, l.model_id, l.status as process,
       case when p.id is null then '대기' else p.status end as work_status,
       p.equipment_id, p.worker_id, w.name as worker_name, p.started_at, p.in_qty, p.hold_min,
       round(extract(epoch from now() - p.started_at) / 60.0)::int as elapsed_min,
       (select count(*) from cell c where c.lot_id = l.lot_id and c.status = '정상')::int as good_cells,
       l.created_at
from lot l
left join process_history p on p.lot_id = l.lot_id and p.ended_at is null
left join worker w on w.worker_id = p.worker_id
where l.status <> '완료';

-- 작업 실적 (끝난 작업)
create or replace view v_work_done with (security_invoker = true) as
select p.id, p.lot_id, l.model_id, p.process, p.equipment_id, w.name as worker_name,
       p.started_at, p.ended_at,
       round(extract(epoch from p.ended_at - p.started_at) / 60.0 - p.hold_min, 1) as work_min,
       p.hold_min, p.in_qty, p.loss_qty, p.out_qty, p.note
from process_history p join lot l using (lot_id) left join worker w on w.worker_id = p.worker_id
where p.ended_at is not null;

grant select on jig_wash to anon;
alter table jig_wash enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'jig_wash' and policyname = 'dashboard_read') then
    create policy dashboard_read on jig_wash for select to anon using (true);
  end if;
end $$;
grant select on process_history to anon;
alter table process_history enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'process_history' and policyname = 'dashboard_read') then
    create policy dashboard_read on process_history for select to anon using (true);
  end if;
end $$;
grant select on v_work_queue, v_work_done to anon;

-- ---------------------------------------------------------------
-- 6. sync: 시뮬레이션으로 이미 열처리에 들어간 오늘 LOT을 '진행 중' 작업으로 맞춘다
-- ---------------------------------------------------------------
insert into process_history(lot_id, process, equipment_id, in_qty, worker_id, status, started_at)
select h.lot_id, '열처리', h.equipment_id,
       (select count(*) from cell c where c.lot_id = h.lot_id and c.status = '정상'), 'W-001', '진행', h.started_at
from heat_run h join lot l using (lot_id)
where l.status = '열처리' and h.ended_at is null
  and not exists (select 1 from process_history p where p.lot_id = h.lot_id and p.ended_at is null);
