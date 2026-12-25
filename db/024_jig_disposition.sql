-- =====================================================================
-- Display MES · 024 · 지그 판정 · 처리 결정 · 폐기 승인 (역할을 원칙대로 나눔)
--   세척 [제조] → 틀어짐 검사 · 판정 [품질]
--     합격   → 투입 가능 (품질 판정으로 끝, 따로 승인 없음)
--     불합격 → 사용 금지 · 격리 (즉시, 승인 기다리지 않음)
--   → 처리 결정 [생산기술]: 수리 / 폐기 요청
--       수리 → 수리 완료 [보전] → 다시 검사 대기 (품질 재판정)
--       폐기 요청 → 최종 승인 [생산관리] → 폐기 (자산) · 새 지그 입고(입고 검사 대기) / 반려 → 다시 처리 결정
--   함수마다 담당 부서를 확인한다 (다른 부서는 버튼을 눌러도 막힘)
-- 선행: 022. 다시 실행해도 안전하다 (기존 검사 기록은 지우지 않는다).
-- =====================================================================

set lock_timeout = '20s';

-- 1. 생산기술 담당 · 상태값
alter table worker drop constraint if exists worker_role_check;
alter table worker add constraint worker_role_check check (role in ('작업자','정비','반장','관리자','품질','생산기술'));
insert into worker(worker_id, name, role, dept) values ('W-501', '[생산기술] 서지호 프로', '생산기술', '생산기술')
on conflict (worker_id) do nothing;

alter table carrier drop constraint if exists carrier_status_check;
alter table carrier add constraint carrier_status_check check (status in
  ('사용 중','세척 대기','세척 중','검사 대기','사용 가능','사용 금지','수리 중','폐기'));

-- 2. 처리 결정 기록
create table if not exists jig_disposition (
  id            bigint generated always as identity primary key,
  carrier_id    text not null references carrier(carrier_id),
  inspection_id bigint references jig_inspection(id),
  decision      text not null check (decision in ('수리','폐기')),
  reason        text,
  decided_by    text not null references worker(worker_id),
  decided_at    timestamptz not null default now(),
  status        text not null check (status in ('수리 중','수리 완료','폐기 승인 대기','폐기','반려')),
  done_by       text references worker(worker_id),     -- 수리 완료
  done_at       timestamptz,
  approved_by   text references worker(worker_id),     -- 폐기 승인 / 반려
  approved_at   timestamptz,
  reject_reason text
);
create index if not exists ix_jig_disposition_carrier on jig_disposition(carrier_id, id desc);
grant select on jig_disposition to anon;
alter table jig_disposition enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'jig_disposition' and policyname = 'dashboard_read') then
    create policy dashboard_read on jig_disposition for select to anon using (true);
  end if;
end $$;

create or replace function fn_need_dept(p_worker text, p_dept text[], p_what text) returns void language plpgsql as $$
declare d text;
begin
  select dept into d from worker where worker_id = p_worker and active;
  if d is null then raise exception '작업자 %이(가) 없습니다', p_worker; end if;
  if not (d = any(p_dept)) then
    raise exception '권한: %은(는) % 담당입니다 (선택한 사람: [%])', p_what, array_to_string(p_dept, ' · '), d;
  end if;
end $$;

-- 3. 검사: 합격은 판정으로 끝 (반장 자동 승인 없앰)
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
  return new;
end $$;

drop function if exists fn_inspect_carrier(text, numeric, numeric);
create or replace function fn_inspect_carrier(p_carrier text, p_skew numeric, p_limit numeric default 1.00, p_inspector text default null)
returns text language plpgsql as $$
declare v_result text := case when p_skew <= p_limit then '합격' else '불합격' end;
begin
  if p_inspector is not null then perform fn_need_dept(p_inspector, array['품질'], '틀어짐 검사 · 판정'); end if;
  if (select status from carrier where carrier_id = p_carrier) <> '검사 대기' then
    raise exception '지그 %은(는) 검사 대기 상태가 아닙니다', p_carrier;
  end if;
  insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspector_id) values (p_carrier, p_skew, p_limit, v_result, p_inspector);
  update carrier set status = case when v_result = '합격' then '사용 가능' else '사용 금지' end, updated_at = now()
  where carrier_id = p_carrier;
  if v_result = '불합격' then
    insert into alarm(grade, source_module, carrier_id, message)
    values ('하', '지그 관리', p_carrier, p_carrier || ' 틀어짐 ' || p_skew || 'mm · 기준 초과 · 사용 금지(격리) · 생산기술 처리 결정 대기');
  end if;
  return v_result;
end $$;

-- 4. 처리 결정 [생산기술] · 수리 완료 [보전 · 생산기술] · 폐기 승인/반려 [생산관리]
create or replace function fn_jig_decide(p_carrier text, p_decision text, p_worker text, p_reason text default null)
returns text language plpgsql as $$
declare v_insp bigint;
begin
  perform fn_need_dept(p_worker, array['생산기술'], '수리 / 폐기 결정');
  if (select status from carrier where carrier_id = p_carrier) <> '사용 금지' then
    raise exception '지그 %은(는) 사용 금지 상태가 아닙니다', p_carrier;
  end if;
  if exists (select 1 from jig_disposition where carrier_id = p_carrier and status in ('수리 중', '폐기 승인 대기')) then
    raise exception '지그 %은(는) 이미 처리 중입니다', p_carrier;
  end if;
  select id into v_insp from jig_inspection where carrier_id = p_carrier order by inspected_at desc limit 1;
  update alarm set status = '해제', cleared_at = now()                    -- 격리 알림은 처리 결정으로 닫는다
  where carrier_id = p_carrier and source_module = '지그 관리' and status <> '해제';
  insert into jig_disposition(carrier_id, inspection_id, decision, reason, decided_by, status)
  values (p_carrier, v_insp, p_decision, p_reason, p_worker, case p_decision when '수리' then '수리 중' else '폐기 승인 대기' end);
  if p_decision = '수리' then
    update carrier set status = '수리 중', updated_at = now() where carrier_id = p_carrier;
    return p_carrier || ' 수리로 보냄';
  end if;
  return p_carrier || ' 폐기 요청 · 생산관리 승인 대기';
end $$;

create or replace function fn_jig_repair_done(p_carrier text, p_worker text)
returns text language plpgsql as $$
begin
  perform fn_need_dept(p_worker, array['보전', '생산기술'], '수리 완료');
  update jig_disposition set status = '수리 완료', done_by = p_worker, done_at = now()
  where carrier_id = p_carrier and status = '수리 중';
  if not found then raise exception '지그 %은(는) 수리 중이 아닙니다', p_carrier; end if;
  update carrier set status = '검사 대기', updated_at = now() where carrier_id = p_carrier;
  return p_carrier || ' 수리 완료 · 품질 재검사 대기';
end $$;

-- 새 지그 입고 (폐기 보충) → 입고 검사 대기
create or replace function fn_jig_add(p_count int default 1) returns text language plpgsql as $$
declare v_n int; v_ids text[] := '{}'; v text;
begin
  select coalesce(max(substring(carrier_id from 3)::int), 0) into v_n from carrier where carrier_id ~ '^J-\d+$';
  for i in 1..p_count loop
    v := 'J-' || lpad((v_n + i)::text, 4, '0');
    insert into carrier(carrier_id, use_count, status, updated_at) values (v, 0, '검사 대기', now());
    v_ids := v_ids || v;
  end loop;
  return array_to_string(v_ids, ', ');
end $$;

create or replace function fn_jig_scrap_approve(p_disposition bigint, p_worker text, p_approve boolean default true, p_reason text default null)
returns text language plpgsql as $$
declare d record; v_new text;
begin
  perform fn_need_dept(p_worker, array['생산관리'], '지그 폐기 최종 승인');
  select * into d from jig_disposition where id = p_disposition;
  if d.id is null or d.status <> '폐기 승인 대기' then raise exception '폐기 승인 대기 건이 아닙니다'; end if;
  if p_approve then
    update jig_disposition set status = '폐기', approved_by = p_worker, approved_at = now() where id = p_disposition;
    update carrier set status = '폐기', updated_at = now() where carrier_id = d.carrier_id;
    v_new := fn_jig_add(1);
    return d.carrier_id || ' 폐기 승인 · 새 지그 ' || v_new || ' 입고 (입고 검사 대기)';
  end if;
  update jig_disposition set status = '반려', approved_by = p_worker, approved_at = now(), reject_reason = p_reason where id = p_disposition;
  return d.carrier_id || ' 폐기 반려 · 생산기술 처리 결정 다시';
end $$;

-- 5. 지난 사용 금지 지그 정리 (12시간 넘은 건은 처리가 끝난 것으로, 최근 건은 진행 중으로)
do $$
declare r record; v_dec text; v_t timestamptz; v_id bigint; v_new text;
begin
  if exists (select 1 from jig_disposition) then return; end if;
  for r in select c.carrier_id, c.use_count, j.id as insp_id, j.skew_mm, j.inspected_at
           from carrier c
           join lateral (select id, skew_mm, inspected_at from jig_inspection x where x.carrier_id = c.carrier_id
                         order by inspected_at desc limit 1) j on true
           where c.status = '사용 금지' order by j.inspected_at loop
    continue when r.inspected_at > now() - interval '70 minutes';          -- 아주 최근 건은 처리 결정 대기로 둔다
    v_dec := case when r.use_count >= 175 or r.skew_mm > 1.15 then '폐기' else '수리' end;
    v_t := r.inspected_at + interval '1 hour';
    insert into jig_disposition(carrier_id, inspection_id, decision, reason, decided_by, decided_at, status)
    values (r.carrier_id, r.insp_id, v_dec,
            case v_dec when '폐기' then '사용 ' || r.use_count || '회 · 틀어짐 ' || r.skew_mm || 'mm → 수리해도 재발 가능성 높음'
                       else '틀어짐 ' || r.skew_mm || 'mm · 프레임 교정으로 복구 가능' end,
            'W-501', v_t, case v_dec when '수리' then '수리 중' else '폐기 승인 대기' end)
    returning id into v_id;
    if v_dec = '수리' then
      if v_t + interval '6 hours' < now() then                              -- 수리 완료 → 재검사 합격
        update jig_disposition set status = '수리 완료', done_by = case fn_shift_of(v_t + interval '6 hours') when '주간' then 'W-101' else 'W-102' end,
               done_at = v_t + interval '6 hours' where id = v_id;
        insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
        values (r.carrier_id, round((0.35 + random() * 0.3)::numeric, 2), 1.00, '합격', v_t + interval '8 hours');
        update carrier set status = '사용 가능', updated_at = v_t + interval '8 hours' where carrier_id = r.carrier_id;
      else
        update carrier set status = '수리 중', updated_at = v_t where carrier_id = r.carrier_id;
      end if;
    elsif v_t + interval '2 hours' < now() then                              -- 폐기 승인 · 새 지그 입고
      update jig_disposition set status = '폐기', approved_by = 'W-301', approved_at = v_t + interval '2 hours' where id = v_id;
      update carrier set status = '폐기', updated_at = v_t + interval '2 hours' where carrier_id = r.carrier_id;
      v_new := fn_jig_add(1);
      insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
      values (v_new, round((0.10 + random() * 0.15)::numeric, 2), 1.00, '합격', v_t + interval '5 hours');
      update carrier set status = '사용 가능', updated_at = v_t + interval '5 hours' where carrier_id = v_new;
    end if;
  end loop;
end $$;

-- 6. 가상 공장: 처리 결정 · 수리 · 폐기 승인도 시간에 맞춰
create or replace function fn_sim_jig_disposition() returns int language plpgsql as $$
declare r record; n int := 0; v_dec text;
begin
  -- 사용 금지 후 40~100분 → 생산기술 결정
  for r in select c.carrier_id, c.use_count, j.skew_mm from carrier c
           join lateral (select skew_mm, inspected_at from jig_inspection x where x.carrier_id = c.carrier_id order by inspected_at desc limit 1) j on true
           where c.status = '사용 금지'
             and not exists (select 1 from jig_disposition d where d.carrier_id = c.carrier_id and d.status in ('수리 중', '폐기 승인 대기'))
             and c.updated_at < now() - (40 + abs(hashtext(c.carrier_id)) % 60) * interval '1 minute' loop
    v_dec := case when r.use_count >= 175 or r.skew_mm > 1.15 then '폐기' else '수리' end;
    perform fn_jig_decide(r.carrier_id, v_dec, 'W-501',
      case v_dec when '폐기' then '사용 ' || r.use_count || '회 · 틀어짐 ' || r.skew_mm || 'mm → 수리해도 재발 가능성 높음'
                 else '틀어짐 ' || r.skew_mm || 'mm · 프레임 교정으로 복구 가능' end);
    n := n + 1;
  end loop;
  -- 수리 4~8시간 → 보전 수리 완료
  for r in select carrier_id from jig_disposition where status = '수리 중'
             and decided_at < now() - (240 + abs(hashtext(carrier_id)) % 240) * interval '1 minute' loop
    perform fn_jig_repair_done(r.carrier_id, case fn_shift_of(now()) when '주간' then 'W-101' else 'W-102' end);
    n := n + 1;
  end loop;
  -- 폐기 요청 1~3시간 → 생산관리 승인 (주간만)
  if fn_shift_of(now()) = '주간' then
    for r in select id from jig_disposition where status = '폐기 승인 대기'
               and decided_at < now() - (60 + abs(hashtext(id::text)) % 120) * interval '1 minute' loop
      perform fn_jig_scrap_approve(r.id, 'W-301', true);
      n := n + 1;
    end loop;
  end if;
  return n;
end $$;

do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_sim_jig_disposition' in src) = 0 then
    execute replace(src, 'perform fn_sim_jig_approve();', 'perform fn_sim_jig_disposition();');
  end if;
  -- 가상 공장의 지그 검사도 같은 검사 함수로 (품질 판정)
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_inspect_carrier(t.carrier_id' in src) = 0 then
    src := replace(src, 'insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
    select t.carrier_id, sk, 1.00, case when sk <= 1.00 then ''합격'' else ''불합격'' end, now()
    from (select round((0.20 + t.use_count / 250.0 + random() * 0.30)::numeric, 2) sk) z;
    update carrier set status = case when (select result from jig_inspection where carrier_id = t.carrier_id
                                            order by inspected_at desc limit 1) = ''합격'' then ''사용 가능'' else ''사용 금지'' end,
           updated_at = now()
    where carrier_id = t.carrier_id;',
      'perform fn_inspect_carrier(t.carrier_id, round((0.20 + t.use_count / 250.0 + random() * 0.30)::numeric, 2), 1.00,
                                case fn_shift_of(now()) when ''주간'' then ''W-401'' else ''W-402'' end);');
    execute src;
  end if;
end $$;

-- 7. 지그 한 개씩 보기: 판정 [품질] · 처리 결정 [생산기술] · 폐기 승인 [생산관리]
drop view if exists v_jig_status;
create view v_jig_status with (security_invoker = true) as
select c.carrier_id, c.status, c.use_count,
       case when c.status = '사용 금지' then coalesce(ji.inspected_at, c.updated_at) else c.updated_at end as status_since,
       case c.status
         when '사용 중'   then '라인 위 · ' || coalesce(l.status, '') || coalesce(' (' || cur.equipment_id || ')', '')
         when '세척 대기' then '세척 대기존'
         when '세척 중'   then '세정기 (CL-01)'
         when '검사 대기' then case when c.use_count = 0 and lu.lot_id is null then '입고 검사 대기 (새 지그)' else '치수(틀어짐) 검사 대기존' end
         when '사용 가능' then '투입 대기 랙'
         when '사용 금지' then '격리 랙'
         when '수리 중'   then '보전 수리실'
         when '폐기'      then '폐기 (반출)'
       end as location,
       lu.lot_id as last_lot, lu.used_at as last_used_at, h.equipment_id as last_furnace,
       ji.skew_mm, ji.limit_mm, ji.result as last_result, ji.inspected_at as last_inspected_at,
       case when c.status = '사용 중' then l.model_id end as model_now,
       l.model_id as last_model,
       ji.model_id as inspected_model,
       wi.name as inspector,
       case when c.status = '사용 금지' and (d.id is null or d.status in ('반려', '수리 완료') or d.decided_at < ji.inspected_at) then '처리 결정 대기'
            when c.status = '수리 중' then '수리 중'
            when c.status = '사용 금지' and d.status = '폐기 승인 대기' then '폐기 승인 대기'
            when c.status = '폐기' then '폐기 완료' end as disp_status,
       d.id as disp_id, d.decision, d.reason as disp_reason, wd.name as decided_by, d.decided_at,
       wr.name as repaired_by, d.done_at as repaired_at,
       wa.name as scrap_approver, d.approved_at as scrap_approved_at
from carrier c
left join lateral (select x.lot_id, s.valid_from as used_at
                   from slot_history s join cell x using (cell_id)
                   where s.carrier_id = c.carrier_id order by s.valid_from desc limit 1) lu on true
left join lot l on l.lot_id = lu.lot_id
left join lateral (select equipment_id from heat_run where lot_id = lu.lot_id limit 1) h on true
left join lateral (select equipment_id from process_history where lot_id = lu.lot_id and ended_at is null limit 1) cur on c.status = '사용 중'
left join lateral (select id, skew_mm, limit_mm, result, inspected_at, model_id, inspector_id
                   from jig_inspection j where j.carrier_id = c.carrier_id order by inspected_at desc limit 1) ji on true
left join lateral (select * from jig_disposition x where x.carrier_id = c.carrier_id order by x.id desc limit 1) d on true
left join worker wi on wi.worker_id = ji.inspector_id
left join worker wd on wd.worker_id = d.decided_by
left join worker wr on wr.worker_id = d.done_by
left join worker wa on wa.worker_id = d.approved_by;
grant select on v_jig_status to anon;
