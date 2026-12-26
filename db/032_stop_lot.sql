-- =====================================================================
-- Display MES · 032 · 멈춘 설비 안에 있던 LOT 처리
--   설비가 작업 중에 멈추면 안에 있던 LOT 은 그냥 이어서 하지 않는다
--   [생산기술] 의견 (폐기 / 계속) + 근거 → 폐기면 [품질] 승인 → LOT 폐기 (지그는 세척으로)
--                                      → 계속이면 복구 후 이어서 작업
--   · 폐기 승인을 기다리는 동안에는 작업 종료가 막힌다 (인터락)
--   · 폐기한 셀 기록은 지우지 않는다 · 검사 불량이 아니므로 외관 · 포장 불량률에는 섞지 않는다 (수율에는 들어간다)
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

create table if not exists stop_lot (
  id           bigint generated always as identity primary key,
  process_id   bigint not null references process_history(id),     -- 멈춘 그 작업
  lot_id       text not null references lot(lot_id),
  process      text not null,
  equipment_id text not null references equipment(equipment_id),
  opinion      text not null check (opinion in ('폐기', '계속')),
  opinion_by   text not null references worker(worker_id),
  opinion_at   timestamptz not null default now(),
  reason       text not null,
  status       text not null check (status in ('승인 대기', '폐기 완료', '계속 진행')),
  approved_by  text references worker(worker_id),
  approved_at  timestamptz,
  approve_note text,
  scrapped     int not null default 0
);
create unique index if not exists ux_stop_lot_open on stop_lot(process_id) where status = '승인 대기';

-- 1. 지금 멈춘 설비 안에 있는 LOT -------------------------------------------------------
create or replace view v_stop_lot with (security_invoker = true) as
select p.id as process_id, p.lot_id, l.model_id, p.process, p.equipment_id, e.name as equipment_name, p.started_at,
       greatest(p.started_at, (select max(v.occurred_at) from equipment_event v where v.equipment_id = p.equipment_id and v.to_status = '정지')) as stop_at,
       case when p.process = '가공' then p.in_qty else (select count(*) from cell c where c.current_lot_id = p.lot_id and c.status in ('정상', '리워크')) end::int as cells,
       coalesce(s.status, '의견 대기') as state,
       case coalesce(s.status, '의견 대기') when '의견 대기' then '생산기술' when '승인 대기' then '품질' end as next_dept,
       s.id as stop_id, s.reason, s.opinion_at, l.order_no
from process_history p
join equipment e on e.equipment_id = p.equipment_id and e.status = '정지'
join lot l on l.lot_id = p.lot_id
left join lateral (select * from stop_lot x where x.process_id = p.id order by x.id desc limit 1) s on true
where p.ended_at is null
union all                                                       -- 폐기 승인 전에 설비가 먼저 복구된 LOT 도 놓치지 않는다
select p.id, p.lot_id, l.model_id, p.process, p.equipment_id, e.name, p.started_at, s.opinion_at,
       case when p.process = '가공' then p.in_qty else (select count(*) from cell c where c.current_lot_id = p.lot_id and c.status in ('정상', '리워크')) end::int,
       s.status, '품질', s.id, s.reason, s.opinion_at, l.order_no
from stop_lot s join process_history p on p.id = s.process_id and p.ended_at is null
join equipment e on e.equipment_id = p.equipment_id and e.status <> '정지'
join lot l on l.lot_id = p.lot_id
where s.status = '승인 대기';

-- 2. 생산기술 의견 ---------------------------------------------------------------------
create or replace function fn_stop_opinion(p_lot text, p_worker text, p_opinion text, p_reason text) returns text language plpgsql as $$
declare v record;
begin
  perform 1 from lot where lot_id = p_lot for update;
  select * into v from v_stop_lot where lot_id = p_lot;
  if v.lot_id is null then raise exception 'LOT %은(는) 멈춘 설비 안에 있지 않습니다', p_lot; end if;
  if v.state = '승인 대기' then raise exception '이미 폐기 의견이 올라가 [품질] 승인을 기다리는 중입니다'; end if;
  if p_opinion is null or p_opinion not in ('폐기', '계속') then raise exception '의견은 폐기 또는 계속입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '의견을 낸 사람을 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '근거를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산기술'], '멈춘 LOT 판단');
  insert into stop_lot(process_id, lot_id, process, equipment_id, opinion, opinion_by, reason, status)
  values (v.process_id, p_lot, v.process, v.equipment_id, p_opinion, p_worker, btrim(p_reason), case p_opinion when '폐기' then '승인 대기' else '계속 진행' end);
  return p_lot || case p_opinion when '폐기' then ' · 폐기 의견 · 다음: [품질] 승인' else ' · 계속 진행 · 설비가 복구되면 이어서 작업' end;
end $$;

-- 3. 품질 승인 → 폐기 ------------------------------------------------------------------
create or replace function fn_stop_approve(p_lot text, p_worker text, p_ok boolean, p_note text) returns text language plpgsql as $$
declare s stop_lot%rowtype; p process_history%rowtype; v_n int := 0; v_carriers text[]; v_left int; v_order text;
begin
  perform 1 from lot where lot_id = p_lot for update;
  select x.* into s from stop_lot x where x.lot_id = p_lot and x.status = '승인 대기' for update;
  if s.id is null then raise exception 'LOT % · 먼저 [생산기술] 폐기 의견이 필요합니다', p_lot; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '승인자를 선택하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '확인 내용을 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], 'LOT 폐기 승인');
  if not coalesce(p_ok, false) then
    update stop_lot set status = '계속 진행', approved_by = p_worker, approved_at = now(), approve_note = btrim(p_note) where id = s.id;
    return p_lot || ' · 폐기 반려 · 복구되면 이어서 작업';
  end if;
  perform fn_check_qhold(p_lot);                                 -- 클레임 조사 중인 LOT 은 폐기하지 않는다
  select * into p from process_history where id = s.process_id;
  select array_agg(distinct h.carrier_id) into v_carriers
  from slot_history h join cell c using (cell_id) where c.current_lot_id = p_lot and h.valid_to is null;
  if s.process = '가공' then
    v_n := p.in_qty;                                             -- 셀이 되기 전 (원장 상태)
  else
    update cell set status = '폐기' where current_lot_id = p_lot and status in ('정상', '리워크');      -- 사유는 stop_lot 에 남는다 (검사 불량 아님)
    get diagnostics v_n = row_count;
  end if;
  update slot_history h set valid_to = now() from cell c where c.cell_id = h.cell_id and c.current_lot_id = p_lot and h.valid_to is null;
  update carrier set status = '세척 대기', updated_at = now() where carrier_id = any(v_carriers);
  update heat_run set ended_at = now() where lot_id = p_lot and ended_at is null;
  update process_history set hold_min = hold_min + case when hold_since is null then 0 else round(extract(epoch from now() - hold_since) / 60.0, 1) end, hold_since = null,
         ended_at = now(), status = '완료', out_qty = 0, loss_qty = v_n, note = concat_ws(' / ', note, '설비 정지 폐기') where id = s.process_id;
  update lot set status = '완료', hold = false, hold_reason = null where lot_id = p_lot;
  update stop_lot set status = '폐기 완료', approved_by = p_worker, approved_at = now(), approve_note = btrim(p_note), scrapped = v_n where id = s.id;
  select order_no into v_order from lot where lot_id = p_lot;
  select greatest(remaining - wip, 0) into v_left from v_order_progress where order_no = v_order;
  return p_lot || ' · ' || v_n || '셀 폐기' || case when coalesce(v_left, 0) > 0 then ' · 수주 ' || v_order || ' ' || v_left || '셀 더 투입해야 함 (예정 LOT 포함) → [생산관리] 확인' else '' end;
end $$;

-- 4. 인터락: 폐기 승인을 기다리는 LOT 은 작업 종료 불가 ------------------------------------------
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_work_end(text,jsonb,text)'::regprocedure), chr(13), '');
  if position('stop_lot' in src) = 0 then
    src := regexp_replace(src, '(\n\s*if v_proc = ''가공'' then\s*\n\s*perform fn_load_cells)', E'\n  if exists (select 1 from stop_lot where process_id = v_id and status = ''승인 대기'') then raise exception ''인터락: 폐기 의견이 올라간 LOT · [품질] 승인 또는 반려 뒤에 종료''; end if;\\1');
    if position('stop_lot' in src) = 0 then raise exception 'fn_work_end 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 5. 가상 공장: 부품을 바꿀 만큼 큰 고장이면 의견 → 승인 (세 번에 두 번은 폐기) ---------------------------
create or replace function fn_sim_stop_lot() returns int language plpgsql as $$
declare v record; n int := 0; h int;
begin
  for v in select x.* from v_stop_lot x where exists (select 1 from sim_slot s where s.lot_id = x.lot_id) or exists (select 1 from sim_rework r where r.lot_id = x.lot_id) loop
    begin
      h := abs(hashtext(v.process_id::text));
      if v.state = '의견 대기' and v.stop_at < now() - interval '30 minutes'
         and exists (select 1 from alarm a where a.equipment_id = v.equipment_id and a.status <> '해제' and a.message like '%부품 교체%') then
        if h % 3 < 2 then perform fn_stop_opinion(v.lot_id, 'W-501', '폐기', '정지 순간 이송 중이던 셀 손상 우려 · 정상과 구분 어려움');
        else perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '검사 시작 전에 멈춤 · 셀 손상 없음'); end if;
      elsif v.state = '승인 대기' and v.opinion_at < now() - interval '20 minutes' then
        perform fn_stop_approve(v.lot_id, case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end, true, '표본 확인 · 의견대로 폐기');
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '멈춘 LOT 처리 실패 %: %', v.lot_id, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_stop_lot' in src) = 0 then
    src := replace(src, '  perform fn_sim_spare();', E'  perform fn_sim_spare();\n  perform fn_sim_stop_lot();');
    if position('fn_sim_stop_lot' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
  src := replace(pg_get_functiondef('fn_sim_flow()'::regprocedure), chr(13), '');            -- 승인 대기 LOT 은 끝내지 않는다
  if position('stop_lot' in src) = 0 then
    src := replace(src, 'where p.ended_at is null and p.status = ''진행'' and e.status <> ''정지''', 'where p.ended_at is null and p.status = ''진행'' and e.status <> ''정지'' and not exists (select 1 from stop_lot k where k.process_id = p.id and k.status = ''승인 대기'')');
    if position('stop_lot' in src) = 0 then raise exception 'fn_sim_flow 패치 실패'; end if;
    execute src;
  end if;
end $$;

grant select on stop_lot, v_stop_lot to anon;
alter table stop_lot enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'stop_lot' and policyname = 'dashboard_read') then
    create policy dashboard_read on stop_lot for select to anon using (true);
  end if;
end $$;
