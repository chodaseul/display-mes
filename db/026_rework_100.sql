-- =====================================================================
-- Display MES · 026 · REWORK LOT 은 100셀(지그 1개)을 채우는 게 원칙
--   · '3일 지나면 자동 구성' 을 없앤다. 3일이 지나면 관제 화면 "지금 봐야 할 것" 에 띄우기만 한다
--   · 100셀 전 구성은 예외: 승인자([생산관리])와 사유를 꼭 받고 rework_early 에 남긴다
--   · 가상 공장도 100셀이 될 때만 구성한다
-- 다시 실행해도 안전하다.
-- =====================================================================

create table if not exists rework_early (          -- 100셀 전 구성(예외) 승인 이력
  rlot_id     text primary key references lot(lot_id),
  model_id    text not null,
  cells       int  not null check (cells between 1 and 99),
  oldest_at   timestamptz,                         -- 그때 가장 오래 기다린 셀의 B급 분리 시각
  approved_by text not null references worker(worker_id),
  reason      text not null check (btrim(reason) <> ''),
  approved_at timestamptz not null default now()
);

drop function if exists fn_rework_lot_build(text, boolean);
-- 100셀 이상: 그냥 구성 / 100셀 전: 승인자 + 사유가 있어야 구성 / 둘 다 없으면 구성하지 않고 null
create or replace function fn_rework_lot_build(p_model text, p_approver text default null, p_reason text default null)
returns text language plpgsql as $$
declare n int; v_old timestamptz; v_lot text; v_k int;
begin
  perform pg_advisory_xact_lock(hashtext('rework_build'));          -- 같은 셀을 두 번 묶지 않게
  p_approver := nullif(btrim(p_approver), ''); p_reason := nullif(btrim(p_reason), '');
  select count(*), min(bgrade_at) into n, v_old from v_bgrade_cell where model_id = p_model;
  if n = 0 then
    if p_approver is not null or p_reason is not null then raise exception '모델 %의 B급 대기 셀이 없습니다', p_model; end if;
    return null;
  end if;
  if n < 100 then
    if p_approver is null and p_reason is null then return null; end if;        -- 원칙: 100셀이 될 때까지 기다린다
    if p_approver is null or p_reason is null then
      raise exception '100셀 전 구성(지금 %셀)은 승인자와 사유를 모두 입력해야 합니다', n;
    end if;
    perform fn_need_dept(p_approver, array['생산관리'], 'REWORK LOT 100셀 전 구성 승인');
  end if;

  select count(*) + 1 into v_k from lot where lot_id like 'R-' || to_char(current_date, 'YYMMDD') || '-%';
  v_lot := 'R-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_k::text, 2, '0');
  while exists (select 1 from lot where lot_id = v_lot) loop
    v_k := v_k + 1; v_lot := 'R-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_k::text, 2, '0');
  end loop;
  insert into lot(lot_id, model_id, order_no, status, lot_type) values (v_lot, p_model, null, '세정', 'REWORK');
  if n < 100 then
    insert into rework_early(rlot_id, model_id, cells, oldest_at, approved_by, reason)
    values (v_lot, p_model, n, v_old, p_approver, p_reason);
  end if;

  with pick as (
    select cell_id, current_lot_id from v_bgrade_cell where model_id = p_model order by bgrade_at, cell_id limit 100
  ), ins as (
    insert into rework_lot_cell(rlot_id, cell_id, from_lot) select v_lot, cell_id, current_lot_id from pick returning cell_id
  )
  update cell c set current_lot_id = v_lot from ins where c.cell_id = ins.cell_id;
  return v_lot;
end $$;

-- ready = 100셀이 찼다 (3일 조건 없음) · overdue = 3일 넘게 기다린 셀이 있다 (알림용)
create or replace view v_bgrade_wait with (security_invoker = true) as
select model_id, count(*)::int as cells, min(bgrade_at) as oldest,
       (count(*) >= 100) as ready,
       greatest(0, 100 - count(*))::int as to_full,
       min(bgrade_at) + interval '3 days' as due_at,
       (count(*) < 100 and min(bgrade_at) <= now() - interval '3 days') as overdue,
       floor(extract(epoch from now() - min(bgrade_at)) / 86400)::int as age_days
from v_bgrade_cell group by model_id;

create or replace view v_rework_lot with (security_invoker = true) as
select l.lot_id, l.model_id, l.status, l.created_at,
       count(rc.cell_id)::int as cells,
       count(rc.scanned_at)::int as scanned,
       count(*) filter (where c.status = '출하' and c.current_lot_id = l.lot_id)::int as shipped,
       count(*) filter (where c.status = 'B급 대기' and c.current_lot_id = l.lot_id and rc.scanned_at is not null)::int as bgrade_again,
       count(*) filter (where c.status = '폐기' and c.current_lot_id = l.lot_id)::int as scrapped,
       string_agg(distinct rc.from_lot, ', ') as from_lots,
       max(rc.carrier_id) as carrier_id,
       (select w.name from rework_early e join worker w on w.worker_id = e.approved_by where e.rlot_id = l.lot_id) as early_by,
       (select e.reason from rework_early e where e.rlot_id = l.lot_id) as early_reason
from lot l
left join rework_lot_cell rc on rc.rlot_id = l.lot_id
left join cell c on c.cell_id = rc.cell_id
where l.lot_type = 'REWORK'
group by l.lot_id, l.model_id, l.status, l.created_at;

-- 가상 공장: 승인 없이 부르므로 100셀이 될 때만 구성된다
create or replace function fn_sim_rework() returns int language plpgsql as $$
declare m text; v text; r record; n int := 0;
begin
  for m in select model_id from model order by 1 loop
    begin
      v := fn_rework_lot_build(m);
      if v is not null then insert into sim_rework(lot_id, created_at) values (v, now()) on conflict do nothing; end if;
    exception when others then raise warning 'REWORK LOT 구성 실패 %: %', m, sqlerrm;
    end;
  end loop;
  for r in select s.lot_id, s.created_at from sim_rework s join lot l using (lot_id) where l.status <> '완료' order by s.created_at loop
    begin
      n := n + fn_sim_rework_advance(r.lot_id, r.created_at);
    exception when others then raise warning 'REWORK LOT 진행 실패 %: %', r.lot_id, sqlerrm;
    end;
  end loop;
  return n;
end $$;

grant select on rework_early, v_bgrade_wait, v_rework_lot to anon;
alter table rework_early enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'rework_early' and policyname = 'dashboard_read') then
    create policy dashboard_read on rework_early for select to anon using (true);
  end if;
end $$;
