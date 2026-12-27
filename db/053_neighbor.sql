-- 053 옆 셀 확인: 로봇이 지그에서 셀을 놓쳐 깨지면, 파편이 튀었을 수 있는 옆자리 셀(상하좌우 · 대각, 최대 8개)을 "재검사 대상"으로 표시한다.
--   로봇이 놓침(051) → 설비 세움(052) → 옆자리 셀 표시(053) → 파편을 치운 뒤 [품질]이 표시된 셀만 다시 본다
--   → 이상 없으면 그대로, 긁힌 셀은 폐기. 다 볼 때까지 그 LOT은 공정을 끝낼 수 없다 (표시만 남고 넘어가는 일을 막는다)
--   필름을 씌운 뒤(포장검사 · 포장·출하)에는 셀이 필름 안에 있고 지그 자리도 없으므로 표시하지 않는다.
--   선행: 001 ~ 052. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

-- 1. 표 -------------------------------------------------------------------------------------
create table if not exists recheck_cell (
  recheck_id bigint generated always as identity primary key,
  miss_id    bigint not null references robot_miss(miss_id),       -- 어느 셀이 깨져서 보는가
  process_id bigint not null references process_history(id),
  lot_id     text not null references lot(lot_id),
  cell_id    text not null references cell(cell_id),
  jig_id     text not null, row_no smallint not null, col_no smallint not null,
  opened_at  timestamptz not null default now(),
  result     text check (result in ('이상 없음', '폐기', '먼저 빠짐')),     -- 먼저 빠짐: 보기 전에 다른 이유로 빠진 셀
  checked_at timestamptz, checked_by text references worker(worker_id), note text,
  source     text not null default '가상' check (source in ('로봇', '가상')),
  unique (process_id, cell_id),
  check ((result is null) = (checked_at is null)),
  check (result is null or result = '먼저 빠짐' or checked_by is not null)
);
create index if not exists ix_recheck_open on recheck_cell(process_id) where result is null;

create or replace function fn_recheck_open(p_process bigint) returns int language sql stable as $$
  select count(*)::int from recheck_cell where process_id = p_process and result is null
$$;

-- 2. 놓치면 옆자리를 표시한다 ---------------------------------------------------------------------------
create or replace function trg_miss_neighbor() returns trigger language plpgsql as $$
declare s slot_history%rowtype;
begin
  update recheck_cell set result = '먼저 빠짐', checked_at = now() where process_id = new.process_id and cell_id = new.cell_id and result is null;      -- 표시된 셀을 또 놓친 경우
  if new.process not in ('외관검사', '필름포장') then return null; end if;
  select * into s from slot_history where cell_id = new.cell_id and valid_to is null;
  if s.id is null then return null; end if;
  insert into recheck_cell(miss_id, process_id, lot_id, cell_id, jig_id, row_no, col_no, opened_at, source)
  select new.miss_id, new.process_id, new.lot_id, c.cell_id, h.carrier_id, h.row_no, h.col_no, new.at, new.source
  from slot_history h join cell c on c.cell_id = h.cell_id
  where h.carrier_id = s.carrier_id and h.valid_to is null and h.row_no between s.row_no - 1 and s.row_no + 1 and h.col_no between s.col_no - 1 and s.col_no + 1
    and c.cell_id <> new.cell_id and c.status in ('정상', '리워크')
  on conflict (process_id, cell_id) do nothing;
  return null;
end $$;
drop trigger if exists miss_neighbor on robot_miss;
create trigger miss_neighbor after insert on robot_miss for each row execute function trg_miss_neighbor();

-- 3. 다시 보기 [품질]: 표시된 셀을 모두 보고, 긁힌 셀만 고른다 -------------------------------------------------------
create or replace function fn_recheck_done(p_process bigint, p_worker text, p_bad text[], p_note text) returns text language plpgsql as $$
declare v_eq text; v_n int; v_bad int; v_lot text; v_proc text; x text;
begin
  select equipment_id, lot_id, process into v_eq, v_lot, v_proc from process_history where id = p_process for update;
  if fn_recheck_open(p_process) = 0 then raise exception '다시 볼 셀이 없습니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '확인한 사람을 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], '옆 셀 확인');
  if fn_shard_blocked(v_eq) then raise exception '파편을 먼저 치우세요 · 파편이 남아 있으면 다시 긁힐 수 있습니다'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '어떻게 확인했는지 적으세요'; end if;
  foreach x in array coalesce(p_bad, '{}') loop
    if not exists (select 1 from recheck_cell where process_id = p_process and cell_id = x and result is null) then raise exception '재검사 대상이 아닌 셀입니다: %', x; end if;
  end loop;
  update recheck_cell r set result = '먼저 빠짐', checked_at = now() from cell c where r.process_id = p_process and r.result is null and c.cell_id = r.cell_id and c.status not in ('정상', '리워크');
  insert into inspection(cell_id, process, result, defect_code, carrier_id, row_no, col_no)
  select r.cell_id, v_proc, '불량', 'SCR', r.jig_id, r.row_no, r.col_no from recheck_cell r where r.process_id = p_process and r.result is null and r.cell_id = any(coalesce(p_bad, '{}'));
  update cell set status = '폐기' where cell_id in (select cell_id from recheck_cell where process_id = p_process and result is null and cell_id = any(coalesce(p_bad, '{}')));
  with u as (update recheck_cell set result = case when cell_id = any(coalesce(p_bad, '{}')) then '폐기' else '이상 없음' end, checked_at = now(), checked_by = p_worker, note = btrim(p_note)
             where process_id = p_process and result is null returning result)
  select count(*), count(*) filter (where result = '폐기') into v_n, v_bad from u;
  return format('%s · 옆 셀 %s개 확인 · 이상 없음 %s · 폐기 %s · 이제 LOT을 끝낼 수 있습니다', v_lot, v_n, v_n - v_bad, v_bad);
end $$;
create or replace function fn_sim_recheck() returns void language plpgsql as $$              -- 가상 공장: 파편을 치우고 4분쯤 뒤 품질이 본다
declare p record; v_bad text[];
begin
  for p in select r.process_id, h.equipment_id from recheck_cell r join process_history h on h.id = r.process_id where r.result is null and r.source = '가상' group by 1, 2 loop
    continue when fn_shard_blocked(p.equipment_id) or coalesce((select max(cleaned_at) from shard_stop where process_id = p.process_id), '-infinity') > now() - interval '4 minutes';
    begin
      select array_agg(cell_id) into v_bad from recheck_cell where process_id = p.process_id and result is null and fn_cell_u(cell_id || ':R') < 0.04;
      perform fn_recheck_done(p.process_id, case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end, v_bad, '확대경으로 표면을 확인함');
    exception when others then raise warning '가상 옆 셀 확인 실패 %: %', p.process_id, sqlerrm;
    end;
  end loop;
end $$;

-- 4. 있던 함수에 끼워 넣기 -----------------------------------------------------------------------------
create or replace function fn_sim_finish(p_lot text, p_process text) returns void language plpgsql as $$
declare p process_history%rowtype;
begin
  perform fn_virtual_inspector(p_lot);
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if fn_reject_open(p.id) > 0 or fn_shard_blocked(p.equipment_id) or fn_recheck_open(p.id) > 0 then return; end if;      -- 배출 확인 · 파편 치우기 · 옆 셀 확인이 남았으면 기다린다
  perform fn_work_end(p_lot);
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_work_end(text,jsonb,text)', '  if v_proc = ''포장검사'' and fn_reject_open(v_id) > 0 then', '  if fn_recheck_open(v_id) > 0 then raise exception ''인터락: 다시 볼 옆 셀 %개 · [로봇이 놓친 셀]에서 [품질]이 확인한 뒤 종료'', fn_recheck_open(v_id); end if;' || chr(10)
      || '  if v_proc = ''포장검사'' and fn_reject_open(v_id) > 0 then', 'fn_recheck_open'],
    ['fn_scan(text,text,text)', '    if fn_reject_open(p.id) > 0 then', '    if fn_recheck_open(p.id) > 0 then' || chr(10) || '      perform set_config(''mes.src'', '''', true); perform set_config(''mes.worker'', '''', true);' || chr(10)
      || '      return ''⚠ 아직 끝나지 않음 · '' || l.lot_id || '' · 다시 볼 옆 셀 '' || fn_recheck_open(p.id) || ''개 · [로봇이 놓친 셀]에서 품질이 확인한 뒤 다시 찍으세요'';' || chr(10) || '    end if;' || chr(10) || '    if fn_reject_open(p.id) > 0 then', 'fn_recheck_open'],
    ['fn_sim_flow()', '(select max(cleaned_at) from shard_stop where process_id = v_id))', '(select max(cleaned_at) from shard_stop where process_id = v_id), (select max(checked_at) from recheck_cell where process_id = v_id))', 'recheck_cell'],
    ['fn_sim_tick()', '  perform fn_sim_pad(); ', '  perform fn_sim_recheck();                               -- 옆 셀 확인' || chr(10) || '  perform fn_sim_pad(); ', 'fn_sim_recheck']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '053: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 5. 조회 -------------------------------------------------------------------------------------
create or replace view v_recheck with (security_invoker = true) as
select r.recheck_id, r.miss_id, r.process_id, r.lot_id, h.equipment_id, e.name as equipment_name, h.process, r.cell_id, r.jig_id, r.row_no, r.col_no, m.spot as missed_spot, m.cause,
       r.opened_at, r.result, r.checked_at, w.name as checked_by, r.note, r.source, fn_shard_blocked(h.equipment_id) as shard_open
from recheck_cell r join process_history h on h.id = r.process_id join equipment e on e.equipment_id = h.equipment_id join robot_miss m using (miss_id) left join worker w on w.worker_id = r.checked_by;

-- 6. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
alter table recheck_cell enable row level security;
revoke insert, update, delete, truncate on recheck_cell from anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'recheck_cell' and policyname = 'dashboard_read') then create policy dashboard_read on recheck_cell for select to anon using (true); end if;
end $$;
grant select on recheck_cell, v_recheck to anon;
notify pgrst, 'reload schema';
