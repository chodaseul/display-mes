-- 046 안전관리: 입구 안전복 확인 → 문 열림, 설비 작업 전 점검, 둘 다 통과해야 작업 시작, 아차사고 → 개선 조치.
--   교대(08시 · 20시)마다 다시 확인한다. 카메라를 못 쓰면 [제조 반장]이 눈으로 확인하고 사유를 남긴다.
--   점검에서 이상이 나오면 [보전]이 조치하고 다시 점검해야 그 설비가 풀린다.
--   아차사고는 누구나 등록하고, [안전]이 위험도와 담당 부서를 정하고, 담당 부서가 조치하면 [안전]이 확인한다.
--   선행: 001 ~ 045. 다시 실행해도 안전하다. 사진은 저장하지 않는다.
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'worker_role_check' and pg_get_constraintdef(oid) like '%안전%') then
    alter table worker drop constraint if exists worker_role_check;
    alter table worker add constraint worker_role_check check (role in ('작업자', '정비', '반장', '관리자', '품질', '생산기술', '안전'));
  end if;
end $$;
insert into worker(worker_id, name, role, dept) values ('W-601', '[안전] 문소희 프로', '안전', '안전') on conflict (worker_id) do nothing;

create or replace function fn_shift_start(p timestamptz) returns timestamptz language sql stable as $$
  select (date_trunc('day', (p at time zone 'Asia/Seoul') - interval '8 hours')
          + case when extract(hour from (p at time zone 'Asia/Seoul') - interval '8 hours') < 12 then interval '8 hours' else interval '20 hours' end) at time zone 'Asia/Seoul'
$$;

create table if not exists safety_gate (
  gate_id     bigint generated always as identity primary key,
  worker_id   text not null references worker(worker_id),
  shift_at    timestamptz not null,                              -- 교대 시작 시각
  at          timestamptz not null default now(),
  method      text not null check (method in ('카메라', '가상 카메라', '반장 확인')),
  result      text not null check (result in ('통과', '막힘')),
  missing     text[] not null default '{}',                      -- 빠졌거나 제자리에 없는 것
  approved_by text references worker(worker_id),
  reason      text,
  check ((method = '반장 확인') = (approved_by is not null and coalesce(btrim(reason), '') <> ''))
);
create index if not exists ix_gate_shift on safety_gate(shift_at, worker_id);

create table if not exists safety_item (
  item_id smallint primary key,
  process text,                                                  -- null = 모든 공정
  name    text not null
);
insert into safety_item values (1, null, '비상정지 버튼 동작'), (2, null, '안전문 · 센서 동작'), (3, null, '통로 · 바닥 정리'), (4, null, '보안경 착용'),
  (11, '가공', '유리 파편 제거'), (12, '열처리', '방열 장갑 · 배기 상태'), (13, '외관검사', '조명 · 의자 고정'), (14, '세정', '누수 · 미끄럼'),
  (15, '필름포장', '칼날 덮개'), (16, '포장검사', '컨베이어 끼임 덮개'), (17, '포장·출하', '박스 적재 높이') on conflict (item_id) do nothing;

create table if not exists safety_check (
  check_id     bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  shift_at     timestamptz not null,
  at           timestamptz not null default now(),
  worker_id    text not null references worker(worker_id),
  result       text not null check (result in ('정상', '이상')),
  ng           text[] not null default '{}',
  note         text,
  fixed_by     text references worker(worker_id),
  fixed_at     timestamptz,
  fix_note     text,
  alarm_id     bigint references alarm(alarm_id)
);
create index if not exists ix_check_shift on safety_check(shift_at, equipment_id, check_id desc);

create table if not exists near_miss (
  nm_id        bigint generated always as identity primary key,
  at           timestamptz not null default now(),
  equipment_id text references equipment(equipment_id),          -- 설비가 아니면 비워 둔다
  place        text not null check (btrim(place) <> ''),
  kind         text not null check (kind in ('베임', '화상', '끼임', '넘어짐', '부딪힘', '떨어짐', '기타')),
  what         text not null check (btrim(what) <> ''),
  reporter     text not null references worker(worker_id),
  status       text not null default '접수' check (status in ('접수', '조치 중', '확인 대기', '완료')),
  risk         text check (risk in ('상', '중', '하')),
  owner_dept   text,
  due_date     date,
  assigned_by  text references worker(worker_id),
  assigned_at  timestamptz,
  action       text,
  action_by    text references worker(worker_id),
  action_at    timestamptz,
  closed_by    text references worker(worker_id),
  closed_at    timestamptz,
  returns      smallint not null default 0,                      -- 확인에서 돌려보낸 횟수
  return_note  text,
  auto         boolean not null default false
);
create index if not exists ix_near_open on near_miss(status) where status <> '완료';

-- 1. 입구 안전복 -------------------------------------------------------------------------
create or replace function fn_gate_items() returns text[] language sql immutable as $$ select array['후드', '방진복', '오른손 장갑', '왼손 장갑', '오른발 방진화', '왼발 방진화'] $$;

create or replace function fn_gate_camera(p_worker text, p_found text[], p_virtual boolean default false) returns text language plpgsql as $$
declare v_miss text[]; v_res text;
begin
  if not exists (select 1 from worker where worker_id = p_worker and active) then raise exception '작업자를 선택하세요'; end if;
  if exists (select 1 from unnest(p_found) f where f <> all (fn_gate_items())) then raise exception '모르는 안전복 항목이 있습니다'; end if;
  select coalesce(array_agg(i order by o), '{}') into v_miss from unnest(fn_gate_items()) with ordinality u(i, o) where i <> all (coalesce(p_found, '{}'));
  v_res := case when cardinality(v_miss) = 0 then '통과' else '막힘' end;
  insert into safety_gate(worker_id, shift_at, method, result, missing) values (p_worker, fn_shift_start(now()), case when p_virtual then '가상 카메라' else '카메라' end, v_res, v_miss);
  return case when v_res = '통과' then '문 열림' else '문 닫힘 · ' || array_to_string(v_miss, ', ') || ' 없음' end;
end $$;

create or replace function fn_gate_leader(p_worker text, p_leader text, p_reason text) returns text language plpgsql as $$
begin
  if not exists (select 1 from worker where worker_id = p_worker and active) then raise exception '작업자를 선택하세요'; end if;
  if not exists (select 1 from worker where worker_id = p_leader and active and role = '반장') then raise exception '권한: 눈으로 확인은 [제조 반장]만 할 수 있습니다'; end if;
  if p_worker = p_leader then raise exception '본인을 본인이 확인할 수 없습니다'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '카메라를 못 쓰는 사유를 입력하세요'; end if;
  insert into safety_gate(worker_id, shift_at, method, result, approved_by, reason) values (p_worker, fn_shift_start(now()), '반장 확인', '통과', p_leader, btrim(p_reason));
  return '문 열림 · 반장 확인';
end $$;

-- 2. 설비 작업 전 점검 --------------------------------------------------------------------
create or replace function fn_safety_check(p_equipment text, p_worker text, p_ng text[] default '{}', p_note text default null) returns text language plpgsql as $$
declare e equipment%rowtype; c safety_check%rowtype; v_sh timestamptz := fn_shift_start(now()); v_ng text[] := coalesce(p_ng, '{}'); v_alarm bigint;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '점검자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['제조', '보전'], '작업 전 점검');
  select * into e from equipment where equipment_id = p_equipment for update;
  if e.equipment_id is null then raise exception '없는 설비입니다: %', p_equipment; end if;
  if exists (select 1 from unnest(v_ng) n where n not in (select name from safety_item where process is null or process = e.process)) then raise exception '이 설비의 점검 항목이 아닙니다'; end if;
  select * into c from safety_check where equipment_id = p_equipment and shift_at = v_sh order by check_id desc limit 1;
  if c.result = '이상' and c.fixed_at is null then raise exception '인터락: % 이상(%)을 [보전]이 조치한 뒤 다시 점검하세요', p_equipment, array_to_string(c.ng, ', '); end if;
  if cardinality(v_ng) > 0 then
    insert into alarm(grade, source_module, equipment_id, message) values ('중', '공통', p_equipment, p_equipment || ' 작업 전 점검 이상 · ' || array_to_string(v_ng, ', ') || ' · 작업 시작 막힘') returning alarm_id into v_alarm;
  end if;
  insert into safety_check(equipment_id, shift_at, worker_id, result, ng, note, alarm_id)
  values (p_equipment, v_sh, p_worker, case when cardinality(v_ng) = 0 then '정상' else '이상' end, v_ng, nullif(btrim(p_note), ''), v_alarm);
  return case when cardinality(v_ng) = 0 then '정상 · 작업할 수 있습니다' else '이상 ' || cardinality(v_ng) || '건 · 작업이 막혔습니다 · [보전] 조치 대기' end;
end $$;

create or replace function fn_safety_fix(p_check bigint, p_worker text, p_note text) returns text language plpgsql as $$
declare c safety_check%rowtype;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '조치자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['보전'], '점검 이상 조치');
  if coalesce(btrim(p_note), '') = '' then raise exception '조치 내용을 입력하세요'; end if;
  select * into c from safety_check where check_id = p_check for update;
  if c.check_id is null or c.result <> '이상' then raise exception '조치할 점검이 없습니다'; end if;
  if c.fixed_at is not null then raise exception '이미 조치했습니다'; end if;
  update safety_check set fixed_by = p_worker, fixed_at = now(), fix_note = btrim(p_note) where check_id = p_check;
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, p_worker) where alarm_id = c.alarm_id and status <> '해제';
  return c.equipment_id || ' 조치 완료 · 다시 점검하면 작업할 수 있습니다';
end $$;

-- 3. 작업 시작 인터락: 안전복을 확인한 사람이, 점검한 설비에서만 시작한다 ------------------------
create or replace function fn_safety_block(p_worker text, p_equipment text) returns text language plpgsql stable as $$
declare v_sh timestamptz := fn_shift_start(now()); c safety_check%rowtype; w text;
begin
  if not exists (select 1 from safety_gate where worker_id = p_worker and shift_at = v_sh and result = '통과') then
    select name into w from worker where worker_id = p_worker;
    return format('이번 교대에 안전복 확인을 하지 않았습니다 · %s · [안전관리]에서 먼저 확인하세요', coalesce(w, '작업자 없음'));
  end if;
  select * into c from safety_check where equipment_id = p_equipment and shift_at = v_sh order by check_id desc limit 1;
  if c.check_id is null then return format('%s 작업 전 점검을 하지 않았습니다 · [안전관리]에서 먼저 점검하세요', p_equipment); end if;
  if c.result = '이상' then return format('%s 점검 이상(%s) · %s', p_equipment, array_to_string(c.ng, ', '), case when c.fixed_at is null then '[보전] 조치 대기' else '조치 완료 · 다시 점검하세요' end); end if;
  return null;
end $$;

create or replace function trg_safety_start() returns trigger language plpgsql as $$
declare v text;
begin
  if new.ended_at is not null or new.started_at < now() - interval '1 minute' then return new; end if;       -- 지난 기록을 채우는 것은 막지 않는다
  v := fn_safety_block(new.worker_id, new.equipment_id);
  if v is not null then raise exception '안전 인터락: %', v; end if;
  return new;
end $$;
drop trigger if exists safety_start on process_history;
create trigger safety_start before insert on process_history for each row execute function trg_safety_start();

-- 4. 아차사고 → 개선 조치 ------------------------------------------------------------------
create or replace function fn_near_report(p_place text, p_equipment text, p_kind text, p_what text, p_reporter text, p_auto boolean default false) returns bigint language plpgsql as $$
declare v bigint;
begin
  if not exists (select 1 from worker where worker_id = p_reporter and active) then raise exception '등록자를 선택하세요'; end if;
  if coalesce(btrim(p_place), '') = '' or coalesce(btrim(p_what), '') = '' then raise exception '장소와 내용을 모두 입력하세요'; end if;
  insert into near_miss(place, equipment_id, kind, what, reporter, auto) values (btrim(p_place), nullif(p_equipment, ''), p_kind, btrim(p_what), p_reporter, p_auto) returning nm_id into v;
  return v;
end $$;

create or replace function fn_near_assign(p_id bigint, p_worker text, p_risk text, p_dept text, p_due date) returns text language plpgsql as $$
declare n near_miss%rowtype;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['안전'], '아차사고 위험도 · 담당 지정');
  if p_risk not in ('상', '중', '하') or p_risk is null then raise exception '위험도를 고르세요'; end if;
  if p_dept is null or p_dept not in ('제조', '보전', '생산관리', '품질', '생산기술') then raise exception '조치할 부서를 고르세요'; end if;
  if p_due is null or p_due < current_date then raise exception '기한은 오늘 이후로 정하세요'; end if;
  select * into n from near_miss where nm_id = p_id for update;
  if n.nm_id is null then raise exception '아차사고 #%이(가) 없습니다', p_id; end if;
  if n.status <> '접수' then raise exception '이미 담당을 정했습니다 (지금: %)', n.status; end if;
  update near_miss set risk = p_risk, owner_dept = p_dept, due_date = p_due, assigned_by = p_worker, assigned_at = now(), status = '조치 중' where nm_id = p_id;
  return format('#%s · 위험도 %s · [%s] %s까지', p_id, p_risk, p_dept, to_char(p_due, 'MM/DD'));
end $$;

create or replace function fn_near_action(p_id bigint, p_worker text, p_action text) returns text language plpgsql as $$
declare n near_miss%rowtype;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '조치자를 선택하세요'; end if;
  if coalesce(btrim(p_action), '') = '' then raise exception '조치 내용을 입력하세요'; end if;
  select * into n from near_miss where nm_id = p_id for update;
  if n.nm_id is null then raise exception '아차사고 #%이(가) 없습니다', p_id; end if;
  if n.status <> '조치 중' then raise exception '조치할 단계가 아닙니다 (지금: %)', n.status; end if;
  perform fn_need_dept(p_worker, array[n.owner_dept], '이 아차사고의 개선 조치');
  update near_miss set action = btrim(p_action), action_by = p_worker, action_at = now(), status = '확인 대기' where nm_id = p_id;
  return '#' || p_id || ' 조치 등록 · [안전] 확인 대기';
end $$;

create or replace function fn_near_confirm(p_id bigint, p_worker text, p_ok boolean, p_note text default null) returns text language plpgsql as $$
declare n near_miss%rowtype;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '확인자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['안전'], '개선 조치 확인');
  select * into n from near_miss where nm_id = p_id for update;
  if n.nm_id is null then raise exception '아차사고 #%이(가) 없습니다', p_id; end if;
  if n.status <> '확인 대기' then raise exception '확인할 단계가 아닙니다 (지금: %)', n.status; end if;
  if p_ok then
    update near_miss set status = '완료', closed_by = p_worker, closed_at = now() where nm_id = p_id;
    return '#' || p_id || ' 완료';
  end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '돌려보내는 이유를 입력하세요'; end if;
  update near_miss set status = '조치 중', returns = returns + 1, return_note = btrim(p_note) where nm_id = p_id;
  return '#' || p_id || ' 돌려보냄 · [' || n.owner_dept || '] 다시 조치';
end $$;

-- 5. 조회 -------------------------------------------------------------------------------
create or replace view v_safety_equipment with (security_invoker = true) as      -- 이번 교대 설비별 점검 상태
select e.equipment_id, e.name, e.process, c.check_id, c.at, w.name as checked_by, c.ng, c.note, c.fixed_at, f.name as fixed_by, c.fix_note,
       case when c.check_id is null then '점검 전' when c.result = '정상' then '정상' when c.fixed_at is null then '조치 대기' else '재점검 대기' end as state
from equipment e left join lateral (select * from safety_check x where x.equipment_id = e.equipment_id and x.shift_at = fn_shift_start(now()) order by x.check_id desc limit 1) c on true
left join worker w on w.worker_id = c.worker_id left join worker f on f.worker_id = c.fixed_by
where e.active and e.process <> '원장 입고';

create or replace view v_near_miss with (security_invoker = true) as
select n.nm_id, n.status, n.at, n.place, n.equipment_id, n.kind, n.what, r.name as reporter, n.risk, n.owner_dept, n.due_date, n.assigned_at, n.action, a.name as action_by, n.action_at,
       c.name as closed_by, n.closed_at, n.returns, n.return_note, (n.status in ('접수', '조치 중') and n.due_date < current_date) as overdue,
       case n.status when '접수' then '안전' when '조치 중' then n.owner_dept when '확인 대기' then '안전' end as next_dept
from near_miss n join worker r on r.worker_id = n.reporter left join worker a on a.worker_id = n.action_by left join worker c on c.worker_id = n.closed_by;

create or replace view v_safety_open with (security_invoker = true) as            -- 지금 막혀 있거나 늦은 것
select '점검 이상' as kind, e.equipment_id || ' · ' || array_to_string(e.ng, ', ') as title, e.state || ' · 작업 시작 막힘' as detail, case e.state when '조치 대기' then '보전' else '제조' end as next_dept, e.at
from v_safety_equipment e where e.state in ('조치 대기', '재점검 대기')
union all
select '아차사고', '#' || n.nm_id || ' ' || n.place || ' · ' || n.kind, case when n.overdue then '기한 ' || to_char(n.due_date, 'MM/DD') || ' 지남' else '위험도 상 · 기한 ' || to_char(n.due_date, 'MM/DD') end, n.next_dept, n.at
from v_near_miss n where n.status <> '완료' and (n.overdue or n.risk = '상');

-- 6. 가상 공장: 교대가 바뀌면 안전복 확인 → 설비 점검, 가끔 빠뜨리거나 이상이 나온다 (실제 작업 함수를 쓴다) ------
create or replace function fn_sim_safety() returns void language plpgsql as $$
declare v_sh timestamptz := fn_shift_start(now()); v_who text := case fn_shift_of(now()) when '주간' then 'W-001' else 'W-002' end; v_mt text := case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end;
        r record; v_ng text[]; v_n int; v_day boolean := extract(hour from now() at time zone 'Asia/Seoul') between 9 and 17; x text[];
begin
  if not exists (select 1 from safety_gate where worker_id = v_who and shift_at = v_sh and result = '통과') then
    select count(*) into v_n from safety_gate where worker_id = v_who and shift_at = v_sh;
    x := fn_gate_items();
    if v_n = 0 and random() < 0.15 then x := array_remove(x, x[(array[1, 3, 4])[1 + floor(random() * 3)::int]]); end if;       -- 처음엔 가끔 하나 빠뜨린다
    perform fn_gate_camera(v_who, x, true);
    if cardinality(x) < 6 then return; end if;                                         -- 다시 입고 5분 뒤에 통과
  end if;
  for r in select * from v_safety_equipment where state <> '정상' loop
    if r.state = '조치 대기' then
      if r.at < now() - interval '15 minutes' then perform fn_safety_fix(r.check_id, v_mt, '조치하고 동작 확인'); end if;
    else
      v_ng := '{}';
      if r.state = '점검 전' and random() < 0.015 then select array_agg(name) into v_ng from (select name from safety_item where process is null or process = r.process order by random() limit 1) z; end if;
      perform fn_safety_check(r.equipment_id, v_who, v_ng, null);
    end if;
  end loop;
  if random() < 0.0018 then
    v_n := 1 + floor(random() * 6)::int;
    perform fn_near_report((array['가공실', '열처리실', 'AMR 통로', '필름포장실', '출하장', '세정실'])[v_n], null, (array['베임', '화상', '부딪힘', '베임', '떨어짐', '넘어짐'])[v_n],
      (array['파편 담는 통이 넘쳐 손에 닿을 뻔함', '로에서 나온 지그를 맨손으로 잡을 뻔함', '모퉁이에서 AMR과 부딪힐 뻔함', '필름 칼날 덮개가 열린 채였음', '쌓아 둔 박스가 기울어 있었음', '바닥 물기에 미끄러질 뻔함'])[v_n], v_who, true);
  end if;
  if v_day then
    for r in select * from near_miss where auto and status <> '완료' loop
      if r.status = '접수' and r.at < now() - interval '1 hour' then
        perform fn_near_assign(r.nm_id, 'W-601', case r.kind when '화상' then '상' when '부딪힘' then '상' when '베임' then '중' else '하' end,
          case r.kind when '부딪힘' then '생산기술' when '화상' then '제조' when '떨어짐' then '제조' else '보전' end, current_date + 3);
      elsif r.status = '조치 중' and r.assigned_at < now() - interval '20 hours' then
        perform fn_near_action(r.nm_id, case r.owner_dept when '생산기술' then 'W-501' when '제조' then 'W-201' else 'W-101' end,
          case r.kind when '부딪힘' then '모퉁이에 거울을 달고 AMR 속도를 낮춤' when '화상' then '방열 장갑 걸이를 로 앞으로 옮김' when '떨어짐' then '적재 높이 표시선을 붙임' when '넘어짐' then '배수 매트를 깔음' else '덮개 닫힘 확인을 작업 전 점검에 넣음' end);
      elsif r.status = '확인 대기' and r.action_at < now() - interval '2 hours' then perform fn_near_confirm(r.nm_id, 'W-601', true);
      end if;
    end loop;
  end if;
exception when others then raise warning '가상 공장 안전 실패: %', sqlerrm;
end $$;

do $$ declare src text; begin
  src := replace(pg_get_functiondef('fn_sim_tick()'::regprocedure), chr(13), '');
  if position('fn_sim_safety' in src) = 0 then
    if position('  perform fn_sim_clean();' in src) = 0 then raise exception '046: fn_sim_tick 에서 넣을 자리를 찾지 못했습니다'; end if;
    execute replace(src, '  perform fn_sim_clean();', '  perform fn_sim_safety();                                -- 안전복 · 작업 전 점검 · 아차사고' || chr(10) || '  perform fn_sim_clean();');
  end if;
end $$;

-- 가상 공장의 작업 시작을 고친다
--   ① 040에서 설명 글(--) 뒤에 붙어 무시되던 조건 두 개를 되살린다: 이번에 막힌 LOT과 품질 HOLD LOT은 건너뛴다 (안 그러면 같은 LOT을 계속 다시 시도한다)
--   ② 작업자는 예정 시각이 아니라 지금 교대 사람으로, 시작 시각은 안전복 확인 · 점검 뒤로 남긴다
create or replace function fn_safety_ready(p_worker text, p_equipment text) returns timestamptz language sql stable as $$
  select greatest((select min(at) from safety_gate where worker_id = p_worker and shift_at = fn_shift_start(now()) and result = '통과'),
                  (select max(at) from safety_check where equipment_id = p_equipment and shift_at = fn_shift_start(now()) and result = '정상'))
$$;
do $$ declare src text; r text[]; begin
  src := replace(pg_get_functiondef('fn_sim_flow()'::regprocedure), chr(13), '');
  if position('fn_safety_ready' in src) > 0 then return; end if;
  foreach r slice 1 in array array[
    ['-- 박스의 지그가 다 모이면 로에 넣는다 and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id)', '-- 박스의 지그가 다 모이면 로에 넣는다' || chr(10) || '            and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id)'],
    ['case when extract(hour from s.t) between 8 and 19 then ''W-001'' else ''W-002'' end);', 'case fn_shift_of(now()) when ''주간'' then ''W-001'' else ''W-002'' end);'],
    ['update process_history set started_at = s.t where', 'update process_history set started_at = greatest(s.t, fn_safety_ready(worker_id, equipment_id)) where'],
    ['update heat_run set started_at = s.t where', 'update heat_run set started_at = greatest(s.t, fn_safety_ready(case fn_shift_of(now()) when ''주간'' then ''W-001'' else ''W-002'' end, s.equipment_id)) where']] loop
    if position(r[1] in src) = 0 then raise exception '046: fn_sim_flow 에서 고칠 자리를 찾지 못했습니다: %', left(r[1], 60); end if;
    src := replace(src, r[1], r[2]);
  end loop;
  execute src;
end $$;

-- 7. 외부(anon)는 읽기만 -----------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['safety_gate', 'safety_item', 'safety_check', 'near_miss'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    execute format('grant select on %I to anon', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_safety_equipment, v_near_miss, v_safety_open to anon;
notify pgrst, 'reload schema';
