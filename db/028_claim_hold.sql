-- =====================================================================
-- Display MES · 028 · 클레임 → 사내 재공 자동 HOLD
--   · 클레임을 접수하면 의심 셀 중 아직 공장 안에 있는 셀을 찾아 자동으로 HOLD 한다
--       LOT HOLD : 진행 중인 LOT (정규 · REWORK LOT) 전체 → 작업 시작 · 스캔 · 재개 · 출하가 막힌다
--       셀 HOLD  : B급 대기 셀 → REWORK LOT 구성 대상에서 빠진다
--   · 해제는 [품질] 담당자 + 사유가 꼭 있어야 한다 (이력으로 남는다)
--   · 클레임 종결은 원인과 조치를 둘 다 입력하고, 남은 HOLD 가 없어야 된다
--   · 이 파일을 넣은 뒤 접수되는 클레임부터 적용된다 (예전 클레임은 건드리지 않는다)
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

create table if not exists quality_hold (
  hold_id        bigint generated always as identity primary key,
  claim_id       bigint not null references claim(claim_id) on delete cascade,
  lot_id         text   not null references lot(lot_id) on delete cascade,     -- HOLD 시점의 현재 LOT
  kind           text   not null check (kind in ('LOT','셀')),
  process        text,                                                         -- HOLD 시점의 공정
  held_at        timestamptz not null default now(),
  released_at    timestamptz,
  released_by    text references worker(worker_id),
  release_reason text,
  unique (claim_id, lot_id, kind),
  check (released_at is null or (released_by is not null and btrim(coalesce(release_reason, '')) <> ''))
);
create table if not exists quality_hold_cell (
  hold_id bigint not null references quality_hold(hold_id) on delete cascade,
  cell_id text   not null references cell(cell_id),
  primary key (hold_id, cell_id)
);
create index if not exists ix_qhold_open on quality_hold(lot_id) where released_at is null;
create index if not exists ix_qhold_cell on quality_hold_cell(cell_id);

create or replace function fn_lot_qhold(p_lot text) returns boolean language sql stable as $$
  select exists (select 1 from quality_hold where lot_id = p_lot and kind = 'LOT' and released_at is null)
$$;

-- 막는 곳에서 부르는 인터락
create or replace function fn_check_qhold(p_lot text) returns void language plpgsql as $$
declare v text;
begin
  select string_agg('#' || claim_id, ', ' order by claim_id) into v
  from quality_hold where lot_id = p_lot and kind = 'LOT' and released_at is null;
  if v is not null then raise exception '인터락: LOT %은(는) 품질 HOLD 중 (클레임 %) · [품질] 해제 후 진행', p_lot, v; end if;
end $$;

-- 1. 자동 HOLD: 의심 셀 → 지금 공장 안에 있는 것만 -----------------------------------------
create or replace function fn_claim_hold(p_claim bigint) returns int language plpgsql as $$
declare r record; v_hold bigint; n int := 0;
begin
  for r in
    select c.current_lot_id as lot_id, l.status as process,
           case when l.status = '완료' or (c.status = 'B급 대기' and l.lot_type <> 'REWORK') then '셀' else 'LOT' end as kind,
           array_agg(c.cell_id) as cells
    from claim_cell k join cell c on c.cell_id = k.cell_id join lot l on l.lot_id = c.current_lot_id
    where k.claim_id = p_claim and c.status in ('정상', '불량', '리워크', 'B급 대기')
    group by 1, 2, 3
  loop
    insert into quality_hold(claim_id, lot_id, kind, process) values (p_claim, r.lot_id, r.kind, r.process)
    on conflict (claim_id, lot_id, kind) do nothing returning hold_id into v_hold;
    continue when v_hold is null;
    insert into quality_hold_cell(hold_id, cell_id) select v_hold, unnest(r.cells);
    n := n + cardinality(r.cells);
    if r.kind = 'LOT' and exists (select 1 from process_history where lot_id = r.lot_id and ended_at is null and status = '진행') then
      perform fn_work_hold(r.lot_id, '품질 HOLD · 클레임 #' || p_claim);          -- 하던 작업도 멈춘다 → 종료 · 출하 불가
    end if;
  end loop;
  return n;
end $$;

-- 2. 해제: [품질] + 사유 -----------------------------------------------------------
create or replace function fn_qhold_release(p_hold bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare h quality_hold%rowtype; v_left int; v_since timestamptz;
begin
  select * into h from quality_hold where hold_id = p_hold for update;
  if h.hold_id is null then raise exception 'HOLD %이(가) 없습니다', p_hold; end if;
  if h.released_at is not null then raise exception '이미 해제된 HOLD 입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '해제 승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '해제 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], '품질 HOLD 해제');
  update quality_hold set released_at = now(), released_by = p_worker, release_reason = btrim(p_reason) where hold_id = p_hold;

  if h.kind = '셀' then return h.lot_id || ' · B급 대기 셀 HOLD 해제'; end if;
  select count(*) into v_left from quality_hold where lot_id = h.lot_id and kind = 'LOT' and released_at is null;
  if v_left > 0 then return h.lot_id || ' · 해제 (다른 클레임 HOLD ' || v_left || '건 남음)'; end if;
  if exists (select 1 from process_history where lot_id = h.lot_id and ended_at is null and status = 'HOLD')
     and (select hold_reason from lot where lot_id = h.lot_id) like '품질 HOLD%' then
    perform fn_work_resume(h.lot_id);
  end if;
  -- 가상 공장: 멈춰 있던 시간만큼 다음 공정 시각을 미룬다 (HOLD 중에 작업한 기록이 생기지 않게)
  select min(held_at) into v_since from quality_hold where lot_id = h.lot_id and kind = 'LOT' and released_at >= h.held_at;
  update sim_slot   set start_at   = start_at   + (now() - v_since) where lot_id = h.lot_id;
  update sim_rework set created_at = created_at + (now() - v_since) where lot_id = h.lot_id;
  return h.lot_id || ' · HOLD 해제 · 작업 가능';
end $$;

-- 3. 종결 조건: 원인 + 조치 + 남은 HOLD 없음 --------------------------------------------------------
create or replace function fn_claim_update(p_claim bigint, p_status text, p_root text default null, p_action text default null)
returns text language plpgsql as $$
declare k claim%rowtype; v_root text; v_action text; v_open int;
begin
  select * into k from claim where claim_id = p_claim for update;
  if k.claim_id is null then raise exception '클레임 %이 없습니다', p_claim; end if;
  v_root   := coalesce(nullif(btrim(p_root), ''),   nullif(btrim(k.root_cause), ''));
  v_action := coalesce(nullif(btrim(p_action), ''), nullif(btrim(k.action), ''));
  if p_status = '종결' and (v_root is null or v_action is null) then
    raise exception '종결하려면 % 입력해야 합니다',
      case when v_root is null and v_action is null then '원인과 조치를' when v_root is null then '원인을' else '조치를' end;
  end if;
  select count(*) into v_open from quality_hold where claim_id = p_claim and released_at is null;
  if p_status = '종결' and v_open > 0 then
    raise exception '품질 HOLD %건이 남아 있어 종결할 수 없습니다 · [품질] 해제 후 종결', v_open;
  end if;
  update claim set status = p_status, root_cause = v_root, action = v_action,
         closed_at = case when p_status = '종결' then coalesce(closed_at, now()) else null end
  where claim_id = p_claim;
  return p_status;
end $$;

-- 4. 기존 함수에 연결 -------------------------------------------------------------
do $$
declare src text; f text;
begin
  -- 접수 두 함수: 끝에서 자동 HOLD
  foreach f in array array['fn_claim_open(text,text,text,text)', 'fn_claim_open_scoped(text,text,text,date,date,text)'] loop
    src := pg_get_functiondef(f::regprocedure);
    if position('fn_claim_hold' in src) = 0 then
      src := replace(src, '  return v_id;', E'  perform fn_claim_hold(v_id);\n  return v_id;');
      if position('fn_claim_hold' in src) = 0 then raise exception '% 패치 실패', f; end if;
      execute src;
    end if;
  end loop;
  -- 막는 곳: 작업 시작 · 재개 · 출하 (맨 앞에서 검사)
  foreach f in array array['fn_work_start(text,text,text)', 'fn_work_resume(text)', 'fn_ship_lot(text)'] loop
    src := pg_get_functiondef(f::regprocedure);
    if position('fn_check_qhold' in src) = 0 then
      src := regexp_replace(src, E'\nbegin\n', E'\nbegin\n  perform fn_check_qhold(p_lot);\n');
      if position('fn_check_qhold' in src) = 0 then raise exception '% 패치 실패', f; end if;
      execute src;
    end if;
  end loop;
  src := pg_get_functiondef('fn_rework_scan(text,text)'::regprocedure);
  if position('fn_check_qhold' in src) = 0 then
    src := regexp_replace(src, E'\nbegin\n', E'\nbegin\n  perform fn_check_qhold(p_rlot);\n');
    if position('fn_check_qhold' in src) = 0 then raise exception 'fn_rework_scan 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- B급 대기: HOLD 된 셀은 REWORK LOT 구성 대상에서 뺀다
create or replace view v_bgrade_cell with (security_invoker = true) as
select c.cell_id, c.lot_id, c.current_lot_id, o.model_id, c.current_qr, c.bgrade_at, c.bgrade_code,
       (select count(*) from rework r where r.cell_id = c.cell_id)::int as rework_count
from cell c
join lot o on o.lot_id = c.lot_id
left join lot cur on cur.lot_id = c.current_lot_id
where c.status = 'B급 대기'
  and not (coalesce(cur.lot_type, '정규') = 'REWORK' and cur.status <> '완료')
  and not exists (select 1 from quality_hold_cell hc join quality_hold h using (hold_id)
                  where hc.cell_id = c.cell_id and h.released_at is null);

create or replace view v_work_queue with (security_invoker = true) as
select l.lot_id, l.model_id, l.status as process,
       case when p.id is null then '대기' else p.status end as work_status,
       p.equipment_id, p.worker_id, w.name as worker_name, p.started_at, p.in_qty, p.hold_min,
       round(extract(epoch from now() - p.started_at) / 60.0)::int as elapsed_min,
       (select count(*) from cell c where c.current_lot_id = l.lot_id
          and (c.status in ('정상', '리워크') or (l.lot_type = 'REWORK' and c.status = 'B급 대기')))::int as good_cells,
       l.created_at, l.lot_type,
       q.claims is not null as qhold, q.claims as qhold_claims
from lot l
left join process_history p on p.lot_id = l.lot_id and p.ended_at is null
left join worker w on w.worker_id = p.worker_id
left join lateral (select string_agg('#' || h.claim_id, ', ' order by h.claim_id) as claims
                   from quality_hold h where h.lot_id = l.lot_id and h.kind = 'LOT' and h.released_at is null) q on true
where l.status <> '완료';

create or replace view v_quality_hold with (security_invoker = true) as
select h.hold_id, h.claim_id, h.lot_id, l.lot_type, l.model_id, l.status as lot_status, h.kind, h.process as held_process,
       (select count(*) from quality_hold_cell x where x.hold_id = h.hold_id)::int as cells,
       h.held_at, h.released_at, w.name as released_by, h.release_reason
from quality_hold h join lot l on l.lot_id = h.lot_id left join worker w on w.worker_id = h.released_by;

create or replace view v_claim_summary as
select k.claim_id, k.received_at, k.qr_code, k.lot_id, k.customer_id, k.defect_code, d.name as defect_name,
       k.cause_type, k.status, k.root_cause, k.action, k.closed_at,
       count(cc.cell_id)::int as suspect_cells,
       count(distinct cc.lot_id)::int as suspect_lots,
       count(cc.cell_id) filter (where cc.status_at_claim = '출하')::int as shipped,
       count(cc.cell_id) filter (where cc.status_at_claim in ('정상','불량','리워크','B급 대기'))::int as in_house,
       count(cc.cell_id) filter (where cc.status_at_claim in ('폐기','파손'))::int as scrapped,
       (select count(*) from quality_hold h where h.claim_id = k.claim_id and h.released_at is null)::int as open_holds
from claim k
left join defect_code d on d.defect_code = k.defect_code
left join claim_cell cc on cc.claim_id = k.claim_id
group by k.claim_id, d.name;
alter view v_claim_summary set (security_invoker = true);

-- 5. 가상 공장: HOLD LOT 은 건너뛴다 · 가상 클레임만 하루 뒤 재검사 해제, 7일 뒤 종결 (같은 함수로) ------------
create or replace function fn_sim_claim() returns int language plpgsql as $$
declare r record; n int := 0;
begin
  for r in select h.hold_id from quality_hold h join claim k using (claim_id)
           where h.released_at is null and h.held_at < now() - interval '20 hours'
             and k.description = '고객 입고검사에서 스크래치 발견' loop
    begin perform fn_qhold_release(r.hold_id, 'W-401', '동일 회차 재공 전수 재검사 · 이상 없음'); n := n + 1;
    exception when others then raise warning '가상 HOLD 해제 실패 %: %', r.hold_id, sqlerrm; end;
  end loop;
  for r in select claim_id from claim where status <> '종결' and received_at < now() - interval '7 days'
             and description = '고객 입고검사에서 스크래치 발견' loop
    begin perform fn_claim_update(r.claim_id, '종결', '열처리 2호기 저녁 순차 냉각 구간 이물', '3순차 투입 전 챔버 청소 추가, 동일 회차 재검사'); n := n + 1;
    exception when others then raise warning '가상 클레임 종결 실패 %: %', r.claim_id, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_lot_qhold' in src) = 0 then
    src := replace(src, 'where l.status <> ''완료'' order by x.start_at', 'where l.status <> ''완료'' and not fn_lot_qhold(l.lot_id) order by x.start_at');
    src := replace(src, '  perform fn_sim_fault();', E'  perform fn_sim_fault();\n  perform fn_sim_claim();');
    if position('fn_lot_qhold' in src) = 0 or position('fn_sim_claim' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
  src := pg_get_functiondef('fn_sim_rework()'::regprocedure);
  if position('fn_lot_qhold' in src) = 0 then
    src := replace(src, 'where l.status <> ''완료'' order by s.created_at', 'where l.status <> ''완료'' and not fn_lot_qhold(l.lot_id) order by s.created_at');
    if position('fn_lot_qhold' in src) = 0 then raise exception 'fn_sim_rework 패치 실패'; end if;
    execute src;
  end if;
end $$;

grant select on quality_hold, quality_hold_cell, v_quality_hold, v_work_queue, v_bgrade_cell, v_claim_summary to anon;
do $$
declare t text;
begin
  foreach t in array array['quality_hold','quality_hold_cell'] loop
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
