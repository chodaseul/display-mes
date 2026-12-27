-- 047 열처리기 온도 센서: 온도 이탈 → 그때 로에 있던 LOT 자동 HOLD → [보전] 조치, [품질] 확인 뒤 해제.
--   센서 값은 5분마다 쌓이고, 설정 온도와의 차이(℃)로 본다. 기준은 가상 값이다.
--     주의: 차이가 5℃ 이상으로 5분 넘게 이어짐  → 중 알람, 돌아오면 자동 해제
--     이탈: 차이가 10℃ 이상으로 10분 넘게 이어짐 → 상 알람 + 로에 있던 LOT HOLD + 그 로에 새로 투입 금지
--     한 번만 튄 값은 센서 튐으로 보고 막지 않는다 (기록은 남는다)
--   로 안의 작업은 끝까지 하고 꺼낸다 (로를 비워야 고칠 수 있다). 꺼낸 LOT은 품질이 풀 때까지 다음 공정에 못 들어간다.
--   투입 금지는 온도가 돌아오고 [보전]이 조치를 등록해야 풀린다. HOLD는 온도가 돌아온 뒤 [품질]이 사유를 적어야 풀린다.
--   가상 센서가 만든 알람은 텔레그램을 보내지 않는다 (alarm.call_off).
--   선행: 001 ~ 046. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 ---------------------------------------------------------------------------------
create table if not exists sensor_rule (
  equipment_id text primary key references equipment(equipment_id),
  warn_dev  numeric(5,1) not null default 5,  warn_min  int not null default 5,
  limit_dev numeric(5,1) not null default 10, limit_min int not null default 10,
  check (warn_dev > 0 and limit_dev > warn_dev and warn_min >= 0 and limit_min >= warn_min)
);
insert into sensor_rule(equipment_id) select equipment_id from equipment where process = '열처리' on conflict do nothing;

create table if not exists sensor_reading (
  equipment_id text not null references sensor_rule(equipment_id),
  read_at      timestamptz not null,
  dev          numeric(5,1) not null,                       -- 설정 온도와의 차이 (℃)
  source       text not null default '센서' check (source in ('센서', '가상')),
  primary key (equipment_id, read_at)
);
create table if not exists sensor_event (                   -- 온도 이탈 1건
  event_id     bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  over_since   timestamptz not null,                        -- 기준을 넘기 시작한 때
  opened_at    timestamptz not null default now(),          -- 이탈로 판정한 때
  peak_dev     numeric(5,1) not null,
  recovered_at timestamptz,                                 -- 온도가 돌아온 때
  fixed_at     timestamptz, fixed_by text references worker(worker_id), fix_note text,
  alarm_id     bigint references alarm(alarm_id),
  source       text not null,
  check (fixed_at is null or (fixed_by is not null and btrim(coalesce(fix_note, '')) <> ''))
);
create unique index if not exists ux_sensor_event_open on sensor_event(equipment_id) where fixed_at is null;
create table if not exists sim_sensor (                     -- 가상 센서가 지금 만들고 있는 온도 변화
  equipment_id text primary key references equipment(equipment_id), kind text not null, start_at timestamptz not null, minutes int not null, peak numeric(5,1) not null
);
alter table alarm add column if not exists call_off boolean not null default false;      -- true면 텔레그램을 보내지 않는다

-- 2. 품질 HOLD를 클레임 말고 온도 이탈로도 걸 수 있게 -------------------------------------------------
alter table quality_hold alter column claim_id drop not null;
alter table quality_hold add column if not exists event_id bigint references sensor_event(event_id);
create unique index if not exists ux_qhold_event on quality_hold(event_id, lot_id, kind) where event_id is not null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'quality_hold_source') then
    alter table quality_hold add constraint quality_hold_source check (num_nonnulls(claim_id, event_id) = 1);
  end if;
end $$;
create or replace function fn_hold_label(p_claim bigint, p_event bigint) returns text language sql immutable as $$
  select case when p_claim is not null then '클레임 #' || p_claim else '온도 이탈 #' || p_event end
$$;
create or replace function fn_check_qhold(p_lot text) returns void language plpgsql as $$
declare v text;
begin
  select string_agg(fn_hold_label(claim_id, event_id), ', ' order by hold_id) into v from quality_hold where lot_id = p_lot and kind = 'LOT' and released_at is null;
  if v is not null then raise exception '인터락: LOT %은(는) 품질 HOLD 중 (%) · [품질] 해제 후 진행', p_lot, v; end if;
end $$;
create or replace view v_quality_hold with (security_invoker = true) as
select h.hold_id, h.claim_id, h.lot_id, l.lot_type, l.model_id, l.status as lot_status, h.kind, h.process as held_process,
       (select count(*) from quality_hold_cell x where x.hold_id = h.hold_id)::int as cells,
       h.held_at, h.released_at, w.name as released_by, h.release_reason, h.event_id, fn_hold_label(h.claim_id, h.event_id) as reason
from quality_hold h join lot l on l.lot_id = h.lot_id left join worker w on w.worker_id = h.released_by;

do $$ declare src text; begin
  src := pg_get_viewdef('v_work_queue'::regclass, true);
  if position('fn_hold_label' in src) = 0 then
    src := regexp_replace(src, 'string_agg\(''#''::text \|\| h\.claim_id, '', ''::text ORDER BY h\.claim_id\)', 'string_agg(fn_hold_label(h.claim_id, h.event_id), '', ''::text ORDER BY h.hold_id)');
    if position('fn_hold_label' in src) = 0 then raise exception '047: v_work_queue 에서 고칠 자리를 찾지 못했습니다'; end if;
    execute 'create or replace view v_work_queue with (security_invoker = true) as ' || src;
  end if;
end $$;

-- 3. 센서 값 1개 받기 → 판정 -----------------------------------------------------------------
-- 지금까지 끊기지 않고 기준을 넘은 것이 언제부터인가 (넘지 않았으면 null)
create or replace function fn_sensor_over(p_equipment text, p_limit numeric) returns timestamptz language sql stable as $$
  select min(read_at) from sensor_reading r
  where equipment_id = p_equipment and abs(dev) >= p_limit
    and read_at > coalesce((select max(read_at) from sensor_reading x where x.equipment_id = p_equipment and abs(x.dev) < p_limit), '-infinity')
$$;

create or replace function fn_sensor_open(p_equipment text, p_since timestamptz, p_dev numeric, p_source text) returns bigint language plpgsql as $$
declare v_id bigint; v_al bigint; r record; v_hold bigint; n int := 0; v_name text;
begin
  insert into sensor_event(equipment_id, over_since, peak_dev, source) values (p_equipment, p_since, p_dev, p_source) returning event_id into v_id;
  -- 기준을 넘기 시작한 뒤로 이 로에 있었던 LOT (이미 꺼낸 것 포함)
  for r in select distinct l.lot_id, l.status from process_history p join lot l using (lot_id)
           where p.equipment_id = p_equipment and p.started_at <= now() and coalesce(p.ended_at, now()) >= p_since and l.status <> '완료'
             and p.started_at > now() - interval '24 hours' order by 1 loop
    insert into quality_hold(event_id, lot_id, kind, process) values (v_id, r.lot_id, 'LOT', r.status) returning hold_id into v_hold;
    insert into quality_hold_cell(hold_id, cell_id) select v_hold, cell_id from cell where current_lot_id = r.lot_id and status in ('정상', '불량', '리워크', 'B급 대기');
    n := n + 1;
    if r.status <> '열처리' and exists (select 1 from process_history where lot_id = r.lot_id and ended_at is null and status = '진행') then
      perform fn_work_hold(r.lot_id, '품질 HOLD · 온도 이탈 #' || v_id);                   -- 벌써 다음 공정을 시작했으면 멈춘다
    end if;
  end loop;
  select name into v_name from equipment where equipment_id = p_equipment;
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now())
  where equipment_id = p_equipment and grade = '중' and status <> '해제' and message like '%온도 편차 경고';      -- 주의가 이탈로 커짐
  insert into alarm(grade, source_module, equipment_id, message, status, occurred_at, call_off)
  values ('상', '설비 보전', p_equipment, v_name || ' 온도 이탈 ' || to_char(p_dev, 'FMS990.0') || '℃ · ' || case when n > 0 then '로에 있던 LOT ' || n || '개 HOLD' else '빈 로' end, '발생', now(), p_source = '가상')
  returning alarm_id into v_al;
  update sensor_event set alarm_id = v_al where event_id = v_id;
  insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
  select equipment_id, status, '주의', '온도 이탈 #' || v_id, now() from equipment where equipment_id = p_equipment and status = '가동';
  update equipment set status = '주의', updated_at = now() where equipment_id = p_equipment and status = '가동';
  return v_id;
end $$;

create or replace function fn_sensor_read(p_equipment text, p_dev numeric, p_source text default '센서', p_at timestamptz default null) returns text language plpgsql as $$
declare k sensor_rule%rowtype; e sensor_event%rowtype; v_at timestamptz := coalesce(p_at, date_trunc('minute', now())); v_since timestamptz; v_id bigint;
begin
  select * into k from sensor_rule where equipment_id = p_equipment for update;
  if k.equipment_id is null then raise exception '% 은(는) 온도 센서가 없는 설비입니다', p_equipment; end if;
  if p_dev is null then raise exception '센서 값이 비어 있습니다'; end if;
  insert into sensor_reading(equipment_id, read_at, dev, source) values (p_equipment, v_at, p_dev, p_source) on conflict do nothing;
  if not found then return '이미 받은 값'; end if;
  if exists (select 1 from sensor_reading where equipment_id = p_equipment and read_at > v_at) then return '늦게 온 값'; end if;     -- 지난 값은 기록만

  select * into e from sensor_event where equipment_id = p_equipment and fixed_at is null;
  if e.event_id is not null then
    if abs(p_dev) > abs(e.peak_dev) then update sensor_event set peak_dev = p_dev where event_id = e.event_id; end if;
    if abs(p_dev) >= k.limit_dev then update sensor_event set recovered_at = null where event_id = e.event_id;
    elsif e.recovered_at is null and (select bool_and(abs(dev) < k.warn_dev) and count(*) = 2 from (select dev from sensor_reading where equipment_id = p_equipment order by read_at desc limit 2) z) then
      update sensor_event set recovered_at = v_at where event_id = e.event_id; return '온도 회복';                              -- 두 번 이어서 정상이어야 회복
    end if;
    return '이탈 처리 중';
  end if;

  v_since := fn_sensor_over(p_equipment, k.limit_dev);
  if v_since is not null and v_since <= v_at - make_interval(mins => k.limit_min) then
    v_id := fn_sensor_open(p_equipment, v_since, (select dev from sensor_reading where equipment_id = p_equipment and read_at >= v_since order by abs(dev) desc limit 1), p_source);
    return '이탈 #' || v_id;
  end if;
  v_since := fn_sensor_over(p_equipment, k.warn_dev);
  if v_since is not null and v_since <= v_at - make_interval(mins => k.warn_min) then
    if not exists (select 1 from alarm where equipment_id = p_equipment and status <> '해제' and message like '%온도 편차 경고') then
      insert into alarm(grade, source_module, equipment_id, message, status, occurred_at, call_off)
      select '중', '설비 보전', equipment_id, name || ' 온도 편차 경고', '발생', now(), p_source = '가상' from equipment where equipment_id = p_equipment;
      insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, status, '주의', '온도 편차', now() from equipment where equipment_id = p_equipment and status = '가동';
      update equipment set status = '주의', updated_at = now() where equipment_id = p_equipment and status = '가동';
    end if;
    return '주의';
  end if;
  if v_since is null then                                              -- 정상으로 돌아왔으면 주의 알람을 푼다
    update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now())
    where equipment_id = p_equipment and grade = '중' and status <> '해제' and message like '%온도 편차 경고';
    if found and not exists (select 1 from alarm where equipment_id = p_equipment and status <> '해제') then
      insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, '주의', '가동', '온도 안정', now() from equipment where equipment_id = p_equipment and status = '주의';
      update equipment set status = '가동', updated_at = now() where equipment_id = p_equipment and status = '주의';
    end if;
  end if;
  return '정상';
end $$;

-- 4. 투입 금지 · 보전 조치 · 품질 해제 ------------------------------------------------------------
create or replace function fn_sensor_blocked(p_equipment text) returns boolean language sql stable as $$
  select exists (select 1 from sensor_event where equipment_id = p_equipment and fixed_at is null)
$$;
create or replace function fn_check_sensor(p_equipment text) returns void language plpgsql as $$
declare v bigint;
begin
  select event_id into v from sensor_event where equipment_id = p_equipment and fixed_at is null;
  if v is not null then raise exception '인터락: % 온도 이탈 #% 조치 전 · [보전] 조치 등록 뒤 투입', p_equipment, v; end if;
end $$;

create or replace function fn_sensor_fix(p_event bigint, p_worker text, p_note text) returns text language plpgsql as $$
declare e sensor_event%rowtype;
begin
  select * into e from sensor_event where event_id = p_event for update;
  if e.event_id is null then raise exception '온도 이탈 #%이(가) 없습니다', p_event; end if;
  if e.fixed_at is not null then raise exception '이미 조치한 건입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '조치자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], '온도 이탈 조치');
  if coalesce(btrim(p_note), '') = '' then raise exception '조치 내용을 입력하세요'; end if;
  if e.recovered_at is null then raise exception '아직 온도가 돌아오지 않았습니다 · 두 번 이어서 정상이어야 조치를 마칠 수 있습니다'; end if;
  update sensor_event set fixed_at = now(), fixed_by = p_worker, fix_note = btrim(p_note) where event_id = p_event;
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, p_worker) where alarm_id = e.alarm_id and status <> '해제';
  if not exists (select 1 from alarm where equipment_id = e.equipment_id and status <> '해제') then
    insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, '주의', '가동', '온도 이탈 #' || p_event || ' 조치 완료', now() from equipment where equipment_id = e.equipment_id and status = '주의';
    update equipment set status = '가동', updated_at = now() where equipment_id = e.equipment_id and status = '주의';
  end if;
  return e.equipment_id || ' · 조치 완료 · 다시 투입할 수 있습니다';
end $$;

create or replace function fn_check_sensor_release(p_event bigint) returns void language plpgsql as $$
begin
  if exists (select 1 from sensor_event where event_id = p_event and recovered_at is null) then
    raise exception '아직 온도 이탈 중입니다 · 온도가 돌아온 뒤에 해제할 수 있습니다';
  end if;
end $$;
create or replace function fn_sensor_release(p_event bigint, p_worker text, p_reason text) returns text language plpgsql as $$
declare r record; n int := 0;
begin
  for r in select hold_id from quality_hold where event_id = p_event and released_at is null order by lot_id loop
    perform fn_qhold_release(r.hold_id, p_worker, p_reason); n := n + 1;
  end loop;
  if n = 0 then raise exception '해제할 HOLD가 없습니다'; end if;
  return '온도 이탈 #' || p_event || ' · LOT ' || n || '개 HOLD 해제';
end $$;

-- 5. 있던 함수에 끼워 넣기 ----------------------------------------------------------------------
create or replace function fn_tg_alarm(p_alarm bigint, p_text text) returns void language plpgsql as $$      -- 알람 소식은 call_off 가 아닐 때만 보낸다
begin
  if not coalesce((select call_off from alarm where alarm_id = p_alarm), false) then perform fn_tg_send(p_text); end if;
end $$;
do $$ declare src text; r text[]; v_mark text; begin
  foreach r slice 1 in array array[
    ['fn_start_heat_run(text,text,numeric)', 'if v_run is null then perform fn_check_clean(p_equipment);', 'if v_run is null then perform fn_check_clean(p_equipment); perform fn_check_sensor(p_equipment);', 'fn_check_sensor'],
    ['fn_qhold_release(bigint,text,text)', '''품질 HOLD 해제'');', '''품질 HOLD 해제'');' || chr(10) || '  perform fn_check_sensor_release(h.event_id);', 'fn_check_sensor_release'],
    ['fn_alarm_call(bigint,integer)', 'or a.acked_at is not null then', 'or a.acked_at is not null or a.call_off then', 'a.call_off'],
    ['fn_alarm_ack(bigint,text)', 'perform fn_tg_send(', 'perform fn_tg_alarm(p_alarm, ', 'fn_tg_alarm'],
    ['fn_alarm_clear(bigint)', E'\nbegin\n', E'\nbegin\n  if exists (select 1 from sensor_event where alarm_id = p_alarm and fixed_at is null) then raise exception ''온도 이탈 알람은 [열처리 온도]에서 [보전]이 조치를 등록하면 해제됩니다''; end if;\n', 'sensor_event'],
    ['fn_alarm_clear(bigint)', 'perform fn_tg_send(', 'perform fn_tg_alarm(p_alarm, ', 'fn_tg_alarm'],
    ['fn_sim_flow()', 'and not (e.equipment_id = any(v_block))', 'and not (e.equipment_id = any(v_block)) and not fn_sensor_blocked(e.equipment_id)', 'fn_sensor_blocked'],
    ['fn_sim_tick()', '  n_step := fn_sim_flow();', '  n_step := fn_sim_flow();' || chr(10) || '  perform fn_sim_sensor();                                -- 열처리기 온도 · 이탈 → HOLD', 'fn_sim_sensor'],
    ['fn_sim_tick()', '(message like ''%온도 편차 경고'' or message like ''%정지 ·%'')', 'message like ''%정지 ·%''', '    and message like ''%정지 ·%'''],
    ['fn_sim_tick()', '''로 내 온도 편차 · 정비 확인 대기'', ''열전대 값 튐 · 보전 점검 대기''', '''로 문 닫힘 신호 없음 · 정비 확인 대기'', ''냉각수 압력 낮음 · 보전 점검 대기''', '로 문 닫힘 신호 없음'],
    ['fn_sim_tick()', '  if random() < 0.007 then' || chr(10) || '    v_eq := ''HT-0''', '  if false then                                           -- 온도 경고는 이제 센서 값으로 만든다 (047)' || chr(10) || '    v_eq := ''HT-0''', '이제 센서 값으로']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '047: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 60); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 6. 가상 센서 ---------------------------------------------------------------------------------
create or replace function fn_sim_sensor_start(p_equipment text, p_kind text) returns text language plpgsql as $$
begin
  if p_kind not in ('주의', '이탈', '튐') then raise exception '종류는 주의 / 이탈 / 튐 중 하나입니다'; end if;
  if not exists (select 1 from sensor_rule where equipment_id = p_equipment) then raise exception '% 은(는) 온도 센서가 없는 설비입니다', p_equipment; end if;
  if fn_sensor_blocked(p_equipment) then raise exception '% 은(는) 이미 온도 이탈을 처리하는 중입니다', p_equipment; end if;
  insert into sim_sensor values (p_equipment, p_kind, date_trunc('minute', now()),
    case p_kind when '튐' then 4 when '주의' then 30 + floor(random() * 20)::int else 45 + floor(random() * 25)::int end,
    (case when random() < 0.7 then 1 else -1 end) * case p_kind when '주의' then 7 + random() else 13 + random() * 4 end)
  on conflict (equipment_id) do update set kind = excluded.kind, start_at = excluded.start_at, minutes = excluded.minutes, peak = excluded.peak;
  return p_equipment || ' · 가상 ' || p_kind || ' 시작';
end $$;

create or replace function fn_sim_sensor() returns void language plpgsql as $$
declare q record; s sim_sensor%rowtype; v_at timestamptz := date_trunc('minute', now()); x numeric; v_dev numeric; v_base numeric; e record;
        v_mt text := case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end; v_qa text := case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end;
begin
  for q in select r.equipment_id, exists (select 1 from process_history p where p.equipment_id = r.equipment_id and p.ended_at is null and p.status = '진행') as busy
           from sensor_rule r join equipment g using (equipment_id) where g.active order by 1 loop
    continue when exists (select 1 from sensor_reading where equipment_id = q.equipment_id and source = '센서' and read_at > now() - interval '1 hour');      -- 진짜 센서가 붙으면 가상은 쉰다
    delete from sim_sensor where equipment_id = q.equipment_id and start_at + minutes * interval '1 minute' < v_at;
    select * into s from sim_sensor where equipment_id = q.equipment_id;
    if s.equipment_id is null and q.busy and not fn_sensor_blocked(q.equipment_id) then
      x := random();
      if x < 0.0004 then perform fn_sim_sensor_start(q.equipment_id, '이탈');
      elsif x < 0.0030 then perform fn_sim_sensor_start(q.equipment_id, '주의');
      elsif x < 0.0045 then perform fn_sim_sensor_start(q.equipment_id, '튐'); end if;
      select * into s from sim_sensor where equipment_id = q.equipment_id;
    end if;
    select dev into v_base from sensor_reading where equipment_id = q.equipment_id and abs(dev) < 3 order by read_at desc limit 1;
    v_dev := 0.6 * coalesce(v_base, 0) + (random() - 0.5) * 2;                                                   -- 평소에는 ±2℃ 안에서 움직인다
    if s.equipment_id is not null then
      x := extract(epoch from v_at - s.start_at) / 60.0 / s.minutes;                                             -- 올라가고 · 머물고 · 내려온다
      v_dev := v_dev + s.peak * case when s.kind = '튐' then 1 when x < 0.2 then x / 0.2 when x < 0.8 then 1 else greatest(0, (1 - x) / 0.2) end;
    end if;
    perform fn_sensor_read(q.equipment_id, round(v_dev, 1), '가상', v_at);
  end loop;
  -- 사람이 할 일: 알람 확인(5분 뒤) → 보전 조치(돌아오고 20분 뒤) → 품질 해제(돌아오고 1시간 뒤)
  for e in select * from sensor_event v where source = '가상' and (fixed_at is null or exists (select 1 from quality_hold h where h.event_id = v.event_id and h.released_at is null)) loop
    update alarm set acked_at = now(), acked_by = v_mt, status = '조치 중' where alarm_id = e.alarm_id and acked_at is null and occurred_at <= now() - interval '5 minutes';
    if e.fixed_at is null and e.recovered_at <= now() - interval '20 minutes' then
      perform fn_sensor_fix(e.event_id, v_mt, (array['히터 접점을 조이고 온도 확인', '열전대를 바꾸고 온도 확인', '냉각 팬을 청소하고 온도 확인'])[1 + e.event_id % 3]);
    end if;
    if e.recovered_at <= now() - interval '60 minutes' and exists (select 1 from quality_hold where event_id = e.event_id and released_at is null) then
      perform fn_sensor_release(e.event_id, v_qa, '표본 두께와 외관을 다시 보고 이상 없음 확인');
    end if;
  end loop;
exception when others then raise warning '가상 센서 실패: %', sqlerrm;
end $$;

-- 7. 조회 --------------------------------------------------------------------------------------
create or replace view v_sensor_status with (security_invoker = true) as
select r.equipment_id, e.name, l.read_at, l.dev, l.source, r.warn_dev, r.limit_dev, r.warn_min, r.limit_min, v.event_id, v.recovered_at,
       (select count(*) from process_history p where p.equipment_id = r.equipment_id and p.ended_at is null and p.started_at > now() - interval '24 hours')::int as lots,
       case when l.read_at is null or l.read_at < now() - interval '15 minutes' then '값 없음' when v.event_id is not null and v.recovered_at is null then '이탈' when v.event_id is not null then '조치 대기'
            when a.alarm_id is not null then '주의' else '정상' end as state
from sensor_rule r join equipment e using (equipment_id)
left join lateral (select read_at, dev, source from sensor_reading x where x.equipment_id = r.equipment_id order by read_at desc limit 1) l on true
left join sensor_event v on v.equipment_id = r.equipment_id and v.fixed_at is null
left join lateral (select alarm_id from alarm x where x.equipment_id = r.equipment_id and x.status <> '해제' and x.message like '%온도 편차 경고' limit 1) a on true;

create or replace view v_sensor_event with (security_invoker = true) as
select v.event_id, v.equipment_id, e.name, v.over_since, v.opened_at, v.peak_dev, v.recovered_at, v.fixed_at, f.name as fixed_by, v.fix_note, v.alarm_id, v.source,
       h.lots, h.cells, h.open_lots, h.released_at, h.released_by, h.release_reason,
       case when v.recovered_at is null then '이탈 중' when v.fixed_at is null and h.open_lots > 0 then '조치 · 판정 대기' when v.fixed_at is null then '조치 대기' when h.open_lots > 0 then '판정 대기' else '완료' end as state,
       case when v.fixed_at is null and v.recovered_at is not null and h.open_lots > 0 then '보전, 품질' when v.fixed_at is null then '보전' when h.open_lots > 0 then '품질' end as next_dept
from sensor_event v join equipment e using (equipment_id) left join worker f on f.worker_id = v.fixed_by
cross join lateral (select count(*)::int as lots, count(*) filter (where q.released_at is null)::int as open_lots, coalesce(sum(q.cells), 0)::int as cells,
                           max(q.released_at) as released_at, max(q.released_by) as released_by, max(q.release_reason) as release_reason
                    from v_quality_hold q where q.event_id = v.event_id) h;

-- 처음 한 번: 화면이 비어 보이지 않게 지난 3일을 채운다 (평소 값 + 그동안의 온도 편차 경고)
insert into sensor_reading(equipment_id, read_at, dev, source)
select r.equipment_id, g, round((sin(extract(epoch from g) / 5200 + ascii(right(r.equipment_id, 1))) * 1.1 + (random() - 0.5) * 1.6
       + case when exists (select 1 from alarm a where a.equipment_id = r.equipment_id and a.message like '%온도 편차 경고' and g between a.occurred_at - interval '10 minutes' and coalesce(a.cleared_at, now()) - interval '5 minutes') then 6.6 else 0 end)::numeric, 1), '가상'
from sensor_rule r, generate_series(date_trunc('hour', now()) - interval '3 days', now() - interval '6 minutes', interval '5 minutes') g
where not exists (select 1 from sensor_reading);

-- 8. 외부(anon)는 읽기만 ------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['sensor_rule', 'sensor_reading', 'sensor_event', 'sim_sensor'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    execute format('grant select on %I to anon', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_sensor_status, v_sensor_event, v_quality_hold, v_work_queue to anon;
notify pgrst, 'reload schema';
