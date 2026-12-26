-- =====================================================================
-- Display MES · 033 · 폐기한 만큼 다음 계획에 보충 투입
--   LOT 을 폐기하면 그 수주가 빈다 → 같은 수주 번호로 보충 건이 자동으로 생긴다
--   [생산관리] 다음 계획에 넣기 (투입일) → 원장 입고 때 같은 수주로 LOT 생성 → 이후는 보통 LOT 과 같다
--              또는 '투입 안 함' (여유로 채워짐 등) + 사유
--   · 어느 LOT 을 폐기해서 어느 LOT 으로 채웠는지 이어서 남는다
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

create table if not exists makeup (
  id           bigint generated always as identity primary key,
  stop_id      bigint not null unique references stop_lot(id),    -- 폐기 1건에 보충 1건
  scrap_lot_id text not null references lot(lot_id),
  order_no     text not null references sales_order(order_no),
  model_id     text not null references model(model_id),
  cells        int not null,                                      -- 폐기한 셀
  status       text not null default '계획 대기' check (status in ('계획 대기', '계획됨', '투입 완료', '투입 안 함')),
  created_at   timestamptz not null default now(),
  planned_by   text references worker(worker_id),
  planned_at   timestamptz,
  plan_date    date,
  note         text,
  new_lot_id   text references lot(lot_id),
  received_at  timestamptz
);

-- 1. 생산관리: 계획에 넣기 / 안 넣기 -------------------------------------------------------
create or replace function fn_makeup_plan(p_id bigint, p_worker text, p_date date, p_note text default null) returns text language plpgsql as $$
declare m makeup%rowtype; v_due date;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status not in ('계획 대기', '계획됨') then raise exception '이미 처리된 보충 건입니다 (%)', m.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  if p_date is null or p_date < current_date then raise exception '투입일은 오늘부터 고를 수 있습니다'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '보충 투입 계획');
  if (select status from v_order_progress where order_no = m.order_no) = '취소' then raise exception '취소된 수주입니다 (%)', m.order_no; end if;
  update makeup set status = '계획됨', planned_by = p_worker, planned_at = now(), plan_date = p_date, note = nullif(btrim(p_note), '') where id = p_id;
  select due_date into v_due from sales_order where order_no = m.order_no;
  return m.order_no || ' · ' || to_char(p_date, 'MM-DD') || ' 계획에 1 LOT 추가' || case when p_date >= v_due then ' · 납기(' || to_char(v_due, 'MM-DD') || ')를 넘길 수 있음 → 고객 협의' else '' end;
end $$;

create or replace function fn_makeup_skip(p_id bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare m makeup%rowtype;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status not in ('계획 대기', '계획됨') then raise exception '이미 처리된 보충 건입니다 (%)', m.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '투입하지 않는 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '보충 투입 계획');
  update makeup set status = '투입 안 함', planned_by = p_worker, planned_at = now(), plan_date = null, note = btrim(p_reason) where id = p_id;
  return m.order_no || ' · 보충 투입 안 함';
end $$;

-- 2. 원장 입고: 같은 수주 번호로 LOT 을 만든다 ------------------------------------------------
create or replace function fn_makeup_receive(p_id bigint) returns text language plpgsql as $$
declare m makeup%rowtype; v_lot text;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status <> '계획됨' then raise exception '계획에 넣은 보충 건만 입고할 수 있습니다 (지금: %)', m.status; end if;
  v_lot := fn_receive_lot(m.model_id, m.order_no);
  update makeup set status = '투입 완료', new_lot_id = v_lot, received_at = now() where id = p_id;
  return v_lot;
end $$;

create or replace view v_makeup with (security_invoker = true) as
select m.id, m.scrap_lot_id, m.order_no, m.model_id, m.cells, m.status, m.created_at, w.name as planned_by, m.planned_at, m.plan_date, m.note,
       m.new_lot_id, l.status as new_lot_status, o.due_date, o.order_qty, o.shipped, o.wip, o.remaining
from makeup m join v_order_progress o using (order_no)
left join worker w on w.worker_id = m.planned_by left join lot l on l.lot_id = m.new_lot_id;

-- 3. 폐기 승인과 동시에 보충 건을 만든다 (REWORK LOT 은 수주가 섞여 있어 만들지 않는다) -----------------------
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_stop_approve(text,text,boolean,text)'::regprocedure), chr(13), '');
  if position('makeup' in src) = 0 then
    src := regexp_replace(src, '\n\s*select greatest\(remaining - wip, 0\).*?else '''' end;',
      E'\n  if v_order is not null and v_n > 0 then\n    insert into makeup(stop_id, scrap_lot_id, order_no, model_id, cells) select s.id, p_lot, v_order, model_id, v_n from lot where lot_id = p_lot;\n  end if;\n  return p_lot || '' · '' || v_n || ''셀 폐기'' || case when v_order is not null then '' · 수주 '' || v_order || '' 보충 1 LOT → [생산관리] 다음 계획에 넣기'' else '''' end;');
    if position('insert into makeup' in src) = 0 then raise exception 'fn_stop_approve 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 4. 가상 공장: 다음 날 계획에 넣고, 1순차와 2순차 사이에 끼워 넣는다 --------------------------------
--    (열처리 가동률을 80% 아래로 잡아 둔 여유가 여기서 쓰인다 · 뒤 순차가 조금씩 밀렸다가 하루 안에 따라잡는다)
create or replace function fn_sim_makeup() returns int language plpgsql as $$
declare m record; n int := 0; v_lot text; v_f text; v_at timestamptz;
begin
  for m in select x.* from makeup x where x.status in ('계획 대기', '계획됨') and exists (select 1 from sim_slot s where s.lot_id = x.scrap_lot_id) loop
    begin
      if m.status = '계획 대기' and m.created_at < now() - interval '30 minutes' then
        perform fn_makeup_plan(m.id, 'W-301', current_date + 1, '폐기 LOT ' || m.scrap_lot_id || ' 보충');
      elsif m.status = '계획됨' and now() >= m.plan_date + time '02:00' then                    -- 열처리 07시 목표, 가공 4시간 + 여유 1시간
        v_f := case when m.model_id = 'DP-B200' then 'HT-03' else 'HT-01' end;
        v_at := greatest(m.plan_date + time '07:00', now() + interval '4 hours');
        v_lot := fn_makeup_receive(m.id);
        insert into sim_slot(day, seq, furnace, lot_id, start_at)
        select v_at::date, greatest(3, coalesce(max(seq), 3)) + 1, v_f, v_lot, v_at from sim_slot where day = v_at::date and furnace = v_f;
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '보충 투입 실패 %: %', m.id, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_makeup' in src) = 0 then
    src := replace(src, '  perform fn_sim_stop_lot();', E'  perform fn_sim_stop_lot();\n  perform fn_sim_makeup();');
    if position('fn_sim_makeup' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
end $$;

grant select on makeup, v_makeup to anon;
alter table makeup enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'makeup' and policyname = 'dashboard_read') then
    create policy dashboard_read on makeup for select to anon using (true);
  end if;
end $$;
