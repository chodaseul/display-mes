-- =====================================================================
-- Display MES · 027 · 고장 접수: 위험 신호는 바로 상 알람 + 상태(접수 → 조치 중 → 완료)
--   · 타는 냄새 · 연기 · 불꽃 · 누출이 있으면 분류(설비/MES/네트워크) · 긴급도와 상관없이 상 알람 → 당직 호출
--     "안전은 점수로 판단하지 않는다": LSTM 긴급도가 낮게 나와도 규칙이 먼저다
--   · 완료된 접수는 목록에서 빠진다 (기록은 남는다)
--   · 가상 공장은 위험 신호가 든 문장을 접수하지 않는다 (진짜 당직 텔레그램이 울리지 않게)
-- 다시 실행해도 안전하다.
-- =====================================================================

-- 1. 위험 신호 (띄어쓰기를 없앤 문장에서 찾는다) ----------------------------------------
create table if not exists fault_safety_rule (
  word    text primary key,          -- 화면에 보이는 이름
  pattern text not null,             -- 찾는 말 (정규식)
  exclude text                       -- 먼저 지우는 말: '일정 연기됐어요' 의 연기는 smoke 가 아니다
);
insert into fault_safety_rule(word, pattern, exclude) values
  ('타는 냄새', '타는냄새|탄냄새|탄내',  null),
  ('연기',      '연기',                 '일정(이|을|은)?연기|연기(됐|되었|된다|됩|돼서|했|합니다|해주|하기로|요청)'),
  ('불꽃',      '불꽃|스파크|화재',       null),
  ('누출',      '누출|누액|누수',         null)
on conflict (word) do update set pattern = excluded.pattern, exclude = excluded.exclude;

create or replace function fn_fault_safety(p_text text) returns text[] language sql stable as $$
  select coalesce(array_agg(r.word order by r.word), '{}')
  from fault_safety_rule r, (select regexp_replace(lower(coalesce(p_text, '')), '\s', '', 'g') as s) t
  where case when r.exclude is null then t.s else regexp_replace(t.s, r.exclude, '', 'g') end ~ r.pattern
$$;

-- 2. 접수 상태 -----------------------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'fault_report' and column_name = 'status') then
    alter table fault_report add column status text not null default '접수' check (status in ('접수','조치 중','완료'));
    alter table fault_report add column safety_words text[] not null default '{}';
    alter table fault_report add column safety boolean generated always as (cardinality(safety_words) > 0) stored;
    alter table fault_report add column alarm_id  bigint references alarm(alarm_id) on delete set null;
    alter table fault_report add column acted_by  text references worker(worker_id);
    alter table fault_report add column acted_at  timestamptz;
    alter table fault_report add column closed_by text references worker(worker_id);
    alter table fault_report add column closed_at timestamptz;
    alter table fault_report add column action    text;
    -- 상태 칸이 생기기 전 기록: 하루 지난 것은 완료로 정리 (지우지 않는다)
    update fault_report set status = '완료', closed_at = now(), action = '상태 칸이 생기기 전 기록 · 일괄 정리'
    where reported_at < now() - interval '1 day';
  end if;
end $$;
create index if not exists ix_fault_open on fault_report(reported_at desc) where status <> '완료';

-- 3. 접수: 분류 + 위험 신호 → 상 알람 (알람 트리거가 1차 당직을 부른다) ---------------------------
create or replace function fn_fault_report(p_equipment text, p_comment text)
returns text language plpgsql as $$
declare c record; w text[]; v_id bigint; v_alarm bigint; v_new boolean := false;
begin
  if coalesce(trim(p_comment), '') = '' then raise exception '고장 내용을 입력하세요'; end if;
  select * into c from fn_classify_fault(p_comment);
  w := fn_fault_safety(p_comment);
  insert into fault_report(equipment_id, comment, category, team, matched, safety_words)
  values (p_equipment, trim(p_comment), c.category, c.team, c.matched, w) returning report_id into v_id;

  if cardinality(w) > 0 then
    -- 같은 설비의 위험 접수를 이미 부르는 중(아직 아무도 확인 안 함)이면 그 알람에 묶는다
    select a.alarm_id into v_alarm from alarm a join fault_report f on f.alarm_id = a.alarm_id
    where a.equipment_id is not distinct from p_equipment and a.grade = '상' and a.status = '발생' and a.acked_at is null
    order by a.alarm_id desc limit 1;
    if v_alarm is null then
      insert into alarm(grade, source_module, equipment_id, message)
      values ('상', '설비 보전', p_equipment, '[안전] ' || array_to_string(w, ' · ') || ' 접수 · ' || trim(p_comment))
      returning alarm_id into v_alarm;
      v_new := true;
    end if;
    update fault_report set alarm_id = v_alarm where report_id = v_id;
  end if;

  return c.category || ' → ' || c.team ||
         case when array_length(c.matched, 1) > 0 then ' (키워드: ' || array_to_string(c.matched, ', ') || ')' else '' end ||
         case when v_alarm is not null then ' · 🚨 위험 신호(' || array_to_string(w, ', ') || ') → 상 알람 #' || v_alarm
              || case when v_new then ' · 당직 호출' else ' (이미 호출 중)' end else '' end;
end $$;

create or replace function fn_fault_start(p_report bigint, p_worker text) returns text language plpgsql as $$
declare v text;
begin
  select name into v from worker where worker_id = p_worker and active;
  if v is null then raise exception '조치할 사람을 선택하세요'; end if;
  update fault_report set status = '조치 중', acted_by = p_worker, acted_at = now() where report_id = p_report and status = '접수';
  if not found then raise exception '접수 #%은(는) 접수 상태가 아닙니다 (지금: %)', p_report,
    coalesce((select status from fault_report where report_id = p_report), '없음'); end if;
  return '조치 중 · ' || v;
end $$;

create or replace function fn_fault_close(p_report bigint, p_worker text, p_action text) returns text language plpgsql as $$
declare f fault_report%rowtype; v text;
begin
  select * into f from fault_report where report_id = p_report for update;
  if f.report_id is null then raise exception '고장 접수 %이 없습니다', p_report; end if;
  if f.status <> '조치 중' then raise exception '접수 #%은(는) 조치 중이 아닙니다 (지금: %)', p_report, f.status; end if;
  if coalesce(btrim(p_action), '') = '' then raise exception '조치 내용을 입력하세요'; end if;
  select name into v from worker where worker_id = p_worker and active;
  if v is null then raise exception '완료한 사람을 선택하세요'; end if;
  if exists (select 1 from alarm where alarm_id = f.alarm_id and status <> '해제') then
    raise exception '연결된 상 알람 #%을(를) 먼저 해제하세요', f.alarm_id;
  end if;
  update fault_report set status = '완료', closed_by = p_worker, closed_at = now(), action = btrim(p_action) where report_id = p_report;
  return '완료 · ' || v;
end $$;

-- 4. 알람 해제: 멈춘 적 없는 설비에 '정지 → 가동' 기록이 남던 것 수정 ------------------------------
create or replace function fn_alarm_clear(p_alarm bigint) returns text language plpgsql as $$
declare v_stopped text;
begin
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now())
  where alarm_id = p_alarm and status <> '해제';
  if not found then return '이미 해제됨'; end if;
  update equipment set status = '가동', updated_at = now()
  where equipment_id = (select equipment_id from alarm where alarm_id = p_alarm) and status = '정지'
  returning equipment_id into v_stopped;
  if v_stopped is not null then
    insert into equipment_event(equipment_id, from_status, to_status, reason)
    values (v_stopped, '정지', '가동', '알람 #' || p_alarm || ' 조치 완료');
  end if;
  perform fn_tg_send('🟢 알람 #' || p_alarm || ' 조치 완료' || case when v_stopped is not null then ' · 설비 재가동' else '' end);
  return '해제';
end $$;

-- 5. 가상 공장: 위험 문장은 빼고 접수 · 접수된 것은 조치 중 → 완료로 흘린다 --------------------------
create or replace function fn_sim_fault() returns int language plpgsql as $$
declare r record; n int := 0; v_w text;
begin
  for r in select f.report_id, f.status, f.reported_at, f.acted_at, f.category from fault_report f
           where f.status <> '완료' and not f.safety
             and exists (select 1 from sim_fault_template s where s.comment = f.comment) loop
    begin
    v_w := case when extract(hour from now()) between 8 and 19 then 'W-101' else 'W-102' end;
    if r.status = '접수' and r.reported_at < now() - (10 + r.report_id % 20) * interval '1 minute' then
      perform fn_fault_start(r.report_id, v_w); n := n + 1;
    elsif r.status = '조치 중' and r.acted_at < now() - (30 + (r.report_id * 7) % 90) * interval '1 minute' then
      perform fn_fault_close(r.report_id, v_w, case r.category when '설비' then '점검 후 재가동 · 이상 없음'
        when 'MES' then '화면 재시작 · 정상 확인' when '네트워크' then '통신 재연결 · 데이터 재전송' else '현장 확인 · 조치' end);
      n := n + 1;
    end if;
    exception when others then raise warning '가상 고장 접수 진행 실패 %: %', r.report_id, sqlerrm;
    end;
  end loop;
  return n;
end $$;

do $$
declare src text; f text;
begin
  foreach f in array array['fn_sim_tick()', 'fn_sim_day(date)'] loop
    src := pg_get_functiondef(f::regprocedure);
    if position('fn_fault_safety' in src) = 0 then
      src := replace(src, 'from sim_fault_template order by random()',
                          'from sim_fault_template where cardinality(fn_fault_safety(comment)) = 0 order by random()');
      if position('fn_fault_safety' in src) = 0 then raise exception '% 패치 실패: 고장 문장 고르는 곳을 못 찾음', f; end if;
      execute src;
    end if;
  end loop;
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_sim_fault()' in src) = 0 then
    src := replace(src, '  perform fn_sim_rework();', E'  perform fn_sim_rework();\n  perform fn_sim_fault();');
    if position('fn_sim_fault()' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
end $$;

grant select on fault_safety_rule to anon;
alter table fault_safety_rule enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'fault_safety_rule' and policyname = 'dashboard_read') then
    create policy dashboard_read on fault_safety_rule for select to anon using (true);
  end if;
end $$;
