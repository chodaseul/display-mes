-- 060 · 사람 먼저: AMR은 횡단보도에서 멈추고, 언제 어디서 왜 얼마나 섰는지 남긴다
--   바닥의 길은 둘이다: 설비 사이 = AMR 길, 설비 앞 = 사람 길. 만나는 곳은 횡단보도뿐이다.
--   · 횡단보도에서 사람을 만남    → AMR이 멈추고 사람이 먼저 간다. 기록만 남긴다 (정상)
--   · 횡단보도가 아닌데 사람이 있음 → AMR이 멈추고, 아차사고로 자동 접수한다 → [안전]이 담당과 기한을 정한다
--   · 멈춘 시간만큼 도착이 늦어지므로 운반이 늦은 이유로 보여 준다
--   사람을 알아보고 서는 일은 AMR에 달린 안전 센서가 한다 (MES나 통신이 끊겨도 서야 하므로). MES는 기록과 개선을 맡는다.
--   진짜 AMR은 다시 출발할 때 fn_amr_yield(AMR 번호, '횡단보도' 또는 '길에 사람', 장소, 멈춘 초) 를 부른다.

create table if not exists amr_stop (
  stop_id bigint generated always as identity primary key,
  at      timestamptz not null default now(),                               -- 멈춘 시각
  amr_no  int not null references amr_unit(amr_no),
  trip    bigint,                                                           -- 옮기던 중이었으면 그 운반
  kind    text not null check (kind in ('횡단보도', '길에 사람')),
  place   text not null check (btrim(place) <> ''),
  sec     int not null check (sec between 1 and 1800),
  nm_id   bigint references near_miss(nm_id),                               -- 길에 사람이 있었으면 아차사고 번호
  source  text not null default 'AMR' check (source in ('AMR', '가상'))
);
create index if not exists ix_amr_stop_at on amr_stop(at desc);
create index if not exists ix_amr_stop_trip on amr_stop(trip);

-- 1. 멈췄다가 다시 출발 ---------------------------------------------------------------------------------
create or replace function fn_amr_yield(p_amr int, p_kind text, p_place text, p_sec int, p_source text default 'AMR', p_trip bigint default null, p_at timestamptz default null) returns text language plpgsql as $$
declare v_trip bigint := p_trip; v_nm bigint; v_at timestamptz;
begin
  if not exists (select 1 from amr_unit where amr_no = p_amr) then raise exception 'AMR %은(는) 없습니다', p_amr; end if;
  if p_kind is null or p_kind not in ('횡단보도', '길에 사람') then raise exception '멈춘 까닭은 횡단보도 또는 길에 사람입니다'; end if;
  if coalesce(btrim(p_place), '') = '' then raise exception '어디서 멈췄는지 알려 주세요'; end if;
  if p_sec is null or p_sec not between 1 and 1800 then raise exception '멈춘 시간은 1 ~ 1800초입니다'; end if;
  v_at := coalesce(p_at, now() - p_sec * interval '1 second');
  if v_trip is null then select trip into v_trip from amr_move where amr_no = p_amr and arrived_at is null order by move_id desc limit 1; end if;
  if p_kind = '길에 사람' then
    v_nm := fn_near_report('AMR 길 · ' || btrim(p_place), null, '부딪힘', format('횡단보도가 아닌 AMR 길에 사람이 있어 AMR %s이 %s초 멈춤', p_amr, p_sec), case fn_shift_of(v_at) when '주간' then 'W-201' else 'W-202' end, true);
    update near_miss set at = v_at where nm_id = v_nm;
  end if;
  insert into amr_stop(at, amr_no, trip, kind, place, sec, nm_id, source) values (v_at, p_amr, v_trip, p_kind, btrim(p_place), p_sec, v_nm, p_source);
  return case when v_nm is null then format('AMR %s · 사람 먼저 · %s초', p_amr, p_sec) else format('AMR %s · 길에 사람 · 아차사고 #%s 접수', p_amr, v_nm) end;
end $$;

-- 2. 가상 AMR: 열두 번에 한 번쯤 횡단보도에서 사람을 만나고, 아주 가끔 길에 들어온 사람을 만난다 ---------------------------
create or replace function fn_sim_walk(p_lot text, p_process text, out kind text, out sec int) language plpgsql immutable as $$
declare k text := case when p_process = '열처리' then regexp_replace(p_lot, '-\d$', '') else p_lot end || p_process || ':WALK'; u numeric := fn_cell_u(k);
begin
  kind := case when u < 0.0006 then '길에 사람' when u < 0.08 then '횡단보도' end;
  sec := case when kind is null then 0 else 8 + abs(hashtext(k)) % 18 end;
end $$;
create or replace function fn_sim_travel(p_lot text, p_process text) returns interval language sql immutable as $$          -- 옮기는 데 3 ~ 6분 + 사람을 기다린 시간 (같은 박스는 같이)
  select (3 + abs(hashtext(case when p_process = '열처리' then regexp_replace(p_lot, '-\d$', '') else p_lot end || p_process || ':AMR')) % 4) * interval '1 minute' + (fn_sim_walk(p_lot, p_process)).sec * interval '1 second'
$$;
create or replace function fn_sim_yield(p_move bigint, p_until timestamptz) returns void language plpgsql as $$
declare m amr_move%rowtype; w record;
begin
  select * into m from amr_move where move_id = p_move;
  if m.amr_no is null or m.lot_id is null or exists (select 1 from amr_stop where trip = m.trip) then return; end if;
  w := fn_sim_walk(m.lot_id, m.to_process);
  if w.kind is null then return; end if;
  perform fn_amr_yield(m.amr_no, w.kind, case m.to_process when '가공' then '원장 창고 · 가공 사이' when '열처리' then '가공 · 열처리 사이' when '외관검사' then '열처리 · 외관검사 사이' when '필름포장' then '외관검사 · 필름포장 사이'
    when '포장검사' then '필름포장 · 포장검사 사이' when '포장·출하' then '포장검사 · 포장·출하 사이' else m.to_process || ' 앞' end, w.sec, '가상', m.trip, m.assigned_at + greatest(interval '0', p_until - m.assigned_at) * 0.5);
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_sim_load(text,text,text,timestamptz)', '  perform set_config(''mes.amr'', '''', true);' || chr(10) || '  v_again', '  perform set_config(''mes.amr'', '''', true);' || chr(10) || '  perform fn_sim_yield(v_id, p_at);                                            -- 횡단보도에서 사람 먼저' || chr(10) || '  v_again', 'fn_sim_yield'],
    ['fn_sim_safety()', 'case r.kind when ''부딪힘'' then ''모퉁이에 거울', 'case when r.place like ''AMR 길 ·%'' then ''지름길로 쓰던 틈에 난간을 세우고 사람 길로 안내'' when r.kind = ''부딪힘'' then ''모퉁이에 거울', '난간을 세우고'],
    ['fn_sim_safety()', 'when ''화상'' then ''방열 장갑 걸이를 로 앞으로 옮김'' when ''떨어짐'' then ''적재 높이 표시선을 붙임'' when ''넘어짐'' then', 'when r.kind = ''화상'' then ''방열 장갑 걸이를 로 앞으로 옮김'' when r.kind = ''떨어짐'' then ''적재 높이 표시선을 붙임'' when r.kind = ''넘어짐'' then', 'r.kind = ''넘어짐''']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '060: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 3. 조회 -------------------------------------------------------------------------------------
create or replace view v_amr_stop with (security_invoker = true) as
select s.stop_id, s.at, s.amr_no, s.kind, s.place, s.sec, s.trip, m.lots, m.to_process, m.move_min, s.nm_id, n.status as near_status, n.owner_dept, n.action, s.source
from amr_stop s left join lateral (select array_agg(x.lot_id order by x.lot_id) filter (where x.lot_id is not null) as lots, min(x.to_process) as to_process, round(max(extract(epoch from coalesce(x.arrived_at, now()) - x.assigned_at)) / 60)::int as move_min from amr_move x where x.trip = s.trip) m on true
left join near_miss n using (nm_id);

-- 4. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table amr_stop enable row level security;
revoke insert, update, delete, truncate on amr_stop from anon, authenticated;
do $$ begin if not exists (select 1 from pg_policies where tablename = 'amr_stop' and policyname = 'dashboard_read') then create policy dashboard_read on amr_stop for select to anon using (true); end if; end $$;
grant select on amr_stop, v_amr_stop to anon;
notify pgrst, 'reload schema';
