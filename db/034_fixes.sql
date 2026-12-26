-- =====================================================================
-- Display MES · 034 · 고치기
--   ① 작업 중에 설비가 멈췄던 LOT 은 [생산기술] 의견(계속 / 폐기)이 있어야 작업을 끝낼 수 있다
--   ② 위험 신호 추가: 가스 냄새, 사람 다침 · 끼임 · 감전 · 쓰러짐 (사람 관련이 맨 앞)
--   ③ 테스트 알람은 응답 · 복구 시간 집계에서 뺀다 (기록은 남긴다) · 응답 시간은 중앙값
--   ④ 납기를 넘겨 다 나간 수주 = '지연 완료'
--   ⑤ 수주 수량을 이미 채웠는데 원장을 더 입고하면 경고 (보충 투입은 예외)
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

-- ③ 테스트 표시 -------------------------------------------------------------------
alter table alarm add column if not exists is_test boolean not null default false;
alter table equipment_event add column if not exists is_test boolean not null default false;
update alarm set is_test = true where not is_test and (message like '%히터 온도 이탈 · 설비 정지%' or message like '%[시험]%');
update equipment_event set is_test = true where not is_test and reason like '히터 온도 이탈 · 설비 정지%';

create or replace function fn_alarm_test(p_equipment text default 'HT-02', p_msg text default '히터 온도 이탈 · 설비 정지') returns bigint language plpgsql as $$
declare v_id bigint;
begin
  update equipment set status = '정지', updated_at = now() where equipment_id = p_equipment;
  insert into equipment_event(equipment_id, from_status, to_status, reason, is_test) values (p_equipment, '가동', '정지', p_msg, true);
  insert into alarm(grade, source_module, equipment_id, message, is_test)
  values ('상', '설비 보전', p_equipment, p_equipment || ' ' || p_msg, true) returning alarm_id into v_id;
  return v_id;
end $$;

create or replace view v_alarm_response with (security_invoker = true) as
select alarm_id, grade, equipment_id, occurred_at,
       case when extract(hour from occurred_at at time zone 'Asia/Seoul') between 8 and 19 then '주간' else '야간' end as shift,
       acked_at, extract(epoch from acked_at - occurred_at) / 60.0 as ack_minutes, call_level as reached_level
from alarm where not is_test;

create or replace view v_stop_loss with (security_invoker = true) as
with s as (
  select e.equipment_id, e.occurred_at as stop_at,
         (select min(e2.occurred_at) from equipment_event e2
          where e2.equipment_id = e.equipment_id and e2.to_status = '가동' and e2.occurred_at > e.occurred_at) as run_at
  from equipment_event e where e.to_status = '정지' and not e.is_test
)
select s.equipment_id, s.stop_at, s.run_at,
       case when extract(hour from s.stop_at at time zone 'Asia/Seoul') between 8 and 19 then '주간' else '야간' end as shift,
       round(extract(epoch from coalesce(s.run_at, now()) - s.stop_at) / 60.0, 1) as stop_minutes,
       round(extract(epoch from coalesce(s.run_at, now()) - s.stop_at) / 3600.0 * coalesce(eq.std_cells_per_hour, 0))::int as lost_cells
from s join equipment eq using (equipment_id);

-- ② 위험 신호 ---------------------------------------------------------------------
alter table fault_safety_rule add column if not exists human boolean not null default false;
insert into fault_safety_rule(word, pattern, exclude, human) values
  ('가스 냄새', '가스냄새|가스내|가스(가|이)?(새|샌|누)|가스누', null, false),
  ('사람 다침', '다쳤|다침|다쳐|다친|부상|피(가|를)?(나|흘)|베였|베임|찔렸|찔림|화상', null, true),
  ('끼임', '끼임|끼였|끼었|끼어|꼈|협착', '(필름|지그|셀|유리|이물|먼지|트레이|종이|라벨|원장|롤|자재|나사)(이|가|은|는)?(자꾸|계속|또)?(끼임|끼였|끼었|끼어|꼈)', true),
  ('감전', '감전|전기(에|가)?(올랐|올라|맞았|통했)|찌릿', null, true),
  ('쓰러짐', '쓰러졌|쓰러짐|쓰러져|쓰러진|기절|실신|의식(이|을)?(없|잃)', '(지그|대차|적재|박스|랙|자재|트레이|선반)(이|가|은|는)?(다)?(쓰러졌|쓰러짐|쓰러져|쓰러진)', true)
on conflict (word) do update set pattern = excluded.pattern, exclude = excluded.exclude, human = excluded.human;

create or replace function fn_fault_safety(p_text text) returns text[] language sql stable as $$
  select coalesce(array_agg(r.word order by r.human desc, r.word), '{}')
  from fault_safety_rule r, (select regexp_replace(lower(coalesce(p_text, '')), '\s', '', 'g') as s) t
  where case when r.exclude is null then t.s else regexp_replace(t.s, r.exclude, '', 'g') end ~ r.pattern
$$;

alter table fault_report add column if not exists human boolean not null default false;      -- 사람이 다칠 수 있는 접수
do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_fault_report(text,text)'::regprocedure), chr(13), '');
  if position('human' in src) = 0 then
    src := replace(src, 'insert into fault_report(equipment_id, comment, category, team, matched, safety_words)', 'insert into fault_report(equipment_id, comment, category, team, matched, safety_words, human)');
    src := replace(src, 'c.category, c.team, c.matched, w) returning', 'c.category, c.team, c.matched, w, exists (select 1 from fault_safety_rule r where r.human and r.word = any(w))) returning');
    src := replace(src, '''[안전] '' ||', 'case when exists (select 1 from fault_safety_rule r where r.human and r.word = any(w)) then ''[인명] '' else ''[안전] '' end ||');
    if position('safety_words, human)' in src) = 0 or position('r.human and r.word = any(w))) returning' in src) = 0 or position('[인명]' in src) = 0 then
      raise exception 'fn_fault_report 패치 실패';
    end if;
    execute src;
  end if;
end $$;

-- ① 작업 중 정지 → 생산기술 의견 필수 ----------------------------------------------------
create or replace function fn_stop_since(p_process bigint) returns timestamptz language sql stable as $$      -- 의견이 필요한 정지 시각 (없으면 null)
  select x.stop_at from process_history p join equipment e on e.equipment_id = p.equipment_id
  cross join lateral (select coalesce((select max(v.occurred_at) from equipment_event v
                                       where v.equipment_id = p.equipment_id and v.to_status = '정지' and v.occurred_at >= p.started_at),
                                      case when e.status = '정지' then greatest(e.updated_at, p.started_at) end) as stop_at) x
  where p.id = p_process and p.ended_at is null and x.stop_at is not null
    and not exists (select 1 from stop_lot s where s.process_id = p.id and s.status = '계속 진행' and coalesce(s.approved_at, s.opinion_at) >= x.stop_at)
$$;

create or replace view v_stop_lot with (security_invoker = true) as
select p.id as process_id, p.lot_id, l.model_id, p.process, p.equipment_id, e.name as equipment_name, p.started_at,
       coalesce(n.since, s.opinion_at) as stop_at,
       case when p.process = '가공' then p.in_qty else (select count(*) from cell c where c.current_lot_id = p.lot_id and c.status in ('정상', '리워크')) end::int as cells,
       case when s.status = '승인 대기' then '승인 대기' when n.since is not null then '의견 대기' else '계속 진행' end as state,
       case when s.status = '승인 대기' then '품질' when n.since is not null then '생산기술' end as next_dept,
       s.id as stop_id, s.reason, s.opinion_at, l.order_no, e.status as equipment_status
from process_history p
join equipment e on e.equipment_id = p.equipment_id
join lot l on l.lot_id = p.lot_id
cross join lateral (select fn_stop_since(p.id) as since) n
left join lateral (select * from stop_lot x where x.process_id = p.id order by x.id desc limit 1) s on true
where p.ended_at is null and (n.since is not null or s.status = '승인 대기' or (e.status = '정지' and s.id is not null));

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_work_end(text,jsonb,text)'::regprocedure), chr(13), '');
  if position('fn_stop_since' in src) = 0 then
    src := regexp_replace(src, '(\n\s*if exists \(select 1 from stop_lot where process_id = v_id)', E'\n  if fn_stop_since(v_id) is not null and not exists (select 1 from stop_lot where process_id = v_id and status = ''승인 대기'') then\n    raise exception ''인터락: 작업 중에 설비가 멈췄던 LOT · [생산기술] 의견(계속 / 폐기)이 있어야 종료할 수 있습니다'';\n  end if;\\1');
    if position('fn_stop_since' in src) = 0 then raise exception 'fn_work_end 패치 실패'; end if;
    execute src;
  end if;
  src := replace(pg_get_functiondef('fn_sim_flow()'::regprocedure), chr(13), '');                -- 가상 공장도 의견 전에는 끝내지 않는다
  if position('fn_stop_since' in src) = 0 then
    src := replace(src, 'k.status = ''승인 대기'')', 'k.status = ''승인 대기'') and fn_stop_since(p.id) is null');
    src := replace(src, 'case when e.updated_at > p.started_at then e.updated_at end) as t', 'case when e.updated_at > p.started_at then e.updated_at end, (select max(k.opinion_at) from stop_lot k where k.process_id = p.id)) as t');
    if position('fn_stop_since' in src) = 0 or position('max(k.opinion_at)' in src) = 0 then raise exception 'fn_sim_flow 패치 실패'; end if;
    execute src;
  end if;
end $$;

create or replace function fn_sim_stop_lot() returns int language plpgsql as $$
declare v record; n int := 0; h int; v_big boolean;
begin
  for v in select x.* from v_stop_lot x where exists (select 1 from sim_slot s where s.lot_id = x.lot_id) or exists (select 1 from sim_rework r where r.lot_id = x.lot_id) loop
    begin
      h := abs(hashtext(v.process_id::text));
      v_big := exists (select 1 from alarm a where a.equipment_id = v.equipment_id and a.occurred_at >= v.stop_at - interval '1 minute' and a.message like '%부품 교체%');
      if v.state = '의견 대기' and v_big and v.stop_at < now() - interval '30 minutes' then              -- 큰 고장: 세 번에 두 번은 폐기
        if h % 3 < 2 then perform fn_stop_opinion(v.lot_id, 'W-501', '폐기', '정지 순간 이송 중이던 셀 손상 우려 · 정상과 구분 어려움');
        else perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '검사 시작 전에 멈춤 · 셀 손상 없음'); end if;
      elsif v.state = '의견 대기' and not v_big and v.stop_at < now() - interval '15 minutes' then       -- 짧은 정지: 확인하고 계속
        perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '짧은 정지 · 셀 손상 없음 확인');
      elsif v.state = '승인 대기' and v.opinion_at < now() - interval '20 minutes' then
        perform fn_stop_approve(v.lot_id, case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end, true, '표본 확인 · 의견대로 폐기');
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '멈춘 LOT 처리 실패 %: %', v.lot_id, sqlerrm; end;
  end loop;
  return n;
end $$;

-- ④ 지연 완료 ---------------------------------------------------------------------
create or replace view v_order_progress with (security_invoker = true) as
with g as (                                              -- 수주 × 지금 담긴 LOT (REWORK LOT 으로 나간 셀도 원래 수주로)
  select l.order_no, ce.current_lot_id, count(*)::int as cells,
         count(*) filter (where ce.status = '출하')::int as shipped,
         count(*) filter (where ce.status in ('정상', '리워크', 'B급 대기'))::int as wip
  from lot l join cell ce using (lot_id) where l.order_no is not null group by 1, 2
), c as (
  select order_no, sum(cells)::int as cells, sum(shipped)::int as shipped, sum(wip)::int as wip from g group by 1
), n as (
  select order_no, count(*)::int as lots, max(created_at) as last_lot_at from lot where order_no is not null group by 1
), d as (                                                -- 누적 출하가 수주 수량을 채운 시각
  select x.order_no, min(x.ended_at) as done_at
  from (select g.order_no, p.ended_at, sum(g.shipped) over (partition by g.order_no order by p.ended_at, g.current_lot_id) as acc
        from g join process_history p on p.lot_id = g.current_lot_id and p.process = '포장·출하' and p.ended_at is not null where g.shipped > 0) x
  join sales_order s on s.order_no = x.order_no and x.acc >= s.order_qty group by 1
)
select s.order_no, s.customer_id, s.model_id, s.order_qty, s.due_date, s.created_at,
       coalesce(n.lots, 0) as lots, coalesce(c.shipped, 0) as shipped, coalesce(c.wip, 0) as wip,
       greatest(s.order_qty - coalesce(c.shipped, 0), 0) as remaining,
       least(round(100.0 * coalesce(c.shipped, 0) / s.order_qty, 1), 100) as progress_pct,
       case when s.canceled then '취소'
            when coalesce(c.shipped, 0) >= s.order_qty then case when d.done_at::date > s.due_date then '지연 완료' else '출하 완료' end
            when s.due_date < current_date then '지연'
            when coalesce(n.lots, 0) > 0 then '생산 중' else '접수' end as status,
       d.done_at
from sales_order s left join n using (order_no) left join c using (order_no) left join d using (order_no);

-- ⑤ 수주 수량을 넘기는 입고 경고 ------------------------------------------------------------
create or replace function fn_receive_check(p_order text) returns text language sql stable as $$             -- 넘기면 경고 문장, 아니면 null
  select case when h.have >= o.order_qty then format('수주 %s은(는) 이미 %s셀이 투입되어 수주 수량 %s셀을 채웠습니다 (폐기 · 파손 제외)', o.order_no, h.have, o.order_qty) end
  from sales_order o cross join lateral (
    select coalesce(sum(case when exists (select 1 from cell c where c.lot_id = l.lot_id)
                             then (select count(*) from cell c where c.lot_id = l.lot_id and c.status not in ('폐기', '파손', '불량'))
                             when l.status = '완료' then 0 else l.sheet_count * 10 end), 0)::int as have
    from lot l where l.order_no = o.order_no) h
  where o.order_no = p_order
$$;
drop function if exists fn_receive_for_order(text);
create or replace function fn_receive_for_order(p_order text, p_over_ok boolean default false) returns text language plpgsql as $$
declare o record; v_warn text;
begin
  select * into o from sales_order where order_no = p_order;
  if o is null then raise exception '수주 %이 없습니다', p_order; end if;
  if o.canceled then raise exception '취소된 수주입니다'; end if;
  v_warn := fn_receive_check(p_order);
  if v_warn is not null and not coalesce(p_over_ok, false) then raise exception '경고: % · 그래도 넣으려면 확인란을 체크하세요', v_warn; end if;
  return fn_receive_lot(o.model_id, o.order_no);
end $$;
