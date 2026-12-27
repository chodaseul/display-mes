-- 051 로봇이 놓친 셀: 셀이 얇아서 집다가 떨어뜨리거나 흡착이 안 돼 날아간 것을 그 순간에 기록한다.
--   로봇의 진공 센서가 안다: 집을 때 진공이 안 잡힘 = 흡착 실패 / 옮기다가 진공이 풀림 = 떨어뜨림
--   → 어느 자리(지그 행 · 열) 또는 어느 QR인지 알고 있으므로 전산에서 바로 뺀다. LOT은 멈추지 않는다
--   로봇도 모르고 지나간 것은 다음 공정에서 실물을 셀 때(050) 걸려서 HOLD 된다
--   같은 로봇이 8시간 안에 3번 놓치면 [보전]에 흡착 패드 점검 알람 → 패드를 바꾸면 횟수를 0부터 다시 센다
--   몇 번 집었을 때부터 많이 놓치는지 모아서 패드 교체 시점을 정한다
--   지금은 가상 로봇이다. 진짜 로봇은 fn_robot_miss 로 보내면 된다.
--   선행: 001 ~ 050. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

insert into defect_code(defect_code, name, process, severity) values ('RBT', '로봇이 놓침', null, '중') on conflict do nothing;

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists robot_pad (                       -- 설비마다 지금 쓰는 흡착 패드
  equipment_id text primary key references equipment(equipment_id),
  picks        int not null default 0,                       -- 이 패드로 집은 횟수
  changed_at   timestamptz not null default now()
);
insert into robot_pad(equipment_id, picks, changed_at)
select equipment_id, 2000 + abs(hashtext(equipment_id)) % 6000, now() - interval '1 day' from equipment where process in ('외관검사', '필름포장', '포장검사', '포장·출하') on conflict do nothing;
create table if not exists robot_run (                       -- 작업 1건에서 몇 번 집고 몇 번 놓쳤나
  process_id   bigint primary key references process_history(id),
  equipment_id text not null references equipment(equipment_id),
  picks int not null, missed int not null, pad_picks int not null,      -- pad_picks = 그때까지 이 패드로 집은 횟수
  at timestamptz not null default now()
);
create table if not exists robot_miss (                      -- 놓친 셀 1개
  miss_id      bigint generated always as identity primary key,
  process_id   bigint not null references process_history(id),
  lot_id       text not null references lot(lot_id),
  equipment_id text not null references equipment(equipment_id),
  process      text not null,
  cell_id      text not null references cell(cell_id),
  spot         text not null,                                -- 지그 자리 또는 QR
  cause        text not null check (cause in ('떨어뜨림', '흡착 실패')),
  at           timestamptz not null default now(),
  source       text not null default '로봇' check (source in ('로봇', '가상')),
  unique (process_id, cell_id)
);
create index if not exists ix_robot_miss_at on robot_miss(equipment_id, at desc);
create table if not exists robot_pad_log (                   -- 패드 교체 기록
  id bigint generated always as identity primary key, equipment_id text not null references equipment(equipment_id),
  picks int not null, missed int not null, worker_id text not null references worker(worker_id), note text not null check (btrim(note) <> ''), at timestamptz not null default now()
);

-- 2. 로봇이 놓쳤다고 알림 → 그 셀을 전산에서 바로 뺀다 ---------------------------------------------------------
create or replace function fn_robot_miss(p_equipment text, p_cause text, p_jig text default null, p_row int default null, p_col int default null, p_qr text default null, p_source text default '로봇') returns text language plpgsql as $$
declare c cell%rowtype; p process_history%rowtype; v_spot text; v_n int; v_since timestamptz;
begin
  if p_cause not in ('떨어뜨림', '흡착 실패') then raise exception '원인은 떨어뜨림 / 흡착 실패 중 하나입니다: %', p_cause; end if;
  if nullif(btrim(p_qr), '') is not null then
    v_spot := btrim(p_qr); select * into c from cell where current_qr = btrim(p_qr);
  else
    v_spot := format('%s %s-%s', p_jig, p_row, p_col);
    select x.* into c from slot_history h join cell x on x.cell_id = h.cell_id where h.carrier_id = p_jig and h.row_no = p_row and h.col_no = p_col and h.valid_to is null;
  end if;
  if c.cell_id is null then raise exception '%에 셀이 없습니다', v_spot; end if;
  select * into p from process_history where lot_id = c.current_lot_id and equipment_id = p_equipment and ended_at is null;
  if p.id is null then raise exception '%에서 지금 작업 중인 LOT의 셀이 아닙니다: %', p_equipment, v_spot; end if;
  if exists (select 1 from robot_miss where process_id = p.id and cell_id = c.cell_id) then return '이미 기록한 셀입니다'; end if;
  if c.status not in ('정상', '리워크') then raise exception '이미 빠진 셀입니다: % (%)', v_spot, c.status; end if;
  insert into robot_miss(process_id, lot_id, equipment_id, process, cell_id, spot, cause, at, source) values (p.id, p.lot_id, p_equipment, p.process, c.cell_id, v_spot, p_cause, fn_done_at(), p_source);
  update cell set status = '폐기' where cell_id = c.cell_id;
  insert into inspection(cell_id, process, result, defect_code, carrier_id, row_no, col_no, qr_code) values (c.cell_id, p.process, '불량', 'RBT', p_jig, p_row, p_col, nullif(btrim(p_qr), ''));

  select changed_at into v_since from robot_pad where equipment_id = p_equipment;
  select count(*) into v_n from robot_miss where equipment_id = p_equipment and at > greatest(coalesce(v_since, '-infinity'), now() - interval '8 hours');
  if v_n >= 3 and not exists (select 1 from alarm where equipment_id = p_equipment and status <> '해제' and message like '%흡착 패드 점검%') then
    insert into alarm(grade, source_module, equipment_id, message, status, occurred_at, call_off)
    select '중', '설비 보전', equipment_id, name || ' 흡착 패드 점검 · 8시간 안에 셀을 ' || v_n || '번 놓침', '발생', now(), p_source = '가상' from equipment where equipment_id = p_equipment;
  end if;
  return format('%s · %s · 전산에서 뺌', v_spot, p_cause);
end $$;

-- 3. 패드 교체 [보전] -----------------------------------------------------------------------------
create or replace function fn_pad_change(p_equipment text, p_worker text, p_note text) returns text language plpgsql as $$
declare d robot_pad%rowtype; v_n int;
begin
  select * into d from robot_pad where equipment_id = p_equipment for update;
  if d.equipment_id is null then raise exception '% 은(는) 흡착 패드가 있는 설비가 아닙니다', p_equipment; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '교체한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], '흡착 패드 교체');
  if coalesce(btrim(p_note), '') = '' then raise exception '교체 내용을 입력하세요'; end if;
  select count(*) into v_n from robot_miss where equipment_id = p_equipment and at > d.changed_at;
  insert into robot_pad_log(equipment_id, picks, missed, worker_id, note) values (p_equipment, d.picks, v_n, p_worker, btrim(p_note));
  update robot_pad set picks = 0, changed_at = now() where equipment_id = p_equipment;
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, p_worker) where equipment_id = p_equipment and status <> '해제' and message like '%흡착 패드 점검%';
  return format('%s · 패드 교체 (%s번 집는 동안 %s번 놓침)', p_equipment, d.picks, v_n);
end $$;

-- 4. 가상 로봇: 새 패드는 거의 안 놓치고, 많이 집을수록 놓친다 ------------------------------------------------------
create or replace function fn_virtual_robot(p_process bigint) returns int language plpgsql as $$
declare p process_history%rowtype; r record; d robot_pad%rowtype; v_p numeric; v_picks int; n int := 0; u numeric;
begin
  select * into p from process_history where id = p_process;
  if p.id is null or p.process not in ('외관검사', '필름포장', '포장검사', '포장·출하') or exists (select 1 from robot_run where process_id = p.id) then return 0; end if;
  select * into d from robot_pad where equipment_id = p.equipment_id for update;
  if d.equipment_id is null then return 0; end if;
  v_p := 0.00006 + 0.0013 * least(1.5, d.picks / 14000.0) ^ 3;
  select count(*) into v_picks from cell where current_lot_id = p.lot_id and status in ('정상', '리워크');
  for r in select c.cell_id, c.current_qr, h.carrier_id, h.row_no, h.col_no from cell c left join slot_history h on h.cell_id = c.cell_id and h.valid_to is null
           where c.current_lot_id = p.lot_id and c.status in ('정상', '리워크') and fn_cell_u(c.cell_id || ':G' || p.id) < v_p loop
    u := fn_cell_u(r.cell_id || ':H' || p.id);
    if r.carrier_id is not null and p.process in ('외관검사', '필름포장') then perform fn_robot_miss(p.equipment_id, case when u < 0.55 then '떨어뜨림' else '흡착 실패' end, r.carrier_id, r.row_no, r.col_no, null, '가상');
    elsif r.current_qr is not null then perform fn_robot_miss(p.equipment_id, case when u < 0.55 then '떨어뜨림' else '흡착 실패' end, null, null, null, r.current_qr, '가상');
    else continue; end if;
    n := n + 1;
  end loop;
  insert into robot_run(process_id, equipment_id, picks, missed, pad_picks, at) values (p.id, p.equipment_id, v_picks, n, d.picks, fn_done_at());
  update robot_pad set picks = picks + v_picks where equipment_id = p.equipment_id;
  return n;
end $$;
create or replace function fn_sim_pad() returns void language plpgsql as $$                      -- 알람 40분 뒤 보전이 패드를 바꾼다
declare a record;
begin
  for a in select * from alarm where status <> '해제' and call_off and message like '%흡착 패드 점검%' and occurred_at < now() - interval '40 minutes' loop
    perform fn_pad_change(a.equipment_id, case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end, '패드 끝이 닳아 새것으로 교체 · 진공 확인');
  end loop;
exception when others then raise warning '가상 패드 교체 실패: %', sqlerrm;
end $$;

do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_virtual_inspector(text)', '  if p.id is null or p.process not in (''열처리''', '  perform fn_virtual_robot(p.id);                                  -- 로봇이 놓친 셀부터 뺀다' || chr(10) || '  if p.id is null or p.process not in (''열처리''', 'fn_virtual_robot'],
    ['fn_sim_tick()', '  perform fn_sim_count(); ', '  perform fn_sim_pad();                                   -- 흡착 패드 교체' || chr(10) || '  perform fn_sim_count(); ', 'fn_sim_pad']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '051: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 5. 정합성: 로봇이 알린 셀은 배출함에 들어가지 않으므로 빼고 비교한다 -------------------------------------------------
do $$ declare src text; begin
  src := pg_get_viewdef('v_match_bad'::regclass, true);
  if position('robot_miss' in src) = 0 then
    if position('k.process_id = p.id AND k.recheck = ''없음''::text AND k.closed_at IS NOT NULL) s ON true' in src) = 0 or position('COALESCE(s.n, 0)' in src) = 0 then raise exception '051: v_match_bad 에서 고칠 자리를 찾지 못했습니다'; end if;
    src := replace(src, 'k.process_id = p.id AND k.recheck = ''없음''::text AND k.closed_at IS NOT NULL) s ON true',
                        'k.process_id = p.id AND k.recheck = ''없음''::text AND k.closed_at IS NOT NULL) s ON true LEFT JOIN LATERAL (SELECT count(*)::integer AS n FROM robot_miss b WHERE b.process_id = p.id) t ON true');
    src := replace(src, 'COALESCE(s.n, 0)', '(COALESCE(s.n, 0) + COALESCE(t.n, 0))');
    execute 'create or replace view v_match_bad with (security_invoker = true) as ' || src;
  end if;
end $$;

-- 6. 조회 -------------------------------------------------------------------------------------
create or replace view v_robot with (security_invoker = true) as
select d.equipment_id, e.name, e.process, d.picks, d.changed_at, coalesce(m.pad, 0) as pad_missed, coalesce(m.week, 0) as missed_7d, coalesce(m.dropped, 0) as dropped_7d, coalesce(m.vacuum, 0) as vacuum_7d, coalesce(m.today, 0) as missed_8h,
       coalesce(q.picks, 0) as picks_7d, round(10000.0 * coalesce(m.week, 0) / nullif(q.picks, 0), 1) as per_10k,
       exists (select 1 from alarm a where a.equipment_id = d.equipment_id and a.status <> '해제' and a.message like '%흡착 패드 점검%') as need_pad
from robot_pad d join equipment e using (equipment_id)
left join lateral (select count(*) filter (where at > d.changed_at)::int as pad, count(*) filter (where at > now() - interval '7 days')::int as week, count(*) filter (where at > now() - interval '7 days' and cause = '떨어뜨림')::int as dropped,
                          count(*) filter (where at > now() - interval '7 days' and cause = '흡착 실패')::int as vacuum, count(*) filter (where at > greatest(d.changed_at, now() - interval '8 hours'))::int as today
                   from robot_miss x where x.equipment_id = d.equipment_id) m on true
left join lateral (select sum(picks)::int as picks from robot_run x where x.equipment_id = d.equipment_id and x.at > now() - interval '7 days') q on true
where e.active;
create or replace view v_robot_wear with (security_invoker = true) as                               -- 패드로 몇 번 집었을 때 얼마나 놓치나
select (pad_picks / 3000) * 3000 as from_picks, sum(picks)::int as picks, sum(missed)::int as missed, round(10000.0 * sum(missed) / nullif(sum(picks), 0), 1) as per_10k from robot_run group by 1;
create or replace view v_robot_miss with (security_invoker = true) as
select m.miss_id, m.at, m.equipment_id, e.name as equipment_name, m.process, m.lot_id, m.cell_id, m.spot, m.cause, m.source from robot_miss m join equipment e using (equipment_id);

-- 수량이 달랐던 LOT: 없어진 셀을 마지막으로 본 곳 → 어디서 찾아야 하는지
create or replace view v_count with (security_invoker = true) as
select c.count_id, c.lot_id, c.equipment_id, c.process, c.method, c.expected, c.counted, c.missing, c.extra, c.result, c.at, c.source, c.recheck, w.name as recheck_by, c.recheck_at, c.recheck_note, c.closed_at,
       q.released_by, q.release_reason, case when c.result = '일치' then '일치' when c.closed_at is not null then '완료' when c.recheck is null then '다시 세기 대기' else '품질 확인 대기' end as state,
       case when c.result = '일치' or c.closed_at is not null then null when c.recheck is null then '제조' else '품질' end as next_dept,
       case when cardinality(c.missing) = 0 then null else coalesce(b.process || '(' || b.equipment_id || ')에 들어갈 때 있었음', '이 LOT을 처음 셈 · 가공과 열처리부터 확인') end as last_seen
from count_log c left join worker w on w.worker_id = c.recheck_by left join v_quality_hold q on q.count_id = c.count_id
left join lateral (select process, equipment_id from count_log x where x.lot_id = c.lot_id and x.count_id < c.count_id order by x.count_id desc limit 1) b on c.result = '다름';

-- 7. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['robot_pad', 'robot_run', 'robot_miss', 'robot_pad_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    execute format('grant select on %I to anon', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
  end loop;
end $$;
grant select on v_robot, v_robot_wear, v_robot_miss, v_count, v_match_bad to anon;
notify pgrst, 'reload schema';
