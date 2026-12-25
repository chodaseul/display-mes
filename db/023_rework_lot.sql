-- =====================================================================
-- Display MES · 023 · B급 재작업을 REWORK LOT 방식으로 [기획 확정]
--
--   1. 판정은 "공정 + 불량 코드"로: 외관검사 불량은 이물 포함 전부 폐기,
--      포장검사의 얼룩 · 이물 · 필름 불량은 B급, 파손 · 이 나감 · 스크래치는 폐기
--   2. 포장검사 B급은 새 QR 없이 'B급 대기'로 분리 → 원래 LOT 은 기다리지 않고 출하 · 완료
--      수량 마감: 투입 = 출하 + 폐기·파손 + B급 분리
--   3. REWORK LOT: 같은 모델끼리(원래 LOT · 날짜 섞어도 됨), 100셀(지그 1개)이 모이거나
--      가장 오래 기다린 셀이 3일 지나면 있는 수량으로 구성 · 번호 R-YYMMDD-NN
--   4. 셀의 원래 LOT(cell.lot_id)은 절대 바꾸지 않는다. 현재 LOT(cell.current_lot_id)을 따로 두고
--      작업 시작/종료 · 출하 · 수량 집계는 현재 LOT 기준
--   5. 경로: 이전 QR 스캔 → 사용 가능 지그 1개에 좌석 배정 → 세정 → 필름포장(새 QR) → 포장검사 → 출하
--      재검사 불량은 다시 B급 대기 · 재작업 2회 초과는 셀 기준으로 세서 폐기
--   6. 출하 수량은 원래 LOT 의 수주에 더한다 (수주 집계는 cell.lot_id 기준)
--   7. LOT 역추적에 원래 LOT + REWORK LOT, 백쉽 기준에 'REWORK LOT'
--   8. 가상 공장도 상태를 직접 고치지 않고 같은 함수를 쓴다 · 기존 기록은 지우지 않는다
-- 선행: 001 ~ 022. 다시 실행해도 안전하다.
-- ⚠ 실행 전 관제 화면 · 5분 공장 장치가 cell · lot 을 읽고 있으면 교착이 날 수 있어 맨 앞에서 표 잠금을 한 번에 잡는다.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. 컬럼 · 상태값
-- ---------------------------------------------------------------------
set lock_timeout = '20s';
lock table lot, cell, process_history, claim, slot_history, inspection, qr_history in access exclusive mode;
alter table cell add column if not exists current_lot_id text references lot(lot_id);
alter table cell add column if not exists bgrade_at   timestamptz;      -- B급 대기로 분리된 시각
alter table cell add column if not exists bgrade_code text;             -- B급 사유 (재작업 이력에 남김)
alter table cell drop constraint if exists cell_status_check;
alter table cell add constraint cell_status_check
  check (status in ('정상','파손','불량','리워크','출하','폐기','B급 대기'));

alter table lot add column if not exists lot_type text not null default '정규';
alter table lot drop constraint if exists lot_lot_type_check;
alter table lot add constraint lot_lot_type_check check (lot_type in ('정규','REWORK'));
alter table lot drop constraint if exists lot_status_check;
alter table lot add constraint lot_status_check
  check (status in ('원장 입고','가공','열처리','외관검사','세정','필름포장','포장검사','포장·출하','완료'));

alter table process_history add column if not exists bgrade_qty integer not null default 0;   -- B급 분리 수량

alter table claim drop constraint if exists claim_cause_type_check;
alter table claim add constraint claim_cause_type_check check (cause_type in ('원장','열처리','포장','지그','재작업','기타'));

-- 현재 LOT: 처음엔 원래 LOT 과 같다
update cell set current_lot_id = lot_id where current_lot_id is null;
create index if not exists ix_cell_current_lot on cell(current_lot_id);
create index if not exists ix_cell_bgrade on cell(status) where status = 'B급 대기';
create or replace function trg_cell_current_lot() returns trigger language plpgsql as $$
begin
  new.current_lot_id := coalesce(new.current_lot_id, new.lot_id);
  return new;
end $$;
drop trigger if exists cell_current_lot on cell;
create trigger cell_current_lot before insert on cell for each row execute function trg_cell_current_lot();

-- ---------------------------------------------------------------------
-- 2. 판정표: 공정 + 불량 코드 → B급 / 폐기
-- ---------------------------------------------------------------------
create table if not exists defect_rule (
  process     text not null,
  defect_code text not null references defect_code(defect_code),
  disposition text not null check (disposition in ('B급','폐기')),
  route       text,
  primary key (process, defect_code)
);
insert into defect_rule(process, defect_code, disposition, route) values
  ('열처리',   'BRK', '폐기', null),
  ('외관검사', 'SCR', '폐기', null),
  ('외관검사', 'CHP', '폐기', null),
  ('외관검사', 'DOT', '폐기', null),
  ('포장검사', 'STN', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'DOT', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'FBB', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'FLF', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'FWR', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'FLM', 'B급',  'REWORK LOT → 세정 → 필름포장'),
  ('포장검사', 'SCR', '폐기', null),
  ('포장검사', 'CHP', '폐기', null),
  ('포장검사', 'BRK', '폐기', null)
on conflict (process, defect_code) do update set disposition = excluded.disposition, route = excluded.route;

create or replace function fn_disposition(p_process text, p_code text) returns text language sql stable as $$
  select coalesce((select disposition from defect_rule where process = p_process and defect_code = p_code), '폐기')
$$;

-- ---------------------------------------------------------------------
-- 3. REWORK LOT 구성 기록 (셀이 어느 REWORK LOT 을 거쳤는지 · 역추적 · 백쉽)
-- ---------------------------------------------------------------------
create table if not exists rework_lot_cell (
  rlot_id     text not null references lot(lot_id),
  cell_id     text not null references cell(cell_id),
  from_lot    text not null,                    -- 배정 직전 현재 LOT (원래 LOT 또는 이전 REWORK LOT)
  assigned_at timestamptz not null default now(),
  scanned_at  timestamptz,
  carrier_id  text,
  primary key (rlot_id, cell_id)
);
create index if not exists ix_rework_lot_cell_cell on rework_lot_cell(cell_id);

-- REWORK LOT 공정 순서: 세정 → 필름포장 → 포장검사 → 포장·출하
create or replace function fn_next_process_lot(p_lot text, p text) returns text language sql stable as $$
  select case when (select lot_type from lot where lot_id = p_lot) = 'REWORK' then
           case p when '세정' then '필름포장' when '필름포장' then '포장검사'
                  when '포장검사' then '포장·출하' when '포장·출하' then '완료' end
         else fn_next_process(p) end
$$;

-- ---------------------------------------------------------------------
-- 4. 포장검사 불량 판정: B급 → 'B급 대기' 분리 (새 QR 없음) / 폐기
-- ---------------------------------------------------------------------
create or replace function fn_rework_or_scrap(p_cell text, p_defect text)
returns text language plpgsql as $$
declare c record; v_disp text; v_name text;
begin
  select * into c from cell where cell_id = p_cell;
  if c.cell_id is null then raise exception '셀 %이 없습니다', p_cell; end if;
  if c.status <> '정상' or c.current_qr is null then
    raise exception '셀 %은(는) 포장검사 판정 대상이 아닙니다 (상태 %, QR %)', p_cell, c.status, coalesce(c.current_qr, '없음');
  end if;
  v_disp := fn_disposition('포장검사', p_defect);
  select name into v_name from defect_code where defect_code = p_defect;
  insert into inspection(cell_id, process, result, defect_code) values (p_cell, '포장검사', '불량', p_defect);

  if v_disp = '폐기' or (select count(*) from rework where cell_id = p_cell) >= 2 then   -- 재작업 2회 초과는 셀 기준 폐기
    update qr_history set status = '대체됨', replaced_at = now() where qr_code = c.current_qr;
    update cell set status = '폐기', current_qr = null where cell_id = p_cell;
    return '폐기: ' || coalesce(v_name, p_defect) || case when v_disp = 'B급' then ' (재작업 2회 초과)' else '' end;
  end if;

  update cell set status = 'B급 대기', bgrade_at = now(), bgrade_code = p_defect where cell_id = p_cell;
  return 'B급 대기: ' || coalesce(v_name, p_defect);
end $$;

-- 작업 종료 때 입력한 불량 수량 처리
create or replace function fn_mark_defects(p_lot text, p_process text, p_code text, p_qty int)
returns integer language plpgsql as $$
declare v_n int := 0; r record; v_disp text;
begin
  if coalesce(p_qty, 0) <= 0 then return 0; end if;
  if p_code = 'BRK' then
    for i in 1..p_qty loop
      select h.carrier_id, h.row_no, h.col_no into r
      from slot_history h join cell c using (cell_id)
      where c.current_lot_id = p_lot and h.valid_to is null and c.status in ('정상', '리워크') order by random() limit 1;
      exit when r.carrier_id is null;
      perform fn_break(r.carrier_id, r.row_no, r.col_no,
                       (select equipment_id from process_history where lot_id = p_lot and ended_at is null));
      v_n := v_n + 1;
    end loop;
    return v_n;
  end if;
  if p_process = '포장검사' then                       -- 셀마다 B급 대기 / 폐기 판정
    for r in select cell_id from cell where current_lot_id = p_lot and status = '정상' and current_qr is not null
             order by random() limit p_qty loop
      perform fn_rework_or_scrap(r.cell_id, p_code);
      v_n := v_n + 1;
    end loop;
    return v_n;
  end if;
  v_disp := fn_disposition(p_process, p_code);           -- 외관검사 등: 판정표대로 (외관 불량은 전부 폐기)
  with pick as (
    select cell_id from cell where current_lot_id = p_lot and status in ('정상', '리워크') order by random() limit p_qty
  ), upd as (
    update cell c set status = case when v_disp = '폐기' then '폐기' else '불량' end
    from pick where c.cell_id = pick.cell_id returning c.cell_id
  )
  insert into inspection(cell_id, process, result, defect_code) select cell_id, p_process, '불량', p_code from upd;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- ---------------------------------------------------------------------
-- 5. 작업 시작 · 종료 · 필름포장 · 출하: 현재 LOT 기준
-- ---------------------------------------------------------------------
create or replace function fn_work_start(p_lot text, p_equipment text, p_worker text)
returns text language plpgsql as $$
declare v_proc text; v_type text; v_in int; v_tag text; v_wait int;
begin
  select status, lot_type into v_proc, v_type from lot where lot_id = p_lot;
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
  if v_type = 'REWORK' and v_proc = '세정' then
    select count(*) into v_wait from cell where current_lot_id = p_lot and status = 'B급 대기';
    if v_wait > 0 then raise exception '인터락: 이전 QR 스캔 · 지그 좌석 배정이 안 된 셀이 %개 있다', v_wait; end if;
  end if;

  if v_proc = '가공' then
    v_in := 500;
    if not exists (select 1 from cell where lot_id = p_lot)
       and (select count(*) from carrier where status = '사용 가능') < 5 then
      raise exception '인터락: 사용 가능한 지그가 5개 미만. 가공을 끝내도 실을 지그가 없다';
    end if;
  else
    select count(*) into v_in from cell where current_lot_id = p_lot and status in ('정상', '리워크');
  end if;

  if v_proc = '열처리' and not exists (select 1 from heat_run where lot_id = p_lot) then
    v_tag := fn_start_heat_run(p_lot, p_equipment);
  end if;

  insert into process_history(lot_id, process, equipment_id, in_qty, worker_id, status)
  values (p_lot, v_proc, p_equipment, v_in, p_worker, '진행');
  update cell set current_process = v_proc where current_lot_id = p_lot and status in ('정상', '리워크');
  return v_proc || ' 시작' || coalesce(' · 열처리 태그 ' || v_tag, '');
end $$;

create or replace function fn_work_end(p_lot text, p_defects jsonb default '{}'::jsonb, p_note text default null)
returns text language plpgsql as $$
declare
  v_id bigint; v_proc text; v_in int; v_out int; v_loss int; v_bq int; v_start timestamptz; k text; v_extra text := ''; v_next text;
begin
  select id, process, in_qty, started_at into v_id, v_proc, v_in, v_start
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

  select count(*) into v_out from cell where current_lot_id = p_lot and status in ('정상', '리워크', '출하');
  v_bq := 0;
  if v_proc = '포장검사' then        -- B급은 포장검사에서만 생긴다
    select count(*) into v_bq from cell where current_lot_id = p_lot and status = 'B급 대기' and bgrade_at >= v_start;
  end if;
  v_loss := greatest(v_in - v_out - v_bq, 0);
  update process_history set ended_at = now(), status = '완료', out_qty = v_out, loss_qty = v_loss, bgrade_qty = v_bq,
         note = concat_ws(' / ', note, p_note)
  where id = v_id;

  v_next := fn_next_process_lot(p_lot, v_proc);
  update lot set status = v_next where lot_id = p_lot;
  update cell set current_process = v_next where current_lot_id = p_lot and status in ('정상', '리워크');
  return v_proc || ' 종료 · In ' || v_in || ' / Loss ' || v_loss || case when v_bq > 0 then ' / B급 분리 ' || v_bq else '' end
         || ' / Out ' || v_out || v_extra;
end $$;

create or replace function fn_film_pack_lot(p_lot text)
returns integer language plpgsql as $$
declare v_n int := 0; r record; v_carriers text[]; v_res text;
begin
  select array_agg(distinct carrier_id) into v_carriers
  from slot_history h join cell c using (cell_id) where c.current_lot_id = p_lot and h.valid_to is null;
  -- 정규 LOT: 첫 QR
  for r in select cell_id from cell where current_lot_id = p_lot and status = '정상' and current_qr is null order by sheet_no, pos loop
    perform fn_issue_qr(r.cell_id);
    v_n := v_n + 1;
  end loop;
  -- REWORK LOT: 이전 QR → 새 QR (재작업 이력 + 2회 초과면 fn_issue_qr 가 폐기)
  for r in select cell_id, bgrade_code from cell where current_lot_id = p_lot and status = '리워크' order by cell_id loop
    v_res := fn_issue_qr(r.cell_id, coalesce(r.bgrade_code, 'FLM'));
    if v_res not like '폐기%' then
      update cell set status = '정상' where cell_id = r.cell_id;
      v_n := v_n + 1;
    end if;
  end loop;
  update slot_history h set valid_to = now()
  from cell c where c.cell_id = h.cell_id and c.current_lot_id = p_lot and h.valid_to is null;
  update carrier set status = '세척 대기', updated_at = now() where carrier_id = any(v_carriers);
  update lot set status = '필름포장' where lot_id = p_lot;
  return v_n;
end $$;

create or replace function fn_ship_lot(p_lot text)
returns integer language plpgsql as $$
declare v_n int;
begin
  update cell set status = '출하', current_process = '포장·출하'
  where current_lot_id = p_lot and status = '정상' and current_qr is not null;
  get diagnostics v_n = row_count;
  update lot set status = '완료' where lot_id = p_lot;
  return v_n;
end $$;

-- ---------------------------------------------------------------------
-- 6. REWORK LOT 구성 · 이전 QR 스캔(지그 좌석 배정)
-- ---------------------------------------------------------------------
-- B급 대기 중 아직 진행 중인 REWORK LOT 에 묶이지 않은 셀
create or replace view v_bgrade_cell with (security_invoker = true) as
select c.cell_id, c.lot_id, c.current_lot_id, o.model_id, c.current_qr, c.bgrade_at, c.bgrade_code,
       (select count(*) from rework r where r.cell_id = c.cell_id)::int as rework_count
from cell c
join lot o on o.lot_id = c.lot_id
left join lot cur on cur.lot_id = c.current_lot_id
where c.status = 'B급 대기'
  and not (coalesce(cur.lot_type, '정규') = 'REWORK' and cur.status <> '완료');

create or replace function fn_rework_lot_build(p_model text, p_force boolean default false)
returns text language plpgsql as $$
declare n int; v_old timestamptz; v_lot text; v_k int;
begin
  select count(*), min(bgrade_at) into n, v_old from v_bgrade_cell where model_id = p_model;
  if n = 0 then
    if p_force then raise exception '모델 %의 B급 대기 셀이 없습니다', p_model; end if;
    return null;
  end if;
  if not p_force and n < 100 and v_old > now() - interval '3 days' then return null; end if;   -- 100셀 또는 3일

  select count(*) + 1 into v_k from lot where lot_id like 'R-' || to_char(current_date, 'YYMMDD') || '-%';
  v_lot := 'R-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_k::text, 2, '0');
  while exists (select 1 from lot where lot_id = v_lot) loop
    v_k := v_k + 1; v_lot := 'R-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_k::text, 2, '0');
  end loop;
  insert into lot(lot_id, model_id, order_no, status, lot_type) values (v_lot, p_model, null, '세정', 'REWORK');

  with pick as (
    select cell_id, current_lot_id from v_bgrade_cell where model_id = p_model order by bgrade_at, cell_id limit 100
  ), ins as (
    insert into rework_lot_cell(rlot_id, cell_id, from_lot) select v_lot, cell_id, current_lot_id from pick returning cell_id
  )
  update cell c set current_lot_id = v_lot from ins where c.cell_id = ins.cell_id;
  return v_lot;
end $$;

create or replace function fn_rework_scan(p_rlot text, p_qr text)
returns text language plpgsql as $$
declare l record; c record; v_jig text; v_idx int;
begin
  select * into l from lot where lot_id = p_rlot;
  if l.lot_id is null or l.lot_type <> 'REWORK' then raise exception 'REWORK LOT %이 아닙니다', p_rlot; end if;
  if l.status <> '세정' or exists (select 1 from process_history where lot_id = p_rlot) then
    raise exception '이미 작업을 시작한 REWORK LOT입니다';
  end if;
  select x.* into c from qr_history q join cell x using (cell_id) where q.qr_code = trim(p_qr) and q.status = '유효';
  if c.cell_id is null then raise exception '유효한 QR이 아닙니다: %', p_qr; end if;
  if c.current_lot_id is distinct from p_rlot then
    raise exception '셀 %은(는) 이 REWORK LOT(%)에 배정되지 않았습니다 · 현재 LOT %', c.cell_id, p_rlot, c.current_lot_id;
  end if;
  if c.status <> 'B급 대기' then raise exception '셀 %은(는) 이미 스캔했습니다 (상태 %)', c.cell_id, c.status; end if;

  select h.carrier_id into v_jig from slot_history h join cell x using (cell_id)
  where x.current_lot_id = p_rlot and h.valid_to is null limit 1;
  if v_jig is null then                                   -- 첫 스캔: 사용 가능 지그 1개
    select carrier_id into v_jig from carrier where status = '사용 가능' order by use_count, carrier_id limit 1;
    if v_jig is null then raise exception '인터락: 사용 가능한 지그가 없다'; end if;
    update carrier set status = '사용 중', use_count = use_count + 1, updated_at = now() where carrier_id = v_jig;
  end if;
  select count(*) into v_idx from slot_history where carrier_id = v_jig and valid_to is null;
  if v_idx >= 100 then raise exception '지그 % 좌석 100개가 가득 찼다', v_jig; end if;

  insert into slot_history(cell_id, carrier_id, row_no, col_no, reason)
  values (c.cell_id, v_jig, v_idx / 10 + 1, v_idx % 10 + 1, '재작업 적재');
  update cell set status = '리워크', current_process = '세정' where cell_id = c.cell_id;
  update rework_lot_cell set scanned_at = now(), carrier_id = v_jig where rlot_id = p_rlot and cell_id = c.cell_id;
  return format('%s → 지그 %s 좌석 %s-%s', c.cell_id, v_jig, v_idx / 10 + 1, v_idx % 10 + 1);
end $$;

-- ---------------------------------------------------------------------
-- 7. 뷰: 현재 LOT 기준 재공 · 역추적 · 수주 · 일별 실적 · REWORK 현황
-- ---------------------------------------------------------------------
create or replace view v_work_queue with (security_invoker = true) as
select l.lot_id, l.model_id, l.status as process,
       case when p.id is null then '대기' else p.status end as work_status,
       p.equipment_id, p.worker_id, w.name as worker_name, p.started_at, p.in_qty, p.hold_min,
       round(extract(epoch from now() - p.started_at) / 60.0)::int as elapsed_min,
       (select count(*) from cell c where c.current_lot_id = l.lot_id
          and (c.status in ('정상', '리워크') or (l.lot_type = 'REWORK' and c.status = 'B급 대기')))::int as good_cells,
       l.created_at, l.lot_type
from lot l
left join process_history p on p.lot_id = l.lot_id and p.ended_at is null
left join worker w on w.worker_id = p.worker_id
where l.status <> '완료';

create or replace view v_carrier_seats with (security_invoker = true) as
select h.carrier_id, h.row_no, h.col_no, h.cell_id, c.lot_id, c.status, c.current_lot_id
from slot_history h join cell c using (cell_id)
where h.valid_to is null;

create or replace view v_trace with (security_invoker = true) as
select q.qr_code, q.status as qr_status, c.cell_id, c.lot_id, c.sheet_no, c.pos, c.status as cell_status,
       h.heat_run_id, h.equipment_id as furnace, h.run_date, h.seq, l.model_id, m.customer_id,
       c.current_lot_id,
       (select string_agg(rc.rlot_id, ' → ' order by rc.assigned_at) from rework_lot_cell rc where rc.cell_id = c.cell_id) as rework_lots
from qr_history q
join cell c using (cell_id)
join lot l using (lot_id)
join model m using (model_id)
left join heat_run h on h.heat_run_id = c.heat_run_id;

create or replace view v_order_progress with (security_invoker = true) as
with c as (
  select l.order_no,
         count(distinct l.lot_id)::int as lots,
         count(ce.cell_id)::int as cells,
         count(ce.cell_id) filter (where ce.status = '출하')::int as shipped,                      -- REWORK LOT 출하분도 원래 LOT 수주로
         count(ce.cell_id) filter (where ce.status in ('정상', '리워크', 'B급 대기'))::int as wip,
         max(l.created_at) as last_lot_at
  from lot l left join cell ce using (lot_id)
  group by l.order_no
)
select s.order_no, s.customer_id, s.model_id, s.order_qty, s.due_date, s.created_at,
       coalesce(c.lots, 0) as lots, coalesce(c.shipped, 0) as shipped, coalesce(c.wip, 0) as wip,
       greatest(s.order_qty - coalesce(c.shipped, 0), 0) as remaining,
       least(round(100.0 * coalesce(c.shipped, 0) / s.order_qty, 1), 100) as progress_pct,
       case when s.canceled then '취소'
            when coalesce(c.shipped, 0) >= s.order_qty then '출하 완료'
            when s.due_date < current_date then '지연'
            when coalesce(c.lots, 0) > 0 then '생산 중'
            else '접수' end as status
from sales_order s left join c using (order_no);

create or replace view v_daily_output with (security_invoker = true) as
with vd as (select cell_id, max(defect_code) as code from inspection where process = '외관검사' and result = '불량' group by 1),
     pk as (select distinct cell_id from inspection where process = '포장검사' and result = '불량')
select h.run_date as day,
       count(distinct h.lot_id)::int as lots,
       count(c.*)::int as input_cells,
       count(*) filter (where c.status = '출하')::int as shipped,
       count(vd.cell_id)::int as defects,
       count(*) filter (where c.status = '파손')::int as breaks,
       count(*) filter (where c.status = '폐기')::int as scrapped,
       round(100.0 * count(*) filter (where c.status = '출하') / nullif(count(c.*), 0), 2) as yield_pct,
       count(*) filter (where c.status = '출하' and (pk.cell_id is not null or vd.code = 'DOT'))::int as b_grade,   -- B급으로 살려 출하 (예전 기록 포함)
       count(*) filter (where c.status = 'B급 대기')::int as b_wait
from heat_run h join cell c on c.heat_run_id = h.heat_run_id
left join vd on vd.cell_id = c.cell_id
left join pk on pk.cell_id = c.cell_id
group by 1 order by 1;

create or replace view v_bgrade_wait with (security_invoker = true) as
select model_id, count(*)::int as cells, min(bgrade_at) as oldest,
       (count(*) >= 100 or min(bgrade_at) <= now() - interval '3 days') as ready,
       greatest(0, 100 - count(*))::int as to_full,
       min(bgrade_at) + interval '3 days' as due_at
from v_bgrade_cell group by model_id;

create or replace view v_rework_lot with (security_invoker = true) as
select l.lot_id, l.model_id, l.status, l.created_at,
       count(rc.cell_id)::int as cells,
       count(rc.scanned_at)::int as scanned,
       count(*) filter (where c.status = '출하' and c.current_lot_id = l.lot_id)::int as shipped,
       count(*) filter (where c.status = 'B급 대기' and c.current_lot_id = l.lot_id and rc.scanned_at is not null)::int as bgrade_again,
       count(*) filter (where c.status = '폐기' and c.current_lot_id = l.lot_id)::int as scrapped,
       string_agg(distinct rc.from_lot, ', ') as from_lots,
       max(rc.carrier_id) as carrier_id
from lot l
left join rework_lot_cell rc on rc.rlot_id = l.lot_id
left join cell c on c.cell_id = rc.cell_id
where l.lot_type = 'REWORK'
group by l.lot_id, l.model_id, l.status, l.created_at;

grant select on defect_rule, rework_lot_cell, v_bgrade_cell, v_bgrade_wait, v_rework_lot,
                 v_work_queue, v_carrier_seats, v_trace, v_order_progress, v_daily_output to anon;
alter table defect_rule enable row level security;
alter table rework_lot_cell enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'defect_rule' and policyname = 'dashboard_read') then
    create policy dashboard_read on defect_rule for select to anon using (true);
  end if;
  if not exists (select 1 from pg_policies where tablename = 'rework_lot_cell' and policyname = 'dashboard_read') then
    create policy dashboard_read on rework_lot_cell for select to anon using (true);
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 8. 백쉽: 'REWORK LOT' 기준
-- ---------------------------------------------------------------------
drop function if exists fn_backship_anchor(text) cascade;
create function fn_backship_anchor(p_qr text)
returns table(cell_id text, lot_id text, model_id text, furnace text, lot_date date, heat_date date, pack_date date, jigs text,
              heat_seq int, heat_run_id text, rework_lots text, rework_date date)
language sql stable as $$
  select c.cell_id, c.lot_id, l.model_id, h.equipment_id, l.created_at::date, h.run_date,
         (select min(q2.issued_at)::date from qr_history q2 where q2.cell_id = c.cell_id),
         (select string_agg(distinct s.carrier_id, ', ') from slot_history s where s.cell_id = c.cell_id),
         h.seq::int, h.heat_run_id,
         (select string_agg(rc.rlot_id, ', ' order by rc.assigned_at) from rework_lot_cell rc where rc.cell_id = c.cell_id),
         (select max(rc.assigned_at)::date from rework_lot_cell rc where rc.cell_id = c.cell_id)
  from qr_history q join cell c using (cell_id) join lot l using (lot_id)
  left join heat_run h on h.heat_run_id = c.heat_run_id
  where q.qr_code = p_qr
$$;

create or replace function fn_backship_scope(p_qr text, p_basis text, p_from date, p_to date)
returns table(cell_id text, lot_id text, heat_run_id text, furnace text, cell_status text, basis_date date)
language plpgsql stable as $$
#variable_conflict use_column
declare a record;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  if p_from > p_to then raise exception '시작일이 종료일보다 늦습니다'; end if;

  if p_basis = '원장' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, l.created_at::date
      from lot l join cell c using (lot_id) left join heat_run h on h.heat_run_id = c.heat_run_id
      where l.model_id = a.model_id and l.lot_type = '정규' and l.created_at::date between p_from and p_to;
  elsif p_basis = '열처리 회차' then
    if a.furnace is null then raise exception '이 셀은 열처리 기록이 없습니다'; end if;
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, h.run_date
      from heat_run h join cell c on c.heat_run_id = h.heat_run_id
      where h.equipment_id = a.furnace and h.seq = a.heat_seq and h.run_date between p_from and p_to;
  elsif p_basis = '열처리기' then
    if a.furnace is null then raise exception '이 셀은 열처리 기록이 없습니다'; end if;
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, h.run_date
      from heat_run h join cell c on c.heat_run_id = h.heat_run_id
      where h.equipment_id = a.furnace and h.run_date between p_from and p_to;
  elsif p_basis = '포장' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, f.d
      from (select q.cell_id cid, min(q.issued_at)::date d from qr_history q group by q.cell_id) f
      join cell c on c.cell_id = f.cid left join heat_run h on h.heat_run_id = c.heat_run_id
      where f.d between p_from and p_to;
  elsif p_basis = '지그' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, min(s.valid_from)::date
      from slot_history s join cell c on c.cell_id = s.cell_id left join heat_run h on h.heat_run_id = c.heat_run_id
      where s.carrier_id in (select s2.carrier_id from slot_history s2 where s2.cell_id = a.cell_id)
        and s.valid_from::date between p_from and p_to
      group by c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status;
  elsif p_basis = 'REWORK LOT' then
    if a.rework_lots is null then raise exception '이 셀은 REWORK LOT을 거치지 않았습니다'; end if;
    return query
      select distinct on (c.cell_id) c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, rc.assigned_at::date
      from rework_lot_cell rc join cell c on c.cell_id = rc.cell_id left join heat_run h on h.heat_run_id = c.heat_run_id
      where rc.rlot_id in (select x.rlot_id from rework_lot_cell x where x.cell_id = a.cell_id)
        and rc.assigned_at::date between p_from and p_to
      order by c.cell_id, rc.assigned_at;
  else
    raise exception '기준은 원장 · 열처리 회차 · 열처리기 · 포장 · 지그 · REWORK LOT 중 하나입니다';
  end if;
end $$;

create or replace function fn_claim_open_scoped(p_qr text, p_defect text, p_basis text, p_from date, p_to date, p_desc text default null)
returns bigint language plpgsql as $$
declare a record; v_id bigint; v_cause text;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  v_cause := case when p_basis like '열처리%' then '열처리' when p_basis = 'REWORK LOT' then '재작업' else p_basis end;
  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description, scope_basis, scope_from, scope_to)
  values (p_qr, a.cell_id, a.lot_id, (select customer_id from qr_history where qr_code = p_qr), p_defect, v_cause, p_desc,
          p_basis, p_from, p_to)
  returning claim_id into v_id;
  insert into claim_cell(claim_id, cell_id, lot_id, heat_run_id, status_at_claim)
  select v_id, s.cell_id, s.lot_id, s.heat_run_id, s.cell_status from fn_backship_scope(p_qr, p_basis, p_from, p_to) s
  on conflict do nothing;
  return v_id;
end $$;

-- ---------------------------------------------------------------------
-- 9. 가상 공장: 같은 함수로 (외관 불량 → 판정표, 포장검사 불량 → B급 대기, REWORK LOT 자동 구성 · 진행)
-- ---------------------------------------------------------------------
create or replace function fn_sim_advance(p_day date, p_seq int, p_furnace text, p_lot text, p_start timestamptz)
returns int language plpgsql as $$
declare
  v_proc text; v_open bigint; st record; v_worker text; v_eq text; n int := 0;
  v_brk int; v_vis int; v_pk int; a int; b int; c int; v_due timestamptz; v_j interval; v_def jsonb; v_code text;
begin
  v_worker := case p_seq when 2 then 'W-001' else 'W-002' end;
  loop
    select status into v_proc from lot where lot_id = p_lot;
    exit when v_proc is null or v_proc = '완료';
    select * into st from fn_sim_step(v_proc);
    v_j := case when v_proc in ('가공', '열처리') then interval '0' else (abs(hashtext(p_lot || v_proc)) % 40) * interval '1 minute' end;
    select id into v_open from process_history where lot_id = p_lot and ended_at is null;

    if v_open is null then
      v_due := p_start + st.s_off + v_j;
      exit when now() < v_due;
      v_eq := case when st.eq_fixed is null then p_furnace else left(st.eq_fixed, length(st.eq_fixed) - 1) || right(p_furnace, 1) end;
      perform fn_work_start(p_lot, v_eq, v_worker);
      update process_history set started_at = v_due where lot_id = p_lot and ended_at is null;
      if v_proc = '열처리' then update heat_run set started_at = v_due where lot_id = p_lot; end if;
    else
      v_due := p_start + st.e_off + v_j;
      exit when now() < v_due;
      if v_proc = '열처리' then
        select round(sum(case when cr.use_count >= 150 then 0.012 else 0.0015 end) + random() - 0.5)::int into v_brk
        from slot_history h join cell x using (cell_id) join carrier cr using (carrier_id)
        where x.current_lot_id = p_lot and h.valid_to is null and x.status = '정상';
        perform fn_work_end(p_lot, jsonb_build_object('BRK', greatest(coalesce(v_brk, 0), 0)));
        update heat_run set ended_at = v_due where lot_id = p_lot;
      elsif v_proc = '외관검사' then             -- 외관 불량 1.0% (2호기 3순차 +3.2%) → 판정표대로 전부 폐기
        v_vis := round((select count(*) from cell where current_lot_id = p_lot and status = '정상')
                       * (0.010 + case when p_furnace = 'HT-02' and p_seq = 3 then 0.032 else 0 end) * (0.6 + random() * 0.8))::int;
        a := round(v_vis * 0.45); b := round(v_vis * 0.15); c := greatest(v_vis - a - b, 0);
        perform fn_work_end(p_lot, jsonb_build_object('SCR', a, 'CHP', b, 'DOT', c));
      elsif v_proc = '포장검사' then             -- 포장 불량 약 0.6% → 판정표대로 B급 대기 / 폐기
        v_pk := greatest(0, round((select count(*) from cell where current_lot_id = p_lot and status = '정상') * 0.006
                                  * (0.5 + random()))::int);
        v_def := '{}'::jsonb;
        for i in 1..v_pk loop
          v_code := (array['FBB','FLF','FWR','STN','FLM','DOT'])[1 + floor(random() * 6)::int];
          v_def := jsonb_set(v_def, array[v_code], to_jsonb(coalesce((v_def ->> v_code)::int, 0) + 1));
        end loop;
        perform fn_work_end(p_lot, v_def);
      else
        perform fn_work_end(p_lot, '{}'::jsonb);
      end if;
      update process_history set ended_at = v_due where id = v_open;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create table if not exists sim_rework (lot_id text primary key references lot(lot_id) on delete cascade, created_at timestamptz not null);

-- REWORK LOT 한 개를 지금 시각까지: 스캔 +10분 · 세정 20~50분 · 필름포장 60~80분 · 포장검사 90~150분 · 출하 160~190분
create or replace function fn_sim_rework_advance(p_lot text, p_t0 timestamptz)
returns int language plpgsql as $$
declare v_proc text; v_open bigint; v_due timestamptz; q record; k int; v_eq text; n int := 0;
        v_pk int; v_def jsonb; v_code text; s_off int; e_off int;
begin
  k := 1 + abs(hashtext(p_lot)) % 3;
  if now() >= p_t0 + interval '10 minutes' and not exists (select 1 from process_history where lot_id = p_lot) then
    for q in select current_qr from cell where current_lot_id = p_lot and status = 'B급 대기' and current_qr is not null loop
      perform fn_rework_scan(p_lot, q.current_qr);
    end loop;
  end if;
  loop
    select status into v_proc from lot where lot_id = p_lot;
    exit when v_proc is null or v_proc = '완료';
    select v.s, v.e, v.eq into s_off, e_off, v_eq from (values
      ('세정', 20, 50, 'CL-01'), ('필름포장', 60, 80, 'FP-0' || k), ('포장검사', 90, 150, 'PI-0' || k), ('포장·출하', 160, 190, 'PK-0' || k)
    ) v(p, s, e, eq) where v.p = v_proc;
    select id into v_open from process_history where lot_id = p_lot and ended_at is null;
    if v_open is null then
      v_due := p_t0 + s_off * interval '1 minute';
      exit when now() < v_due;
      perform fn_work_start(p_lot, v_eq, 'W-001');
      update process_history set started_at = v_due where lot_id = p_lot and ended_at is null;
    else
      v_due := p_t0 + e_off * interval '1 minute';
      exit when now() < v_due;
      if v_proc = '포장검사' then
        v_pk := greatest(0, round((select count(*) from cell where current_lot_id = p_lot and status = '정상') * 0.006
                                  * (0.5 + random()) + random() - 0.5)::int);
        v_def := '{}'::jsonb;
        for i in 1..v_pk loop
          v_code := (array['FBB','FLF','FWR','STN','FLM'])[1 + floor(random() * 5)::int];
          v_def := jsonb_set(v_def, array[v_code], to_jsonb(coalesce((v_def ->> v_code)::int, 0) + 1));
        end loop;
        perform fn_work_end(p_lot, v_def);
      else
        perform fn_work_end(p_lot, '{}'::jsonb);
      end if;
      update process_history set ended_at = v_due where id = v_open;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function fn_sim_rework() returns int language plpgsql as $$
declare m text; v text; r record; n int := 0;
begin
  for m in select model_id from model order by 1 loop
    begin
      v := fn_rework_lot_build(m, false);
      if v is not null then insert into sim_rework(lot_id, created_at) values (v, now()) on conflict do nothing; end if;
    exception when others then null;
    end;
  end loop;
  for r in select s.lot_id, s.created_at from sim_rework s join lot l using (lot_id) where l.status <> '완료' order by s.created_at loop
    begin
      n := n + fn_sim_rework_advance(r.lot_id, r.created_at);
    exception when others then null;
    end;
  end loop;
  return n;
end $$;

-- tick: REWORK LOT 처리 추가 · 멈춰 있던 날은 하루치 일괄 생성 대신 같은 함수로 (최대 7일 소급)
do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_sim_rework()' in src) = 0 then
    src := replace(src, '  if not exists (select 1 from heat_run where run_date >= current_date - 1) then
    perform fn_sim_catchup_days();
  end if;', '');
    src := replace(src, 'generate_series(current_date - 1, current_date + 1, interval ''1 day'')',
      'generate_series(greatest(current_date - 7, least(current_date - 1, coalesce((select max(run_date) from heat_run) + 1, current_date - 1))), current_date + 1, interval ''1 day'')');
    src := replace(src, '  update carrier set status = ''세척 중'', updated_at = now()', '  perform fn_sim_rework();
  update carrier set status = ''세척 중'', updated_at = now()');
    execute src;
  end if;
end $$;
