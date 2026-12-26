-- =====================================================================
-- Display MES · 037 · 작업자는 찍기만, 숫자는 시스템이
--   ① LOT 바코드를 찍으면 시작 / 종료를 알아서 판단한다 (fn_scan)
--   ② 불량은 검사기가 셀별로 보낸다: 외관검사 = 지그 좌석, 포장검사 = QR, 열처리 파손 = 지그 좌석
--      개수만 받아 무작위로 셀을 고르던 방식(fn_mark_defects)은 없앤다
--   ③ 손 입력은 사유가 있어야만 들어간다 · 손 입력 비율(%)을 센다
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

-- 1. 입력 기록: 어떻게 들어왔나 (스캔 / 설비 / 손 입력) --------------------------------------------
create table if not exists entry_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  lot_id text references lot(lot_id), process text, action text not null check (action in ('시작', '종료', '불량')),
  src text not null check (src in ('스캔', '설비', '손 입력')),
  worker_id text references worker(worker_id), reason text, qty int,
  constraint hand_needs_reason check (src <> '손 입력' or coalesce(btrim(reason), '') <> '')
);
create index if not exists ix_entry_log_at on entry_log(at);

create or replace function fn_entry(p_lot text, p_process text, p_action text, p_worker text, p_qty int default null) returns void language plpgsql as $$
declare v_src text := coalesce(nullif(current_setting('mes.src', true), ''), '손 입력'); v_reason text := nullif(btrim(current_setting('mes.reason', true)), '');
begin
  if v_src = '손 입력' and v_reason is null then raise exception '손 입력은 사유가 있어야 합니다 · 바코드를 찍거나 사유를 적으세요'; end if;
  insert into entry_log(lot_id, process, action, src, worker_id, reason, qty) values (p_lot, p_process, p_action, v_src, p_worker, v_reason, p_qty);
end $$;

create or replace view v_entry_ratio with (security_invoker = true) as          -- 최근 7일 손 입력 비율
select coalesce(process, '전체') as process, count(*)::int as entries, count(*) filter (where src = '손 입력')::int as hand,
       round(100.0 * count(*) filter (where src = '손 입력') / nullif(count(*), 0), 1) as hand_pct
from entry_log where at > now() - interval '7 days' group by rollup(process);

-- 2. 불량을 셀별로 받는다 -------------------------------------------------------------
alter table inspection add column if not exists carrier_id text;                -- 검사기가 보낸 위치
alter table inspection add column if not exists row_no smallint;
alter table inspection add column if not exists col_no smallint;
alter table inspection add column if not exists qr_code text;
create table if not exists insp_run (                                           -- 검사기 결과 수신 (작업 1건에 1번)
  process_id bigint primary key references process_history(id), lot_id text not null, process text not null,
  cells int not null, defects int not null, sent_at timestamptz not null default now()
);

create or replace function fn_defect_report(p_lot text, p_items jsonb, p_src text default '설비', p_worker text default null, p_reason text default null) returns text language plpgsql as $$
declare p process_history%rowtype; it record; c cell%rowtype; s record; v_ok int := 0; v_dup int := 0; v_where text;
begin
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if p.id is null then raise exception 'LOT %은(는) 작업 중이 아닙니다 · 작업을 시작한 뒤 불량을 받습니다', p_lot; end if;
  if p.process not in ('열처리', '외관검사', '포장검사') then raise exception '% 공정에서는 불량을 받지 않습니다', p.process; end if;
  if p_src not in ('설비', '손 입력') then raise exception '입력 방법이 잘못됐습니다: %', p_src; end if;
  -- 파손은 뒤 좌석부터 처리한다 (앞에서부터 빼면 좌석이 당겨져 다음 좌표가 어긋난다)
  for it in select x ->> 'jig' as jig, (x ->> 'row')::int as r, (x ->> 'col')::int as k, btrim(x ->> 'qr') as qr, x ->> 'code' as code
            from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x order by 1, 2 desc, 3 desc loop
    if not exists (select 1 from defect_rule where process = p.process and defect_code = it.code) then
      raise exception '% 공정의 불량 코드가 아닙니다: %', p.process, it.code;
    end if;
    c := null;
    if nullif(it.qr, '') is not null then
      v_where := 'QR ' || it.qr;
      select x.* into c from qr_history h join cell x on x.cell_id = h.cell_id where h.qr_code = it.qr;
    else
      v_where := format('지그 %s 좌석 %s-%s', it.jig, it.r, it.k);
      select x.* into c from slot_history h join cell x on x.cell_id = h.cell_id
      where h.carrier_id = it.jig and h.row_no = it.r and h.col_no = it.k and h.valid_to is null;
    end if;
    if c.cell_id is null then raise exception '%에 셀이 없습니다', v_where; end if;
    if c.current_lot_id is distinct from p_lot then raise exception '%의 셀은 이 LOT(%)이 아닙니다 · 현재 LOT %', v_where, p_lot, c.current_lot_id; end if;
    if c.status not in ('정상', '리워크') then v_dup := v_dup + 1; continue; end if;                    -- 같은 셀을 또 보내면 무시
    if p.process = '열처리' then
      perform fn_break(it.jig, it.r, it.k, p.equipment_id);
    elsif p.process = '포장검사' then
      perform fn_rework_or_scrap(c.cell_id, it.code);
      update inspection set qr_code = it.qr where id = (select max(id) from inspection where cell_id = c.cell_id);
    else
      update cell set status = case when fn_disposition(p.process, it.code) = '폐기' then '폐기' else '불량' end where cell_id = c.cell_id;
      insert into inspection(cell_id, process, result, defect_code, carrier_id, row_no, col_no) values (c.cell_id, p.process, '불량', it.code, it.jig, it.r, it.k);
    end if;
    v_ok := v_ok + 1;
  end loop;
  insert into entry_log(lot_id, process, action, src, worker_id, reason, qty) values (p_lot, p.process, '불량', p_src, p_worker, nullif(btrim(p_reason), ''), v_ok);
  return format('%s · 불량 %s셀 반영%s', p.process, v_ok, case when v_dup > 0 then ' · 이미 판정된 ' || v_dup || '셀은 건너뜀' else '' end);
exception when check_violation then
  raise exception '손 입력은 사유가 있어야 합니다 · 바코드를 찍거나 사유를 적으세요';
end $$;

-- 3. 가상 검사기: 셀마다 정해진 값으로 판정 (같은 셀을 다시 재도 같은 결과) ---------------------------------
create or replace function fn_cell_u(p_key text) returns numeric language sql immutable as $$          -- 셀 고유값 0~1
  select (hashtextextended(p_key, 7) & 9007199254740991)::numeric / 9007199254740992
$$;
create or replace function fn_virtual_inspector(p_lot text) returns int language plpgsql as $$
declare p process_history%rowtype; v_items jsonb; v_p numeric; v_dot numeric; v_film numeric; v_n int;
begin
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if p.id is null or p.process not in ('열처리', '외관검사', '포장검사') or exists (select 1 from insp_run where process_id = p.id) then return 0; end if;
  if p.process = '열처리' then                    -- 설비가 파손 좌표를 보낸다 · 150회 넘은 지그에서 많다
    select jsonb_agg(jsonb_build_object('jig', h.carrier_id, 'row', h.row_no, 'col', h.col_no, 'code', 'BRK')) into v_items
    from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null join carrier r on r.carrier_id = h.carrier_id
    where c.current_lot_id = p_lot and c.status = '정상' and fn_cell_u(c.cell_id || ':H') < case when r.use_count >= 150 then 0.012 else 0.0015 end;
  elsif p.process = '외관검사' then               -- 1.0% (2호기 3순차 +3.2%) · 이물은 청소가 밀리면 늘어난다
    select 0.010 + case when equipment_id = 'HT-02' and seq = 3 then 0.032 else 0 end into v_p from heat_run where lot_id = p_lot;
    v_p := coalesce(v_p, 0.010); v_dot := fn_sim_dot_factor(p_lot);
    select jsonb_agg(jsonb_build_object('jig', x.carrier_id, 'row', x.row_no, 'col', x.col_no,
                                        'code', case when x.u < 0.45 * v_p then 'SCR' when x.u < 0.60 * v_p then 'CHP' else 'DOT' end)) into v_items
    from (select h.carrier_id, h.row_no, h.col_no, fn_cell_u(c.cell_id || ':V') as u
          from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null where c.current_lot_id = p_lot and c.status = '정상') x
    where x.u < (0.60 + 0.40 * v_dot) * v_p;
  else                                             -- 포장검사: QR 을 읽는다 · 습도가 높으면 늘어난다
    v_film := 0.006 * fn_sim_film_factor();
    select jsonb_agg(jsonb_build_object('qr', x.current_qr, 'code', (array['FBB','FLF','FWR','STN','FLM','DOT'])[1 + floor(fn_cell_u(x.k || ':C') * 6)::int])) into v_items
    from (select c.current_qr, c.cell_id || ':P' || (select count(*) from rework w where w.cell_id = c.cell_id) as k
          from cell c where c.current_lot_id = p_lot and c.status = '정상' and c.current_qr is not null) x
    where fn_cell_u(x.k) < v_film;
  end if;
  v_n := coalesce(jsonb_array_length(v_items), 0);
  perform fn_defect_report(p_lot, v_items, '설비');
  insert into insp_run(process_id, lot_id, process, cells, defects) values (p.id, p_lot, p.process, p.in_qty, v_n);
  return v_n;
end $$;

-- 4. 작업 시작 · 종료에 입력 방법을 남기고, 개수로 넣는 불량은 받지 않는다 -----------------------------------
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_work_start(text,text,text)'::regprocedure), chr(13), '');
  if position('fn_entry' in src) = 0 then
    src := replace(src, '  update cell set current_process = v_proc where current_lot_id = p_lot', E'  perform fn_entry(p_lot, v_proc, ''시작'', p_worker);\n  update cell set current_process = v_proc where current_lot_id = p_lot');
    if position('fn_entry' in src) = 0 then raise exception 'fn_work_start 패치 실패'; end if;
    execute src;
  end if;
  src := replace(pg_get_functiondef('fn_work_end(text,jsonb,text)'::regprocedure), chr(13), '');
  if position('fn_entry' in src) = 0 then
    src := regexp_replace(src, '\n\s*for k in select jsonb_object_keys.*?end loop;', E'\n  if coalesce(p_defects, ''{}''::jsonb) <> ''{}''::jsonb then\n    raise exception ''불량은 개수로 넣을 수 없습니다 · 검사기가 셀별(지그 좌석 / QR)로 보냅니다'';\n  end if;\n  if v_proc in (''외관검사'', ''포장검사'') and not exists (select 1 from insp_run where process_id = v_id) and coalesce(current_setting(''mes.src'', true), '''') = ''스캔'' then\n    raise exception ''검사기 결과가 아직 없습니다'';\n  end if;\n  perform fn_entry(p_lot, v_proc, ''종료'', coalesce(nullif(current_setting(''mes.worker'', true), ''''), (select worker_id from process_history where id = v_id)));');
    if position('fn_entry' in src) = 0 or position('fn_mark_defects' in src) > 0 then raise exception 'fn_work_end 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 5. 바코드 스캔: 찍으면 시작 또는 종료 -------------------------------------------------------
create or replace function fn_scan(p_code text, p_worker text, p_equipment text default null) returns text language plpgsql as $$
declare l lot%rowtype; p process_history%rowtype; v_eq text; v text; v_n int;
begin
  select * into l from lot where lot_id = upper(btrim(p_code)) for update;
  if l.lot_id is null then raise exception '등록되지 않은 LOT 바코드입니다: %', btrim(p_code); end if;
  if nullif(btrim(p_worker), '') is null then raise exception '작업자를 먼저 선택하세요'; end if;
  if l.status = '완료' then raise exception 'LOT %은(는) 이미 끝난 LOT입니다', l.lot_id; end if;
  perform set_config('mes.src', '스캔', true); perform set_config('mes.reason', '', true); perform set_config('mes.worker', p_worker, true);
  select * into p from process_history where lot_id = l.lot_id and ended_at is null;
  if p.id is not null then                                     -- 작업 중 → 종료
    if p.started_at > now() - interval '1 minute' then raise exception '방금 시작한 작업입니다 · 두 번 찍힌 것으로 보고 끝내지 않았습니다'; end if;
    if p.status <> 'HOLD' and fn_stop_since(p.id) is null then v_n := fn_virtual_inspector(l.lot_id); end if;
    v := '■ 종료 · ' || l.lot_id || ' · ' || fn_work_end(l.lot_id);
  else                                                         -- 대기 → 시작
    v_eq := nullif(btrim(p_equipment), '');
    if v_eq is null or not exists (select 1 from equipment where equipment_id = v_eq and process = l.status) then      -- 비어 있는 설비를 알아서 고른다
      select e.equipment_id into v_eq from equipment e
      where e.process = l.status and e.active and e.status <> '정지'
        and not exists (select 1 from process_history h where h.equipment_id = e.equipment_id and h.ended_at is null and h.started_at > now() - interval '24 hours')
        and (not exists (select 1 from model_equipment m where m.equipment_id = e.equipment_id)
             or exists (select 1 from model_equipment m where m.equipment_id = e.equipment_id and m.model_id = l.model_id))
        and not exists (select 1 from v_clean_status c where c.equipment_id = e.equipment_id and c.state = '투입 막힘')
      order by e.equipment_id limit 1;
      if v_eq is null then raise exception '% 공정에 지금 비어 있는 설비가 없습니다', l.status; end if;
    end if;
    v := '▶ 시작 · ' || l.lot_id || ' · ' || (select name from equipment where equipment_id = v_eq) || ' · ' || fn_work_start(l.lot_id, v_eq, p_worker);
  end if;
  perform set_config('mes.src', '', true); perform set_config('mes.worker', '', true);
  return v;
end $$;

-- 6. 손 입력 (스캐너 · 검사기가 안 될 때): 사유 필수 ----------------------------------------------
create or replace function fn_manual_start(p_lot text, p_equipment text, p_worker text, p_reason text) returns text language plpgsql as $$
declare v text;
begin
  perform set_config('mes.src', '손 입력', true); perform set_config('mes.reason', coalesce(p_reason, ''), true);
  v := fn_work_start(p_lot, p_equipment, p_worker);
  perform set_config('mes.src', '', true); perform set_config('mes.reason', '', true);
  return v;
end $$;
create or replace function fn_manual_end(p_lot text, p_worker text, p_reason text, p_note text default null) returns text language plpgsql as $$
declare v text;
begin
  perform set_config('mes.src', '손 입력', true); perform set_config('mes.reason', coalesce(p_reason, ''), true); perform set_config('mes.worker', coalesce(p_worker, ''), true);
  v := fn_work_end(p_lot, '{}'::jsonb, p_note);
  perform set_config('mes.src', '', true); perform set_config('mes.reason', '', true); perform set_config('mes.worker', '', true);
  return v;
end $$;
create or replace function fn_manual_break(p_jig text, p_row int, p_col int, p_equipment text, p_worker text, p_reason text) returns int language plpgsql as $$
declare v_lot text; v_proc text; v int;
begin
  if coalesce(btrim(p_reason), '') = '' then raise exception '손 입력은 사유가 있어야 합니다'; end if;
  select c.current_lot_id, l.status into v_lot, v_proc from slot_history h join cell c using (cell_id) join lot l on l.lot_id = c.current_lot_id
  where h.carrier_id = p_jig and h.row_no = p_row and h.col_no = p_col and h.valid_to is null;
  v := fn_break(p_jig, p_row, p_col, p_equipment);
  insert into entry_log(lot_id, process, action, src, worker_id, reason, qty) values (v_lot, v_proc, '불량', '손 입력', p_worker, btrim(p_reason), 1);
  return v;
end $$;

-- 7. 가상 공장도 같은 길로: 스캔 + 검사기 ------------------------------------------------------
create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
begin
  perform fn_virtual_inspector(p_lot);
  perform fn_work_end(p_lot);
end $$;
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_flow()'::regprocedure), chr(13), '');
  if position('mes.src' in src) = 0 then
    src := regexp_replace(src, '\nbegin\n', E'\nbegin\n  perform set_config(''mes.src'', ''스캔'', true);\n');
    src := regexp_replace(src, '\n  return n;', E'\n  perform set_config(''mes.src'', '''', true);\n  return n;');
    if position('mes.src' in src) = 0 then raise exception 'fn_sim_flow 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 8. 무작위로 셀을 고르던 함수 제거 ----------------------------------------------------------
drop function if exists fn_mark_defects(text, text, text, int);
drop function if exists fn_visual_inspect(text, numeric);
drop function if exists fn_sim_advance(date, int, text, text, timestamptz);
drop function if exists fn_sim_rework_advance(text, timestamptz);
drop function if exists fn_sim_catchup(int);                     -- 030 이후 쓰지 않는 옛 가상 공장
drop function if exists fn_sim_live();
drop function if exists fn_simulate(int, int, double precision);

grant select on entry_log, insp_run, v_entry_ratio to anon;
do $$
declare t text;
begin
  foreach t in array array['entry_log', 'insp_run'] loop
    execute format('alter table %I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
