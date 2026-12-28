-- 059 AMR 충전 · 고장: 배터리가 있는 AMR만 일을 받고, 쉴 때 충전한다. 고장 나면 다른 AMR이 이어받는다.
--   충전  배터리가 65% 아래이고 쉬는 시간이 5분을 넘고 충전기가 비었으면 틈새 충전 (80%까지, 50%를 넘으면 충전 중에도 일을 받는다)
--         30% 아래로 내려가면 하던 일을 마치고 충전하러 간다 (80%가 될 때까지 일을 받지 않는다)
--         옮기고 나서 20%가 남지 않을 일은 처음부터 맡기지 않는다
--   고장  싣고 가던 것은 다른 AMR이 이어받고, [보전]이 고치면 다시 일을 받는다
--   AMR이 모두 충전 · 고장이면 사람이 대차로 옮기고 [공정 작업]에서 찍는다
--   배터리 값은 가상이다. 진짜 AMR은 fn_amr_report 로 배터리를 알리고, 멈추면 fn_amr_fault 를 부르면 된다
--   선행: 001 ~ 058. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists amr_unit (
  amr_no  int primary key check (amr_no between 1 and 9),
  battery numeric(5,2) not null check (battery between 0 and 100),
  as_of   timestamptz not null,                              -- battery 를 잰 시각
  state   text not null default '대기' check (state in ('대기', '충전', '고장')),
  charger text,                                              -- 꽂혀 있는 충전기
  must    boolean not null default false                     -- 부족해서 충전 중 (80%까지 일을 받지 않는다)
);
insert into amr_unit(amr_no, battery, as_of) values (1, 78, now()), (2, 64, now()), (3, 71, now()) on conflict do nothing;
create table if not exists amr_charge (
  charge_id bigint generated always as identity primary key,
  amr_no int not null references amr_unit(amr_no), charger text not null, kind text not null check (kind in ('틈새', '부족')),
  from_at timestamptz not null, from_pct numeric(5,2) not null, to_at timestamptz, to_pct numeric(5,2)
);
create index if not exists ix_charge_at on amr_charge(from_at desc);
create table if not exists amr_fault (
  fault_id bigint generated always as identity primary key,
  amr_no int not null references amr_unit(amr_no), at timestamptz not null, what text not null check (btrim(what) <> ''),
  move_id bigint references amr_move(move_id), taken_by int,                     -- 싣고 있던 것과 이어받은 AMR
  reported_by text references worker(worker_id),
  fixed_at timestamptz, fixed_by text references worker(worker_id), action text,
  source text not null default '설비' check (source in ('설비', '사람', '가상')),
  check ((fixed_at is null) = (fixed_by is null)), check (fixed_at is null or btrim(coalesce(action, '')) <> '')
);
create unique index if not exists ux_amr_fault_open on amr_fault(amr_no) where fixed_at is null;
alter table amr_move alter column amr_no drop not null;                        -- 비어 있으면 사람이 대차로 옮긴 것
alter table amr_move add column if not exists taken_from int;                  -- 고장 난 AMR에게서 이어받았으면 그 번호

-- 2. 배터리 규칙 (한곳에 모아 둔다) ------------------------------------------------------------------------
create or replace function fn_amr_rule(p text) returns numeric language sql immutable as $$
  select case p when 'move' then 0.8 when 'idle' then 0.05 when 'charge' then 2.0          -- 1분에 쓰는 %, 쉴 때 쓰는 %, 충전되는 % (가상 값)
                when 'low' then 30 when 'full' then 80 when 'callable' then 50 when 'keep' then 20 when 'rest' then 5 when 'top' then 65 end
$$;
create or replace function fn_charger_free(p_at timestamptz) returns text language sql stable as $$      -- 빈 충전기 (2대)
  select c from unnest(array['충전기 1', '충전기 2']) c where not exists (select 1 from amr_unit u where u.charger = c)
    and not exists (select 1 from amr_charge g where g.charger = c and g.from_at <= p_at and coalesce(g.to_at, 'infinity') > p_at) order by c limit 1
$$;
create or replace function fn_amr_plug(p_amr int, p_at timestamptz, p_must boolean) returns boolean language plpgsql as $$
declare v_c text := fn_charger_free(p_at);
begin
  if v_c is null then return false; end if;
  insert into amr_charge(amr_no, charger, kind, from_at, from_pct) select amr_no, v_c, case when p_must then '부족' else '틈새' end, p_at, battery from amr_unit where amr_no = p_amr;
  update amr_unit set state = '충전', charger = v_c, must = p_must, as_of = p_at where amr_no = p_amr;
  return true;
end $$;
create or replace function fn_amr_unplug(p_amr int, p_at timestamptz, p_pct numeric) returns void language plpgsql as $$
begin
  update amr_charge set to_at = p_at, to_pct = p_pct where amr_no = p_amr and to_at is null;
  update amr_unit set state = '대기', charger = null, must = false, battery = p_pct, as_of = p_at where amr_no = p_amr;
end $$;
create or replace function fn_amr_pct(p_amr int, p_at timestamptz) returns numeric language sql stable as $$          -- 그 시각의 배터리
  select round(case when state = '충전' then least(greatest(fn_amr_rule('full'), battery), battery + fn_amr_rule('charge') * m) when state = '고장' then battery else greatest(1, battery - fn_amr_rule('idle') * m) end, 2)
  from (select *, greatest(0, extract(epoch from p_at - as_of) / 60)::numeric as m from amr_unit where amr_no = p_amr) u
$$;
create or replace function fn_amr_settle(p_at timestamptz) returns void language plpgsql as $$      -- 그 시각까지의 충전을 정리한다
declare u amr_unit%rowtype; v_end timestamptz; v_from timestamptz; i int;
begin
  for i in 1..4 loop                                                          -- 충전기를 내준 뒤 기다리던 AMR이 이어서 꽂을 수 있게 되풀이한다
    for u in select * from amr_unit where as_of < p_at and state <> '고장' order by battery, amr_no loop
      if u.state = '충전' then
        v_end := u.as_of + greatest(0, fn_amr_rule('full') - u.battery) / fn_amr_rule('charge') * interval '1 minute';
        if v_end <= p_at then perform fn_amr_unplug(u.amr_no, v_end, greatest(u.battery, fn_amr_rule('full'))); end if;
      elsif u.battery < fn_amr_rule('low') then
        perform fn_amr_plug(u.amr_no, u.as_of, true) where fn_charger_free(u.as_of) is not null;
        if (select state from amr_unit where amr_no = u.amr_no) = '대기' and fn_charger_free(p_at) is not null then update amr_unit set battery = fn_amr_pct(u.amr_no, p_at), as_of = p_at where amr_no = u.amr_no; perform fn_amr_plug(u.amr_no, p_at, true); end if;
      elsif u.battery < fn_amr_rule('top') then
        v_from := u.as_of + fn_amr_rule('rest') * interval '1 minute';
        if v_from <= p_at and fn_charger_free(v_from) is not null then
          update amr_unit set battery = fn_amr_pct(u.amr_no, v_from) where amr_no = u.amr_no; perform fn_amr_plug(u.amr_no, v_from, false);
        end if;
      end if;
    end loop;
  end loop;
end $$;
create or replace function fn_amr_can(p_amr int, p_from timestamptz, p_to timestamptz) returns boolean language sql stable as $$      -- 이 일을 맡을 배터리가 되나 (고장 · 부족 충전 중이면 안 된다)
  select state <> '고장' and not must and battery >= fn_amr_rule('low') and (state = '대기' or fn_amr_pct(amr_no, p_from) >= fn_amr_rule('callable'))
     and fn_amr_pct(amr_no, p_from) - fn_amr_rule('move') * extract(epoch from p_to - p_from)::numeric / 60 >= fn_amr_rule('keep')
  from amr_unit where amr_no = p_amr
$$;
create or replace function fn_amr_use(p_amr int, p_from timestamptz, p_to timestamptz) returns void language plpgsql as $$      -- 일을 하나 했다: 배터리를 쓴다
declare v numeric;
begin
  if p_amr is null then return; end if;
  v := fn_amr_pct(p_amr, p_from);
  if (select state from amr_unit where amr_no = p_amr) = '충전' then perform fn_amr_unplug(p_amr, greatest(p_from, (select as_of from amr_unit where amr_no = p_amr)), v); end if;
  update amr_unit set battery = greatest(1, v - fn_amr_rule('move') * least(20, greatest(0, extract(epoch from p_to - p_from)::numeric / 60))), as_of = greatest(as_of, p_to) where amr_no = p_amr and state <> '고장';
end $$;

-- 3. 고르기: 배터리가 되는 AMR 중에서 --------------------------------------------------------------------
create or replace function fn_amr_free(p_from timestamptz, p_to timestamptz) returns int language sql stable as $$      -- 그 시간에 비어 있고 배터리가 되는 AMR 중 가장 오래 쉰 것
  select u.amr_no from amr_unit u
  where fn_amr_can(u.amr_no, p_from, p_to) and u.as_of <= p_from                    -- 그 뒤로 이미 다른 일이나 충전을 한 AMR은 뺀다 · 충전 중인 AMR은 되도록 부르지 않는다
    and not exists (select 1 from amr_move m where m.amr_no = u.amr_no and m.assigned_at < p_to and coalesce(m.arrived_at, 'infinity') > p_from and m.assigned_at > p_from - interval '1 day')
  order by (u.state = '충전'), (select max(m.arrived_at) from amr_move m where m.amr_no = u.amr_no and m.arrived_at <= p_from and m.assigned_at > p_from - interval '1 day') nulls first, u.amr_no limit 1
$$;
create or replace function fn_amr_next() returns int language sql stable as $$      -- 지금 일을 받을 수 있는 AMR 중 가장 오래 쉰 것
  select u.amr_no from amr_unit u where fn_amr_can(u.amr_no, now(), now() + interval '5 minutes')
  order by (u.state = '충전'), (select max(coalesce(arrived_at, assigned_at)) from amr_move m where m.amr_no = u.amr_no and m.assigned_at > now() - interval '1 day') nulls first, u.amr_no limit 1
$$;

-- 4. AMR이 알려 옴 · 고장 · 수리 ------------------------------------------------------------------------
create or replace function fn_amr_report(p_amr int, p_battery numeric) returns text language plpgsql as $$      -- 진짜 AMR: 배터리를 알리면 할 일을 돌려준다
declare u amr_unit%rowtype;
begin
  if p_battery is null or p_battery not between 0 and 100 then raise exception '배터리는 0에서 100 사이여야 합니다'; end if;
  update amr_unit set battery = p_battery, as_of = now() where amr_no = p_amr returning * into u;
  if u.amr_no is null then raise exception 'AMR %이(가) 없습니다', p_amr; end if;
  if u.state = '충전' and p_battery >= fn_amr_rule('full') then perform fn_amr_unplug(p_amr, now(), p_battery); return '충전 끝 · 대기'; end if;
  if u.state = '대기' and p_battery < fn_amr_rule('low') and not exists (select 1 from amr_move where amr_no = p_amr and arrived_at is null) then
    if fn_amr_plug(p_amr, now(), true) then return '충전하러 가세요 · ' || (select charger from amr_unit where amr_no = p_amr); end if;
    return '충전기가 비기를 기다리세요';
  end if;
  return u.state;
end $$;
create or replace function fn_amr_fault(p_amr int, p_what text, p_worker text default null, p_source text default '설비') returns text language plpgsql as $$
declare u amr_unit%rowtype; m amr_move%rowtype; v_new int; v_at timestamptz := fn_event_at();
begin
  select * into u from amr_unit where amr_no = p_amr for update;
  if u.amr_no is null then raise exception 'AMR %이(가) 없습니다', p_amr; end if;
  if u.state = '고장' then raise exception 'AMR %은(는) 이미 고장으로 접수됐습니다', p_amr; end if;
  if coalesce(btrim(p_what), '') = '' then raise exception '어떤 고장인지 적으세요'; end if;
  if p_source = '사람' then
    if nullif(btrim(p_worker), '') is null then raise exception '접수한 사람을 선택하세요'; end if;
    perform fn_need_dept(p_worker, array['제조', '보전'], 'AMR 고장 접수');
  end if;
  if u.state = '충전' then perform fn_amr_unplug(p_amr, greatest(v_at, u.as_of), fn_amr_pct(p_amr, v_at)); end if;
  update amr_unit set state = '고장', battery = fn_amr_pct(p_amr, v_at), as_of = greatest(as_of, v_at), charger = null, must = false where amr_no = p_amr;
  select * into m from amr_move where amr_no = p_amr and arrived_at is null order by move_id desc limit 1;
  if m.move_id is not null then
    v_new := fn_amr_free(v_at, v_at + interval '5 minutes');
    update amr_move set amr_no = v_new, taken_from = p_amr, issue_at = coalesce(issue_at, v_at) where trip = m.trip and arrived_at is null;      -- 없으면 사람이 대차로
  end if;
  insert into amr_fault(amr_no, at, what, move_id, taken_by, reported_by, source) values (p_amr, v_at, btrim(p_what), m.move_id, v_new, nullif(btrim(p_worker), ''), p_source);
  insert into alarm(grade, source_module, message, status, occurred_at) values ('중', '설비 보전', format('AMR %s 멈춤 · %s · [보전] 수리 필요', p_amr, btrim(p_what)), '발생', now());
  return format('AMR %s 고장 접수', p_amr) || case when m.move_id is null then '' when v_new is null then ' · 싣고 있던 것은 사람이 대차로 옮겨 [공정 작업]에서 찍으세요' else format(' · 싣고 있던 것은 AMR %s이(가) 이어받습니다', v_new) end;
end $$;
create or replace function fn_amr_fix(p_fault bigint, p_worker text, p_action text) returns text language plpgsql as $$
declare r amr_fault%rowtype;
begin
  select * into r from amr_fault where fault_id = p_fault for update;
  if r.fault_id is null or r.fixed_at is not null then raise exception '고칠 AMR 고장이 없습니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '고친 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], 'AMR 수리');
  if coalesce(btrim(p_action), '') = '' then raise exception '어떻게 고쳤는지 적으세요'; end if;
  update amr_fault set fixed_at = now(), fixed_by = p_worker, action = btrim(p_action) where fault_id = p_fault;
  update amr_unit set state = '대기', as_of = now() where amr_no = r.amr_no;
  update alarm set status = '해제', cleared_at = now() where message like format('AMR %s 멈춤 ·%%', r.amr_no) and status <> '해제';
  return format('AMR %s 다시 일합니다', r.amr_no);
end $$;

-- 5. 배정에 배터리를 넣는다 ------------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_amr_order(text,text,bigint,text,timestamptz)', '  insert into amr_move(trip, amr_no, lot_id,', '  if v_amr is null and p_source <> ''가상'' and nullif(current_setting(''mes.amr'', true), '''') is null and fn_amr_next() is null then
    raise exception ''보낼 수 있는 AMR이 없습니다 (충전 · 고장) · 사람이 대차로 옮기고 [공정 작업]에서 찍으세요''; end if;' || chr(10) || '  insert into amr_move(trip, amr_no, lot_id,', '보낼 수 있는 AMR이 없습니다'],
    ['fn_load_read(text,text,text,text)', '  perform set_config(''mes.src'', ''설비'', true);' || chr(10) || '  v := fn_work_start', '  perform fn_amr_use(m.amr_no, coalesce(m.issue_at, m.assigned_at), fn_event_at()) where p_source = ''가상'' and not exists (select 1 from amr_move x where x.trip = m.trip and x.move_id < m.move_id);' || chr(10) || '  perform set_config(''mes.src'', ''설비'', true);' || chr(10) || '  v := fn_work_start', 'fn_amr_use'],
    ['fn_load_hand(bigint,text,text,text)', '  perform set_config(''mes.src'', ''스캔'', true);', '  perform fn_amr_use(m.amr_no, m.assigned_at, m.issue_at) where m.source = ''가상'';' || chr(10) || '  perform set_config(''mes.src'', ''스캔'', true);', 'fn_amr_use']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '059: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 6. 가상 AMR ------------------------------------------------------------------------------------
create or replace function fn_sim_load(p_lot text, p_equipment text, p_worker text, p_at timestamptz) returns void language plpgsql as $$
declare v_proc text; u numeric; v_trip bigint; v_id bigint; v_wrong text; v_from timestamptz; v_amr int; v_again boolean;
begin
  select status into v_proc from lot where lot_id = p_lot;
  v_from := greatest(fn_lot_ready(p_lot), p_at - fn_sim_travel(p_lot, v_proc));
  perform fn_amr_settle(v_from);
  select trip, assigned_at, amr_no into v_trip, v_from, v_amr from amr_move where to_equipment = p_equipment and arrived_at = p_at and v_proc = '열처리' limit 1;      -- 같이 실은 지그
  if v_trip is null then
    v_from := greatest(fn_lot_ready(p_lot), p_at - fn_sim_travel(p_lot, v_proc));
    loop v_amr := fn_amr_free(v_from, p_at); exit when v_amr is not null or v_from + interval '1 minute' >= p_at; v_from := v_from + interval '1 minute'; end loop;      -- 다른 것을 옮기던 AMR이 오느라 늦게 출발
    if v_amr is null then select amr_no into v_amr from amr_unit where fn_amr_can(amr_no, v_from, p_at) order by battery desc limit 1; end if;
    if v_amr is null then                                                                          -- 모두 충전 · 고장: 사람이 대차로 옮긴다
      insert into amr_move(trip, amr_no, lot_id, code, cells, from_place, to_process, to_equipment, status, assigned_at, arrived_at, worker_id, reason)
      select nextval('amr_trip_seq'), null, p_lot, fn_lot_code(p_lot), (select count(*) from cell where current_lot_id = p_lot and status in ('정상', '리워크', 'B급 대기')),
             coalesce((select x.equipment_id from process_history x where x.lot_id = p_lot order by x.id desc limit 1), '원장 창고'), v_proc, p_equipment, '사람 확인', v_from, p_at, p_worker, 'AMR이 모두 충전 · 고장이라 대차로 옮김';
      perform fn_work_start(p_lot, p_equipment, p_worker); return;
    end if;
  elsif v_amr is null then v_trip := null; end if;
  perform set_config('mes.amr', coalesce(v_amr::text, ''), true);
  v_id := fn_amr_order(p_lot, p_equipment, v_trip, '가상', v_from);
  perform set_config('mes.amr', '', true);
  v_again := v_proc = '열처리' or exists (select 1 from amr_move where lot_id = p_lot and to_process = v_proc and issue_at is not null and move_id <> v_id);      -- 문제는 한 번만
  if not v_again and fn_cell_u(p_lot || v_proc || ':AMRF') < 0.002 then      -- 가다가 멈춤 → 다른 AMR이 이어받아 5분쯤 늦게 도착
    perform fn_amr_fault(v_amr, (array['바닥의 물건에 걸려 멈춤', '위치를 놓침', '바퀴 모터 과열', '통신 끊김'])[1 + abs(hashtext(p_lot || ':W')) % 4], null, '가상');
    return;
  end if;
  u := case when v_again then 1 else fn_cell_u(p_lot || v_proc || ':LOAD') end;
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
  perform fn_amr_settle(now());
  for m in select * from amr_fault where fixed_at is null and source = '가상' and at < now() - (20 + fault_id % 25) * interval '1 minute' loop
    perform fn_amr_fix(m.fault_id, case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end, case m.what when '바퀴 모터 과열' then '식힌 뒤 바퀴에 낀 테이프 제거' when '통신 끊김' then '통신기 다시 켬' when '위치를 놓침' then '위치를 다시 맞춤' else '바닥의 물건을 치움' end);
  end loop;
  for m in select * from amr_move where arrived_at is null and source = '가상' and issue_at < now() - interval '5 minutes' order by move_id loop
    begin
      if fn_lot_qhold(m.lot_id) then perform fn_move_cancel(m.move_id, v_w, 'LOT이 품질 HOLD로 막힘');
      elsif m.status in ('잘못 온 곳', '이동 중') and m.amr_no is not null then perform fn_load_read(m.to_equipment, m.code, '가상', v_w);
      else perform fn_load_hand(m.move_id, v_w, m.code, case when m.amr_no is null then 'AMR이 멈춰 대차로 옮기고 찍음' else '바코드가 가려져 있어 바로 놓고 찍음' end); end if;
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
    perform fn_amr_use(v_n, v_at, v_at + interval '4 minutes');
  end loop;
end $$;

-- 7. 조회 -------------------------------------------------------------------------------------
create or replace view v_amr with (security_invoker = true) as
select u.amr_no, round(fn_amr_pct(u.amr_no, now()))::int as battery, case when u.state = '대기' and exists (select 1 from amr_move m where m.amr_no = u.amr_no and m.arrived_at is null) then '운반' else u.state end as state, u.must, u.charger,
       case when u.state = '충전' then ceil(greatest(0, fn_amr_rule('full') - fn_amr_pct(u.amr_no, now())) / fn_amr_rule('charge'))::int end as full_in,
       (select f.what from amr_fault f where f.amr_no = u.amr_no and f.fixed_at is null) as fault,
       (select count(distinct trip) from amr_move m where m.amr_no = u.amr_no and m.assigned_at > now() - interval '1 day')::int as trips,
       (select count(*) from amr_charge g where g.amr_no = u.amr_no and g.from_at > now() - interval '1 day')::int as charges,
       (select round(sum(extract(epoch from least(coalesce(g.to_at, now()), now()) - g.from_at) / 60)) from amr_charge g where g.amr_no = u.amr_no and g.from_at > now() - interval '1 day')::int as charge_min
from amr_unit u;
create or replace view v_amr_fault with (security_invoker = true) as
select f.fault_id, f.amr_no, f.at, f.what, m.lot_id, f.taken_by, f.fixed_at, w.name as fixed_by, f.action, round(extract(epoch from coalesce(f.fixed_at, now()) - f.at) / 60)::int as stop_min, f.source
from amr_fault f left join amr_move m using (move_id) left join worker w on w.worker_id = f.fixed_by;
drop view if exists v_move;
create view v_move with (security_invoker = true) as
select m.move_id, m.trip, m.amr_no, m.lot_id, m.code, m.cells, m.from_place, coalesce(f.name, m.from_place) as from_name, m.to_process, m.to_equipment, coalesce(e.name, m.to_process) as to_name, m.status, m.tries, m.wrong_equipment, x.name as wrong_name, m.taken_from,
       m.assigned_at, m.issue_at, m.arrived_at, round(extract(epoch from coalesce(m.arrived_at, now()) - m.assigned_at) / 60)::int as move_min, w.name as worker_name, m.reason, m.source
from amr_move m left join equipment e on e.equipment_id = m.to_equipment left join equipment f on f.equipment_id = m.from_place left join equipment x on x.equipment_id = m.wrong_equipment left join worker w on w.worker_id = m.worker_id;

-- 8. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['amr_unit', 'amr_charge', 'amr_fault'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
    execute format('grant select on %I to anon', t);
  end loop;
end $$;
grant select on v_amr, v_amr_fault, v_move to anon;
notify pgrst, 'reload schema';
