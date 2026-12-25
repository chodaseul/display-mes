-- =====================================================================
-- Display MES · 009 · 백쉽(고객 반품) · 간이 QMS
--   반품 QR 1개 → 원인 추정에 따라 같이 의심할 셀 범위를 자동으로 묶는다
--     원장 이상   → 같은 원장 LOT 셀 전부
--     열처리 이상 → 같은 열처리기 · 같은 날 돌린 회차의 셀 전부 (다른 LOT 포함)
--     포장 이상   → 같은 날 필름포장(QR 발번)한 셀 전부
--     기타        → 반품된 셀 하나
--   클레임 상태: 접수 → 조사 중 → 종결 (원인 · 조치 기록)
-- 다시 실행해도 안전하다.
-- =====================================================================

create table if not exists claim (
  claim_id      bigint generated always as identity primary key,
  qr_code       text not null references qr_history(qr_code),
  cell_id       text not null references cell(cell_id),
  lot_id        text not null references lot(lot_id),
  customer_id   text references customer(customer_id),
  defect_code   text references defect_code(defect_code),
  cause_type    text not null check (cause_type in ('원장','열처리','포장','기타')),
  description   text,
  status        text not null default '접수' check (status in ('접수','조사 중','종결')),
  root_cause    text,
  action        text,
  received_at   timestamptz not null default now(),
  closed_at     timestamptz
);

create table if not exists claim_cell (               -- 클레임으로 같이 의심받는 셀 (접수 시점 상태 기록)
  claim_id      bigint not null references claim(claim_id) on delete cascade,
  cell_id       text not null references cell(cell_id),
  lot_id        text not null,
  heat_run_id   text,
  status_at_claim text not null,
  primary key (claim_id, cell_id)
);
create index if not exists ix_claim_cell_lot on claim_cell(lot_id);

-- 접수: 반품 QR + 불량 + 원인 추정 → 클레임 번호
create or replace function fn_claim_open(p_qr text, p_defect text, p_cause text, p_desc text default null)
returns bigint language plpgsql as $$
declare
  v_cell text; v_lot text; v_cust text; v_run text; v_furnace text; v_rdate date; v_pdate date; v_id bigint;
begin
  select q.cell_id, c.lot_id, q.customer_id, c.heat_run_id into v_cell, v_lot, v_cust, v_run
  from qr_history q join cell c using (cell_id) where q.qr_code = p_qr;
  if v_cell is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;

  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description)
  values (p_qr, v_cell, v_lot, v_cust, p_defect, p_cause, p_desc)
  returning claim_id into v_id;

  if p_cause = '원장' then
    insert into claim_cell select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status from cell c where c.lot_id = v_lot;

  elsif p_cause = '열처리' then
    select equipment_id, run_date into v_furnace, v_rdate from heat_run where heat_run_id = v_run;
    if v_furnace is null then raise exception '셀 %의 열처리 기록이 없습니다', v_cell; end if;
    insert into claim_cell
    select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status
    from cell c join heat_run h on h.heat_run_id = c.heat_run_id
    where h.equipment_id = v_furnace and h.run_date = v_rdate;

  elsif p_cause = '포장' then
    select min(issued_at)::date into v_pdate from qr_history where cell_id = v_cell;
    insert into claim_cell
    select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status
    from cell c
    where c.cell_id in (select cell_id from qr_history group by cell_id having min(issued_at)::date = v_pdate);

  else
    insert into claim_cell select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status from cell c where c.cell_id = v_cell;
  end if;

  return v_id;
end $$;

-- 상태 · 원인 · 조치 갱신 (종결 시 종결 시각 기록)
create or replace function fn_claim_update(p_claim bigint, p_status text, p_root text default null, p_action text default null)
returns text language plpgsql as $$
begin
  update claim set status = p_status,
         root_cause = coalesce(nullif(p_root, ''), root_cause),
         action = coalesce(nullif(p_action, ''), action),
         closed_at = case when p_status = '종결' then coalesce(closed_at, now()) else null end
  where claim_id = p_claim;
  if not found then raise exception '클레임 %이 없습니다', p_claim; end if;
  return p_status;
end $$;

-- 클레임 목록 + 의심 범위 요약 (출하 · 사내 재공 · 폐기)
create or replace view v_claim_summary as
select k.claim_id, k.received_at, k.qr_code, k.lot_id, k.customer_id, k.defect_code, d.name as defect_name,
       k.cause_type, k.status, k.root_cause, k.action, k.closed_at,
       count(cc.cell_id)::int as suspect_cells,
       count(distinct cc.lot_id)::int as suspect_lots,
       count(cc.cell_id) filter (where cc.status_at_claim = '출하')::int as shipped,
       count(cc.cell_id) filter (where cc.status_at_claim in ('정상','불량','리워크'))::int as in_house,
       count(cc.cell_id) filter (where cc.status_at_claim in ('폐기','파손'))::int as scrapped
from claim k
left join defect_code d on d.defect_code = k.defect_code
left join claim_cell cc on cc.claim_id = k.claim_id
group by k.claim_id, d.name;

do $$
declare t text;
begin
  foreach t in array array['claim','claim_cell'] loop
    execute format('grant select on public.%I to anon', t);
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_claim_summary to anon;
alter view v_claim_summary set (security_invoker = true);
