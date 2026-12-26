-- 043 고객 박스 번호: 원장 박스에 고객이 붙여 온 번호를 입고 때 찍어 우리 박스 번호와 짝지어 둔다.
--   고객은 자기 번호로 묻고, 우리는 우리 번호로 추적한다. 둘 중 어느 쪽으로 찾아도 같은 셀이 나온다.
--   같은 고객의 같은 번호는 두 번 입고할 수 없다. 가상 공장이 넣는 박스와 지난 박스에는 가상의 번호(BX-…)를 붙인다.
alter table raw_box add column if not exists customer_id text references customer;
alter table raw_box add column if not exists cust_box_no text;
create sequence if not exists raw_box_cust_seq;
create or replace function fn_virtual_box_no(p_customer text) returns text language sql volatile as $$
  select 'BX-' || right(p_customer, 1) || '-' || lpad(nextval('raw_box_cust_seq')::text, 6, '0') $$;
update raw_box b set customer_id = m.customer_id from model m where m.model_id = b.model_id and b.customer_id is null;
do $$ declare r record; begin
  for r in select box_id, customer_id from raw_box where cust_box_no is null order by received_at, box_id loop
    update raw_box set cust_box_no = fn_virtual_box_no(r.customer_id) where box_id = r.box_id;
  end loop;
end $$;
alter table raw_box alter column customer_id set not null, alter column cust_box_no set not null;
create unique index if not exists raw_box_cust_uq on raw_box(customer_id, cust_box_no);
revoke all on sequence raw_box_cust_seq from public, anon, authenticated;

drop function if exists fn_receive_box(text, text, int);
create or replace function fn_receive_box(p_model text, p_order text, p_jigs int default 5, p_box_no text default null) returns text language plpgsql as $$
declare v_n int; v_box text; v_cust text; v_no text := upper(btrim(p_box_no)); v_dup text;
begin
  if p_jigs not between 1 and 5 then raise exception '원장 박스 하나는 지그 1~5개로 나눕니다'; end if;
  if v_no = '' then raise exception '고객 박스 번호를 찍으세요 (원장 박스에 붙어 있는 바코드)'; end if;
  select customer_id into v_cust from model where model_id = p_model;
  if v_no is null then v_no := fn_virtual_box_no(v_cust); end if;                       -- 가상 공장
  select box_id into v_dup from raw_box where customer_id = v_cust and cust_box_no = v_no;
  if v_dup is not null then raise exception '인터락: 이미 입고한 박스입니다 · 고객 번호 % = 우리 박스 %', v_no, v_dup; end if;
  select count(*) + 1 into v_n from raw_box where received_at::date = current_date;
  loop
    v_box := 'L-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
    exit when not exists (select 1 from raw_box where box_id = v_box) and not exists (select 1 from lot where lot_id = v_box);
    v_n := v_n + 1;
  end loop;
  insert into raw_box(box_id, model_id, order_no, sheet_count, customer_id, cust_box_no) values (v_box, p_model, p_order, p_jigs * 10, v_cust, v_no);
  insert into lot(lot_id, model_id, order_no, status, sheet_count, box_id, jig_no)
  select v_box || '-' || g, p_model, p_order, '가공', 10, v_box, g from generate_series(1, p_jigs) g;
  return v_box;
end $$;

drop function if exists fn_receive_for_order(text, boolean);
drop function if exists fn_makeup_receive(bigint);
CREATE OR REPLACE FUNCTION public.fn_receive_for_order(p_order text, p_over_ok boolean DEFAULT false, p_box_no text DEFAULT ''::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare o record; v_warn text;
begin
  select * into o from sales_order where order_no = p_order;
  if o is null then raise exception '수주 %이 없습니다', p_order; end if;
  if o.canceled then raise exception '취소된 수주입니다'; end if;
  v_warn := fn_receive_check(p_order);
  if v_warn is not null and not coalesce(p_over_ok, false) then raise exception '경고: % · 그래도 넣으려면 확인란을 체크하세요', v_warn; end if;
  return fn_receive_box(o.model_id, o.order_no, 5, coalesce(p_box_no, ''));
end $function$;

CREATE OR REPLACE FUNCTION public.fn_makeup_receive(p_id bigint, p_box_no text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare m makeup%rowtype; v_lot text;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status <> '계획됨' then raise exception '계획에 넣은 보충 건만 입고할 수 있습니다 (지금: %)', m.status; end if;
  v_lot := fn_receive_box(m.model_id, m.order_no, greatest(1, least(5, ceil(m.cells / 100.0)::int)), p_box_no);
  update makeup set status = '투입 완료', new_lot_id = v_lot, received_at = now() where id = p_id;
  return v_lot;
end $function$;

create or replace view v_trace with (security_invoker = true) as
 SELECT q.qr_code,
    q.status AS qr_status,
    c.cell_id,
    c.lot_id,
    c.sheet_no,
    c.pos,
    c.status AS cell_status,
    h.heat_run_id,
    h.equipment_id AS furnace,
    h.run_date,
    h.seq,
    l.model_id,
    m.customer_id,
    c.current_lot_id,
    ( SELECT string_agg(rc.rlot_id, ' → '::text ORDER BY rc.assigned_at) AS string_agg
           FROM rework_lot_cell rc
          WHERE rc.cell_id = c.cell_id) AS rework_lots,
    l.box_id,
    l.jig_no,
    x.slot_no AS furnace_slot,
    (( SELECT count(DISTINCT b.box_id) AS count
           FROM heat_run_lot y
             JOIN lot b ON b.lot_id = y.lot_id
          WHERE y.heat_run_id = c.heat_run_id))::integer AS run_boxes,
    rb.cust_box_no
   FROM qr_history q
     JOIN cell c USING (cell_id)
     JOIN lot l USING (lot_id)
     JOIN model m USING (model_id)
     LEFT JOIN heat_run h ON h.heat_run_id = c.heat_run_id
     LEFT JOIN heat_run_lot x ON x.heat_run_id = c.heat_run_id AND x.lot_id = c.lot_id
     LEFT JOIN raw_box rb ON rb.box_id = l.box_id;

grant select on v_trace, raw_box to anon;
notify pgrst, 'reload schema';
