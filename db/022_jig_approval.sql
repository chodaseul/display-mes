-- =====================================================================
-- Display MES · 022 · 지그 틀어짐 검사 → 점검자 · 승인
--   검사 기록에 "어느 모델을 싣고 쓴 뒤 검사했는지 · 누가 점검했는지 · 누가 언제 승인했는지"를 남긴다
--     합격   → 근무 반장이 바로 확인 (투입 가능)
--     불합격 → 사용 금지 격리 → [생산관리] 최종 승인 전까지 "승인 대기"
--   지그 목록(관제 화면)에 적용 모델 · 점검자 · 승인자 · 승인 시각이 보인다
-- 다시 실행해도 안전하다.
-- =====================================================================

-- 1. 품질 점검자
insert into worker(worker_id, name, role, dept) values
  ('W-401', '[품질] 윤지아 프로', '품질', '품질'),
  ('W-402', '[품질] 강태오 프로', '품질', '품질')
on conflict (worker_id) do nothing;

-- 2. 검사 기록에 모델 · 점검자 · 승인
alter table jig_inspection add column if not exists model_id     text;
alter table jig_inspection add column if not exists inspector_id text references worker(worker_id);
alter table jig_inspection add column if not exists approved_by  text references worker(worker_id);
alter table jig_inspection add column if not exists approved_at  timestamptz;

-- 근무조: 08~20 주간 / 그 외 야간
create or replace function fn_shift_of(p timestamptz) returns text language sql stable as $$
  select case when extract(hour from p at time zone 'Asia/Seoul') between 8 and 19 then '주간' else '야간' end
$$;

-- 검사 기록이 들어오면: 그 직전에 실었던 모델 · 근무조 점검자 · (합격이면) 반장 확인
create or replace function trg_jig_inspection_fill() returns trigger language plpgsql as $$
begin
  if new.model_id is null then
    select l.model_id into new.model_id
    from slot_history s join cell c using (cell_id) join lot l using (lot_id)
    where s.carrier_id = new.carrier_id and s.valid_from < new.inspected_at
    order by s.valid_from desc limit 1;
  end if;
  if new.inspector_id is null then
    new.inspector_id := case fn_shift_of(new.inspected_at) when '주간' then 'W-401' else 'W-402' end;
  end if;
  if new.result = '합격' and new.approved_by is null then
    new.approved_by := case fn_shift_of(new.inspected_at) when '주간' then 'W-201' else 'W-202' end;
    new.approved_at := new.inspected_at;
  end if;
  return new;
end $$;
drop trigger if exists jig_inspection_fill on jig_inspection;
create trigger jig_inspection_fill before insert on jig_inspection for each row execute function trg_jig_inspection_fill();

-- 지난 기록 채우기
update jig_inspection j set model_id = (
    select l.model_id from slot_history s join cell c using (cell_id) join lot l using (lot_id)
    where s.carrier_id = j.carrier_id and s.valid_from < j.inspected_at
    order by s.valid_from desc limit 1)
where j.model_id is null;
update jig_inspection set inspector_id = case fn_shift_of(inspected_at) when '주간' then 'W-401' else 'W-402' end
where inspector_id is null;
update jig_inspection set approved_by = case fn_shift_of(inspected_at) when '주간' then 'W-201' else 'W-202' end,
                          approved_at = inspected_at
where result = '합격' and approved_by is null;
-- 불합격(사용 금지): 30~120분 뒤 생산관리 승인 · 아직 그 시각이 안 됐으면 승인 대기
update jig_inspection set approved_by = 'W-301',
                          approved_at = inspected_at + (30 + abs(hashtext(id::text)) % 90) * interval '1 minute'
where result = '불합격' and approved_by is null
  and inspected_at + (30 + abs(hashtext(id::text)) % 90) * interval '1 minute' <= now();

-- 3. 사용 금지 승인 (가상 공장: 30~120분 뒤 생산관리 승인)
create or replace function fn_sim_jig_approve() returns int language plpgsql as $$
declare n int;
begin
  update jig_inspection set approved_by = 'W-301', approved_at = now()
  where result = '불합격' and approved_by is null
    and inspected_at < now() - (30 + abs(hashtext(id::text)) % 90) * interval '1 minute';
  get diagnostics n = row_count;
  return n;
end $$;

-- 화면에서 쓰는 승인 함수 (관리 화면용)
create or replace function fn_jig_approve(p_inspection bigint, p_worker text) returns text language plpgsql as $$
begin
  update jig_inspection set approved_by = p_worker, approved_at = now() where id = p_inspection and approved_by is null;
  if not found then raise exception '이미 승인됐거나 없는 검사 기록입니다'; end if;
  return '승인 완료';
end $$;

do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_sim_jig_approve' in src) = 0 then
    execute replace(src, 'if random() < 0.005 and extract(hour', 'perform fn_sim_jig_approve();
  if random() < 0.005 and extract(hour');
  end if;
end $$;

-- 4. 지그 한 개씩 보기 확장: 지금 적용 모델 · 마지막 모델 · 점검자 · 승인자 · 승인 시각
create or replace view v_jig_status with (security_invoker = true) as
select c.carrier_id, c.status, c.use_count,
       case when c.status = '사용 금지' then coalesce(ji.inspected_at, c.updated_at) else c.updated_at end as status_since,
       case c.status
         when '사용 중'   then '라인 위 · ' || coalesce(l.status, '') || coalesce(' (' || cur.equipment_id || ')', '')
         when '세척 대기' then '세척 대기존'
         when '세척 중'   then '세정기 (CL-01)'
         when '검사 대기' then '치수(틀어짐) 검사 대기존'
         when '사용 가능' then '투입 대기 랙'
         when '사용 금지' then '격리 랙 (수리 · 폐기 대기)'
       end as location,
       lu.lot_id as last_lot, lu.used_at as last_used_at, h.equipment_id as last_furnace,
       ji.skew_mm, ji.limit_mm, ji.result as last_result, ji.inspected_at as last_inspected_at,
       case when c.status = '사용 중' then l.model_id end as model_now,
       l.model_id as last_model,
       ji.model_id as inspected_model,
       wi.name as inspector, wa.name as approver, ji.approved_at,
       ji.id as inspection_id
from carrier c
left join lateral (select x.lot_id, s.valid_from as used_at
                   from slot_history s join cell x using (cell_id)
                   where s.carrier_id = c.carrier_id order by s.valid_from desc limit 1) lu on true
left join lot l on l.lot_id = lu.lot_id
left join lateral (select equipment_id from heat_run where lot_id = lu.lot_id limit 1) h on true
left join lateral (select equipment_id from process_history where lot_id = lu.lot_id and ended_at is null limit 1) cur on c.status = '사용 중'
left join lateral (select id, skew_mm, limit_mm, result, inspected_at, model_id, inspector_id, approved_by, approved_at
                   from jig_inspection j where j.carrier_id = c.carrier_id order by inspected_at desc limit 1) ji on true
left join worker wi on wi.worker_id = ji.inspector_id
left join worker wa on wa.worker_id = ji.approved_by;
grant select on v_jig_status to anon;
