-- 052 파편 치우기: 로봇이 셀을 놓치면 설비 안에서 깨지므로, 그 설비를 세우고 파편을 치웠다고 확인해야 다시 돌린다.
--   로봇이 놓침(051) → 설비 세움: 하던 LOT을 끝낼 수 없고, 그 설비에서 새 LOT도 시작할 수 없다
--   → [제조]가 파편을 치우고, 센서 · 작업대까지 확인했다고 적으면 풀린다
--   치우는 동안 또 놓치면 같은 건에 더한다. 멈춘 시간(분)을 설비별로 모은다
--   선행: 001 ~ 051. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists shard_stop (
  shard_id     bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  process_id   bigint not null references process_history(id),
  lot_id       text not null references lot(lot_id),
  cells        int not null default 1,                        -- 이 건에서 놓친 셀
  opened_at    timestamptz not null default now(),
  cleaned_at   timestamptz, cleaned_by text references worker(worker_id), note text,
  spots        text[],                                        -- 치웠다고 확인한 곳
  source       text not null default '가상' check (source in ('로봇', '가상')),
  check (cleaned_at is null or (cleaned_by is not null and btrim(coalesce(note, '')) <> '' and spots @> array['바닥', '작업대', '센서 · 흡착 패드']))
);
create unique index if not exists ux_shard_open on shard_stop(equipment_id) where cleaned_at is null;
create index if not exists ix_shard_at on shard_stop(opened_at desc);
alter table robot_miss add column if not exists shard_id bigint references shard_stop(shard_id);      -- 이 셀 때문에 세운 건

create or replace function fn_shard_blocked(p_equipment text) returns boolean language sql stable as $$
  select exists (select 1 from shard_stop where equipment_id = p_equipment and cleaned_at is null)
$$;
create or replace function fn_check_shard(p_equipment text) returns void language plpgsql as $$
begin
  if fn_shard_blocked(p_equipment) then raise exception '인터락: % 파편 치우기 전 · [로봇이 놓친 셀]에서 [제조]가 확인한 뒤 다시 돌립니다', p_equipment; end if;
end $$;

-- 2. 놓치면 바로 세운다 (로봇이 보냈든 가상이든 같은 길) -----------------------------------------------------------
create or replace function trg_miss_shard() returns trigger language plpgsql as $$
begin
  update shard_stop set cells = cells + 1 where equipment_id = new.equipment_id and cleaned_at is null returning shard_id into new.shard_id;
  if new.shard_id is null then                              -- 가상 공장이 밀린 작업을 몰아서 처리해도 멈춘 시간이 부풀지 않게 5분 전까지만 본다
    insert into shard_stop(equipment_id, process_id, lot_id, opened_at, source) values (new.equipment_id, new.process_id, new.lot_id, greatest(new.at, now() - interval '5 minutes'), new.source) returning shard_id into new.shard_id;
  end if;
  insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, status, '주의', '파편 치우기', now() from equipment where equipment_id = new.equipment_id and status = '가동';
  update equipment set status = '주의', updated_at = now() where equipment_id = new.equipment_id and status = '가동';
  return new;
end $$;
drop trigger if exists miss_shard on robot_miss;
create trigger miss_shard before insert on robot_miss for each row execute function trg_miss_shard();

-- 3. 치우고 확인 [제조] -------------------------------------------------------------------------------
create or replace function fn_shard_clean(p_shard bigint, p_worker text, p_spots text[], p_note text) returns text language plpgsql as $$
declare s shard_stop%rowtype; v_left text[]; v_min int;
begin
  select * into s from shard_stop where shard_id = p_shard for update;
  if s.shard_id is null then raise exception '파편 치우기 %이(가) 없습니다', p_shard; end if;
  if s.cleaned_at is not null then raise exception '이미 치운 건입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '치운 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '파편 치우기');
  select array_agg(x) into v_left from unnest(array['바닥', '작업대', '센서 · 흡착 패드']) x where not x = any(coalesce(p_spots, '{}'));
  if v_left is not null then raise exception '아직 확인하지 않은 곳이 있습니다: %', array_to_string(v_left, ', '); end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '무엇을 치웠는지 적으세요'; end if;
  update shard_stop set cleaned_at = now(), cleaned_by = p_worker, spots = p_spots, note = btrim(p_note) where shard_id = p_shard;
  v_min := greatest(1, round(extract(epoch from now() - s.opened_at) / 60))::int;
  if not exists (select 1 from alarm where equipment_id = s.equipment_id and status <> '해제' and message not like '%흡착 패드 점검%') then
    insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, '주의', '가동', '파편 치움', now() from equipment where equipment_id = s.equipment_id and status = '주의';
    update equipment set status = '가동', updated_at = now() where equipment_id = s.equipment_id and status = '주의';
  end if;
  return s.equipment_id || ' · 파편 치움 · ' || v_min || '분 만에 다시 돌립니다';
end $$;
create or replace function fn_sim_shard() returns void language plpgsql as $$                    -- 가상 공장: 8분쯤 뒤 제조가 치운다
declare s record;
begin
  for s in select * from shard_stop where cleaned_at is null and source = '가상' and opened_at < now() - interval '8 minutes' loop
    perform fn_shard_clean(s.shard_id, case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end, array['바닥', '작업대', '센서 · 흡착 패드'], '진공청소기로 파편을 치우고 작업대를 닦음');
  end loop;
exception when others then raise warning '가상 파편 치우기 실패: %', sqlerrm;
end $$;

-- 4. 있던 함수에 끼워 넣기 -----------------------------------------------------------------------------
create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
declare p process_history%rowtype;
begin
  perform fn_virtual_inspector(p_lot);
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if fn_reject_open(p.id) > 0 or fn_shard_blocked(p.equipment_id) then return; end if;             -- 배출 확인 · 파편 치우기가 남았으면 끝내지 않고 기다린다
  perform fn_work_end(p_lot);
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_work_start(text,text,text)', '  perform fn_check_equipment(p_lot, p_equipment);', '  perform fn_check_shard(p_equipment);' || chr(10) || '  perform fn_check_equipment(p_lot, p_equipment);', 'fn_check_shard'],
    ['fn_work_end(text,jsonb,text)', '  if v_proc = ''포장검사'' and fn_reject_open(v_id) > 0 then', '  perform fn_check_shard((select equipment_id from process_history where id = v_id));' || chr(10) || '  if v_proc = ''포장검사'' and fn_reject_open(v_id) > 0 then', 'fn_check_shard'],
    ['fn_scan(text,text,text)', '    if fn_reject_open(p.id) > 0 then', '    if fn_shard_blocked(p.equipment_id) then' || chr(10) || '      perform set_config(''mes.src'', '''', true); perform set_config(''mes.worker'', '''', true);' || chr(10)
      || '      return ''⚠ 설비를 세웠습니다 · '' || p.equipment_id || '' 로봇이 셀을 놓침 · [로봇이 놓친 셀]에서 파편을 치웠다고 확인한 뒤 다시 찍으세요'';' || chr(10) || '    end if;' || chr(10) || '    if fn_reject_open(p.id) > 0 then', 'fn_shard_blocked'],
    ['fn_sim_flow()', 'and not fn_sensor_blocked(e.equipment_id)', 'and not fn_sensor_blocked(e.equipment_id) and not fn_shard_blocked(e.equipment_id)', 'fn_shard_blocked'],
    ['fn_sim_flow()', 'greatest(f.t, (select max(done_at) from reject_log where process_id = v_id))', 'greatest(f.t, (select max(done_at) from reject_log where process_id = v_id), (select max(cleaned_at) from shard_stop where process_id = v_id))', 'max(cleaned_at) from shard_stop'],
    ['fn_sim_tick()', '  perform fn_sim_pad(); ', '  perform fn_sim_shard();                                 -- 파편 치우기' || chr(10) || '  perform fn_sim_pad(); ', 'fn_sim_shard'],
    ['fn_sim_tick()', 'and e.equipment_id <> ''RCV-01''' || chr(10) || '      and not exists (select 1 from alarm a', 'and e.equipment_id <> ''RCV-01'' and not fn_shard_blocked(e.equipment_id)' || chr(10) || '      and not exists (select 1 from alarm a', 'fn_shard_blocked']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '052: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 5. 조회 -------------------------------------------------------------------------------------
create or replace view v_shard with (security_invoker = true) as
select s.shard_id, s.equipment_id, e.name, s.lot_id, s.cells, s.opened_at, s.cleaned_at, w.name as cleaned_by, s.note, s.source,
       greatest(1, round(extract(epoch from coalesce(s.cleaned_at, now()) - s.opened_at) / 60))::int as stop_min,
       (select string_agg(m.spot || ' ' || m.cause, ', ' order by m.miss_id) from robot_miss m where m.shard_id = s.shard_id) as missed
from shard_stop s join equipment e using (equipment_id) left join worker w on w.worker_id = s.cleaned_by;

create or replace view v_robot with (security_invoker = true) as
select d.equipment_id, e.name, e.process, d.picks, d.changed_at, coalesce(m.pad, 0) as pad_missed, coalesce(m.week, 0) as missed_7d, coalesce(m.dropped, 0) as dropped_7d, coalesce(m.vacuum, 0) as vacuum_7d, coalesce(m.today, 0) as missed_8h,
       coalesce(q.picks, 0) as picks_7d, round(10000.0 * coalesce(m.week, 0) / nullif(q.picks, 0), 1) as per_10k,
       exists (select 1 from alarm a where a.equipment_id = d.equipment_id and a.status <> '해제' and a.message like '%흡착 패드 점검%') as need_pad,
       fn_shard_blocked(d.equipment_id) as stopped, coalesce(h.n, 0) as stops_7d, coalesce(h.m, 0) as stop_min_7d
from robot_pad d join equipment e using (equipment_id)
left join lateral (select count(*) filter (where at > d.changed_at)::int as pad, count(*) filter (where at > now() - interval '7 days')::int as week, count(*) filter (where at > now() - interval '7 days' and cause = '떨어뜨림')::int as dropped,
                          count(*) filter (where at > now() - interval '7 days' and cause = '흡착 실패')::int as vacuum, count(*) filter (where at > greatest(d.changed_at, now() - interval '8 hours'))::int as today
                   from robot_miss x where x.equipment_id = d.equipment_id) m on true
left join lateral (select sum(picks)::int as picks from robot_run x where x.equipment_id = d.equipment_id and x.at > now() - interval '7 days') q on true
left join lateral (select count(*)::int as n, sum(stop_min)::int as m from v_shard x where x.equipment_id = d.equipment_id and x.opened_at > now() - interval '7 days') h on true
where e.active;

-- 6. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table shard_stop enable row level security;
revoke insert, update, delete, truncate on shard_stop from anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'shard_stop' and policyname = 'dashboard_read') then create policy dashboard_read on shard_stop for select to anon using (true); end if;
end $$;
grant select on shard_stop, v_shard, v_robot to anon;
notify pgrst, 'reload schema';
