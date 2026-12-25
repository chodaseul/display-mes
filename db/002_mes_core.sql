-- =====================================================================
-- Display MES · 002 MES 코어 (LOT · 가상 셀 ID · 지그 좌석 · 열처리 태그 · 실물 셀 QR)
-- 선행: 001_common.sql
-- 핵심 함수
--   fn_create_lot(model, order_no)            LOT 생성 → 원장 50장 → 가상 셀 500개 → 지그 5개 좌석 배정
--   fn_start_heat_run(lot, equipment)         열처리 투입 (모델 허용 설비 · 지그 상태 인터락) → 열처리 태그
--   fn_break(carrier, row, col)               설비가 보낸 파손 좌표 → 셀 파손 + 뒤 셀 좌석 한 칸씩 당김
--   fn_issue_qr(cell)                         필름포장: 고객사 규칙으로 실물 셀 QR 발번 (리워크면 이전 QR 대체, 2회 초과 시 폐기)
-- 다시 돌려도 안전 (create if not exists / create or replace)
-- =====================================================================

-- ---------------------------------------------------------------
-- 1. LOT · 원장 · 가상 셀
-- ---------------------------------------------------------------
create table if not exists lot (
  lot_id         text primary key,                      -- 'L-261026-01'  (LOT = 원장 박스)
  model_id       text not null references model(model_id),
  order_no       text,                                  -- 수주 번호 (004에서 sales_order와 연결)
  sheet_count    integer not null default 50,
  status         text not null default '원장 입고' check (status in
                 ('원장 입고','가공','열처리','외관검사','필름포장','포장검사','포장·출하','완료')),
  hold           boolean not null default false,
  hold_reason    text,
  created_at     timestamptz not null default now()
);

create table if not exists sheet (
  lot_id         text not null references lot(lot_id),
  sheet_no       smallint not null check (sheet_no between 1 and 50),
  primary key (lot_id, sheet_no)
);

create table if not exists heat_run (                   -- 열처리 태그 = 호기 + 날짜 + 순차
  heat_run_id    text primary key,                      -- 'HT-01-261026-03'
  equipment_id   text not null references equipment(equipment_id),
  run_date       date not null,
  seq            smallint not null,                     -- 그 호기의 오늘 몇 번째 투입
  lot_id         text not null unique references lot(lot_id),   -- LOT 하나 = 열처리 1회
  temp_set       numeric(5,1),
  started_at     timestamptz not null default now(),
  ended_at       timestamptz,
  hold           boolean not null default false,
  unique (equipment_id, run_date, seq)
);

create table if not exists cell (
  cell_id        text primary key,                      -- 가상 셀 ID: LOT-장-위치  'L-261026-01-05-06'
  lot_id         text not null references lot(lot_id),
  sheet_no       smallint not null,
  pos            smallint not null check (pos between 1 and 10),
  status         text not null default '정상' check (status in ('정상','파손','불량','리워크','출하','폐기')),
  current_process text not null default '가공',
  heat_run_id    text references heat_run(heat_run_id), -- 열처리 후 붙는 태그
  current_qr     text,                                  -- 필름포장 후 실물 셀 QR
  created_at     timestamptz not null default now(),
  foreign key (lot_id, sheet_no) references sheet(lot_id, sheet_no),
  unique (lot_id, sheet_no, pos)
);
create index if not exists ix_cell_lot on cell(lot_id);

-- ---------------------------------------------------------------
-- 2. 지그 좌석 이력 (가공 ~ 필름포장 동안 가상 셀 ID를 식별하는 논리적 위치)
-- ---------------------------------------------------------------
create table if not exists slot_history (
  id             bigint generated always as identity primary key,
  cell_id        text not null references cell(cell_id),
  carrier_id     text not null references carrier(carrier_id),
  row_no         smallint not null,
  col_no         smallint not null,
  valid_from     timestamptz not null default now(),
  valid_to       timestamptz,                           -- null = 지금 앉아 있는 좌석
  reason         text not null default '적재'            -- 적재 · 파손 당김 · 이동 · 하차
);
create unique index if not exists ux_slot_seat_now on slot_history(carrier_id, row_no, col_no) where valid_to is null;
create unique index if not exists ux_slot_cell_now on slot_history(cell_id) where valid_to is null;

create table if not exists break_log (
  break_id       bigint generated always as identity primary key,
  carrier_id     text not null references carrier(carrier_id),
  row_no         smallint not null,
  col_no         smallint not null,
  cell_id        text references cell(cell_id),         -- 그 좌석에 있던 셀 (MES가 찾아냄)
  equipment_id   text references equipment(equipment_id),
  shifted_cells  integer not null default 0,            -- 당겨진 셀 수
  occurred_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------
-- 3. 공정 실적 · 검사
-- ---------------------------------------------------------------
create table if not exists process_history (
  id             bigint generated always as identity primary key,
  lot_id         text not null references lot(lot_id),
  process        text not null,
  equipment_id   text references equipment(equipment_id),
  in_qty         integer,
  out_qty        integer,
  worker_id      text references worker(worker_id),
  started_at     timestamptz not null default now(),
  ended_at       timestamptz
);

create table if not exists inspection (
  id             bigint generated always as identity primary key,
  cell_id        text not null references cell(cell_id),
  process        text not null check (process in ('외관검사','포장검사')),
  result         text not null check (result in ('합격','불량')),
  defect_code    text references defect_code(defect_code),
  inspected_at   timestamptz not null default now()
);

-- ---------------------------------------------------------------
-- 4. 실물 셀 QR · 리워크
-- ---------------------------------------------------------------
create sequence if not exists seq_qr;

create table if not exists qr_history (
  qr_code        text primary key,
  cell_id        text not null references cell(cell_id),
  customer_id    text not null references customer(customer_id),
  status         text not null default '유효' check (status in ('유효','대체됨')),
  issued_at      timestamptz not null default now(),
  replaced_at    timestamptz,
  replaced_by    text references qr_history(qr_code)
);
create unique index if not exists ux_qr_valid_per_cell on qr_history(cell_id) where status = '유효';

create table if not exists rework (
  id             bigint generated always as identity primary key,
  cell_id        text not null references cell(cell_id),
  defect_code    text references defect_code(defect_code),
  old_qr         text references qr_history(qr_code),
  new_qr         text references qr_history(qr_code),
  rework_no      smallint not null default 1,
  created_at     timestamptz not null default now()
);

-- =====================================================================
-- 함수
-- =====================================================================

-- LOT 생성: 원장 50장 × 10셀 = 가상 셀 500개, 사용 가능한 지그 5개에 좌석 배정 (행 = 원장, 열 = 위치)
create or replace function fn_create_lot(p_model text, p_order text default null)
returns text language plpgsql as $$
declare
  v_lot text; v_n int; v_carriers text[]; s int; p int; v_cell text; v_jig int;
begin
  select count(*) + 1 into v_n from lot where created_at::date = current_date;
  v_lot := 'L-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');

  select array_agg(carrier_id order by carrier_id) into v_carriers
  from (select carrier_id from carrier where status = '사용 가능' order by carrier_id limit 5) c;
  if coalesce(array_length(v_carriers, 1), 0) < 5 then
    raise exception '사용 가능한 지그가 5개 미만이다 (LOT 1개 = 지그 5개)';
  end if;

  insert into lot(lot_id, model_id, order_no, status) values (v_lot, p_model, p_order, '가공');
  for s in 1..50 loop
    insert into sheet values (v_lot, s);
    v_jig := (s - 1) / 10 + 1;                                     -- 원장 10장 = 지그 1개
    for p in 1..10 loop
      v_cell := v_lot || '-' || lpad(s::text, 2, '0') || '-' || lpad(p::text, 2, '0');
      insert into cell(cell_id, lot_id, sheet_no, pos) values (v_cell, v_lot, s, p);
      insert into slot_history(cell_id, carrier_id, row_no, col_no)
      values (v_cell, v_carriers[v_jig], (s - 1) % 10 + 1, p);
    end loop;
  end loop;
  update carrier set status = '사용 중', use_count = use_count + 1, updated_at = now()
  where carrier_id = any(v_carriers);
  return v_lot;
end $$;

-- 열처리 투입: 인터락 2개 (모델 허용 설비, 지그 상태) → 열처리 태그 생성 → 셀에 태그
create or replace function fn_start_heat_run(p_lot text, p_equipment text, p_temp numeric default 450)
returns text language plpgsql as $$
declare
  v_model text; v_seq int; v_run text; v_bad text;
begin
  select model_id into v_model from lot where lot_id = p_lot;
  if v_model is null then raise exception 'LOT % 없음', p_lot; end if;

  if not exists (select 1 from model_equipment where model_id = v_model and equipment_id = p_equipment) then
    raise exception '인터락: 모델 %은(는) % 투입 불가', v_model, p_equipment;
  end if;

  select string_agg(distinct c.carrier_id, ',') into v_bad
  from slot_history h join carrier c using (carrier_id)
  join cell x on x.cell_id = h.cell_id
  where x.lot_id = p_lot and h.valid_to is null and c.status in ('사용 금지','검사 대기','세척 대기');
  if v_bad is not null then
    raise exception '인터락: 지그 % 상태 불가 (세척·검사 전이거나 사용 금지)', v_bad;
  end if;

  select coalesce(max(seq), 0) + 1 into v_seq
  from heat_run where equipment_id = p_equipment and run_date = current_date;
  v_run := p_equipment || '-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_seq::text, 2, '0');

  insert into heat_run(heat_run_id, equipment_id, run_date, seq, lot_id, temp_set)
  values (v_run, p_equipment, current_date, v_seq, p_lot, p_temp);
  update cell set heat_run_id = v_run, current_process = '열처리' where lot_id = p_lot and status = '정상';
  update lot set status = '열처리' where lot_id = p_lot;
  return v_run;
end $$;

-- 파손: 설비가 좌석 좌표만 보낸다 → 그 셀 파손 → 뒤 셀들이 한 칸씩 앞으로 (좌석만 갱신, 셀 ID는 그대로)
create or replace function fn_break(p_carrier text, p_row int, p_col int, p_equipment text default null)
returns integer language plpgsql as $$
declare
  v_cols int; v_idx int; v_cell text; v_moved int := 0; r record; v_now timestamptz := clock_timestamp();
begin
  select cols_n into v_cols from carrier where carrier_id = p_carrier;
  v_idx := (p_row - 1) * v_cols + p_col;

  select cell_id into v_cell from slot_history
  where carrier_id = p_carrier and row_no = p_row and col_no = p_col and valid_to is null;
  if v_cell is null then raise exception '좌석 %-%-% 비어 있음', p_carrier, p_row, p_col; end if;

  update slot_history set valid_to = v_now where cell_id = v_cell and valid_to is null;
  update cell set status = '파손' where cell_id = v_cell;

  for r in
    select id, cell_id, row_no, col_no from slot_history
    where carrier_id = p_carrier and valid_to is null and (row_no - 1) * v_cols + col_no > v_idx
    order by (row_no - 1) * v_cols + col_no
  loop
    update slot_history set valid_to = v_now where id = r.id;
    insert into slot_history(cell_id, carrier_id, row_no, col_no, valid_from, reason)
    values (r.cell_id, p_carrier,
            ((r.row_no - 1) * v_cols + r.col_no - 2) / v_cols + 1,
            ((r.row_no - 1) * v_cols + r.col_no - 2) % v_cols + 1,
            v_now, '파손 당김');
    v_moved := v_moved + 1;
  end loop;

  insert into break_log(carrier_id, row_no, col_no, cell_id, equipment_id, shifted_cells)
  values (p_carrier, p_row, p_col, v_cell, p_equipment, v_moved);
  return v_moved;
end $$;

-- 실물 셀 QR 발번: 고객사 규칙 {yyMMdd}, {seq:N} 치환. 이미 유효 QR이 있으면 리워크로 보고 대체
create or replace function fn_issue_qr(p_cell text, p_defect text default null)
returns text language plpgsql as $$
declare
  v_customer text; v_rule text; v_qr text; v_old text; v_len int; v_no int;
begin
  select m.customer_id, cu.qr_rule into v_customer, v_rule
  from cell c join lot l using (lot_id) join model m using (model_id) join customer cu using (customer_id)
  where c.cell_id = p_cell;
  if v_rule is null then raise exception '셀 % 또는 고객사 QR 규칙 없음', p_cell; end if;

  v_len := coalesce(substring(v_rule from '\{seq:(\d+)\}')::int, 6);
  v_qr := replace(v_rule, '{yyMMdd}', to_char(current_date, 'YYMMDD'));
  v_qr := regexp_replace(v_qr, '\{seq:\d+\}', lpad(nextval('seq_qr')::text, v_len, '0'));

  select qr_code into v_old from qr_history where cell_id = p_cell and status = '유효';
  -- 리워크는 2회까지. 3번째 불량이면 폐기하고 막는다
  if v_old is not null and (select count(*) from rework where cell_id = p_cell) >= 2 then
    update cell set status = '폐기', current_qr = null where cell_id = p_cell;
    update qr_history set status = '대체됨', replaced_at = now() where qr_code = v_old;
    return '폐기: 리워크 2회 초과';   -- 에러로 막으면 폐기 기록까지 되돌려지므로 결과로 알린다
  end if;
  if v_old is not null then
    update qr_history set status = '대체됨', replaced_at = now() where qr_code = v_old;
  end if;
  insert into qr_history(qr_code, cell_id, customer_id) values (v_qr, p_cell, v_customer);
  if v_old is not null then
    update qr_history set replaced_by = v_qr where qr_code = v_old;
    select count(*) + 1 into v_no from rework where cell_id = p_cell;
    insert into rework(cell_id, defect_code, old_qr, new_qr, rework_no) values (p_cell, p_defect, v_old, v_qr, v_no);
  end if;

  update slot_history set valid_to = now() where cell_id = p_cell and valid_to is null;  -- 지그에서 하차
  update cell set current_qr = v_qr, current_process = '필름포장' where cell_id = p_cell;
  return v_qr;
end $$;

-- 역추적: 실물 셀 QR(이전 QR 포함) 하나로 LOT · 열처리 회차 · 모델 · 고객사까지
create or replace view v_trace as
select q.qr_code, q.status as qr_status, c.cell_id, c.lot_id, c.sheet_no, c.pos, c.status as cell_status,
       h.heat_run_id, h.equipment_id as furnace, h.run_date, h.seq,
       l.model_id, m.customer_id
from qr_history q
join cell c using (cell_id)
join lot l using (lot_id)
join model m using (model_id)
left join heat_run h on h.heat_run_id = c.heat_run_id;

-- 지그 현재 좌석판 (관제 지그 그리드용)
create or replace view v_carrier_seats as
select h.carrier_id, h.row_no, h.col_no, h.cell_id, c.lot_id, c.status
from slot_history h join cell c using (cell_id)
where h.valid_to is null;
