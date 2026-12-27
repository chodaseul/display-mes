-- 048 포장검사 자동 배출: 검사기에 달린 로봇이 불량 셀을 골라 빼고, 배출함에서 QR을 다시 읽어 확인한다.
--   검사기가 불량 QR을 판정 → MES가 로봇(PLC)에 배출 지시 → 로봇이 집어 B급함 / 폐기함으로 → 배출함 QR 리더가 읽음 → 배출 확인
--   확인이 안 된 셀이 하나라도 있으면 그 LOT의 포장검사를 끝낼 수 없다 (전산에서 뺀 수 = 실제로 뺀 수)
--   로봇이 3번 못 집으면 사람을 부른다: [제조] 또는 [보전]이 꺼내고 사유를 남긴다
--   지시하지 않은 QR이 배출함에 들어오면(양품을 잘못 뺌) 오배출로 잡고 되돌려 놓아야 끝난다
--   지금은 가상 로봇이다. 주소(M · D)는 LS PLC 표기로 정해 둔 것이다.
--   선행: 001 ~ 047. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -----------------------------------------------------------------------------------
create table if not exists reject_log (
  reject_id    bigint generated always as identity primary key,
  process_id   bigint not null references process_history(id),
  lot_id       text not null references lot(lot_id),
  equipment_id text not null references equipment(equipment_id),
  cell_id      text not null references cell(cell_id),
  qr_code      text not null,
  defect_code  text references defect_code(defect_code),                      -- 오배출(양품)은 비어 있다
  bin          text not null check (bin in ('B급함', '폐기함')),
  status       text not null default '지시' check (status in ('지시', '배출 확인', '실패', '오배출', '사람 처리')),
  tries        int  not null default 0,
  ordered_at   timestamptz not null default now(),
  done_at      timestamptz,
  worker_id    text references worker(worker_id), reason text,
  alarm_id     bigint references alarm(alarm_id),
  source       text not null default '가상' check (source in ('PLC', '가상')),
  unique (process_id, cell_id),
  check (status <> '사람 처리' or (worker_id is not null and btrim(coalesce(reason, '')) <> ''))
);
create index if not exists ix_reject_open on reject_log(process_id) where status in ('지시', '실패', '오배출');
create index if not exists ix_reject_at on reject_log(ordered_at desc);
create table if not exists plc_signal (                      -- MES와 PLC가 주고받은 신호
  id        bigint generated always as identity primary key,
  reject_id bigint not null references reject_log(reject_id) on delete cascade,
  at        timestamptz not null, dir text not null check (dir in ('MES→PLC', 'PLC→MES')),
  device    text not null, name text not null, value text not null
);
create index if not exists ix_plc_signal on plc_signal(reject_id, id);

create or replace function fn_done_at() returns timestamptz language sql stable as $$      -- 가상 공장이 지난 작업을 이어서 처리할 때 쓰는 끝난 시각
  select coalesce(nullif(current_setting('mes.done', true), '')::timestamptz, now())
$$;
create or replace function fn_reject_open(p_process bigint) returns int language sql stable as $$
  select count(*)::int from reject_log where process_id = p_process and status in ('지시', '실패', '오배출')
$$;
create or replace function fn_plc(p_reject bigint, p_at timestamptz, p_device text, p_name text, p_value text) returns void language sql as $$
  insert into plc_signal(reject_id, at, dir, device, name, value)
  values (p_reject, p_at, case when p_device in ('D100', 'D101', 'M100') then 'MES→PLC' else 'PLC→MES' end, p_device, p_name, p_value)
$$;

-- 2. 배출 지시 (검사기가 불량을 판정하면 자동) -------------------------------------------------------------
create or replace function fn_reject_order(p_process bigint, p_cell text, p_qr text, p_code text) returns bigint language plpgsql as $$
declare p process_history%rowtype; v_bin text := case when fn_disposition('포장검사', p_code) = 'B급' then 'B급함' else '폐기함' end; v_id bigint; v_at timestamptz := fn_done_at();
begin
  select * into p from process_history where id = p_process;
  if p.equipment_id is null then return null; end if;
  insert into reject_log(process_id, lot_id, equipment_id, cell_id, qr_code, defect_code, bin, ordered_at)
  values (p.id, p.lot_id, p.equipment_id, p_cell, coalesce(nullif(btrim(p_qr), ''), (select current_qr from cell where cell_id = p_cell), p_cell), p_code, v_bin, v_at)
  on conflict (process_id, cell_id) do nothing returning reject_id into v_id;
  if v_id is null then return null; end if;
  perform fn_plc(v_id, v_at, 'D100', '지시 번호', v_id::text);
  perform fn_plc(v_id, v_at, 'D101', '배출함', case v_bin when 'B급함' then '1 (B급함)' else '2 (폐기함)' end);
  perform fn_plc(v_id, v_at, 'M100', '배출 요청', 'ON');
  return v_id;
end $$;

-- 3. 배출함 QR 리더가 읽은 값 / 로봇이 못 집었다는 신호 --------------------------------------------------------
create or replace function fn_reject_alarm(p_id bigint, p_msg text) returns void language plpgsql as $$
declare r reject_log%rowtype; v bigint;
begin
  select * into r from reject_log where reject_id = p_id;
  insert into alarm(grade, source_module, equipment_id, lot_id, message, status, occurred_at, call_off)
  values ('중', '설비 보전', r.equipment_id, r.lot_id, (select name from equipment where equipment_id = r.equipment_id) || ' ' || p_msg || ' · ' || r.qr_code, '발생', now(), r.source = '가상') returning alarm_id into v;
  update reject_log set alarm_id = v where reject_id = p_id;
  insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, status, '주의', '자동 배출 · ' || p_msg, now() from equipment where equipment_id = r.equipment_id and status = '가동';
  update equipment set status = '주의', updated_at = now() where equipment_id = r.equipment_id and status = '가동';
end $$;

create or replace function fn_reject_read(p_equipment text, p_qr text, p_bin text) returns text language plpgsql as $$
declare p process_history%rowtype; r reject_log%rowtype; c cell%rowtype; v_id bigint; v_at timestamptz := fn_done_at();
begin
  if p_bin not in ('B급함', '폐기함') then raise exception '배출함은 B급함 / 폐기함 중 하나입니다: %', p_bin; end if;
  select x.* into c from qr_history h join cell x on x.cell_id = h.cell_id where h.qr_code = btrim(p_qr);
  if c.cell_id is null then raise exception '등록되지 않은 QR입니다: %', p_qr; end if;
  select * into p from process_history where equipment_id = p_equipment and process = '포장검사' and ended_at is null and lot_id = c.current_lot_id order by started_at desc limit 1;
  if p.id is null then raise exception '%에서 지금 검사 중인 LOT의 셀이 아닙니다: %', p_equipment, p_qr; end if;
  select * into r from reject_log where process_id = p.id and cell_id = c.cell_id for update;
  if r.reject_id is null then                                                    -- 지시하지 않은 셀 = 양품을 뺐다
    insert into reject_log(process_id, lot_id, equipment_id, cell_id, qr_code, bin, status, ordered_at) values (p.id, p.lot_id, p_equipment, c.cell_id, btrim(p_qr), p_bin, '오배출', v_at) returning reject_id into v_id;
    perform fn_plc(v_id, v_at, 'M211', '지시 없는 QR', 'ON');
    perform fn_reject_alarm(v_id, '양품을 잘못 뺌');
    return '오배출 · 지시하지 않은 셀입니다 · 트레이에 되돌려 놓아야 합니다';
  end if;
  if r.status in ('배출 확인', '사람 처리') then return '이미 확인한 셀'; end if;
  if r.bin <> p_bin then
    if r.status <> '오배출' then
      update reject_log set status = '오배출' where reject_id = r.reject_id;
      perform fn_plc(r.reject_id, v_at, 'M212', '다른 배출함', p_bin);
      perform fn_reject_alarm(r.reject_id, r.bin || '에 넣을 셀이 ' || p_bin || '으로 감');
    end if;
    return '오배출 · ' || r.bin || '에 넣어야 하는 셀입니다';
  end if;
  update reject_log set status = '배출 확인', done_at = v_at, tries = greatest(tries, 1) where reject_id = r.reject_id;
  perform fn_plc(r.reject_id, v_at, 'M202', '배출함 QR 확인', btrim(p_qr));
  perform fn_plc(r.reject_id, v_at, 'M203', '배출 완료', 'ON');
  if r.alarm_id is not null then perform fn_reject_clear(r.reject_id); end if;
  return '배출 확인';
end $$;

create or replace function fn_reject_miss(p_reject bigint) returns text language plpgsql as $$      -- 로봇이 한 번 못 집음
declare r reject_log%rowtype;
begin
  update reject_log set tries = tries + 1 where reject_id = p_reject and status = '지시' returning * into r;
  if r.reject_id is null then return '이미 끝난 지시'; end if;
  perform fn_plc(p_reject, fn_done_at(), 'M201', '흡착 확인', 'OFF (' || r.tries || '번째)');
  if r.tries < 3 then return '다시 시도'; end if;
  update reject_log set status = '실패' where reject_id = p_reject;
  perform fn_plc(p_reject, fn_done_at(), 'M210', '배출 실패', 'ON');
  perform fn_reject_alarm(p_reject, '로봇이 3번 못 집음');
  return '실패 · 사람을 부릅니다';
end $$;

-- 4. 사람 처리: 로봇이 못 한 것만 ----------------------------------------------------------------------
create or replace function fn_reject_clear(p_reject bigint) returns void language plpgsql as $$
declare r reject_log%rowtype;
begin
  select * into r from reject_log where reject_id = p_reject;
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, r.worker_id) where alarm_id = r.alarm_id and status <> '해제';
  if not exists (select 1 from alarm where equipment_id = r.equipment_id and status <> '해제') then
    insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) select equipment_id, '주의', '가동', '자동 배출 확인 완료', now() from equipment where equipment_id = r.equipment_id and status = '주의';
    update equipment set status = '가동', updated_at = now() where equipment_id = r.equipment_id and status = '주의';
  end if;
end $$;
create or replace function fn_reject_hand(p_reject bigint, p_worker text, p_qr text, p_reason text) returns text language plpgsql as $$
declare r reject_log%rowtype; v_open int;
begin
  select * into r from reject_log where reject_id = p_reject for update;
  if r.reject_id is null then raise exception '배출 지시 %이(가) 없습니다', p_reject; end if;
  if r.status not in ('실패', '오배출') then raise exception '사람이 처리할 셀이 아닙니다 (지금: %)', r.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '처리한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조', '보전'], '배출 처리');
  if btrim(coalesce(p_qr, '')) <> r.qr_code then raise exception '꺼낸 셀의 QR이 다릅니다 · 찍은 QR %, 꺼내야 할 QR %', coalesce(nullif(btrim(p_qr), ''), '없음'), r.qr_code; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '사유를 입력하세요'; end if;
  update reject_log set status = '사람 처리', done_at = now(), worker_id = p_worker, reason = btrim(p_reason) where reject_id = p_reject;
  perform fn_reject_clear(p_reject);
  v_open := fn_reject_open(r.process_id);
  return r.qr_code || case when r.defect_code is null then ' · 트레이로 되돌림' else ' · ' || r.bin || '에 넣음' end || case when v_open > 0 then ' · 남은 셀 ' || v_open || '개' else ' · 이제 LOT을 끝낼 수 있습니다' end;
end $$;

-- 5. 가상 로봇: 100번에 3번쯤 다시 집고, 70번에 1번쯤 끝내 못 집는다 (같은 셀은 늘 같은 결과) --------------------------------
create or replace function fn_virtual_reject(p_process bigint) returns int language plpgsql as $$
declare r record; u numeric;
begin
  for r in select * from reject_log where process_id = p_process and status = '지시' order by reject_id loop
    u := fn_cell_u(r.cell_id || ':R' || p_process);
    perform fn_plc(r.reject_id, fn_done_at(), 'M200', '요청 받음', 'ON');
    if u < 0.014 then perform fn_reject_miss(r.reject_id); perform fn_reject_miss(r.reject_id); perform fn_reject_miss(r.reject_id); continue; end if;
    if u < 0.045 then perform fn_reject_miss(r.reject_id); end if;
    update reject_log set tries = tries + 1 where reject_id = r.reject_id;
    perform fn_plc(r.reject_id, fn_done_at(), 'M201', '흡착 확인', 'ON');
    perform fn_reject_read(r.equipment_id, r.qr_code, r.bin);
  end loop;
  return fn_reject_open(p_process);
end $$;
create or replace function fn_sim_reject() returns void language plpgsql as $$                       -- 로봇이 못 한 셀은 10분 뒤 사람이 꺼낸다
declare r record;
begin
  for r in select * from reject_log where status in ('실패', '오배출') and source = '가상' and ordered_at < now() - interval '10 minutes' loop
    perform fn_reject_hand(r.reject_id, case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end, r.qr_code, case when r.status = '실패' then '필름이 들떠 흡착이 안 됨 · 손으로 꺼냄' else '제자리로 옮김' end);
  end loop;
exception when others then raise warning '가상 배출 처리 실패: %', sqlerrm;
end $$;

-- 6. 있던 함수에 끼워 넣기 --------------------------------------------------------------------------
create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
begin
  perform fn_virtual_inspector(p_lot);
  if fn_reject_open((select id from process_history where lot_id = p_lot and ended_at is null)) > 0 then return; end if;      -- 배출 확인이 남았으면 끝내지 않고 기다린다
  perform fn_work_end(p_lot);
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_defect_report(text,jsonb,text,text,text)', 'where id = (select max(id) from inspection where cell_id = c.cell_id);', 'where id = (select max(id) from inspection where cell_id = c.cell_id);' || chr(10) || '      perform fn_reject_order(p.id, c.cell_id, it.qr, it.code);                      -- 로봇에 배출 지시', 'fn_reject_order'],
    ['fn_virtual_inspector(text)', '  return v_n;' || chr(10) || 'end', '  if p.process = ''포장검사'' then perform fn_virtual_reject(p.id); end if;' || chr(10) || '  return v_n;' || chr(10) || 'end', 'fn_virtual_reject'],
    ['fn_virtual_inspector(text)', '(array[''FBB'',''FLF'',''FWR'',''STN'',''FLM'',''DOT''])[1 + floor(fn_cell_u(x.k || '':C'') * 6)::int]', '(array[''FBB'',''FLF'',''FWR'',''STN'',''FLM'',''DOT'',''FBB'',''FLF'',''FWR'',''STN'',''DOT'',''SCR''])[1 + floor(fn_cell_u(x.k || '':C'') * 12)::int]', '''SCR''])[1'],      -- 열두 번에 한 번은 스크래치 = 폐기함
    ['fn_scan(text,text,text)', 'then v_n := fn_virtual_inspector(l.lot_id); end if;', 'then v_n := fn_virtual_inspector(l.lot_id); end if;' || chr(10) || '    if fn_reject_open(p.id) > 0 then' || chr(10) || '      perform set_config(''mes.src'', '''', true); perform set_config(''mes.worker'', '''', true);' || chr(10) || '      return ''⚠ 아직 끝나지 않음 · '' || l.lot_id || '' · 로봇이 못 뺀 셀 '' || fn_reject_open(p.id) || ''개 · [자동 배출]에서 처리한 뒤 다시 찍으세요'';' || chr(10) || '    end if;', 'fn_reject_open'],
    ['fn_work_end(text,jsonb,text)', '  if v_proc = ''가공'' then', '  if v_proc = ''포장검사'' and fn_reject_open(v_id) > 0 then' || chr(10) || '    raise exception ''인터락: 배출 확인이 안 된 셀 %개 · [자동 배출]에서 처리한 뒤 종료'', fn_reject_open(v_id);' || chr(10) || '  end if;' || chr(10) || '  if v_proc = ''가공'' then', 'fn_reject_open'],
    ['fn_sim_flow()', '        perform fn_sim_finish(f.lot_id, f.process);' || chr(10) || '        update process_history set ended_at = f.t where id = v_id;',
     '        perform set_config(''mes.done'', f.t::text, true); perform fn_sim_finish(f.lot_id, f.process); perform set_config(''mes.done'', '''', true);' || chr(10)
     || '        if exists (select 1 from process_history where id = v_id and ended_at is null) then v_bad := v_bad || f.lot_id; continue; end if;      -- 배출 확인 대기' || chr(10)
     || '        update process_history set ended_at = greatest(f.t, (select max(done_at) from reject_log where process_id = v_id)) where id = v_id;', 'mes.done'],
    ['fn_sim_tick()', '  n_step := fn_sim_flow();', '  perform fn_sim_reject();                                -- 로봇이 못 뺀 셀' || chr(10) || '  n_step := fn_sim_flow();', 'fn_sim_reject']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '048: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 7. 조회 ----------------------------------------------------------------------------------------
create or replace view v_reject with (security_invoker = true) as
select r.reject_id, r.lot_id, r.equipment_id, e.name as equipment_name, r.cell_id, r.qr_code, r.defect_code, coalesce(d.name, '양품') as defect_name, r.bin, r.status, r.tries, r.ordered_at, r.done_at,
       w.name as worker_name, r.reason, r.process_id, r.source
from reject_log r join equipment e using (equipment_id) left join defect_code d using (defect_code) left join worker w on w.worker_id = r.worker_id;
create or replace view v_reject_robot with (security_invoker = true) as                          -- 로봇마다 오늘(08시부터)
select e.equipment_id, e.name, e.status, (select p.lot_id from process_history p where p.equipment_id = e.equipment_id and p.ended_at is null order by p.started_at desc limit 1) as lot_id,
       count(r.*)::int as orders, count(*) filter (where r.status = '배출 확인')::int as robot, count(*) filter (where r.status = '사람 처리')::int as hand,
       count(*) filter (where r.status in ('지시', '실패', '오배출'))::int as open, count(*) filter (where r.bin = 'B급함' and r.defect_code is not null)::int as bgrade, count(*) filter (where r.bin = '폐기함' and r.defect_code is not null)::int as scrap,
       count(*) filter (where r.tries > 1)::int as retried
from equipment e left join reject_log r on r.equipment_id = e.equipment_id
     and r.ordered_at >= (date_trunc('day', (now() at time zone 'Asia/Seoul') - interval '8 hours') + interval '8 hours') at time zone 'Asia/Seoul'
where e.process = '포장검사' and e.active group by e.equipment_id, e.name, e.status;

-- 8. 외부(anon)는 읽기만 --------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['reject_log', 'plc_signal'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    execute format('grant select on %I to anon', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_reject, v_reject_robot to anon;
notify pgrst, 'reload schema';
