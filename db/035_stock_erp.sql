-- =====================================================================
-- Display MES · 035 · 출하 확정 · 반제품 · 간이 ERP 대조
--   재고가 움직이는 순간 (작업자가 따로 입력하지 않는다)
--     원장 입고 +원장 / 가공 시작 −원장 / 외관검사 종료 +반제품 / 필름포장 시작 −반제품
--     포장검사 합격 +완제품 · B급 +재작업 재공 / 출하 확정 −완제품
--   움직일 때마다 간이 ERP 로 자동 전송 · 같은 건은 두 번 들어가지 않는다 (tx_key)
--   하루 한 번 MES 실물 수량과 ERP 수량을 맞춰 보고, 차이가 나면 관제 화면에 올린다
--   확정된 출하는 고치거나 지울 수 없다 → 취소(안 나감) · 반품(돌아옴)은 사유 · 승인자와 함께 따로 기록
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

-- 1. 셀 상태에 '반품' 추가 -----------------------------------------------------------
do $$ begin
  if not exists (select 1 from pg_constraint where conrelid = 'cell'::regclass and conname = 'cell_status_check' and pg_get_constraintdef(oid) like '%반품%') then
    alter table cell drop constraint cell_status_check;
    alter table cell add constraint cell_status_check check (status in ('정상', '파손', '불량', '리워크', '출하', '폐기', 'B급 대기', '반품'));
  end if;
end $$;
create index if not exists ix_cell_returned on cell(current_lot_id) where status = '반품';

-- 2. 출하 확정 · 취소 · 반품 -----------------------------------------------------------
create table if not exists shipment (
  ship_id      bigint generated always as identity primary key,
  lot_id       text not null references lot(lot_id),
  order_no     text references sales_order(order_no),               -- REWORK LOT 은 수주가 섞여 있어 비워 둔다
  model_id     text not null references model(model_id),
  qty          int not null check (qty > 0),
  confirmed_at timestamptz not null default now(),
  worker_id    text references worker(worker_id)
);
create index if not exists ix_shipment_lot on shipment(lot_id);
create table if not exists ship_cancel (                              -- 확정했는데 실제로는 안 나감
  id bigint generated always as identity primary key,
  ship_id bigint not null unique references shipment(ship_id), qty int not null,
  reason text not null, approved_by text not null references worker(worker_id), at timestamptz not null default now()
);
create table if not exists ship_return (                              -- 나갔다가 고객에게서 돌아옴 (셀 1개 = 한 줄)
  id bigint generated always as identity primary key,
  ship_id bigint references shipment(ship_id), cell_id text not null unique references cell(cell_id), qr_code text not null,
  reason text not null, approved_by text not null references worker(worker_id), at timestamptz not null default now()
);

create or replace function trg_no_change() returns trigger language plpgsql as $$
begin
  raise exception '확정된 기록은 고치거나 지울 수 없습니다 (%) · 취소 / 반품으로 따로 기록하세요', tg_table_name;
end $$;
create or replace function trg_shipped_cell() returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('mes.ship_change', true), '') <> 'on' then
    raise exception '출하된 셀 %은(는) 상태를 바꿀 수 없습니다 · 출하 취소 / 반품 입고로 처리하세요', old.cell_id;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
do $$
declare t text;
begin
  foreach t in array array['shipment', 'ship_cancel', 'ship_return'] loop
    execute format('drop trigger if exists no_change on %I', t);
    execute format('create trigger no_change before update or delete on %I for each row execute function trg_no_change()', t);
  end loop;
  drop trigger if exists shipped_cell_u on cell;
  create trigger shipped_cell_u before update of status on cell for each row when (old.status = '출하' and new.status is distinct from old.status) execute function trg_shipped_cell();
  drop trigger if exists shipped_cell_d on cell;
  create trigger shipped_cell_d before delete on cell for each row when (old.status = '출하') execute function trg_shipped_cell();
end $$;

insert into shipment(lot_id, order_no, model_id, qty, confirmed_at, worker_id)       -- 지난 출하도 확정 기록으로 옮긴다
select p.lot_id, l.order_no, l.model_id, p.out_qty, p.ended_at, p.worker_id
from process_history p join lot l using (lot_id)
where p.process = '포장·출하' and p.ended_at is not null and p.out_qty > 0 and not exists (select 1 from shipment) order by p.ended_at;

-- 3. 반제품 LOT: 원래 LOT + 지그 번호 -----------------------------------------------------
create table if not exists semi_lot (
  semi_id    text primary key,
  lot_id     text not null references lot(lot_id),                   -- 원래 LOT
  carrier_id text not null references carrier(carrier_id),           -- 담긴 지그
  qty        int not null,
  in_at      timestamptz not null default now(),                     -- 반제품 입고 (외관검사 합격)
  out_at     timestamptz,                                            -- 반제품 출고 (필름포장 시작)
  unique (lot_id, carrier_id)
);
create or replace function fn_semi_in(p_lot text) returns int language plpgsql as $$
declare v_n int;
begin
  insert into semi_lot(semi_id, lot_id, carrier_id, qty)
  select 'S' || substr(p_lot, 2) || '-' || row_number() over (order by h.carrier_id), p_lot, h.carrier_id, count(*)
  from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null
  where c.current_lot_id = p_lot and c.status = '정상' group by h.carrier_id
  on conflict (lot_id, carrier_id) do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;
select fn_semi_in(lot_id) from lot l where status = '필름포장' and lot_type = '정규'
  and not exists (select 1 from process_history p where p.lot_id = l.lot_id and p.process = '필름포장');

-- 4. 간이 ERP 전송 -----------------------------------------------------------------
create table if not exists erp_tx (                                   -- MES 가 보낸 전송 기록
  id bigint generated always as identity primary key,
  tx_key text not null unique,                                        -- 같은 일은 한 번만
  kind text not null, item text not null check (item in ('원장', '반제품', '재작업 재공', '완제품', '반품')),
  model_id text not null references model(model_id), lot_id text references lot(lot_id), qty int not null,
  status text not null default '전송 대기' check (status in ('전송 대기', '완료', '실패')),
  tries int not null default 0, error text, created_at timestamptz not null default now(), sent_at timestamptz
);
create index if not exists ix_erp_tx_open on erp_tx(id) where status <> '완료';
create table if not exists erp_ledger (                               -- ERP 가 받은 재고 원장
  tx_key text primary key, kind text not null, item text not null, model_id text not null, lot_id text, qty int not null,
  received_at timestamptz not null default now()
);

create or replace function fn_erp_push(p_id bigint) returns text language plpgsql as $$
declare x erp_tx%rowtype; v_fail int;
begin
  select * into x from erp_tx where id = p_id for update;
  if x.id is null then raise exception '전송 건 %이(가) 없습니다', p_id; end if;
  if x.status = '완료' then return '이미 전송됨'; end if;
  select value::int into v_fail from app_config where key = 'erp_fail_left' for update;       -- 시연: 다음 n건을 일부러 실패
  if coalesce(v_fail, 0) > 0 then
    update app_config set value = (v_fail - 1)::text where key = 'erp_fail_left';
    update erp_tx set status = '실패', tries = tries + 1, error = 'ERP 응답 없음 (시연)' where id = p_id;
    return '실패';
  end if;
  insert into erp_ledger(tx_key, kind, item, model_id, lot_id, qty) values (x.tx_key, x.kind, x.item, x.model_id, x.lot_id, x.qty)
  on conflict (tx_key) do nothing;                                    -- ERP 도 같은 건은 두 번 받지 않는다
  update erp_tx set status = '완료', tries = tries + 1, error = null, sent_at = now() where id = p_id;
  return '완료';
end $$;

create or replace function fn_erp_emit(p_key text, p_kind text, p_item text, p_model text, p_lot text, p_qty int) returns void language plpgsql as $$
declare v_id bigint;
begin
  if coalesce(p_qty, 0) = 0 then return; end if;
  insert into erp_tx(tx_key, kind, item, model_id, lot_id, qty) values (p_key, p_kind, p_item, p_model, p_lot, p_qty)
  on conflict (tx_key) do nothing returning id into v_id;
  if v_id is not null then perform fn_erp_push(v_id); end if;
end $$;

-- 5. 재고가 움직이는 순간을 DB 가 잡는다 -------------------------------------------------------
create or replace function trg_stock_lot() returns trigger language plpgsql as $$
begin
  perform fn_erp_emit('RCV:' || new.lot_id, '원장 입고', '원장', new.model_id, new.lot_id, new.sheet_count);
  return null;
end $$;

create or replace function trg_stock_start() returns trigger language plpgsql as $$
declare l lot%rowtype;
begin
  select * into l from lot where lot_id = new.lot_id;
  if new.process = '가공' then
    perform fn_erp_emit('S:' || new.id, '가공 투입', '원장', l.model_id, l.lot_id, -l.sheet_count);
  elsif new.process = '필름포장' and l.lot_type = '정규' then
    update semi_lot set out_at = now() where lot_id = l.lot_id and out_at is null;
    perform fn_erp_emit('S:' || new.id, '필름포장 투입', '반제품', l.model_id, l.lot_id, -new.in_qty);
  end if;
  return null;
end $$;

create or replace function trg_stock_end() returns trigger language plpgsql as $$
declare l lot%rowtype; k text := 'E:' || new.id; v_lost int;
begin
  select * into l from lot where lot_id = new.lot_id;
  v_lost := coalesce(new.in_qty, 0) - coalesce(new.out_qty, 0);
  if l.lot_type = '정규' then
    if new.process = '외관검사' then
      perform fn_erp_emit(k, '외관검사 합격', '반제품', l.model_id, l.lot_id, new.out_qty);
      if new.out_qty > 0 then perform fn_semi_in(l.lot_id); end if;
    elsif new.process = '세정' then
      perform fn_erp_emit(k, '재세정 중 손실', '반제품', l.model_id, l.lot_id, -v_lost);
    elsif new.process = '포장검사' then
      perform fn_erp_emit(k, '포장검사 합격', '완제품', l.model_id, l.lot_id, new.out_qty);
      perform fn_erp_emit(k || ':B', 'B급 분리', '재작업 재공', l.model_id, l.lot_id, new.bgrade_qty);
    end if;
  else
    if new.process in ('세정', '필름포장') then
      perform fn_erp_emit(k, '재작업 중 폐기', '재작업 재공', l.model_id, l.lot_id, -v_lost);
    elsif new.process = '포장검사' then
      perform fn_erp_emit(k || ':R', '재작업 완료', '재작업 재공', l.model_id, l.lot_id, coalesce(new.bgrade_qty, 0) - new.in_qty);
      perform fn_erp_emit(k, '포장검사 합격', '완제품', l.model_id, l.lot_id, new.out_qty);
    end if;
  end if;
  if new.process = '포장·출하' then
    if new.out_qty > 0 then
      insert into shipment(lot_id, order_no, model_id, qty, worker_id) values (l.lot_id, l.order_no, l.model_id, new.out_qty, new.worker_id);
    end if;
    perform fn_erp_emit(k, '출하 확정', '완제품', l.model_id, l.lot_id, -new.out_qty);
    perform fn_erp_emit(k || ':L', '출하 전 폐기', '완제품', l.model_id, l.lot_id, -v_lost);
  end if;
  return null;
end $$;

create or replace function trg_stock_break() returns trigger language plpgsql as $$               -- 공정 사이에서 기다리던 셀이 깨졌을 때
declare l lot%rowtype;
begin
  select l2.* into l from cell c join lot l2 on l2.lot_id = c.current_lot_id where c.cell_id = new.cell_id;
  if l.lot_id is null or l.status <> '필름포장' or exists (select 1 from process_history where lot_id = l.lot_id and ended_at is null) then return null; end if;
  perform fn_erp_emit('B:' || new.break_id, '대기 중 파손', case when l.lot_type = '정규' then '반제품' else '재작업 재공' end, l.model_id, l.lot_id, -1);
  return null;
end $$;

drop trigger if exists stock_lot on lot;
create trigger stock_lot after insert on lot for each row when (new.lot_type = '정규') execute function trg_stock_lot();
drop trigger if exists stock_start on process_history;
create trigger stock_start after insert on process_history for each row when (new.ended_at is null) execute function trg_stock_start();
drop trigger if exists stock_end on process_history;
create trigger stock_end after update of ended_at on process_history for each row when (old.ended_at is null and new.ended_at is not null) execute function trg_stock_end();
drop trigger if exists stock_break on break_log;
create trigger stock_break after insert on break_log for each row execute function trg_stock_break();

-- 6. MES 실물 수량 (셀을 직접 센다) vs ERP 수량 (받은 전송의 합) ------------------------------------
create or replace view v_stock_mes with (security_invoker = true) as
with open_lot as (
  select l.lot_id, l.model_id, l.lot_type, l.status, l.sheet_count,
         exists (select 1 from process_history p where p.lot_id = l.lot_id and p.process = l.status and p.ended_at is null) as working
  from lot l where l.status <> '완료'
), q as (
  select '원장' as item, model_id, sum(sheet_count)::int as qty from open_lot where lot_type = '정규' and status in ('원장 입고', '가공') and not working group by 2
  union all
  select '반제품', o.model_id, count(*)::int from open_lot o join cell c on c.current_lot_id = o.lot_id and c.status = '정상'
  where o.lot_type = '정규' and ((o.status = '필름포장' and not o.working) or o.status = '세정') group by 2
  union all
  select '재작업 재공', o.model_id, count(*)::int from open_lot o join cell c on c.current_lot_id = o.lot_id and c.status in ('정상', '리워크')
  where o.lot_type = 'REWORK' and o.status in ('세정', '필름포장', '포장검사') group by 2
  union all
  select '재작업 재공', l.model_id, count(*)::int from cell c join lot l on l.lot_id = c.lot_id where c.status = 'B급 대기' group by 2
  union all
  select '완제품', o.model_id, count(*)::int from open_lot o join cell c on c.current_lot_id = o.lot_id and c.status = '정상' where o.status = '포장·출하' group by 2
  union all
  select '반품', l.model_id, count(*)::int from cell c join lot l on l.lot_id = c.lot_id where c.status = '반품' group by 2
)
select i.item, i.ord, m.model_id, coalesce(sum(q.qty), 0)::int as qty
from (values ('원장', 1), ('반제품', 2), ('재작업 재공', 3), ('완제품', 4), ('반품', 5)) i(item, ord) cross join model m
left join q on q.item = i.item and q.model_id = m.model_id group by 1, 2, 3;

insert into erp_ledger(tx_key, kind, item, model_id, qty)                                     -- 연동 시작 시점의 기초 재고 (한 번만)
select 'OPEN:' || item || ':' || model_id, '기초 재고', item, model_id, qty from v_stock_mes
where not exists (select 1 from erp_ledger where kind = '기초 재고');

create or replace view v_stock with (security_invoker = true) as
select s.item, s.ord, s.model_id, s.qty as mes_qty, coalesce(e.qty, 0)::int as erp_qty, s.qty - coalesce(e.qty, 0)::int as diff
from v_stock_mes s left join (select item, model_id, sum(qty) as qty from erp_ledger group by 1, 2) e using (item, model_id);

-- 7. 하루 한 번 대조 ----------------------------------------------------------------
create table if not exists erp_recon (
  day date not null, item text not null, model_id text not null, mes_qty int not null, erp_qty int not null, diff int not null,
  checked_at timestamptz not null default now(), primary key (day, item, model_id)
);
create or replace function fn_erp_recon() returns text language plpgsql as $$
declare v_bad int;
begin
  insert into erp_recon(day, item, model_id, mes_qty, erp_qty, diff) select (now() at time zone 'Asia/Seoul')::date, item, model_id, mes_qty, erp_qty, diff from v_stock
  on conflict (day, item, model_id) do update set mes_qty = excluded.mes_qty, erp_qty = excluded.erp_qty, diff = excluded.diff, checked_at = now();
  select count(*) into v_bad from erp_recon where day = (now() at time zone 'Asia/Seoul')::date and diff <> 0;
  return case when v_bad = 0 then '대조 완료 · 모두 일치' else '대조 완료 · 차이 ' || v_bad || '건' end;
end $$;
create or replace view v_erp_diff with (security_invoker = true) as                          -- 마지막 대조에서 안 맞은 것
select r.*, (select count(*) from erp_tx t where t.status = '실패' and t.item = r.item and t.model_id = r.model_id)::int as failed_tx
from erp_recon r where r.day = (select max(day) from erp_recon) and r.diff <> 0;

create or replace function fn_erp_resend(p_id bigint) returns text language plpgsql as $$
declare v text;
begin
  if (select status from erp_tx where id = p_id) = '완료' then raise exception '이미 전송된 건입니다 · 두 번 보내지 않습니다'; end if;
  v := fn_erp_push(p_id);
  return case when v = '완료' then '재전송 완료 · ' || fn_erp_recon() else '재전송 실패' end;
end $$;
create or replace function fn_erp_fail_demo(p_n int default 1) returns text language sql as $$     -- 시연: 다음 전송 n건을 실패시킨다
  insert into app_config(key, value) values ('erp_fail_left', p_n::text) on conflict (key) do update set value = excluded.value
  returning '다음 전송 ' || p_n || '건이 실패합니다'
$$;

-- 8. 출하 취소 · 반품 입고 -------------------------------------------------------------
create or replace function fn_ship_cancel(p_ship bigint, p_approver text, p_reason text) returns text language plpgsql as $$
declare s shipment%rowtype; v_n int;
begin
  select * into s from shipment where ship_id = p_ship;
  if s.ship_id is null then raise exception '출하 %이(가) 없습니다', p_ship; end if;
  perform 1 from lot where lot_id = s.lot_id for update;
  if exists (select 1 from ship_cancel where ship_id = p_ship) then raise exception '이미 취소된 출하입니다'; end if;
  if exists (select 1 from ship_return where ship_id = p_ship) then raise exception '반품이 들어온 출하입니다 · 이미 고객에게 나갔으므로 취소할 수 없습니다'; end if;
  if nullif(btrim(p_approver), '') is null then raise exception '승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 사유를 입력하세요'; end if;
  perform fn_need_dept(p_approver, array['생산관리'], '출하 취소 승인');
  insert into ship_cancel(ship_id, qty, reason, approved_by) values (p_ship, s.qty, btrim(p_reason), p_approver);
  perform set_config('mes.ship_change', 'on', true);
  update cell set status = '정상' where current_lot_id = s.lot_id and status = '출하';
  get diagnostics v_n = row_count;
  perform set_config('mes.ship_change', 'off', true);
  if v_n <> s.qty then raise exception '출하 수량(%)과 셀 수(%)가 달라 취소할 수 없습니다', s.qty, v_n; end if;
  update lot set status = '포장·출하' where lot_id = s.lot_id;
  perform fn_erp_emit('CXL:' || p_ship, '출하 취소', '완제품', s.model_id, s.lot_id, s.qty);
  return s.lot_id || ' · ' || s.qty || '셀 출하 취소 · 완제품으로 되돌림 (다시 출하 확정 가능)';
end $$;

create or replace function fn_ship_return(p_qrs text[], p_approver text, p_reason text) returns text language plpgsql as $$
declare q text; c record; v_ship bigint; n int := 0;
begin
  if nullif(btrim(p_approver), '') is null then raise exception '승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '반품 사유를 입력하세요'; end if;
  perform fn_need_dept(p_approver, array['품질'], '반품 입고 승인');
  foreach q in array coalesce(p_qrs, '{}') loop
    q := btrim(q); continue when q = '';
    select x.*, l.model_id into c from qr_history h join cell x on x.cell_id = h.cell_id join lot l on l.lot_id = x.lot_id where h.qr_code = q for update of x;
    if c.cell_id is null then raise exception '없는 QR입니다: %', q; end if;
    if c.status = '반품' then raise exception '이미 반품 입고된 셀입니다: %', q; end if;
    if c.status <> '출하' then raise exception '출하된 셀이 아닙니다: % (상태 %)', q, c.status; end if;
    select max(s.ship_id) into v_ship from shipment s where s.lot_id = c.current_lot_id and not exists (select 1 from ship_cancel k where k.ship_id = s.ship_id);
    insert into ship_return(ship_id, cell_id, qr_code, reason, approved_by) values (v_ship, c.cell_id, q, btrim(p_reason), p_approver);
    perform set_config('mes.ship_change', 'on', true);
    update cell set status = '반품' where cell_id = c.cell_id;
    perform set_config('mes.ship_change', 'off', true);
    perform fn_erp_emit('RTN:' || c.cell_id, '반품 입고', '반품', c.model_id, c.lot_id, 1);
    n := n + 1;
  end loop;
  if n = 0 then raise exception '반품 QR을 입력하세요'; end if;
  return n || '셀 반품 입고 · 완제품과 섞지 않고 반품 재고로';
end $$;

create or replace view v_shipment with (security_invoker = true) as
select s.ship_id, s.confirmed_at, s.lot_id, s.order_no, s.model_id, s.qty, w.name as worker_name,
       case when c.id is not null then '취소됨' when r.n > 0 then '반품 ' || r.n || '셀' else '확정' end as state,
       c.reason as cancel_reason, a.name as cancel_by, c.at as cancel_at, coalesce(r.n, 0)::int as returned
from shipment s left join worker w on w.worker_id = s.worker_id
left join ship_cancel c using (ship_id) left join worker a on a.worker_id = c.approved_by
left join lateral (select count(*) as n from ship_return x where x.ship_id = s.ship_id) r on true;

-- 9. 다른 집계도 맞춘다 --------------------------------------------------------------
create or replace view v_work_done with (security_invoker = true) as          -- 취소된 출하는 실적에서 뺀다
select p.id, p.lot_id, l.model_id, p.process, p.equipment_id, w.name as worker_name, p.started_at, p.ended_at,
       round(extract(epoch from p.ended_at - p.started_at) / 60.0 - p.hold_min, 1) as work_min, p.hold_min, p.in_qty, p.loss_qty, p.out_qty, p.note
from process_history p join lot l using (lot_id) left join worker w on w.worker_id = p.worker_id
where p.ended_at is not null and coalesce(p.note, '') not like '%출하 취소%';

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_ship_cancel(bigint,text,text)'::regprocedure), chr(13), '');
  if position('note = concat_ws' in src) = 0 then
    src := replace(src, '  update lot set status = ''포장·출하''', E'  update process_history set note = concat_ws('' / '', note, ''출하 취소'') where id = (select max(id) from process_history where lot_id = s.lot_id and process = ''포장·출하'' and ended_at is not null);\n  update lot set status = ''포장·출하''');
    execute src;
  end if;
  src := replace(pg_get_functiondef('fn_refresh_dash_agg(boolean)'::regprocedure), chr(13), '');
  if position('반품' in src) = 0 then
    src := replace(src, 'c.status = ''출하''', 'c.status in (''출하'', ''반품'')'); execute src;
  end if;
  src := pg_get_viewdef('v_order_progress'::regclass);
  if position('반품' in src) = 0 then
    src := regexp_replace(src, '\(ce\.status = ''출하''::text\)', '(ce.status = ANY (ARRAY[''출하''::text, ''반품''::text]))', 'g');
    if position('반품' in src) = 0 then raise exception 'v_order_progress 패치 실패'; end if;
    execute 'create or replace view v_order_progress with (security_invoker = true) as ' || src;
  end if;
end $$;

-- 10. 수율 나누기: 셀 수율 (가공 투입 → 외관검사 합격) / 포장 수율 (필름포장 투입 → 포장검사 첫 합격) ------------------
create or replace view v_yield_split with (security_invoker = true) as
with c as (          -- 외관검사까지 끝났거나 그 전에 폐기된 LOT
  select max(p.ended_at)::date as day, p.lot_id, 500 as in_cells,
         coalesce(max(p.out_qty) filter (where p.process = '외관검사'), 0) as ok
  from process_history p join lot l using (lot_id) where l.lot_type = '정규' and p.process in ('가공', '열처리', '외관검사') and p.ended_at is not null
  group by p.lot_id having bool_or(p.process = '외관검사') or bool_or(p.out_qty = 0)
), bad as (           -- 포장검사에서 한 번이라도 불량이 난 셀 (B급 포함 · 셀 기준이라 재작업해도 한 번만 센다)
  select c.lot_id, count(distinct i.cell_id)::int as n from inspection i join cell c using (cell_id)
  where i.process = '포장검사' and i.result = '불량' group by 1
), f as (            -- 포장검사까지 끝났거나 그 전에 폐기된 LOT
  select max(p.ended_at)::date as day, p.lot_id, max(p.in_qty) filter (where p.process = '필름포장') as in_cells,
         coalesce(max(p.out_qty + p.bgrade_qty) filter (where p.process = '포장검사' and p.out_qty > 0), 0) as passed
  from process_history p join lot l using (lot_id) where l.lot_type = '정규' and p.process in ('필름포장', '포장검사') and p.ended_at is not null
  group by p.lot_id having bool_or(p.process = '포장검사') or bool_or(p.out_qty = 0)
)
select d.day, a.in_cells as cell_in, a.ok as cell_ok, round(100.0 * a.ok / nullif(a.in_cells, 0), 2) as cell_yield,
       b.in_cells as pack_in, b.ok as pack_ok, round(100.0 * b.ok / nullif(b.in_cells, 0), 2) as pack_yield
from (select day from c union select day from f) d
left join (select day, sum(in_cells)::int as in_cells, sum(ok)::int as ok from c group by 1) a using (day)
left join (select f.day, sum(f.in_cells)::int as in_cells, sum(case when f.passed = 0 then 0 else f.in_cells - coalesce(bad.n, 0) end)::int as ok from f left join bad using (lot_id) group by 1) b using (day);

-- 11. 권한 · 예약 -------------------------------------------------------------------
grant select on shipment, ship_cancel, ship_return, semi_lot, erp_tx, erp_ledger, erp_recon, v_stock_mes, v_stock, v_erp_diff, v_shipment, v_yield_split, v_work_done, v_order_progress to anon;
do $$
declare t text;
begin
  foreach t in array array['shipment', 'ship_cancel', 'ship_return', 'semi_lot', 'erp_tx', 'erp_ledger', 'erp_recon'] loop
    execute format('alter table %I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
select cron.schedule('display-mes-erp-recon', '10 15 * * *', $$select fn_erp_recon()$$);      -- 매일 00:10 (KST)
select fn_erp_recon();
