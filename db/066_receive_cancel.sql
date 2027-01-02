-- 066 입고 · LOT 등록 취소
-- 가공을 시작하기 전까지만 취소할 수 있다. 시작한 LOT은 막고, 같은 박스에서 아직 시작하지 않은 LOT만 취소할 수 있다.
-- 기록은 지우지 않는다: LOT 줄은 남기고 lot_cancel 에 누가 · 왜 취소했는지 적는다.
--   LOT 상태는 '완료'(더 진행하지 않음)로 닫고 수주와의 연결만 끊는다 → 재공 · 재고 · 수주 투입 수량에서 모두 빠진다.
create table if not exists lot_cancel (
  lot_id      text primary key references lot(lot_id),
  box_id      text not null references raw_box(box_id),
  model_id    text not null references model(model_id),
  order_no    text references sales_order(order_no),
  cust_box_no text not null,
  sheet_count int  not null,
  received_at timestamptz not null,
  canceled_at timestamptz not null default now(),
  worker_id   text not null references worker(worker_id),
  reason      text not null check (btrim(reason) <> '')
);
create index if not exists ix_lot_cancel_box on lot_cancel(box_id);
alter table lot_cancel enable row level security;
revoke insert, update, delete, truncate on lot_cancel from anon, authenticated;
grant select on lot_cancel to anon;
drop policy if exists dashboard_read on lot_cancel;
create policy dashboard_read on lot_cancel for select to anon using (true);

-- 통째로 취소한 박스는 같은 고객 박스 번호로 다시 입고할 수 있다
alter table raw_box add column if not exists canceled_at timestamptz;
drop index if exists raw_box_cust_uq;
create unique index raw_box_cust_uq on raw_box(customer_id, cust_box_no) where canceled_at is null;

do $$
declare d text; a text; b text;
begin
  select pg_get_functiondef('fn_receive_box(text,text,int,text)'::regprocedure) into d;
  a := 'where customer_id = v_cust and cust_box_no = v_no;';
  if position('canceled_at is null' in d) = 0 then
    if position(a in d) = 0 then raise exception 'fn_receive_box 를 고칠 자리를 찾지 못했습니다'; end if;
    execute replace(d, a, 'where customer_id = v_cust and cust_box_no = v_no and canceled_at is null;');
  end if;
  select pg_get_functiondef('fn_scan(text,text,text)'::regprocedure) into d;
  a := '  if l.status = ''완료'' then';
  b := '  if exists (select 1 from lot_cancel where lot_id = l.lot_id) then raise exception ''입고를 취소한 LOT입니다: % · 다시 쓰려면 새로 입고하세요'', l.lot_id; end if;' || chr(10);
  if position('lot_cancel' in d) = 0 then
    if position(a in d) = 0 then raise exception 'fn_scan 을 고칠 자리를 찾지 못했습니다'; end if;
    execute replace(d, a, b || a);
  end if;
end $$;

-- p_lots 가 비어 있으면 박스 통째로
create or replace function fn_receive_cancel(p_box text, p_lots text[], p_worker text, p_reason text) returns text language plpgsql as $$
declare x raw_box%rowtype; l record; v_ids text[] := p_lots; v text; n int := 0; v_all boolean;
begin
  select * into x from raw_box where box_id = p_box for update;
  if x.box_id is null then raise exception '원장 박스 %이(가) 없습니다', p_box; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '취소하는 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '입고 취소');
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 사유를 입력하세요'; end if;
  if coalesce(cardinality(v_ids), 0) = 0 then select array_agg(lot_id) into v_ids from lot where box_id = p_box; end if;
  select string_agg(u, ', ') into v from unnest(v_ids) u where not exists (select 1 from lot where lot_id = u and box_id = p_box);
  if v is not null then raise exception '%은(는) 박스 %의 LOT이 아닙니다', v, p_box; end if;
  for l in select * from lot where lot_id = any(v_ids) order by lot_id for update loop             -- 잠그고 본다: 취소와 시작이 겹치지 않게
    if exists (select 1 from lot_cancel where lot_id = l.lot_id) then raise exception '%은(는) 이미 취소한 LOT입니다', l.lot_id; end if;
    if l.status <> '가공' or exists (select 1 from process_history where lot_id = l.lot_id) then
      raise exception '인터락: %은(는) 이미 가공을 시작해 입고를 취소할 수 없습니다', l.lot_id;
    end if;
    perform fn_check_qhold(l.lot_id);
    update amr_move set status = '취소', arrived_at = now(), worker_id = p_worker, reason = '입고 취소' where lot_id = l.lot_id and arrived_at is null;
    insert into lot_cancel(lot_id, box_id, model_id, order_no, cust_box_no, sheet_count, received_at, worker_id, reason)
    values (l.lot_id, p_box, l.model_id, l.order_no, x.cust_box_no, l.sheet_count, l.created_at, p_worker, btrim(p_reason));
    update lot set status = '완료', hold = false, hold_reason = null, order_no = null where lot_id = l.lot_id;
    perform fn_erp_emit('RCVX:' || l.lot_id, '입고 취소', '원장', l.model_id, l.lot_id, -l.sheet_count);
    n := n + 1;
  end loop;
  v_all := not exists (select 1 from lot a where a.box_id = p_box and not exists (select 1 from lot_cancel c where c.lot_id = a.lot_id));
  if v_all then
    update raw_box set canceled_at = now(), order_no = null where box_id = p_box;
    update sim_slot set lot_id = null where lot_id = p_box;                                         -- 계획 자리는 비워 두고 새 원장을 기다린다
    update prod_plan_slot set lot_id = null where lot_id = p_box;
    update makeup set status = '계획됨', new_lot_id = null, received_at = null where new_lot_id = p_box;
    return p_box || ' 입고 취소 · LOT ' || n || '개 · 고객 번호 ' || x.cust_box_no || '는 다시 입고할 수 있습니다';
  end if;
  return p_box || ' · LOT ' || n || '개 등록 취소 · 나머지 LOT은 그대로 진행합니다';
end $$;
revoke execute on function fn_receive_cancel(text, text[], text, text) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke execute on function fn_receive_cancel(text, text[], text, text) from anon'; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then execute 'revoke execute on function fn_receive_cancel(text, text[], text, text) from authenticated'; end if;
end $$;
