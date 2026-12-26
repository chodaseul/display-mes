-- =====================================================================
-- Display MES · 031 · 예비 설비: 오래 세워 둔 설비는 바로 못 켠다
--   외관검사는 1대라 멈추면 뒤 공정이 다 선다 → 미사용이던 2호기를 예비기로
--   투입 순서:  [생산관리] 투입 승인 → [보전] PM → [품질] 시료 확인 · 승인 → 투입 가능
--               품질이 불합격이면 PM 부터 다시 · 다 쓰면 [생산관리]가 예비 대기로 돌린다
--   · 단계를 건너뛰면 DB 가 막는다 (인터락)  · 단계마다 누가 · 언제 · 무엇을 했는지 남는다
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

alter table equipment add column if not exists spare boolean not null default false;
update equipment set spare = true where equipment_id = 'VI-02' and not spare;

create table if not exists spare_run (
  id           bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  status       text not null default 'PM 대기' check (status in ('PM 대기', '품질 대기', '투입 중', '종료')),
  reason       text not null,
  approved_by  text not null references worker(worker_id),
  approved_at  timestamptz not null default now(),
  pm_by        text references worker(worker_id),
  pm_at        timestamptz,
  qa_by        text references worker(worker_id),
  qa_at        timestamptz,                             -- 품질 승인 = 투입 가능 시각
  closed_by    text references worker(worker_id),
  closed_at    timestamptz
);
create unique index if not exists ux_spare_run_open on spare_run(equipment_id) where status <> '종료';   -- 한 설비에 진행 건은 하나

create table if not exists spare_log (                  -- 단계별 기록 (불합격 · 재PM 도 지우지 않고 쌓는다)
  id        bigint generated always as identity primary key,
  run_id    bigint not null references spare_run(id),
  step      text not null,
  worker_id text not null references worker(worker_id),
  note      text,
  at        timestamptz not null default now()
);

-- 1. 단계별 함수 ----------------------------------------------------------------
create or replace function fn_spare_approve(p_equipment text, p_worker text, p_reason text) returns text language plpgsql as $$
declare e equipment%rowtype; v_id bigint;
begin
  select * into e from equipment where equipment_id = p_equipment for update;
  if e.equipment_id is null or not e.spare then raise exception '%은(는) 예비 설비가 아닙니다', p_equipment; end if;
  if exists (select 1 from spare_run where equipment_id = p_equipment and status <> '종료') then raise exception '% 투입 절차가 이미 진행 중입니다', p_equipment; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '투입 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '예비 설비 투입 승인');
  insert into spare_run(equipment_id, reason, approved_by) values (p_equipment, btrim(p_reason), p_worker) returning id into v_id;
  insert into spare_log(run_id, step, worker_id, note) values (v_id, '투입 승인', p_worker, btrim(p_reason));
  return e.name || ' 투입 승인 · 다음: [보전] PM';
end $$;

create or replace function fn_spare_pm(p_equipment text, p_worker text, p_note text) returns text language plpgsql as $$
declare r spare_run%rowtype;
begin
  select * into r from spare_run where equipment_id = p_equipment and status <> '종료' for update;
  if r.id is null then raise exception '% · 먼저 [생산관리] 투입 승인이 필요합니다', p_equipment; end if;
  if r.status <> 'PM 대기' then raise exception '% · 지금은 PM 단계가 아닙니다 (%)', p_equipment, r.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception 'PM 담당자를 선택하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception 'PM 점검 내용을 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], '예비 설비 PM');
  update spare_run set status = '품질 대기', pm_by = p_worker, pm_at = now() where id = r.id;
  insert into spare_log(run_id, step, worker_id, note) values (r.id, 'PM 완료', p_worker, btrim(p_note));
  return p_equipment || ' PM 완료 · 다음: [품질] 시료 확인 · 승인';
end $$;

create or replace function fn_spare_qa(p_equipment text, p_worker text, p_ok boolean, p_note text) returns text language plpgsql as $$
declare r spare_run%rowtype;
begin
  select * into r from spare_run where equipment_id = p_equipment and status <> '종료' for update;
  if r.id is null then raise exception '% · 먼저 [생산관리] 투입 승인이 필요합니다', p_equipment; end if;
  if r.status <> '품질 대기' then raise exception '% · PM 이 끝나야 품질 승인을 할 수 있습니다 (%)', p_equipment, r.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '품질 승인자를 선택하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '시료 확인 결과를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], '예비 설비 품질 승인');
  if not coalesce(p_ok, false) then
    update spare_run set status = 'PM 대기' where id = r.id;
    insert into spare_log(run_id, step, worker_id, note) values (r.id, '품질 불합격', p_worker, btrim(p_note));
    return p_equipment || ' 품질 불합격 · PM 부터 다시';
  end if;
  update spare_run set status = '투입 중', qa_by = p_worker, qa_at = now() where id = r.id;
  update equipment set active = true, updated_at = now() where equipment_id = p_equipment;
  insert into spare_log(run_id, step, worker_id, note) values (r.id, '품질 승인', p_worker, btrim(p_note));
  return p_equipment || ' 품질 승인 · 이제 투입할 수 있습니다';
end $$;

create or replace function fn_spare_close(p_equipment text, p_worker text, p_note text default null) returns text language plpgsql as $$
declare r spare_run%rowtype;
begin
  select * into r from spare_run where equipment_id = p_equipment and status <> '종료' for update;
  if r.id is null then raise exception '%은(는) 이미 예비 대기입니다', p_equipment; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '예비 대기 전환');
  if exists (select 1 from process_history where equipment_id = p_equipment and ended_at is null) then
    raise exception '% 작업 중 · 끝난 뒤 예비 대기로 돌리세요', p_equipment;
  end if;
  update spare_run set status = '종료', closed_by = p_worker, closed_at = now() where id = r.id;
  update equipment set active = false, updated_at = now() where equipment_id = p_equipment;
  insert into spare_log(run_id, step, worker_id, note) values (r.id, case when r.qa_at is null then '투입 취소' else '예비 대기로' end, p_worker, nullif(btrim(p_note), ''));
  return p_equipment || case when r.qa_at is null then ' 투입 취소 · 예비 대기' else ' 예비 대기로 전환' end;
end $$;

-- 2. 상태 뷰 -------------------------------------------------------------------
create or replace view v_spare with (security_invoker = true) as
select e.equipment_id, e.name, e.process, e.active,
       coalesce(r.status, '예비 대기') as state,
       case r.status when 'PM 대기' then '보전' when '품질 대기' then '품질' when '투입 중' then '생산관리' end as next_dept,
       r.id as run_id, r.reason, r.approved_at, r.pm_at, r.qa_at,
       m.equipment_id as main_id, m.name as main_name, m.status as main_status,
       case when m.status = '정지' then (select max(v.occurred_at) from equipment_event v where v.equipment_id = m.equipment_id and v.to_status = '정지') end as main_stop_at,
       coalesce((select round(avg(extract(epoch from x.qa_at - x.approved_at)) / 60)::int from spare_run x where x.equipment_id = e.equipment_id and x.qa_at > x.approved_at + interval '10 minutes'), 90) as prep_min
from equipment e
left join spare_run r on r.equipment_id = e.equipment_id and r.status <> '종료'
left join lateral (select * from equipment q where q.process = e.process and not q.spare and q.active
                   order by (q.status = '정지') desc, q.equipment_id limit 1) m on true
where e.spare;

create or replace view v_equipment with (security_invoker = true) as
select e.equipment_id, e.name, e.process, e.status, e.active,
       m.models,                                                 -- null = 공용
       s.std_min, s.jc_min,
       case when m.models is not null then '전용' when coalesce(s.jc_min, 0) > 0 then '공용 (잡체인지)' else '공용' end as kind,
       e.spare
from equipment e
left join process_std s on s.process = e.process
left join (select equipment_id, string_agg(model_id, ', ' order by model_id) as models from model_equipment group by 1) m using (equipment_id);

-- 3. 인터락: 예비기는 지금 단계를 알려 주며 막는다 -------------------------------------------
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_check_equipment(text,text)'::regprocedure), chr(13), '');
  if position('v_spare' in src) = 0 then
    src := regexp_replace(src, '(\n\s*if not \(select active from equipment)', E'\n  if exists (select 1 from equipment where equipment_id = p_equipment and spare and not active) then\n    raise exception ''인터락: %은(는) 예비 설비 (%) · [생산관리] 승인 → [보전] PM → [품질] 승인 뒤 투입'', p_equipment, (select state from v_spare where equipment_id = p_equipment);\n  end if;\\1');
    if position('v_spare' in src) = 0 then raise exception 'fn_check_equipment 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 4. 가상 공장: 큰 고장(부품 교체 · 4~8시간)이 가끔 나고, 예비기를 같은 함수로 투입한다 ------------------
create or replace function fn_sim_spare() returns int language plpgsql as $$
declare s record; n int := 0; v_h int;
begin
  for s in select * from v_spare loop
    begin
      v_h := abs(hashtext(coalesce(s.run_id, 0)::text));
      if s.state = '예비 대기' and s.main_status = '가동' and random() < 0.00025 then          -- 평균 2주에 한 번
        insert into alarm(grade, source_module, equipment_id, message, status, occurred_at)
        values ('중', '설비 보전', s.main_id, s.main_name || ' 정지 · 카메라 고장 (부품 교체)', '발생', now());
        update equipment set status = '정지', updated_at = now() where equipment_id = s.main_id;
        insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at) values (s.main_id, '가동', '정지', '카메라 고장 (부품 교체)', now());
      elsif s.state = '예비 대기' and s.main_status = '정지' and s.main_stop_at < now() - interval '15 minutes'
            and exists (select 1 from alarm a where a.equipment_id = s.main_id and a.status <> '해제' and a.message like '%부품 교체%') then
        perform fn_spare_approve(s.equipment_id, 'W-301', s.main_name || ' 부품 교체 · 반나절 정지 예상');
      elsif s.state = 'PM 대기' and s.main_status <> '정지' and s.qa_at is null then
        perform fn_spare_close(s.equipment_id, 'W-301', '주 설비 복구');
      elsif s.state = 'PM 대기' and coalesce(s.pm_at, s.approved_at) < now() - (40 + v_h % 20) * interval '1 minute' then
        perform fn_spare_pm(s.equipment_id, case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end, '렌즈 청소 · 조명 밝기 · 이송부 점검');
      elsif s.state = '품질 대기' and s.pm_at < now() - (20 + v_h % 15) * interval '1 minute' then
        if v_h % 6 = 0 and not exists (select 1 from spare_log where run_id = s.run_id and step = '품질 불합격') then
          perform fn_spare_qa(s.equipment_id, 'W-401', false, '표준 시료 판정 차이 · 조명 재조정 필요');
        else
          perform fn_spare_qa(s.equipment_id, case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end, true, '표준 시료 20셀 판정 일치');
        end if;
      elsif s.state = '투입 중' and s.main_status <> '정지'
            and not exists (select 1 from process_history where equipment_id = s.equipment_id and ended_at is null) then
        perform fn_spare_close(s.equipment_id, 'W-301', '주 설비 복구');
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '가상 예비기 실패 %: %', s.equipment_id, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_spare' in src) = 0 then
    src := replace(src, '  perform fn_sim_clean();', E'  perform fn_sim_clean();\n  perform fn_sim_spare();');
    src := replace(src, 'case when message like ''%정지 ·%'' then 20 +', 'case when message like ''%부품 교체%'' then 240 + abs(hashtext(alarm_id::text)) % 240 when message like ''%정지 ·%'' then 20 +');
    if position('fn_sim_spare' in src) = 0 or position('부품 교체' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 5. 관제 화면 읽기 권한
grant select on spare_run, spare_log, v_spare, v_equipment to anon;
do $$
declare t text;
begin
  foreach t in array array['spare_run', 'spare_log'] loop
    execute format('alter table %I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
