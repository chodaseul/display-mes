-- 050 실물 세기: 설비가 LOT을 받을 때 실물을 직접 세고, 전산과 다르면 그 LOT을 바로 HOLD 한다.
--   전산끼리 비교해서는 셀이 없어진 것을 알 수 없다. 그래서 실물을 보는 곳을 정한다.
--     외관검사 · 필름포장: 지그 사진으로 자리마다 셀이 있는지   /   포장검사 · 포장·출하: 셀 QR을 하나씩 읽음
--   수만 세지 않고 "있어야 할 셀" 과 하나씩 비교한다 (수는 같아도 다른 셀이 섞이면 다름으로 본다)
--   다르면 → LOT HOLD → [제조]가 다시 세서 찾음 / 없음을 적음 → [품질]이 확인하고 해제
--     없음이면 해제할 때 전산에서도 그 셀을 '분실'로 빼서 수를 맞춘다
--   지금은 가상 설비가 센다. 진짜 설비는 fn_count_seats(지그 자리) · fn_count_qr(QR 목록)에 값을 넣으면 된다.
--   선행: 001 ~ 049. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

insert into defect_code(defect_code, name, process, severity) values ('LOS', '분실 (실물 없음)', null, '상') on conflict do nothing;

-- 1. 표 ------------------------------------------------------------------------------------
create table if not exists count_log (
  count_id     bigint generated always as identity primary key,
  process_id   bigint not null references process_history(id),
  lot_id       text not null references lot(lot_id),
  equipment_id text references equipment(equipment_id),
  process      text not null,
  method       text not null check (method in ('지그 사진', 'QR')),
  expected     int not null, counted int not null,
  missing      text[] not null default '{}',                    -- 있어야 하는데 안 보인 셀
  extra        text[] not null default '{}',                    -- 있으면 안 되는데 보인 셀 / QR
  result       text not null check (result in ('일치', '다름')),
  at           timestamptz not null default now(),
  source       text not null default '가상' check (source in ('설비', '가상')),
  recheck      text check (recheck in ('찾음', '없음')), recheck_by text references worker(worker_id), recheck_at timestamptz, recheck_note text,
  closed_at    timestamptz,
  unique (process_id),
  check (recheck is null or (recheck_by is not null and btrim(coalesce(recheck_note, '')) <> ''))
);
create index if not exists ix_count_at on count_log(at desc);
create index if not exists ix_count_open on count_log(lot_id) where result = '다름' and closed_at is null;

-- 2. 품질 HOLD의 원인에 '수량 다름'을 더한다 -----------------------------------------------------------
alter table quality_hold add column if not exists count_id bigint references count_log(count_id);
create unique index if not exists ux_qhold_count on quality_hold(count_id) where count_id is not null;
do $$ begin
  if (select pg_get_constraintdef(oid) from pg_constraint where conname = 'quality_hold_source') not like '%count_id%' then
    alter table quality_hold drop constraint quality_hold_source;
    alter table quality_hold add constraint quality_hold_source check (num_nonnulls(claim_id, event_id, count_id) = 1);
  end if;
end $$;
create or replace function fn_hold_label(p_claim bigint, p_event bigint, p_count bigint) returns text language sql immutable as $$
  select case when p_claim is not null then '클레임 #' || p_claim when p_event is not null then '온도 이탈 #' || p_event else '수량 다름 #' || p_count end
$$;
create or replace function fn_check_qhold(p_lot text) returns void language plpgsql as $$
declare v text;
begin
  select string_agg(fn_hold_label(claim_id, event_id, count_id), ', ' order by hold_id) into v from quality_hold where lot_id = p_lot and kind = 'LOT' and released_at is null;
  if v is not null then raise exception '인터락: LOT %은(는) 품질 HOLD 중 (%) · [품질] 해제 후 진행', p_lot, v; end if;
end $$;
create or replace view v_quality_hold with (security_invoker = true) as
select h.hold_id, h.claim_id, h.lot_id, l.lot_type, l.model_id, l.status as lot_status, h.kind, h.process as held_process,
       (select count(*) from quality_hold_cell x where x.hold_id = h.hold_id)::int as cells,
       h.held_at, h.released_at, w.name as released_by, h.release_reason, h.event_id, fn_hold_label(h.claim_id, h.event_id, h.count_id) as reason, h.count_id
from quality_hold h join lot l on l.lot_id = h.lot_id left join worker w on w.worker_id = h.released_by;
do $$ declare src text; begin
  src := pg_get_viewdef('v_work_queue'::regclass, true);
  if position('h.count_id' in src) = 0 then
    if position('fn_hold_label(h.claim_id, h.event_id)' in src) = 0 then raise exception '050: v_work_queue 에서 고칠 자리를 찾지 못했습니다'; end if;
    execute 'create or replace view v_work_queue with (security_invoker = true) as ' || replace(src, 'fn_hold_label(h.claim_id, h.event_id)', 'fn_hold_label(h.claim_id, h.event_id, h.count_id)');
  end if;
end $$;

-- 3. 센 결과를 받아 비교 ---------------------------------------------------------------------------
create or replace function fn_count_save(p_lot text, p_seen text[], p_unknown text[], p_method text, p_source text) returns text language plpgsql as $$
declare p process_history%rowtype; v_exp text[]; v_miss text[]; v_extra text[]; v_id bigint; v_hold bigint; v_n int := cardinality(p_seen) + cardinality(p_unknown);
begin
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if p.id is null then raise exception 'LOT %은(는) 작업 중이 아닙니다 · 작업을 시작한 뒤 셉니다', p_lot; end if;
  if p.process not in ('외관검사', '필름포장', '포장검사', '포장·출하') then raise exception '% 공정에서는 세지 않습니다', p.process; end if;
  if exists (select 1 from count_log where process_id = p.id) then return '이미 센 작업입니다'; end if;
  select coalesce(array_agg(cell_id order by cell_id), '{}') into v_exp from cell where current_lot_id = p_lot and status in ('정상', '리워크');
  select coalesce(array_agg(x order by x), '{}') into v_miss from unnest(v_exp) x where not x = any(p_seen);
  select coalesce(array_agg(x order by x), '{}') into v_extra from (select distinct unnest(p_seen) x except select unnest(v_exp)) z;
  v_extra := v_extra || p_unknown;
  insert into count_log(process_id, lot_id, equipment_id, process, method, expected, counted, missing, extra, result, source)
  values (p.id, p_lot, p.equipment_id, p.process, p_method, cardinality(v_exp), v_n, v_miss, v_extra, case when cardinality(v_miss) + cardinality(v_extra) = 0 then '일치' else '다름' end, p_source) returning count_id into v_id;
  if cardinality(v_miss) + cardinality(v_extra) = 0 then return '일치'; end if;
  insert into quality_hold(count_id, lot_id, kind, process) values (v_id, p_lot, 'LOT', p.process) returning hold_id into v_hold;
  insert into quality_hold_cell(hold_id, cell_id) select v_hold, unnest(v_exp);
  if p.status = '진행' then perform fn_work_hold(p_lot, '품질 HOLD · 수량 다름 #' || v_id); end if;
  return format('수량 다름 · 전산 %s셀, 실물 %s셀 · LOT HOLD', cardinality(v_exp), v_n);
end $$;
create or replace function fn_count_seats(p_lot text, p_jig text, p_seats jsonb, p_source text default '설비') returns text language plpgsql as $$      -- 셀이 보이는 자리 [[행,열], ...]
declare v_seen text[]; v_unknown text[];
begin
  select coalesce(array_agg(h.cell_id) filter (where h.cell_id is not null), '{}'), coalesce(array_agg(format('%s %s-%s', p_jig, s.r, s.k)) filter (where h.cell_id is null), '{}') into v_seen, v_unknown
  from (select distinct (x ->> 0)::int as r, (x ->> 1)::int as k from jsonb_array_elements(p_seats) x) s
  left join slot_history h on h.carrier_id = p_jig and h.row_no = s.r and h.col_no = s.k and h.valid_to is null;
  return fn_count_save(p_lot, v_seen, v_unknown, '지그 사진', p_source);
end $$;
create or replace function fn_count_qr(p_lot text, p_qrs text[], p_source text default '설비') returns text language plpgsql as $$
declare v_seen text[]; v_unknown text[];
begin
  select coalesce(array_agg(distinct c.cell_id) filter (where c.cell_id is not null), '{}'), coalesce(array_agg(q) filter (where c.cell_id is null), '{}') into v_seen, v_unknown
  from (select distinct btrim(x) as q from unnest(p_qrs) x) s left join cell c on c.current_qr = s.q;
  return fn_count_save(p_lot, v_seen, v_unknown, 'QR', p_source);
end $$;

-- 4. 다시 세기 [제조] → 해제 [품질] --------------------------------------------------------------------
create or replace function fn_count_recheck(p_count bigint, p_worker text, p_result text, p_note text) returns text language plpgsql as $$
declare c count_log%rowtype;
begin
  select * into c from count_log where count_id = p_count for update;
  if c.count_id is null then raise exception '세기 기록 %이(가) 없습니다', p_count; end if;
  if c.result = '일치' or c.closed_at is not null then raise exception '다시 셀 것이 없는 기록입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '다시 센 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '실물 다시 세기');
  if p_result not in ('찾음', '없음') then raise exception '결과는 찾음 / 없음 중 하나입니다'; end if;
  if p_result = '없음' and cardinality(c.missing) = 0 then raise exception '없어진 셀이 없는 기록입니다 · 섞인 셀을 제자리로 돌려놓고 [찾음]으로 적으세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '어디서 어떻게 확인했는지 적으세요'; end if;
  update count_log set recheck = p_result, recheck_by = p_worker, recheck_at = now(), recheck_note = btrim(p_note) where count_id = p_count;
  return c.lot_id || ' · 다시 셈: ' || p_result || ' · [품질] 확인 대기';
end $$;
-- [품질]이 해제하는 순간: 다시 센 기록이 있어야 하고, 없음이면 전산에서도 뺀다
create or replace function fn_count_close(p_count bigint) returns void language plpgsql as $$
declare c count_log%rowtype; x text;
begin
  if p_count is null then return; end if;
  select * into c from count_log where count_id = p_count for update;
  if c.recheck is null then raise exception '[제조]가 아직 다시 세지 않았습니다 · 실물을 다시 센 뒤에 해제할 수 있습니다'; end if;
  if c.recheck = '없음' then
    foreach x in array c.missing loop
      update cell set status = '폐기' where cell_id = x and status in ('정상', '리워크');
      if found then insert into inspection(cell_id, process, result, defect_code) values (x, c.process, '불량', 'LOS'); end if;
    end loop;
  end if;
  update count_log set closed_at = now() where count_id = p_count;
end $$;
create or replace function fn_count_release(p_count bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare v bigint;
begin
  select hold_id into v from quality_hold where count_id = p_count and released_at is null;
  if v is null then raise exception '해제할 HOLD가 없습니다'; end if;
  return fn_qhold_release(v, p_worker, p_reason);
end $$;

-- 5. 가상 설비: 작업을 시작하면 바로 센다. 300번에 1번쯤 다르다 (절반 남짓은 정말 없어진 셀, 나머지는 사진 · QR을 잘못 읽음) -----------------------
create or replace function fn_virtual_count(p_lot text) returns text language plpgsql as $$
declare p process_history%rowtype; v_seen text[]; v_drop text; v text;
begin
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if p.id is null or p.process not in ('외관검사', '필름포장', '포장검사', '포장·출하') or exists (select 1 from count_log where process_id = p.id) then return null; end if;
  select array_agg(cell_id order by cell_id) into v_seen from cell where current_lot_id = p_lot and status in ('정상', '리워크');
  if v_seen is null then return null; end if;
  if fn_cell_u(p.id || ':N') < 0.0033 then v_drop := v_seen[1 + floor(fn_cell_u(p.id || ':M') * cardinality(v_seen))::int]; v_seen := array_remove(v_seen, v_drop); end if;
  v := fn_count_save(p_lot, v_seen, '{}', case when p.process in ('외관검사', '필름포장') then '지그 사진' else 'QR' end, '가상');
  return nullif(v, '일치');
end $$;
create or replace function fn_sim_count() returns void language plpgsql as $$                      -- 10분 뒤 제조가 다시 세고, 30분 뒤 품질이 해제
declare c record; v_day boolean := fn_shift_of(now()) = '주간';
begin
  for c in select * from count_log where result = '다름' and closed_at is null and source = '가상' loop
    if c.recheck is null and c.at < now() - interval '10 minutes' then
      if fn_cell_u(c.process_id || ':T') < 0.55 then perform fn_count_recheck(c.count_id, case when v_day then 'W-001' else 'W-002' end, '없음', '지그와 설비 안, 바닥까지 찾았으나 없음');
      else perform fn_count_recheck(c.count_id, case when v_day then 'W-001' else 'W-002' end, '찾음', '셀은 제자리에 있음 · 반사 때문에 잘못 읽음'); end if;
    elsif c.recheck is not null and c.at < now() - interval '30 minutes' then
      perform fn_count_release(c.count_id, case when v_day then 'W-401' else 'W-402' end, case c.recheck when '없음' then '분실 확인 · 전산에서 뺌' else '실물 수량 일치 확인' end);
    end if;
  end loop;
exception when others then raise warning '가상 다시 세기 실패: %', sqlerrm;
end $$;

-- 6. 있던 함수에 끼워 넣기 -----------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_work_start(text,text,text)', '  return v_proc || '' 시작'' || coalesce('' · 열처리 태그 '' || v_tag, '''');', '  return v_proc || '' 시작'' || coalesce('' · 열처리 태그 '' || v_tag, '''') || coalesce('' · ⚠ '' || fn_virtual_count(p_lot), '''');', 'fn_virtual_count'],
    ['fn_qhold_release(bigint,text,text)', '  perform fn_check_sensor_release(h.event_id);', '  perform fn_check_sensor_release(h.event_id);' || chr(10) || '  perform fn_count_close(h.count_id);', 'fn_count_close'],
    ['fn_sim_tick()', '  perform fn_sim_reject(); ', '  perform fn_sim_count();                                 -- 수량이 다른 LOT 다시 세기' || chr(10) || '  perform fn_sim_reject(); ', 'fn_sim_count']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '050: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 7. 조회: 실물을 본 것과 전산끼리 비교한 것을 나눈다 --------------------------------------------------------
create or replace view v_count with (security_invoker = true) as
select c.count_id, c.lot_id, c.equipment_id, c.process, c.method, c.expected, c.counted, c.missing, c.extra, c.result, c.at, c.source, c.recheck, w.name as recheck_by, c.recheck_at, c.recheck_note, c.closed_at,
       q.released_by, q.release_reason, case when c.result = '일치' then '일치' when c.closed_at is not null then '완료' when c.recheck is null then '다시 세기 대기' else '품질 확인 대기' end as state,
       case when c.result = '일치' or c.closed_at is not null then null when c.recheck is null then '제조' else '품질' end as next_dept
from count_log c left join worker w on w.worker_id = c.recheck_by left join v_quality_hold q on q.count_id = c.count_id;

create or replace view v_match_bad with (security_invoker = true) as
select 1 as ord, p.lot_id as key, p.process as place, p.loss_qty + p.bgrade_qty - coalesce(s.n, 0) as sys_qty, coalesce(r.n, 0) as real_qty, p.ended_at as at
from process_history p join insp_run i on i.process_id = p.id
left join lateral (select count(*)::int as n from reject_log x where x.process_id = p.id and x.defect_code is not null and x.status in ('배출 확인', '사람 처리')) r on true
left join lateral (select cardinality(k.missing) as n from count_log k where k.process_id = p.id and k.recheck = '없음' and k.closed_at is not null) s on true
where p.process = '포장검사' and p.ended_at > now() - interval '7 days' and p.started_at >= (select min(ordered_at) from reject_log) and p.loss_qty + p.bgrade_qty - coalesce(s.n, 0) <> coalesce(r.n, 0)
union all
select 2, lot_id, process || ' · ' || method, expected, counted, at from count_log where result = '다름' and closed_at is null
union all
select 3, lot_id, process, in_qty, out_qty + loss_qty + bgrade_qty, ended_at from process_history
where ended_at > now() - interval '7 days' and in_qty <> out_qty + loss_qty + bgrade_qty
union all
select 4, lot_id, prev_process || ' → ' || process, prev_out, in_qty, started_at
from (select lot_id, process, in_qty, started_at, lag(out_qty) over w as prev_out, lag(process) over w as prev_process from process_history
      where lot_id in (select lot_id from process_history where started_at > now() - interval '7 days') window w as (partition by lot_id order by started_at, id)) z
where started_at > now() - interval '7 days' and prev_out <> in_qty
union all
select 5, b.box_no, '출하 박스', b.qty, coalesce(x.n, 0), b.packed_at
from ship_box b left join lateral (select sum(cardinality(l.cells))::int as n from ship_box_lot l where l.ship_box_id = b.ship_box_id) x on true
where b.packed_at > now() - interval '7 days' and b.status <> '해체됨' and b.qty <> coalesce(x.n, 0)
union all
select 6, item || ' ' || model_id, 'ERP', erp_qty, mes_qty, checked_at from v_erp_diff;

create or replace view v_match with (security_invoker = true) as
select c.ord, c.name, c.rule, c.checked, coalesce(b.bad, 0) as bad, c.unit, b.sample, c.kind
from (values
  (1, '불량 배출', '전산에서 뺀 셀 = 배출함에서 QR을 읽은 셀', (select count(*)::int from process_history p join insp_run i on i.process_id = p.id where p.process = '포장검사' and p.ended_at > now() - interval '7 days' and p.started_at >= (select min(ordered_at) from reject_log)), 'LOT', '실물'),
  (2, '투입 수량', '전산에 있어야 할 셀 = 설비가 직접 센 셀 (지그 사진 · QR)', (select count(*)::int from count_log where at > now() - interval '7 days'), 'LOT', '실물'),
  (3, '공정 안', '들어온 수 = 나간 수 + 폐기 + B급', (select count(*)::int from process_history where ended_at > now() - interval '7 days'), '작업', '전산끼리'),
  (4, '공정 사이', '앞 공정에서 나온 수 = 다음 공정에 들어간 수', (select count(*)::int from process_history p where p.started_at > now() - interval '7 days' and exists (select 1 from process_history q where q.lot_id = p.lot_id and q.started_at < p.started_at)), '이동', '전산끼리'),
  (5, '출하 박스', '박스에 적힌 수 = 담긴 셀 수', (select count(*)::int from ship_box where packed_at > now() - interval '7 days' and status <> '해체됨'), '박스', '전산끼리'),
  (6, 'ERP', 'MES 재고 = ERP 재고', (select count(*)::int from erp_recon where day = (select max(day) from erp_recon)), '품목', '전산끼리')) c(ord, name, rule, checked, unit, kind)
left join (select ord, count(*)::int as bad, string_agg(key, ', ' order by at desc) filter (where rn <= 3) as sample from (select *, row_number() over (partition by ord order by at desc) as rn from v_match_bad) y group by ord) b using (ord);

create or replace view v_match_caught with (security_invoker = true) as                   -- 최근 7일에 실물을 보다가 잡아낸 것
select s.wrong_cell, s.wrong_bin, s.robot_fail, greatest(s.last_at, c.last_at) as last_at, c.count_diff, c.lost, c.misread
from (select count(distinct reject_id) filter (where device = 'M211')::int as wrong_cell, count(distinct reject_id) filter (where device = 'M212')::int as wrong_bin,
             count(distinct reject_id) filter (where device = 'M210')::int as robot_fail, max(at) filter (where device in ('M211', 'M212')) as last_at
      from plc_signal where at > now() - interval '7 days' and device in ('M210', 'M211', 'M212')) s
cross join (select count(*)::int as count_diff, coalesce(sum(cardinality(missing)) filter (where recheck = '없음'), 0)::int as lost, count(*) filter (where recheck = '찾음')::int as misread, max(at) as last_at
            from count_log where at > now() - interval '7 days' and result = '다름') c;

-- 8. 외부(anon)는 읽기만 -------------------------------------------------------------------------------
alter table count_log enable row level security;
revoke insert, update, delete, truncate on count_log from anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'count_log' and policyname = 'dashboard_read') then create policy dashboard_read on count_log for select to anon using (true); end if;
end $$;
grant select on count_log, v_count, v_match, v_match_bad, v_match_caught, v_quality_hold, v_work_queue to anon;
notify pgrst, 'reload schema';
