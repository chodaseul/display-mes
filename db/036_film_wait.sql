-- =====================================================================
-- Display MES · 036 · 필름포장 전 대기시간 제한
--   외관검사가 끝나고 필름포장을 시작할 때까지 100분 (가상 기준 · 설정값 app_config.film_wait_min 하나)
--   넘으면 필름포장이 막힌다 → 재세정 → 재검사 없이 바로 필름포장 (시계는 재세정이 끝난 때부터 다시)
--   재세정은 불량 재작업이 아니다: B급 재작업 횟수(2번까지)에 넣지 않는다
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

insert into app_config(key, value) values ('film_wait_min', '100') on conflict (key) do nothing;
create or replace function fn_film_limit() returns int language sql stable security definer set search_path = public as $$
  select coalesce((select value::int from app_config where key = 'film_wait_min'), 100)
$$;
create or replace function fn_now() returns timestamptz language sql stable as $$      -- 가상 공장이 지난 시각의 작업을 이어서 처리할 때 쓰는 '그때'
  select coalesce(nullif(current_setting('mes.at', true), '')::timestamptz, now())
$$;

create table if not exists film_reclean (
  id bigint generated always as identity primary key,
  lot_id text not null references lot(lot_id), waited_min int not null, limit_min int not null, at timestamptz not null default now()
);
create index if not exists ix_film_reclean_lot on film_reclean(lot_id);

create or replace function fn_film_wait(p_lot text) returns int language sql stable as $$        -- 외관검사(또는 재세정)가 끝난 뒤 몇 분째
  select floor(extract(epoch from fn_now() - max(p.ended_at)) / 60)::int from process_history p join lot l using (lot_id)
  where p.lot_id = p_lot and l.lot_type = '정규' and p.process in ('외관검사', '세정') and p.ended_at is not null
$$;

create or replace function fn_reclean_send(p_lot text) returns text language plpgsql as $$
declare l lot%rowtype; v int;
begin
  select * into l from lot where lot_id = p_lot for update;
  if l.lot_id is null then raise exception 'LOT % 없음', p_lot; end if;
  perform fn_check_qhold(p_lot);
  if l.lot_type <> '정규' or l.status <> '필름포장' or exists (select 1 from process_history where lot_id = p_lot and ended_at is null) then
    raise exception 'LOT %은(는) 필름포장을 기다리는 LOT이 아닙니다', p_lot;
  end if;
  v := fn_film_wait(p_lot);
  if v <= fn_film_limit() then raise exception '아직 %분째입니다 (제한 %분) · 바로 필름포장을 시작하세요', v, fn_film_limit(); end if;
  insert into film_reclean(lot_id, waited_min, limit_min, at) values (p_lot, v, fn_film_limit(), fn_now());
  update lot set status = '세정' where lot_id = p_lot;
  update cell set current_process = '세정' where current_lot_id = p_lot and status = '정상';
  return p_lot || ' · 대기 ' || v || '분 (제한 ' || fn_film_limit() || '분) → 재세정으로 · 끝나면 재검사 없이 필름포장';
end $$;

create or replace function fn_next_process_lot(p_lot text, p text) returns text language sql stable as $$
  select case when (select lot_type from lot where lot_id = p_lot) = 'REWORK' then
           case p when '세정' then '필름포장' when '필름포장' then '포장검사'
                  when '포장검사' then '포장·출하' when '포장·출하' then '완료' end
         when p = '세정' then '필름포장'                       -- 재세정: 재검사 없이 바로
         else fn_next_process(p) end
$$;

create or replace function fn_lot_ready(p_lot text) returns timestamptz language sql stable as $$
  select greatest(coalesce((select max(ended_at) from process_history where lot_id = p_lot), (select created_at from lot where lot_id = p_lot)),
                  (select max(released_at) from quality_hold where lot_id = p_lot and kind = 'LOT'),
                  (select max(at) from film_reclean where lot_id = p_lot))
$$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_work_start(text,text,text)'::regprocedure), chr(13), '');
  if position('fn_film_wait' in src) = 0 then
    src := replace(src, '  perform fn_check_equipment(p_lot, p_equipment);', E'  perform fn_check_equipment(p_lot, p_equipment);\n  if v_proc = ''필름포장'' and v_type = ''정규'' and fn_film_wait(p_lot) > fn_film_limit() then\n    raise exception ''인터락: 외관검사 뒤 %분이 지났습니다 (제한 %분) · 재세정 후 필름포장'', fn_film_wait(p_lot), fn_film_limit();\n  end if;');
    if position('fn_film_wait' in src) = 0 then raise exception 'fn_work_start 패치 실패'; end if;
    execute src;
  end if;
  src := replace(pg_get_functiondef('fn_sim_flow()'::regprocedure), chr(13), '');
  if position('fn_reclean_send' in src) = 0 then
    src := replace(src, '        perform fn_work_start(s.lot_id, s.equipment_id,', E'        perform set_config(''mes.at'', s.t::text, true);\n        if s.process = ''필름포장'' and coalesce(fn_film_wait(s.lot_id), 0) > fn_film_limit() then      \n          perform fn_reclean_send(s.lot_id); perform set_config(''mes.at'', '''', true); n := n + 1; continue;\n        end if;\n        perform fn_work_start(s.lot_id, s.equipment_id,');
    src := replace(src, '        update process_history set started_at = s.t', E'        perform set_config(''mes.at'', '''', true);\n        update process_history set started_at = s.t');
    if position('fn_reclean_send' in src) = 0 then raise exception 'fn_sim_flow 패치 실패'; end if;
    execute src;
  end if;
  src := pg_get_viewdef('v_work_queue'::regclass);
  if position('film_wait' in src) = 0 then
    src := regexp_replace(src, '(AS queue_no)', E'\\1,\n    CASE WHEN p.id IS NULL AND l.status = ''필름포장'' AND l.lot_type = ''정규'' THEN fn_film_wait(l.lot_id) END AS film_wait,\n    fn_film_limit() AS film_limit');
    if position('film_wait' in src) = 0 then raise exception 'v_work_queue 패치 실패'; end if;
    execute 'create or replace view v_work_queue with (security_invoker = true) as ' || src;
  end if;
end $$;

grant select on film_reclean, v_work_queue to anon;
alter table film_reclean enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'film_reclean' and policyname = 'dashboard_read') then
    create policy dashboard_read on film_reclean for select to anon using (true);
  end if;
end $$;
