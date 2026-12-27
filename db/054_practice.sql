-- 054 직접 써 보기: 가상 공장을 잠깐 멈춰 두고, 사람이 LOT을 직접 찍어 볼 수 있게 한다.
--   멈춘 동안: 가상 공장이 LOT을 옮기지 않고, 고장 · 놓침도 만들지 않는다. 화면의 기록은 그대로 남는다
--   끝나면: 시간이 되면 저절로 다시 돈다 (최대 2시간). 멈춘 동안 밀린 작업을 이어서 처리하고, 사람이 넣은 LOT도 이어받는다
--   선행: 001 ~ 053. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

create table if not exists sim_pause (
  pause_id   bigint generated always as identity primary key,
  started_at timestamptz not null default now(),
  until_at   timestamptz not null,
  ended_at   timestamptz,                          -- 다시 돌린 시각
  handed     int,                                  -- 이어받은 박스 · REWORK LOT 수
  check (until_at > started_at and until_at <= started_at + interval '2 hours')
);
create unique index if not exists ux_pause_open on sim_pause((true)) where ended_at is null;

create or replace function fn_sim_paused() returns boolean language sql stable as $$
  select exists (select 1 from sim_pause where ended_at is null and until_at > now())
$$;
create or replace function fn_sim_handover() returns void language plpgsql as $$      -- 멈춤이 끝났으면 사람이 넣은 LOT을 이어받는다
declare p sim_pause%rowtype; b record; v_f text; n int := 0;
begin
  select * into p from sim_pause where ended_at is null and until_at <= now() for update;
  if p.pause_id is null then return; end if;
  for b in select r.box_id, r.model_id from raw_box r where r.received_at >= p.started_at and exists (select 1 from lot l where l.box_id = r.box_id and l.status <> '완료')
             and not exists (select 1 from sim_slot x where x.lot_id = r.box_id) order by r.received_at loop
    select coalesce((select h.equipment_id from heat_run h where h.lot_id = b.box_id order by h.heat_run_id desc limit 1),
                    (select e.equipment_id from equipment e join model_equipment m using (equipment_id) where e.process = '열처리' and e.active and m.model_id = b.model_id
                     order by (select count(*) from sim_slot s join lot l on l.box_id = s.lot_id where s.furnace = e.equipment_id and l.status in ('가공', '열처리')), e.equipment_id limit 1)) into v_f;
    insert into sim_slot(day, seq, furnace, lot_id, start_at) select current_date, greatest(3, coalesce(max(seq), 0)) + 1, v_f, b.box_id, now() from sim_slot where day = current_date and furnace = v_f;
    n := n + 1;
  end loop;
  with i as (insert into sim_rework(lot_id, created_at) select l.lot_id, l.created_at from lot l where l.lot_type = 'REWORK' and l.status <> '완료' and l.created_at >= p.started_at on conflict do nothing returning 1) select n + count(*) into n from i;
  update sim_pause set ended_at = now(), handed = n where pause_id = p.pause_id;
end $$;
create or replace function fn_sim_pause(p_min int) returns text language plpgsql as $$
declare v timestamptz;
begin
  if p_min is null or p_min not between 10 and 120 then raise exception '10분에서 120분 사이로 정하세요'; end if;
  if fn_sim_paused() then raise exception '이미 멈춰 있습니다'; end if;
  perform fn_sim_handover();
  insert into sim_pause(until_at) values (now() + p_min * interval '1 minute') returning until_at into v;
  return '가상 공장을 멈췄습니다 · ' || to_char(v at time zone 'Asia/Seoul', 'HH24:MI') || '에 저절로 다시 돕니다';
end $$;
create or replace function fn_sim_resume() returns text language plpgsql as $$
declare n int;
begin
  if not fn_sim_paused() then raise exception '멈춰 있지 않습니다'; end if;
  update sim_pause set until_at = greatest(now(), started_at + interval '1 second') where ended_at is null;
  return '가상 공장을 다시 돌립니다 · 5분 안에 밀린 작업과 직접 넣은 LOT을 이어받습니다';
end $$;

do $$ declare src text; begin
  src := replace(pg_get_functiondef('public.fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_paused' in src) = 0 then
    if position('  perform set_config(''timezone'', ''Asia/Seoul'', true);' in src) = 0 then raise exception '054: fn_sim_tick 에서 고칠 자리를 찾지 못했습니다'; end if;
    execute replace(src, '  perform set_config(''timezone'', ''Asia/Seoul'', true);', '  perform set_config(''timezone'', ''Asia/Seoul'', true);' || chr(10)
      || '  if fn_sim_paused() then return ''잠깐 멈춤''; end if;       -- 사람이 직접 써 보는 중' || chr(10) || '  perform fn_sim_handover();');
  end if;
end $$;

create or replace view v_sim_pause with (security_invoker = true) as
select pause_id, started_at, until_at, ended_at, handed, (ended_at is null and until_at > now()) as active from sim_pause;

alter table sim_pause enable row level security;
revoke insert, update, delete, truncate on sim_pause from anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'sim_pause' and policyname = 'dashboard_read') then create policy dashboard_read on sim_pause for select to anon using (true); end if;
end $$;
grant select on sim_pause, v_sim_pause to anon;
notify pgrst, 'reload schema';
