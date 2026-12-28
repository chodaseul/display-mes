-- 058 AMR 운반과 설비 투입구: 물건은 모두 AMR이 옮기고, 다음 설비에 내려놓으면 설비가 바코드를 읽어 작업을 시작한다.
--   배출구(057)에서 알림을 받음 → 빈 설비를 정해 AMR 배정 → 옮김 → 투입구가 바코드를 읽음 → 배정받은 설비 · LOT이 맞나?
--     맞으면        작업 시작 (입력 방법 = 설비)
--     다른 설비면   시작하지 않는다. AMR이 다시 실어 맞는 설비로 간다
--     못 읽으면     3번 다시 읽고, 그래도 안 되면 [제조]가 직접 찍는다
--   바코드: 지그에 앉은 LOT은 지그 번호, 지그가 없는 LOT(원장 · 필름포장 뒤)은 LOT 번호
--   사람이 직접 놓았을 때는 전과 같이 [공정 작업]에서 찍으면 시작된다
--   지금은 가상 AMR · 가상 설비다. 진짜 장비는 fn_amr_order / fn_load_read / fn_load_fail 을 부르면 된다
--   선행: 001 ~ 057. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create sequence if not exists amr_trip_seq;
create table if not exists amr_move (
  move_id      bigint generated always as identity primary key,
  trip         bigint not null,                                   -- 한 번에 같이 실은 묶음
  amr_no       int not null check (amr_no between 1 and 9),
  lot_id       text references lot(lot_id),                       -- 빈 지그를 옮길 때는 비어 있다
  code         text not null,                                     -- 읽어야 할 바코드 (지그 번호 또는 LOT 번호)
  cells        int not null default 0,
  from_place   text not null, to_process text not null, to_equipment text references equipment(equipment_id),
  status       text not null default '이동 중' check (status in ('이동 중', '도착', '잘못 온 곳', '못 읽음', '사람 확인', '취소')),
  tries        int not null default 0,
  wrong_equipment text,
  assigned_at  timestamptz not null, issue_at timestamptz, arrived_at timestamptz,
  worker_id    text references worker(worker_id), reason text,
  source       text not null default '가상' check (source in ('설비', '가상')),
  check ((status in ('도착', '사람 확인', '취소')) = (arrived_at is not null)),
  check (status not in ('사람 확인', '취소') or btrim(coalesce(reason, '')) <> '')
);
create unique index if not exists ux_move_open on amr_move(lot_id) where arrived_at is null;
create index if not exists ix_move_eq on amr_move(to_equipment) where arrived_at is null;
create index if not exists ix_move_at on amr_move(assigned_at desc);

create or replace function fn_event_at() returns timestamptz language sql stable as $$ select coalesce(nullif(current_setting('mes.at', true), '')::timestamptz, now()) $$;
create or replace function fn_lot_code(p_lot text) returns text language sql stable as $$          -- 이 LOT을 읽을 바코드
  select coalesce((select h.carrier_id from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null where c.current_lot_id = p_lot limit 1), p_lot)
$$;
create or replace function fn_code_lot(p_code text) returns text language sql stable as $$          -- 읽은 바코드가 어느 LOT인가
  select coalesce((select c.current_lot_id from slot_history h join cell c on c.cell_id = h.cell_id where h.carrier_id = p_code and h.valid_to is null limit 1), (select lot_id from lot where lot_id = p_code))
$$;
create or replace function fn_shift_worker(p_equipment text) returns text language sql stable as $$      -- 이번 교대에 이 설비를 점검한 사람
  select worker_id from safety_check where equipment_id = p_equipment and shift_at = fn_shift_start(now()) and result = '정상' order by at desc limit 1
$$;

-- 2. AMR 배정 ----------------------------------------------------------------------------------
create or replace function fn_amr_next() returns int language sql stable as $$      -- 가장 오래 쉰 AMR
  select n from generate_series(1, 3) n order by (select max(coalesce(arrived_at, assigned_at)) from amr_move m where m.amr_no = n and m.assigned_at > now() - interval '1 day') nulls first, n limit 1
$$;
create or replace function fn_amr_free(p_from timestamptz, p_to timestamptz) returns int language sql stable as $$      -- 그 시간에 아무것도 옮기지 않는 AMR 중 가장 오래 쉰 것
  select n from generate_series(1, 3) n
  where not exists (select 1 from amr_move m where m.amr_no = n and m.assigned_at < p_to and coalesce(m.arrived_at, 'infinity') > p_from and m.assigned_at > p_from - interval '1 day')
  order by (select max(m.arrived_at) from amr_move m where m.amr_no = n and m.arrived_at <= p_from and m.assigned_at > p_from - interval '1 day') nulls first, n limit 1
$$;
create or replace function fn_amr_order(p_lot text, p_equipment text, p_trip bigint default null, p_source text default '설비', p_at timestamptz default now()) returns bigint language plpgsql as $$
declare l lot%rowtype; e equipment%rowtype; v_from text; v_amr int; v_trip bigint := coalesce(p_trip, nextval('amr_trip_seq')); v_id bigint;
begin
  select * into l from lot where lot_id = p_lot; select * into e from equipment where equipment_id = p_equipment;
  if l.lot_id is null then raise exception 'LOT % 없음', p_lot; end if;
  if e.equipment_id is null or e.process <> l.status then raise exception '%은(는) 지금 % 공정 차례라 %(으)로 보낼 수 없습니다', p_lot, l.status, p_equipment; end if;
  if not e.active or e.status = '정지' then raise exception '%은(는) 지금 쓸 수 없는 설비라 보낼 수 없습니다', p_equipment; end if;                  -- 도착해서 막히지 않게 보내기 전에 본다
  if exists (select 1 from model_equipment where equipment_id = p_equipment) and not exists (select 1 from model_equipment where equipment_id = p_equipment and model_id = l.model_id) then
    raise exception '%은(는) 모델 % 전용 설비가 아니라 보낼 수 없습니다', p_equipment, l.model_id; end if;
  if fn_lot_qhold(p_lot) then raise exception '%은(는) 품질 HOLD 중이라 옮길 수 없습니다', p_lot; end if;
  if exists (select 1 from process_history where lot_id = p_lot and ended_at is null) then raise exception '%은(는) 작업 중입니다', p_lot; end if;
  if exists (select 1 from amr_move where lot_id = p_lot and arrived_at is null) then raise exception '%은(는) 이미 옮기는 중입니다', p_lot; end if;
  select x.equipment_id into v_from from process_history x where x.lot_id = p_lot order by x.id desc limit 1;
  select amr_no into v_amr from amr_move where trip = v_trip limit 1;
  insert into amr_move(trip, amr_no, lot_id, code, cells, from_place, to_process, to_equipment, assigned_at, source)
  values (v_trip, coalesce(v_amr, nullif(current_setting('mes.amr', true), '')::int, fn_amr_next()), p_lot, fn_lot_code(p_lot), (select count(*) from cell where current_lot_id = p_lot and status in ('정상', '리워크', 'B급 대기')),
          coalesce(v_from, case when l.lot_type = 'REWORK' then 'B급 보관대' else '원장 창고' end), l.status, p_equipment, p_at, p_source)
  returning move_id into v_id;
  return v_id;
end $$;

-- 3. 투입구가 읽음 → 시작 ----------------------------------------------------------------------------
create or replace function fn_load_read(p_equipment text, p_code text, p_source text default '설비', p_worker text default null) returns text language plpgsql as $$
declare m amr_move%rowtype; v_lot text; v_old text := current_setting('mes.src', true); v text;
begin
  p_code := upper(btrim(coalesce(p_code, '')));
  v_lot := fn_code_lot(p_code);
  if v_lot is null then raise exception 'LOT을 찾을 수 없는 바코드입니다: %', p_code; end if;
  select * into m from amr_move where lot_id = v_lot and arrived_at is null for update;
  if m.move_id is null then raise exception '%은(는) AMR 배정이 없습니다 · 사람이 놓았으면 [공정 작업]에서 찍으세요', p_code; end if;
  if m.to_equipment <> p_equipment then
    update amr_move set status = '잘못 온 곳', wrong_equipment = p_equipment, issue_at = fn_event_at() where move_id = m.move_id;
    return '⚠ 시작하지 않음 · ' || p_code || '은(는) ' || m.to_equipment || '(으)로 가야 합니다 · AMR ' || m.amr_no || '이 다시 싣습니다';
  end if;
  update amr_move set status = '도착', arrived_at = fn_event_at() where move_id = m.move_id;
  perform set_config('mes.src', '설비', true);
  v := fn_work_start(v_lot, p_equipment, coalesce(nullif(btrim(p_worker), ''), fn_shift_worker(p_equipment)));
  perform set_config('mes.src', coalesce(v_old, ''), true);
  return '▶ ' || p_code || ' 확인 · ' || v_lot || ' · ' || v;
end $$;
create or replace function fn_load_fail(p_equipment text) returns text language plpgsql as $$          -- 못 읽음: 3번까지 다시
declare n int;
begin
  update amr_move set tries = tries + 1, status = case when tries >= 2 then '못 읽음' else status end, issue_at = case when tries >= 2 then fn_event_at() else issue_at end
  where move_id = (select move_id from amr_move where to_equipment = p_equipment and arrived_at is null and tries < 3 order by move_id limit 1) returning tries into n;
  if n is null then raise exception '%에 내려놓은 것이 없습니다', p_equipment; end if;
  return case when n >= 3 then '⚠ 3번 못 읽음 · [제조]가 직접 찍으세요' else n || '번째 못 읽음 · 다시 읽는 중' end;
end $$;
create or replace function fn_load_hand(p_move bigint, p_worker text, p_code text, p_reason text) returns text language plpgsql as $$      -- 사람이 보고 직접 찍음 [제조]
declare m amr_move%rowtype; v text;
begin
  select * into m from amr_move where move_id = p_move for update;
  if m.move_id is null then raise exception '운반 기록 %이(가) 없습니다', p_move; end if;
  if m.arrived_at is not null then raise exception '이미 끝난 운반입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '확인한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '투입구 바코드 확인');
  if coalesce(btrim(p_reason), '') = '' then raise exception '왜 못 읽었는지 적으세요'; end if;
  if fn_code_lot(upper(btrim(coalesce(p_code, '')))) is distinct from m.lot_id then raise exception '이 설비에 올 물건이 아닙니다: % · % 이(가) 와야 합니다', upper(btrim(coalesce(p_code, ''))), m.code; end if;
  update amr_move set status = '사람 확인', arrived_at = now(), worker_id = p_worker, reason = btrim(p_reason) where move_id = p_move;
  perform set_config('mes.src', '스캔', true);
  v := fn_work_start(m.lot_id, m.to_equipment, p_worker);
  perform set_config('mes.src', '', true);
  return m.lot_id || ' · ' || v;
end $$;
create or replace function fn_move_cancel(p_move bigint, p_worker text, p_reason text) returns text language plpgsql as $$      -- 배정 취소 [제조]: LOT은 대기로 돌아간다
declare m amr_move%rowtype;
begin
  select * into m from amr_move where move_id = p_move for update;
  if m.move_id is null or m.arrived_at is not null then raise exception '취소할 운반이 없습니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '취소하는 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '운반 취소');
  if coalesce(btrim(p_reason), '') = '' then raise exception '취소 이유를 적으세요'; end if;
  update amr_move set status = '취소', arrived_at = now(), worker_id = p_worker, reason = btrim(p_reason) where move_id = p_move;
  return m.lot_id || ' 운반 취소 · 다시 배정을 기다립니다';
end $$;
create or replace function trg_start_closes_move() returns trigger language plpgsql as $$      -- 옮기는 중에 사람이 [공정 작업]에서 시작을 찍으면 운반을 닫는다
begin
  update amr_move set status = '사람 확인', arrived_at = now(), worker_id = new.worker_id, reason = '[공정 작업]에서 시작을 찍음' where lot_id = new.lot_id and arrived_at is null;
  return null;
end $$;
drop trigger if exists start_closes_move on process_history;
create trigger start_closes_move after insert on process_history for each row execute function trg_start_closes_move();

-- 4. 가상 AMR ------------------------------------------------------------------------------------
create or replace function fn_sim_travel(p_lot text, p_process text) returns interval language sql immutable as $$          -- 옮기는 데 3 ~ 6분 (같은 박스는 같이)
  select (3 + abs(hashtext(case when p_process = '열처리' then regexp_replace(p_lot, '-\d$', '') else p_lot end || p_process || ':AMR')) % 4) * interval '1 minute'
$$;
create or replace function fn_sim_load(p_lot text, p_equipment text, p_worker text, p_at timestamptz) returns void language plpgsql as $$
declare v_proc text; u numeric; v_trip bigint; v_id bigint; v_wrong text; v_from timestamptz; v_amr int;
begin
  select status into v_proc from lot where lot_id = p_lot;
  v_from := greatest(fn_lot_ready(p_lot), p_at - fn_sim_travel(p_lot, v_proc));
  select trip into v_trip from amr_move where to_equipment = p_equipment and arrived_at = p_at and v_proc = '열처리' limit 1;      -- 같이 실은 지그
  if v_trip is not null then select assigned_at into v_from from amr_move where trip = v_trip limit 1;
  else
    loop v_amr := fn_amr_free(v_from, p_at); exit when v_amr is not null or v_from + interval '1 minute' >= p_at; v_from := v_from + interval '1 minute'; end loop;      -- 다른 것을 옮기던 AMR이 오느라 늦게 출발
  end if;
  perform set_config('mes.amr', coalesce(v_amr::text, ''), true);
  v_id := fn_amr_order(p_lot, p_equipment, v_trip, '가상', v_from);
  perform set_config('mes.amr', '', true);
  u := case when v_proc = '열처리' or exists (select 1 from amr_move where lot_id = p_lot and to_process = v_proc and issue_at is not null and move_id <> v_id) then 1 else      -- 문제는 한 번만
            fn_cell_u(p_lot || v_proc || ':LOAD') end;
  if u < 0.005 then update amr_move set status = '못 읽음', tries = 3, issue_at = p_at where move_id = v_id; return; end if;
  if u < 0.009 then
    select equipment_id into v_wrong from equipment where process = v_proc and equipment_id <> p_equipment order by equipment_id limit 1;
    if v_wrong is not null then perform fn_load_read(v_wrong, (select code from amr_move where move_id = v_id), '가상', p_worker); return; end if;
  end if;
  perform fn_load_read(p_equipment, (select code from amr_move where move_id = v_id), '가상', p_worker);
end $$;
create or replace function fn_sim_move() returns void language plpgsql as $$
declare m record; v_at timestamptz; v_n int; v_w text := case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end;
begin
  for m in select * from amr_move where arrived_at is null and source = '가상' and issue_at < now() - interval '5 minutes' order by move_id loop
    begin
      if fn_lot_qhold(m.lot_id) then perform fn_move_cancel(m.move_id, v_w, 'LOT이 품질 HOLD로 막힘');
      elsif m.status = '잘못 온 곳' then perform fn_load_read(m.to_equipment, m.code, '가상', v_w);
      else perform fn_load_hand(m.move_id, v_w, m.code, '바코드가 가려져 있어 바로 놓고 찍음'); end if;
    exception when others then                                       -- 설비가 막혀 시작할 수 없으면 대기로 돌려보낸다
      if m.issue_at < now() - interval '1 hour' then perform fn_move_cancel(m.move_id, v_w, left('시작할 수 없음 · ' || sqlerrm, 120)); end if;
    end;
  end loop;
  for m in select a.*, p.source as src from amr_call a join port_read p using (port_id)                       -- 필름포장에서 나온 빈 지그 → 세척
           where a.to_process = '지그 세척' and p.source = '가상' and a.called_at > now() - interval '1 day' and not exists (select 1 from amr_move x where x.code = a.jig_id and x.to_process = '지그 세척' and x.assigned_at >= a.called_at) order by a.call_id loop
    v_at := m.called_at; v_n := null;                                                                          -- 급하지 않으므로 쉬는 AMR이 생길 때 옮긴다
    while v_n is null and v_at + interval '4 minutes' <= now() loop v_n := fn_amr_free(v_at, v_at + interval '4 minutes'); if v_n is null then v_at := v_at + interval '1 minute'; end if; end loop;
    continue when v_n is null;
    insert into amr_move(trip, amr_no, lot_id, code, from_place, to_process, status, assigned_at, arrived_at) values (nextval('amr_trip_seq'), v_n, null, m.jig_id, m.from_equipment, '지그 세척', '도착', v_at, v_at + interval '4 minutes');
  end loop;
end $$;

-- 5. 있던 함수에 끼워 넣기 -----------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_sim_flow()', 'greatest(w.ready, m.free_at, w.plan_at) as t', 'greatest(w.ready + fn_sim_travel(w.lot_id, w.process), m.free_at, w.plan_at) as t', 'fn_sim_travel'],
    ['fn_sim_flow()', 'and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id)', 'and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id) and not exists (select 1 from amr_move a where a.lot_id = l.lot_id and a.arrived_at is null)', 'a.lot_id = l.lot_id and a.arrived_at'],
    ['fn_sim_flow()', 'and not fn_shard_blocked(e.equipment_id)' || chr(10), 'and not fn_shard_blocked(e.equipment_id) and not exists (select 1 from amr_move a where a.to_equipment = e.equipment_id and a.arrived_at is null)' || chr(10), 'a.to_equipment = e.equipment_id'],
    ['fn_sim_flow()', 'perform fn_work_start(q.lot_id, s.equipment_id, case fn_shift_of(now()) when ''주간'' then ''W-001'' else ''W-002'' end);', 'perform fn_sim_load(q.lot_id, s.equipment_id, case fn_shift_of(now()) when ''주간'' then ''W-001'' else ''W-002'' end, s.t);', 'fn_sim_load('],
    ['fn_sim_tick()', '  perform fn_sim_port(); ', '  perform fn_sim_move();                                  -- 투입구가 못 읽었거나 잘못 온 것' || chr(10) || '  perform fn_sim_port(); ', 'fn_sim_move']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '058: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 6. 조회 -------------------------------------------------------------------------------------
create or replace view v_move with (security_invoker = true) as
select m.move_id, m.trip, m.amr_no, m.lot_id, m.code, m.cells, m.from_place, coalesce(f.name, m.from_place) as from_name, m.to_process, m.to_equipment, coalesce(e.name, m.to_process) as to_name, m.status, m.tries, m.wrong_equipment, x.name as wrong_name,
       m.assigned_at, m.issue_at, m.arrived_at, round(extract(epoch from coalesce(m.arrived_at, now()) - m.assigned_at) / 60)::int as move_min, w.name as worker_name, m.reason, m.source
from amr_move m left join equipment e on e.equipment_id = m.to_equipment left join equipment f on f.equipment_id = m.from_place left join equipment x on x.equipment_id = m.wrong_equipment left join worker w on w.worker_id = m.worker_id;
create or replace view v_entry_way with (security_invoker = true) as            -- 시작 · 종료를 누가 찍었나 (최근 7일)
select process, action, count(*)::int as n, count(*) filter (where src = '설비')::int as machine, count(*) filter (where src = '스캔')::int as scan, count(*) filter (where src = '손 입력')::int as hand
from entry_log where action in ('시작', '종료') and at > now() - interval '7 days' group by process, action;
create or replace view v_amr_day with (security_invoker = true) as
select amr_no, count(distinct trip)::int as trips, count(*)::int as items, round(avg(extract(epoch from arrived_at - assigned_at) / 60))::int as avg_min, max(arrived_at) as last_at
from amr_move where assigned_at > now() - interval '1 day' and arrived_at is not null and status <> '취소' group by amr_no;

-- 7. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table amr_move enable row level security;
revoke insert, update, delete, truncate on amr_move from anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'amr_move' and policyname = 'dashboard_read') then create policy dashboard_read on amr_move for select to anon using (true); end if;
end $$;
grant select on amr_move, v_move, v_entry_way, v_amr_day to anon;
notify pgrst, 'reload schema';
