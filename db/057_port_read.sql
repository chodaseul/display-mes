-- 057 설비 배출구: 지그가 나올 때 설비가 지그 바코드를 읽어 작업을 끝낸다. 사람이 종료를 찍지 않으므로 늦게 찍거나 빠뜨리는 일이 없다.
--   설비 작업 끝 → 배출구 리더가 지그 바코드를 읽음 → 이 설비에서 작업 중인 LOT의 지그가 맞는지 확인
--     맞으면   작업 이력 저장(LOT 종료, 입력 방법 = 설비) + AMR에 옮길 정보 전달(지그 · LOT · 셀 · 다음 공정 · 납기)
--     다르면   끝내지 않고 배출구에 세워 둠 → [제조]가 지그를 확인하고 직접 찍음
--     못 읽으면 3번 다시 읽고, 그래도 안 되면 [제조]가 직접 찍음
--   지그에 실려 나오는 공정만: 가공(이때 셀이 앉은 지그가 정해진다) · 열처리 · 외관검사 · 필름포장(빈 지그). 포장검사와 포장·출하는 지그가 없어 전과 같이 사람이 찍는다
--   지금은 가상 설비가 값을 보낸다. 진짜 설비는 fn_port_read / fn_port_fail 을 부르면 된다
--   선행: 001 ~ 056. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists port_read (
  port_id      bigint generated always as identity primary key,
  process_id   bigint not null unique references process_history(id),
  lot_id       text not null references lot(lot_id), process text not null, equipment_id text not null references equipment(equipment_id),
  jig_id       text references carrier(carrier_id),               -- 읽은 (확인된) 지그
  wrong_jig    text,                                              -- 처음에 다르게 읽힌 번호
  status       text not null check (status in ('일치', '못 읽음', '다름', '사람 확인')),
  tries        int not null default 1 check (tries between 1 and 3),
  opened_at    timestamptz not null default now(), done_at timestamptz,
  worker_id    text references worker(worker_id), reason text,
  source       text not null default '가상' check (source in ('설비', '가상')),
  check ((status in ('일치', '사람 확인')) = (done_at is not null)),
  check (status <> '사람 확인' or (worker_id is not null and btrim(coalesce(reason, '')) <> ''))
);
create index if not exists ix_port_open on port_read(equipment_id) where done_at is null;
create index if not exists ix_port_at on port_read(opened_at desc);
create table if not exists amr_call (                                   -- AMR에 보낸 정보 (어느 지그를 어디로)
  call_id    bigint generated always as identity primary key,
  port_id    bigint not null unique references port_read(port_id),
  lot_id     text not null, jig_id text not null, from_equipment text not null, to_process text not null,
  cells      int not null, due_date date, called_at timestamptz not null
);

create or replace function fn_port_process(p_process text) returns boolean language sql immutable as $$ select p_process in ('가공', '열처리', '외관검사', '필름포장') $$;
create or replace function fn_port_open(p_process bigint) returns boolean language sql stable as $$ select exists (select 1 from port_read where process_id = p_process and done_at is null) $$;

-- 2. 지그가 맞는지: 맞으면 작업, 아니면 이유 -----------------------------------------------------------------
create or replace function fn_port_match(p_equipment text, p_jig text, out process_id bigint, out why text) language plpgsql stable as $$
declare p process_history%rowtype; v_status text;
begin
  select status into v_status from carrier where carrier_id = p_jig;
  if v_status is null then why := '등록되지 않은 지그입니다: ' || coalesce(p_jig, ''); return; end if;
  select * into p from process_history where equipment_id = p_equipment and ended_at is null order by started_at limit 1;
  if p.id is null then why := p_equipment || '에서 작업 중인 LOT이 없습니다'; return; end if;
  if p.process = '가공' then                                      -- 가공은 이때 셀이 지그에 앉는다: 세척 · 검사를 마친 빈 지그여야 한다
    process_id := p.id;
    if v_status <> '사용 가능' then why := '쓸 수 없는 지그입니다: ' || p_jig || ' (' || v_status || ')'; end if;
    return;
  end if;
  select x.id into process_id from process_history x join cell c on c.current_lot_id = x.lot_id join slot_history h on h.cell_id = c.cell_id and h.valid_to is null
  where x.equipment_id = p_equipment and x.ended_at is null and h.carrier_id = p_jig limit 1;
  if process_id is null then process_id := p.id; why := '이 설비에 들어간 지그가 아닙니다: ' || p_jig; end if;
end $$;

-- 3. 끝내기 + AMR에 알리기 -----------------------------------------------------------------------------
create or replace function fn_port_finish(p_port bigint, p_src text) returns text language plpgsql as $$
declare r port_read%rowtype; v_old text := current_setting('mes.src', true); v text; v_n int;
begin
  select * into r from port_read where port_id = p_port;
  perform set_config('mes.src', p_src, true); perform set_config('mes.jig', case when r.process = '가공' then r.jig_id else '' end, true);
  v := fn_work_end(r.lot_id);
  perform set_config('mes.src', coalesce(v_old, ''), true); perform set_config('mes.jig', '', true);
  select out_qty into v_n from process_history where id = r.process_id;
  if r.process <> '필름포장' then                                  -- 필름포장은 빈 지그가 나오므로 세척장으로 보낸다
    insert into amr_call(port_id, lot_id, jig_id, from_equipment, to_process, cells, due_date, called_at) values (p_port, r.lot_id, r.jig_id, r.equipment_id, fn_next_process_lot(r.lot_id, r.process), v_n, fn_lot_due(r.lot_id), r.done_at);
  else
    insert into amr_call(port_id, lot_id, jig_id, from_equipment, to_process, cells, due_date, called_at) values (p_port, r.lot_id, r.jig_id, r.equipment_id, '지그 세척', 0, null, r.done_at);
  end if;
  return v;
end $$;
create or replace function fn_port_read(p_equipment text, p_jig text, p_source text default '설비') returns text language plpgsql as $$
declare m record; p process_history%rowtype; v_id bigint; v text; v_at timestamptz := fn_done_at();
begin
  p_jig := upper(btrim(coalesce(p_jig, '')));
  select * into m from fn_port_match(p_equipment, p_jig);
  if m.process_id is null then raise exception '%', m.why; end if;
  select * into p from process_history where id = m.process_id for update;
  if not fn_port_process(p.process) then raise exception '% 공정은 지그가 나오지 않습니다 · LOT 바코드를 찍으세요', p.process; end if;
  if fn_shard_blocked(p_equipment) then raise exception '인터락: % 파편을 치우기 전에는 지그를 내보낼 수 없습니다', p_equipment; end if;
  if m.why is null and p.status = 'HOLD' then raise exception '작업 HOLD 중인 LOT입니다: %', p.lot_id; end if;
  if m.why is not null then
    insert into port_read(process_id, lot_id, process, equipment_id, wrong_jig, status, opened_at, source) values (p.id, p.lot_id, p.process, p_equipment, p_jig, '다름', v_at, p_source)
    on conflict (process_id) do update set wrong_jig = excluded.wrong_jig, status = '다름' where port_read.done_at is null;
    return '⚠ 내보내지 않음 · ' || m.why || ' · [AMR · 설비 출입구]에서 [제조]가 지그를 확인하세요';
  end if;
  insert into port_read(process_id, lot_id, process, equipment_id, jig_id, status, opened_at, done_at, source) values (p.id, p.lot_id, p.process, p_equipment, p_jig, '일치', v_at, v_at, p_source)
  on conflict (process_id) do update set jig_id = excluded.jig_id, status = '일치', done_at = excluded.done_at where port_read.done_at is null returning port_id into v_id;
  if v_id is null then return '이미 읽은 지그입니다'; end if;
  v := fn_port_finish(v_id, '설비');
  return '■ ' || p_jig || ' 확인 · ' || p.lot_id || ' · ' || v || ' · AMR에 알림';
end $$;
create or replace function fn_port_fail(p_equipment text, p_source text default '설비') returns text language plpgsql as $$         -- 못 읽음: 3번까지 다시
declare p process_history%rowtype; n int;
begin
  select x.* into p from process_history x where x.equipment_id = p_equipment and x.ended_at is null and not exists (select 1 from port_read r where r.process_id = x.id and r.tries >= 3) order by x.started_at, x.lot_id limit 1;
  if p.id is null then raise exception '%에서 작업 중인 LOT이 없습니다', p_equipment; end if;
  if not fn_port_process(p.process) then raise exception '% 공정은 지그가 나오지 않습니다', p.process; end if;
  insert into port_read(process_id, lot_id, process, equipment_id, status, opened_at, source) values (p.id, p.lot_id, p.process, p_equipment, '못 읽음', fn_done_at(), p_source)
  on conflict (process_id) do update set tries = port_read.tries + 1 where port_read.done_at is null and port_read.tries < 3 returning tries into n;
  return case when n >= 3 then '⚠ 3번 못 읽음 · [제조]가 직접 찍으세요' else n || '번째 못 읽음 · 다시 읽는 중' end;
end $$;
create or replace function fn_port_hand(p_port bigint, p_worker text, p_jig text, p_reason text) returns text language plpgsql as $$      -- 사람이 지그를 보고 직접 찍음 [제조]
declare r port_read%rowtype; m record;
begin
  select * into r from port_read where port_id = p_port for update;
  if r.port_id is null then raise exception '배출구 기록 %이(가) 없습니다', p_port; end if;
  if r.done_at is not null then raise exception '이미 내보낸 지그입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '확인한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조'], '배출구 지그 확인');
  if coalesce(btrim(p_reason), '') = '' then raise exception '왜 못 읽었는지 적으세요'; end if;
  if fn_shard_blocked(r.equipment_id) then raise exception '인터락: % 파편을 먼저 치우세요', r.equipment_id; end if;
  select * into m from fn_port_match(r.equipment_id, upper(btrim(coalesce(p_jig, ''))));
  if m.why is not null then raise exception '% · 배출구에 있는 지그를 다시 확인하세요', m.why; end if;
  if m.process_id is distinct from r.process_id then raise exception '다른 LOT의 지그입니다: %', upper(btrim(p_jig)); end if;
  update port_read set status = '사람 확인', jig_id = upper(btrim(p_jig)), done_at = now(), worker_id = p_worker, reason = btrim(p_reason) where port_id = p_port;
  perform set_config('mes.worker', p_worker, true);
  return r.lot_id || ' · ' || fn_port_finish(p_port, '스캔') || ' · AMR에 알림';
end $$;

-- 4. 가상 설비 -------------------------------------------------------------------------------------
create or replace function fn_sim_jig(p_process bigint) returns text language sql stable as $$      -- 지금 배출구에 있는 진짜 지그
  select case when p.process = '가공' then (select carrier_id from carrier where status = '사용 가능' order by use_count, carrier_id limit 1)
              else (select h.carrier_id from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null where c.current_lot_id = p.lot_id limit 1) end
  from process_history p where p.id = p_process
$$;
create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
declare p process_history%rowtype; v_jig text; u numeric;
begin
  perform fn_virtual_inspector(p_lot);
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if fn_reject_open(p.id) > 0 or fn_shard_blocked(p.equipment_id) or fn_recheck_open(p.id) > 0 or fn_port_open(p.id) then return; end if;      -- 배출 확인 · 파편 치우기 · 옆 셀 확인 · 배출구 지그 확인이 남았으면 기다린다
  v_jig := case when fn_port_process(p.process) then fn_sim_jig(p.id) end;
  if v_jig is null then perform fn_work_end(p_lot); return; end if;                           -- 지그가 없는 공정 · 예전 LOT은 사람이 찍는다
  if p.process = '열처리' and (select count(distinct h.carrier_id) from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null where c.current_lot_id = p_lot) > 1 then perform fn_work_end(p_lot); return; end if;
  u := fn_cell_u(p_lot || p_process || ':PORT');
  if u < 0.008 then perform fn_port_fail_lot(p.id); return; end if;                            -- 바코드가 긁히거나 가려져 못 읽음
  if u < 0.011 and p.process <> '가공' then perform fn_port_wrong(p.id, (select carrier_id from carrier where carrier_id > v_jig order by carrier_id limit 1)); if fn_port_open(p.id) then return; end if; end if;
  perform fn_port_read(p.equipment_id, v_jig, '가상');
end $$;
create or replace function fn_port_fail_lot(p_process bigint) returns void language sql as $$
  insert into port_read(process_id, lot_id, process, equipment_id, status, tries, opened_at, source) select id, lot_id, process, equipment_id, '못 읽음', 3, fn_done_at(), '가상' from process_history where id = p_process on conflict do nothing
$$;
create or replace function fn_port_wrong(p_process bigint, p_jig text) returns void language sql as $$         -- 옆 배출구의 지그를 읽음
  insert into port_read(process_id, lot_id, process, equipment_id, wrong_jig, status, opened_at, source) select id, lot_id, process, equipment_id, p_jig, '다름', fn_done_at(), '가상' from process_history where id = p_process and p_jig is not null on conflict do nothing
$$;
create or replace function fn_sim_port() returns void language plpgsql as $$                       -- 가상 공장: 6분쯤 뒤 제조가 직접 찍는다
declare r record;
begin
  for r in select * from port_read where done_at is null and source = '가상' and opened_at < now() - interval '6 minutes' order by port_id loop
    begin perform fn_port_hand(r.port_id, case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end, fn_sim_jig(r.process_id), case r.status when '다름' then '옆 자리 지그가 읽힘 · 번호를 보고 다시 찍음' else '바코드가 긁혀 있어 닦고 다시 찍음' end);
    exception when others then raise warning '가상 배출구 확인 실패 %: %', r.port_id, sqlerrm; end;
  end loop;
end $$;
create or replace function fn_sim_late(p_lot text, p_process text) returns boolean language sql immutable as $$      -- 종료를 늦게 찍는 일은 사람이 찍는 공정에서만
  select p_process in ('포장검사', '포장·출하') and abs(hashtext(p_lot || p_process || ':late')) % 1000 < 12
$$;

-- 5. 있던 함수에 끼워 넣기 -----------------------------------------------------------------------------
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_load_cells(text)', '  if coalesce(array_length(v_carriers, 1), 0) < v_need then', '  if nullif(current_setting(''mes.jig'', true), '''') is not null and v_need = 1 then v_carriers := array[current_setting(''mes.jig'', true)]; end if;      -- 배출구가 읽은 지그' || chr(10) || '  if coalesce(array_length(v_carriers, 1), 0) < v_need then', 'mes.jig'],
    ['fn_work_end(text,jsonb,text)', '  if fn_recheck_open(v_id) > 0 then', '  if fn_port_open(v_id) then raise exception ''인터락: 배출구에서 지그를 확인하지 못한 LOT · [AMR · 설비 출입구]에서 [제조]가 확인하면 종료됩니다''; end if;' || chr(10) || '  if fn_recheck_open(v_id) > 0 then', 'fn_port_open'],
    ['fn_scan(text,text,text)', '    if fn_recheck_open(p.id) > 0 then', '    if fn_port_open(p.id) then' || chr(10) || '      perform set_config(''mes.src'', '''', true); perform set_config(''mes.worker'', '''', true);' || chr(10)
      || '      return ''⚠ 아직 끝나지 않음 · '' || l.lot_id || '' · 배출구에서 지그를 확인하지 못함 · [AMR · 설비 출입구]에서 지그 번호를 찍으면 끝납니다'';' || chr(10) || '    end if;' || chr(10) || '    if fn_recheck_open(p.id) > 0 then', 'fn_port_open'],
    ['fn_sim_flow()', '(select max(checked_at) from recheck_cell where process_id = v_id))', '(select max(checked_at) from recheck_cell where process_id = v_id), (select done_at from port_read where process_id = v_id))', 'port_read'],
    ['fn_sim_tick()', '  perform fn_sim_pad(); ', '  perform fn_sim_port();                                  -- 배출구가 못 읽은 지그' || chr(10) || '  perform fn_sim_pad(); ', 'fn_sim_port'],
    ['fn_stopped_min(bigint)', 'where r.status in (''실패'', ''오배출'', ''사람 처리''))', 'where r.status in (''실패'', ''오배출'', ''사람 처리'')' || chr(10) || '    union all select r.opened_at, coalesce(r.done_at, now()) from p join port_read r on r.process_id = p.id)', 'port_read']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '057: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
  src := pg_get_viewdef('v_work_time'::regclass);                  -- 시간 초과 원인에 "배출구 확인"을 더한다
  if position('fn_port_open' in src) = 0 then
    if position('WHEN fn_shard_blocked(equipment_id) THEN ''파편 치우기''::text' in src) = 0 then raise exception '057: v_work_time 에서 고칠 자리를 찾지 못했습니다'; end if;
    src := replace(src, 'WHEN fn_shard_blocked(equipment_id) THEN ''파편 치우기''::text', 'WHEN fn_shard_blocked(equipment_id) THEN ''파편 치우기''::text WHEN fn_port_open(process_id) THEN ''배출구 지그 확인''::text');
    src := replace(src, 'WHEN fn_shard_blocked(equipment_id) THEN ''제조''::text', 'WHEN fn_shard_blocked(equipment_id) THEN ''제조''::text WHEN fn_port_open(process_id) THEN ''제조''::text');
    execute 'create or replace view v_work_time with (security_invoker = true) as ' || src;
  end if;
end $$;

-- 6. 조회 -------------------------------------------------------------------------------------
create or replace view v_port with (security_invoker = true) as
select r.port_id, r.process_id, r.lot_id, r.process, r.equipment_id, e.name as equipment_name, r.jig_id, r.wrong_jig, r.status, r.tries, r.opened_at, r.done_at, w.name as worker_name, r.reason, r.source,
       a.to_process, a.cells, a.due_date, a.called_at, round(extract(epoch from coalesce(r.done_at, now()) - r.opened_at) / 60)::int as wait_min
from port_read r join equipment e using (equipment_id) left join worker w on w.worker_id = r.worker_id left join amr_call a using (port_id);
create or replace view v_end_way with (security_invoker = true) as            -- 종료를 누가 찍었나 (최근 7일)
select process, count(*)::int as ends, count(*) filter (where src = '설비')::int as machine, count(*) filter (where src = '스캔')::int as scan, count(*) filter (where src = '손 입력')::int as hand
from entry_log where action = '종료' and at > now() - interval '7 days' group by process;

-- 7. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table port_read enable row level security;
alter table amr_call enable row level security;
revoke insert, update, delete, truncate on port_read, amr_call from anon, authenticated;
do $$ declare t text; begin
  foreach t in array array['port_read', 'amr_call'] loop
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
  end loop;
end $$;
grant select on port_read, amr_call, v_port, v_end_way, v_work_time to anon;
notify pgrst, 'reload schema';
