-- 044 출하 박스 · 재포장: 고객이 박스당 수량을 바꾸면 박스 번호만 새로 받는다.
--   포장·출하가 끝나면 출하 박스(SB-YYMMDD-NNN)가 생기고, 매일 17시에 상차(실물 출발)한다.
--   상차 전: [생산관리] 재포장 지시 → [제조] 이전 박스를 모두 스캔 → 새 박스. 셀 ID · QR · LOT · 출하 수량은 그대로다.
--   이전 박스는 지우지 않고 '해체됨'으로 남겨 새 박스와 이어 둔다. 상차한 뒤에는 재포장도 출하 취소도 안 되고 반품 입고만 된다.
--   선행: 001 ~ 043. 다시 실행해도 안전하다.

alter table sales_order add column if not exists pack_qty int not null default 100;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'sales_order_pack_qty_check') then
    alter table sales_order add constraint sales_order_pack_qty_check check (pack_qty between 1 and 500);
  end if;
end $$;

create table if not exists repack (
  repack_id    bigint generated always as identity primary key,
  order_no     text not null references sales_order(order_no),
  new_qty      int  not null check (new_qty between 1 and 500),
  reason       text not null check (btrim(reason) <> ''),
  status       text not null default '지시' check (status in ('지시', '완료', '취소')),
  requested_by text not null references worker(worker_id),
  requested_at timestamptz not null default now(),
  done_by      text references worker(worker_id),               -- 완료한 [제조] 또는 거둔 [생산관리]
  done_at      timestamptz,
  drop_reason  text,
  auto         boolean not null default false                   -- 가상 공장이 만든 지시
);
create table if not exists ship_box (
  ship_box_id int generated always as identity primary key,
  box_no      text not null unique,
  order_no    text references sales_order(order_no),
  model_id    text not null references model(model_id),
  qty         int  not null check (qty > 0),
  pack_qty    int  not null,                                     -- 이때의 박스당 기준 수량
  status      text not null default '포장됨' check (status in ('포장됨', '상차됨', '해체됨')),
  packed_at   timestamptz not null default now(),
  packed_by   text references worker(worker_id),
  from_repack bigint references repack(repack_id),               -- 재포장으로 생긴 박스
  loaded_at   timestamptz,
  loaded_by   text references worker(worker_id),
  opened_at   timestamptz,
  open_reason text
);
create index if not exists ix_ship_box_live on ship_box(order_no) where status = '포장됨';
create index if not exists ix_ship_box_packed on ship_box(packed_at);
create index if not exists ix_ship_box_from on ship_box(from_repack) where from_repack is not null;
create table if not exists ship_box_lot (                        -- 박스 안의 셀. 셀마다 한 줄 대신 LOT별로 묶어 용량을 줄인다
  ship_box_id int  not null references ship_box(ship_box_id),
  lot_id      text not null references lot(lot_id),
  cells       text[] not null check (cardinality(cells) > 0),
  primary key (ship_box_id, lot_id)
);
create index if not exists ix_ship_box_lot on ship_box_lot(lot_id);
create table if not exists repack_box (                          -- 재포장으로 해체하는 이전 박스
  repack_id   bigint not null references repack(repack_id),
  ship_box_id int    not null references ship_box(ship_box_id),
  primary key (repack_id, ship_box_id)
);
create index if not exists ix_repack_box on repack_box(ship_box_id);

-- 1. 박스 만들기: 받은 순서대로 p_qty 개씩 담는다 -------------------------------------
create or replace function fn_box_make(p_order text, p_model text, p_cells text[], p_qty int, p_worker text, p_repack bigint default null, p_at timestamptz default now())
returns text[] language plpgsql as $$
declare v_day text := to_char(p_at at time zone 'Asia/Seoul', 'YYMMDD'); v_n int; v_id int; v_no text; v_out text[] := '{}'; v_part text[]; i int := 1;
begin
  perform pg_advisory_xact_lock(hashtext('ship_box_no'));
  select coalesce(max(substr(box_no, 11)::int), 0) into v_n from ship_box where box_no like 'SB-' || v_day || '-%';
  while i <= coalesce(cardinality(p_cells), 0) loop
    v_part := p_cells[i : i + p_qty - 1]; v_n := v_n + 1; v_no := 'SB-' || v_day || '-' || lpad(v_n::text, greatest(3, length(v_n::text)), '0');
    insert into ship_box(box_no, order_no, model_id, qty, pack_qty, packed_at, packed_by, from_repack)
    values (v_no, p_order, p_model, cardinality(v_part), p_qty, p_at, p_worker, p_repack) returning ship_box_id into v_id;
    insert into ship_box_lot select v_id, c.current_lot_id, array_agg(c.cell_id order by u.o)
      from unnest(v_part) with ordinality u(cell_id, o) join cell c using (cell_id) group by 2;
    v_out := v_out || v_no; i := i + p_qty;
  end loop;
  return v_out;
end $$;

create or replace function trg_ship_pack() returns trigger language plpgsql as $$
declare v_cells text[];
begin
  select array_agg(cell_id order by cell_id) into v_cells from cell where current_lot_id = new.lot_id and status = '출하';
  perform fn_box_make(new.order_no, new.model_id, v_cells, coalesce((select pack_qty from sales_order where order_no = new.order_no), 100), new.worker_id, null, new.confirmed_at);
  return null;
end $$;
drop trigger if exists ship_pack on shipment;
create trigger ship_pack after insert on shipment for each row execute function trg_ship_pack();

-- 2. 상차 [제조]: 박스 번호를 찍는다. 하나라도 안 되면 아무것도 싣지 않는다 ---------------
create or replace function fn_box_block(p_id int) returns text language sql stable as $$      -- 상차할 수 없는 이유 (없으면 null)
  select coalesce(
    (select '재포장 지시 #' || r.repack_id || ' 진행 중' from repack_box b join repack r using (repack_id) where b.ship_box_id = p_id and r.status = '지시' limit 1),
    (select '클레임 #' || min(k.claim_id) || ' 의심 셀 ' || count(distinct k.cell_id) || '개 포함 · 종결 뒤 상차'
     from ship_box_lot x join claim_cell k on k.lot_id = x.lot_id and k.cell_id = any(x.cells) join claim m on m.claim_id = k.claim_id
     where x.ship_box_id = p_id and m.status <> '종결' having count(*) > 0),
    (select '클레임 #' || min(k.claim_id) || ' 의심 셀 ' || count(distinct k.cell_id) || '개 포함 · 종결 뒤 상차'
     from claim m join claim_cell k using (claim_id) join cell c on c.cell_id = k.cell_id and c.current_lot_id <> k.lot_id
          join ship_box_lot x on x.lot_id = c.current_lot_id and c.cell_id = any(x.cells)
     where x.ship_box_id = p_id and m.status <> '종결' having count(*) > 0))
$$;

create or replace function fn_box_load(p_boxes text[], p_worker text) returns text language plpgsql as $$
declare k text; b ship_box%rowtype; v text; n int := 0; q int := 0;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '작업자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '상차');
  for k in select distinct upper(btrim(u)) from unnest(p_boxes) u where btrim(u) <> '' order by 1 loop
    select * into b from ship_box where box_no = k for update;
    if b.ship_box_id is null then raise exception '없는 출하 박스 번호입니다: %', k; end if;
    if b.status = '상차됨' then raise exception '이미 상차한 박스입니다: %', k; end if;
    if b.status = '해체됨' then
      select string_agg(y.box_no, ', ' order by y.box_no) into v from repack_box r join repack p on p.repack_id = r.repack_id and p.status = '완료'
        join ship_box y on y.from_repack = r.repack_id where r.ship_box_id = b.ship_box_id;
      raise exception '인터락: %은(는) 해체된 박스입니다%', k, coalesce(' · 새 박스 번호 ' || v, ' · ' || b.open_reason);
    end if;
    v := fn_box_block(b.ship_box_id);
    if v is not null then raise exception '인터락: % 상차 막힘 · %', k, v; end if;
    update ship_box set status = '상차됨', loaded_at = now(), loaded_by = p_worker where ship_box_id = b.ship_box_id;
    n := n + 1; q := q + b.qty;
  end loop;
  if n = 0 then raise exception '박스 번호를 찍으세요'; end if;
  return format('박스 %s개 · %s셀 상차', n, q);
end $$;

-- 3. 재포장: [생산관리] 지시 → [제조] 스캔 · 완료 ----------------------------------------
create or replace function fn_repack_request(p_order text, p_boxes text[], p_qty int, p_approver text, p_reason text, p_next boolean default true, p_auto boolean default false)
returns bigint language plpgsql as $$
declare v_ids int[]; v_sizes int[]; v_sum int; v_id bigint; v text; b record;
begin
  if nullif(btrim(p_approver), '') is null then raise exception '지시자를 선택하세요'; end if;
  perform fn_need_dept(p_approver, array['생산관리'], '재포장 지시');
  if coalesce(btrim(p_reason), '') = '' then raise exception '고객 요청 내용을 입력하세요'; end if;
  if p_qty is null or p_qty not between 1 and 500 then raise exception '박스당 수량은 1 ~ 500셀로 입력하세요'; end if;
  perform 1 from sales_order where order_no = p_order for update;
  if not found then raise exception '없는 수주입니다: %', p_order; end if;
  if coalesce(cardinality(p_boxes), 0) = 0 then raise exception '다시 포장할 박스를 고르세요'; end if;
  for b in select u.no, x.* from (select distinct upper(btrim(k)) as no from unnest(p_boxes) k) u left join ship_box x on x.box_no = u.no order by 1 loop
    if b.ship_box_id is null then raise exception '없는 출하 박스 번호입니다: %', b.no; end if;
    if b.order_no is distinct from p_order then raise exception '다른 수주의 박스입니다: % (%)', b.no, b.order_no; end if;
    if b.status = '상차됨' then raise exception '이미 상차한 박스입니다: % · 돌아온 뒤 반품 입고로 처리합니다', b.no; end if;
    if b.status = '해체됨' then raise exception '이미 해체된 박스입니다: %', b.no; end if;
    select '#' || r.repack_id into v from repack_box y join repack r using (repack_id) where y.ship_box_id = b.ship_box_id and r.status = '지시' limit 1;
    if v is not null then raise exception '이미 재포장 지시 %에 들어 있는 박스입니다: %', v, b.no; end if;
    v_ids := v_ids || b.ship_box_id;
  end loop;
  perform 1 from ship_box where ship_box_id = any(v_ids) order by ship_box_id for update;
  select sum(qty), array_agg(qty order by qty desc) into v_sum, v_sizes from ship_box where ship_box_id = any(v_ids);
  if v_sizes = (select array_agg(least(p_qty, v_sum - g * p_qty) order by g) from generate_series(0, (v_sum - 1) / p_qty) g) then
    raise exception '지금 포장과 같습니다 · 박스당 %셀로 다시 나눌 것이 없습니다', p_qty;
  end if;
  insert into repack(order_no, new_qty, reason, requested_by, auto) values (p_order, p_qty, btrim(p_reason), p_approver, p_auto) returning repack_id into v_id;
  insert into repack_box select v_id, unnest(v_ids);
  if p_next then update sales_order set pack_qty = p_qty where order_no = p_order; end if;      -- 이 수주의 다음 박스부터 같은 수량으로
  return v_id;
end $$;

create or replace function fn_repack_done(p_id bigint, p_scan text[], p_worker text) returns text language plpgsql as $$
declare r repack%rowtype; v_model text; v_old text[]; v_miss text; v_more text; v_cells text[]; v_sum int; v_new text[];
begin
  if nullif(btrim(p_worker), '') is null then raise exception '작업자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '재포장 작업');
  select * into r from repack where repack_id = p_id for update;
  if r.repack_id is null then raise exception '재포장 지시 #%이(가) 없습니다', p_id; end if;
  if r.status <> '지시' then raise exception '이미 % 처리된 지시입니다', r.status; end if;
  perform 1 from ship_box where ship_box_id in (select ship_box_id from repack_box where repack_id = p_id) order by ship_box_id for update;
  select array_agg(b.box_no order by b.box_no), sum(b.qty), min(b.model_id) into v_old, v_sum, v_model from repack_box y join ship_box b using (ship_box_id) where y.repack_id = p_id;
  select string_agg(k, ', ' order by k) into v_miss from unnest(v_old) k where k <> all (select upper(btrim(u)) from unnest(p_scan) u);
  select string_agg(distinct upper(btrim(u)), ', ') into v_more from unnest(p_scan) u where btrim(u) <> '' and upper(btrim(u)) <> all (v_old);
  if v_more is not null then raise exception '인터락: 지시에 없는 박스를 찍었습니다: %', v_more; end if;
  if v_miss is not null then raise exception '아직 안 찍은 박스가 있습니다: %', v_miss; end if;
  select array_agg(c.cell_id order by b.box_no, x.lot_id, c.o) into v_cells
  from repack_box y join ship_box b using (ship_box_id) join ship_box_lot x using (ship_box_id) cross join lateral unnest(x.cells) with ordinality c(cell_id, o) where y.repack_id = p_id;
  if cardinality(v_cells) <> v_sum then raise exception '박스 수량(%)과 셀 수(%)가 다릅니다', v_sum, cardinality(v_cells); end if;
  update ship_box set status = '해체됨', opened_at = now(), open_reason = '재포장 #' || p_id where ship_box_id in (select ship_box_id from repack_box where repack_id = p_id);
  v_new := fn_box_make(r.order_no, v_model, v_cells, r.new_qty, p_worker, p_id);
  update repack set status = '완료', done_by = p_worker, done_at = now() where repack_id = p_id;
  return format('박스 %s개 해체 → 새 박스 %s개 · %s셀 그대로 (%s)', cardinality(v_old), cardinality(v_new), v_sum,
                v_new[1] || case when cardinality(v_new) > 1 then ' ~ ' || v_new[cardinality(v_new)] else '' end);
end $$;

create or replace function fn_repack_drop(p_id bigint, p_approver text, p_reason text) returns text language plpgsql as $$
declare r repack%rowtype;
begin
  if nullif(btrim(p_approver), '') is null then raise exception '담당자를 선택하세요'; end if;
  perform fn_need_dept(p_approver, array['생산관리'], '재포장 지시 취소');
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 사유를 입력하세요'; end if;
  select * into r from repack where repack_id = p_id for update;
  if r.repack_id is null then raise exception '재포장 지시 #%이(가) 없습니다', p_id; end if;
  if r.status <> '지시' then raise exception '이미 % 처리된 지시입니다', r.status; end if;
  update repack set status = '취소', done_by = p_approver, done_at = now(), drop_reason = btrim(p_reason) where repack_id = p_id;
  return '재포장 지시 #' || p_id || ' 취소 · 이전 박스 그대로 상차할 수 있습니다';
end $$;

-- 4. 출하 취소는 상차 전에만, 반품 입고는 상차한 뒤에만 -----------------------------------
create or replace function trg_cancel_box() returns trigger language plpgsql as $$
declare v_lot text; b record;
begin
  select lot_id into v_lot from shipment where ship_id = new.ship_id;
  for b in select x.*, (select count(*) from ship_box_lot y where y.ship_box_id = x.ship_box_id) as lots from ship_box x
           where x.status <> '해체됨' and exists (select 1 from ship_box_lot y where y.ship_box_id = x.ship_box_id and y.lot_id = v_lot) order by x.ship_box_id for update of x loop
    if b.status = '상차됨' then raise exception '이미 상차한 박스입니다(%) · 취소가 아니라 돌아온 뒤 반품 입고로 처리합니다', b.box_no; end if;
    if exists (select 1 from repack_box y join repack r using (repack_id) where y.ship_box_id = b.ship_box_id and r.status = '지시') then raise exception '재포장 중인 박스입니다(%) · 재포장을 끝내거나 지시를 취소하세요', b.box_no; end if;
    if b.lots > 1 then raise exception '다른 LOT과 함께 담긴 박스입니다(%) · 이 LOT만 취소할 수 없습니다', b.box_no; end if;
    update ship_box set status = '해체됨', opened_at = now(), open_reason = '출하 취소 · 출하번호 ' || new.ship_id where ship_box_id = b.ship_box_id;
  end loop;
  return new;
end $$;
drop trigger if exists cancel_box on ship_cancel;
create trigger cancel_box before insert on ship_cancel for each row execute function trg_cancel_box();

create or replace function trg_return_box() returns trigger language plpgsql as $$
declare v text;
begin
  select b.box_no into v from cell c join ship_box_lot x on x.lot_id = c.current_lot_id and c.cell_id = any(x.cells) join ship_box b using (ship_box_id) where c.cell_id = new.cell_id and b.status = '포장됨';
  if v is not null then raise exception '아직 상차하지 않은 박스의 셀입니다(% · %) · 반품이 아니라 출하 취소로 처리합니다', new.qr_code, v; end if;
  return new;
end $$;
drop trigger if exists return_box on ship_return;
create trigger return_box before insert on ship_return for each row execute function trg_return_box();

-- 5. 조회 -------------------------------------------------------------------------------
create or replace view v_ship_box with (security_invoker = true) as
select b.ship_box_id, b.box_no, b.order_no, o.customer_id, b.model_id, b.qty, b.pack_qty, b.status, b.packed_at, p.name as packed_by, b.loaded_at, l.name as loaded_by,
       b.opened_at, b.open_reason, x.lots, x.lot_ids, b.from_repack,
       (select string_agg(y.box_no, ', ' order by y.box_no) from repack_box r join ship_box y using (ship_box_id) where r.repack_id = b.from_repack) as prev_boxes,
       (select string_agg(y.box_no, ', ' order by y.box_no) from repack_box r join repack k on k.repack_id = r.repack_id and k.status = '완료' join ship_box y on y.from_repack = k.repack_id where r.ship_box_id = b.ship_box_id) as next_boxes,
       case when b.status = '포장됨' then fn_box_block(b.ship_box_id) end as block
from ship_box b left join sales_order o using (order_no) left join worker p on p.worker_id = b.packed_by left join worker l on l.worker_id = b.loaded_by
left join lateral (select count(*)::int as lots, string_agg(y.lot_id || '(' || cardinality(y.cells) || ')', ', ' order by y.lot_id) as lot_ids from ship_box_lot y where y.ship_box_id = b.ship_box_id) x on true;

create or replace view v_repack with (security_invoker = true) as
select r.repack_id, r.status, r.order_no, o.customer_id, x.model_id, r.new_qty, r.reason, r.requested_at, w.name as requested_by, r.done_at, d.name as done_by, r.drop_reason,
       x.old_n, x.cells, x.old_boxes, x.old_sizes, y.new_n, y.new_boxes, y.new_sizes, r.auto
from repack r join sales_order o using (order_no) join worker w on w.worker_id = r.requested_by left join worker d on d.worker_id = r.done_by
left join lateral (select count(*)::int as old_n, sum(b.qty)::int as cells, min(b.model_id) as model_id, string_agg(b.box_no, ', ' order by b.box_no) as old_boxes, string_agg(b.qty::text, ' + ' order by b.box_no) as old_sizes
                   from repack_box k join ship_box b using (ship_box_id) where k.repack_id = r.repack_id) x on true
left join lateral (select count(*)::int as new_n, string_agg(b.box_no, ', ' order by b.box_no) as new_boxes, string_agg(b.qty::text, ' + ' order by b.box_no) as new_sizes from ship_box b where b.from_repack = r.repack_id) y on true;

create or replace function fn_cell_boxes(p_cells text[]) returns table(cell_id text, box_no text, status text, packed_at timestamptz, loaded_at timestamptz, opened_at timestamptz, open_reason text) language sql stable as $$
  select c.cell_id, b.box_no, b.status, b.packed_at, b.loaded_at, b.opened_at, b.open_reason
  from cell c join ship_box_lot x on x.lot_id = c.current_lot_id and c.cell_id = any(x.cells) join ship_box b using (ship_box_id)
  where c.cell_id = any(p_cells) order by c.cell_id, b.ship_box_id
$$;

-- 6. 가상 공장: 매일 17시 상차, 가끔 고객이 박스당 수량을 바꾼다 (실제 작업 함수를 쓴다) -------
create or replace function fn_sim_ship() returns void language plpgsql as $$
declare v_cut timestamptz; v_no text[]; r record; v_who text := case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end; v_q int;
begin
  v_cut := (date_trunc('day', (now() at time zone 'Asia/Seoul') - interval '17 hours') + interval '17 hours') at time zone 'Asia/Seoul';      -- 지난 17시
  select array_agg(box_no) into v_no from ship_box where status = '포장됨' and packed_at < v_cut and fn_box_block(ship_box_id) is null;
  if v_no is not null then perform fn_box_load(v_no, v_who); end if;
  for r in select k.repack_id, array_agg(b.box_no) as nos from repack k join repack_box y using (repack_id) join ship_box b using (ship_box_id)
           where k.status = '지시' and k.auto and k.requested_at < now() - interval '40 minutes' group by 1 loop
    perform fn_repack_done(r.repack_id, r.nos, v_who);
  end loop;
  if extract(hour from now() at time zone 'Asia/Seoul') between 9 and 15 and random() < 0.005 and not exists (select 1 from repack where status = '지시') then
    select b.order_no, min(o.pack_qty) as pack, array_agg(b.box_no) as nos into r from ship_box b join sales_order o using (order_no)
    where b.status = '포장됨' and fn_box_block(b.ship_box_id) is null group by 1 having count(*) >= 2 order by random() limit 1;
    if r.order_no is not null then
      v_q := (array_remove(array[50, 80, 120], r.pack))[1 + floor(random() * 2)::int];
      perform fn_repack_request(r.order_no, r.nos, v_q, 'W-301', '고객사 요청 · 박스당 ' || v_q || '셀로 변경', true, true);
    end if;
  end if;
exception when others then raise warning '가상 공장 출하 박스 실패: %', sqlerrm;
end $$;

do $$ declare src text; begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_ship' in src) = 0 then
    if position('perform fn_sim_jig_disposition();' in src) = 0 then raise exception '044: fn_sim_tick 에서 넣을 자리를 찾지 못했습니다'; end if;
    execute replace(src, 'perform fn_sim_jig_disposition();', 'perform fn_sim_jig_disposition();' || chr(10) || '  perform fn_sim_ship();                                  -- 출하 박스 상차 · 재포장');
  end if;
end $$;

-- 7. 이미 출하한 것: LOT마다 박스를 만들어 준다 (지난 17시 전에 나간 것은 상차됨) -------------
do $$ declare v_cut timestamptz := (date_trunc('day', (now() at time zone 'Asia/Seoul') - interval '17 hours') + interval '17 hours') at time zone 'Asia/Seoul'; begin
  create temp table t_pack on commit drop as
  select s.ship_id, s.lot_id, s.order_no, s.model_id, s.confirmed_at, s.worker_id, x.part, x.cells,
         to_char(s.confirmed_at at time zone 'Asia/Seoul', 'YYMMDD') as d, row_number() over (partition by (s.confirmed_at at time zone 'Asia/Seoul')::date order by s.confirmed_at, s.ship_id, x.part) as n
  from shipment s cross join lateral (select (z.rn - 1) / 100 as part, array_agg(z.cell_id order by z.rn) as cells
       from (select cell_id, row_number() over (order by cell_id) as rn from cell where current_lot_id = s.lot_id and status in ('출하', '반품')) z group by 1) x
  where not exists (select 1 from ship_cancel k where k.ship_id = s.ship_id) and not exists (select 1 from ship_box_lot y where y.lot_id = s.lot_id);
  if exists (select 1 from ship_box) then return; end if;                            -- 첫 실행에서만 채운다
  insert into ship_box(box_no, order_no, model_id, qty, pack_qty, status, packed_at, packed_by, loaded_at, loaded_by)
  select 'SB-' || d || '-' || lpad(n::text, greatest(3, length(n::text)), '0'), order_no, model_id, cardinality(cells), 100, case when confirmed_at < v_cut then '상차됨' else '포장됨' end, confirmed_at, worker_id,
         case when confirmed_at < v_cut then (date_trunc('day', (confirmed_at at time zone 'Asia/Seoul') + interval '7 hours') + interval '17 hours') at time zone 'Asia/Seoul' end, case when confirmed_at < v_cut then worker_id end
  from t_pack order by confirmed_at, n;
  insert into ship_box_lot select b.ship_box_id, t.lot_id, t.cells from t_pack t join ship_box b on b.box_no = 'SB-' || t.d || '-' || lpad(t.n::text, greatest(3, length(t.n::text)), '0');
end $$;

-- 8. 외부(anon)는 읽기만 -----------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['ship_box', 'ship_box_lot', 'repack', 'repack_box'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    execute format('grant select on %I to anon', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_ship_box, v_repack to anon;
notify pgrst, 'reload schema';
