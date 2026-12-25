-- =====================================================================
-- Display MES · 011 · 간이 ERP (수주 → 생산 → 출하)
--   수주(고객 · 모델 · 수량 · 납기) → 원장 입고 시 수주 번호로 LOT 연결 → 출하 셀 수로 진행률 · 납기 판단
--   상태: 접수 → 생산 중 → 출하 완료 / 납기가 지났는데 덜 나갔으면 '지연'
-- 다시 실행해도 안전하다.
-- =====================================================================

create table if not exists sales_order (
  order_no     text primary key,                         -- 'SO-261225-01'
  customer_id  text not null references customer(customer_id),
  model_id     text not null references model(model_id),
  order_qty    integer not null check (order_qty > 0),   -- 셀 수량
  due_date     date not null,
  canceled     boolean not null default false,
  created_at   timestamptz not null default now()
);

-- 시뮬레이션 LOT의 수주 번호(SO-MMDD)는 모델이 섞여 있어서 모델별로 나눠 붙인다 (한 수주 = 한 모델)
update lot set order_no = order_no || case model_id when 'DP-A100' then '-A' else '-B' end
where order_no ~ '^SO-\d{4}$';

-- 기존 LOT으로 수주 채우기 (없을 때만): 수량 = LOT 셀 × 95%, 납기 = 마지막 입고 + 2일
insert into sales_order(order_no, customer_id, model_id, order_qty, due_date, created_at)
select l.order_no, m.customer_id, l.model_id,
       (round(count(*) * 500 * 0.95 / 100) * 100)::int,
       (max(l.created_at) + interval '2 days')::date,
       min(l.created_at) - interval '1 day'
from lot l join model m using (model_id)
where l.order_no is not null and not exists (select 1 from sales_order s where s.order_no = l.order_no)
group by l.order_no, m.customer_id, l.model_id
on conflict do nothing;

-- 수주 등록
create or replace function fn_order_create(p_model text, p_qty int, p_due date)
returns text language plpgsql as $$
declare v_cust text; v_n int; v_no text;
begin
  select customer_id into v_cust from model where model_id = p_model;
  if v_cust is null then raise exception '모델 %이 없습니다', p_model; end if;
  if coalesce(p_qty, 0) <= 0 then raise exception '수량은 1 이상이어야 합니다'; end if;
  if p_due < current_date then raise exception '납기는 오늘 이후여야 합니다'; end if;
  select count(*) + 1 into v_n from sales_order where created_at::date = current_date;
  v_no := 'SO-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
  while exists (select 1 from sales_order where order_no = v_no) loop
    v_n := v_n + 1; v_no := 'SO-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
  end loop;
  insert into sales_order(order_no, customer_id, model_id, order_qty, due_date) values (v_no, v_cust, p_model, p_qty, p_due);
  return v_no;
end $$;

-- 원장 입고: 수주와 모델이 다르면 막는다 (기존 fn_receive_lot 앞단 검사)
create or replace function fn_receive_for_order(p_order text)
returns text language plpgsql as $$
declare o record;
begin
  select * into o from sales_order where order_no = p_order;
  if o is null then raise exception '수주 %이 없습니다', p_order; end if;
  if o.canceled then raise exception '취소된 수주입니다'; end if;
  return fn_receive_lot(o.model_id, o.order_no);
end $$;

-- 수주 진행 현황
create or replace view v_order_progress as
with c as (
  select l.order_no,
         count(distinct l.lot_id)::int as lots,
         count(ce.cell_id)::int as cells,
         count(ce.cell_id) filter (where ce.status = '출하')::int as shipped,
         count(ce.cell_id) filter (where ce.status in ('정상','리워크'))::int as wip,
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

do $$
begin
  execute 'grant select on public.sales_order to anon';
  execute 'alter table public.sales_order enable row level security';
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'sales_order' and policyname = 'dashboard_read') then
    execute 'create policy dashboard_read on public.sales_order for select to anon using (true)';
  end if;
end $$;
grant select on v_order_progress to anon;
alter view v_order_progress set (security_invoker = true);
