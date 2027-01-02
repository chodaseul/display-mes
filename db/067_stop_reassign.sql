-- 067 멈춘 설비 안의 LOT: 폐기 / 계속 / 다른 설비로 다시 투입
-- [생산기술]이 셀 상태를 보고 고른다. '재투입'이면 [생산관리]나 [반장]이 보낼 설비를 고르고, 그 설비에서 이어서 작업한다.
-- 사람이 설비를 골라도 인터락(전용 설비 · 작업 중 · 잡체인지 · 청소 · 온도 이탈 · 파편 · 품질 HOLD)은 그대로 본다.
-- 열처리는 막는다: 가열이 한 번 들어간 셀을 다시 넣으면 두 번 열처리가 된다 (가정).
-- 작업이력은 한 줄을 이어서 쓴다(투입 수량이 두 번 잡히지 않게). 원래 설비와 옮긴 설비는 stop_lot 과 비고에 남는다.
alter table stop_lot add column if not exists to_equipment text references equipment(equipment_id);
alter table stop_lot drop constraint if exists stop_lot_opinion_check;
alter table stop_lot add constraint stop_lot_opinion_check check (opinion in ('폐기', '계속', '재투입'));
alter table stop_lot drop constraint if exists stop_lot_status_check;
alter table stop_lot add constraint stop_lot_status_check check (status in ('승인 대기', '폐기 완료', '계속 진행', '배정 대기', '다시 투입', '의견 바꿈'));

CREATE OR REPLACE FUNCTION public.fn_stop_since(p_process bigint)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
AS $function$      -- 의견이 필요한 정지 시각 (없으면 null)
  select x.stop_at from process_history p join equipment e on e.equipment_id = p.equipment_id
  cross join lateral (select coalesce((select max(v.occurred_at) from equipment_event v
                                       where v.equipment_id = p.equipment_id and v.to_status = '정지' and v.occurred_at >= p.started_at),
                                      case when e.status = '정지' then greatest(e.updated_at, p.started_at) end) as stop_at) x
  where p.id = p_process and p.ended_at is null and x.stop_at is not null
    and not exists (select 1 from stop_lot s where s.process_id = p.id and s.status in ('계속 진행', '다시 투입') and coalesce(s.approved_at, s.opinion_at) >= x.stop_at)
$function$;

create or replace view v_stop_lot with (security_invoker = true) as
select p.id as process_id, p.lot_id, l.model_id, p.process, p.equipment_id, e.name as equipment_name, p.started_at,
       coalesce(n.since, s.opinion_at) as stop_at,
       (case when p.process = '가공' then p.in_qty::bigint else (select count(*) from cell c where c.current_lot_id = p.lot_id and c.status in ('정상', '리워크')) end)::int as cells,
       case when s.status = '승인 대기' then '승인 대기' when s.status = '배정 대기' then '설비 배정 대기' when n.since is not null then '의견 대기' else '계속 진행' end as state,
       case when s.status = '승인 대기' then '품질' when s.status = '배정 대기' then '생산관리 · 반장' when n.since is not null then '생산기술' end as next_dept,
       s.id as stop_id, s.reason, s.opinion_at, l.order_no, e.status as equipment_status
from process_history p join equipment e on e.equipment_id = p.equipment_id join lot l on l.lot_id = p.lot_id
cross join lateral (select fn_stop_since(p.id) as since) n
left join lateral (select x.* from stop_lot x where x.process_id = p.id order by x.id desc limit 1) s on true
where p.ended_at is null and (n.since is not null or s.status in ('승인 대기', '배정 대기') or (e.status = '정지' and s.id is not null));

create or replace function fn_stop_opinion(p_lot text, p_worker text, p_opinion text, p_reason text) returns text language plpgsql as $$
declare v record;
begin
  perform 1 from lot where lot_id = p_lot for update;
  select * into v from v_stop_lot where lot_id = p_lot;
  if v.lot_id is null then raise exception 'LOT %은(는) 멈춘 설비 안에 있지 않습니다', p_lot; end if;
  if v.state = '승인 대기' then raise exception '이미 폐기 의견이 올라가 [품질] 승인을 기다리는 중입니다'; end if;
  if p_opinion is null or p_opinion not in ('폐기', '계속', '재투입') then raise exception '의견은 폐기, 계속, 재투입 중 하나입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '의견을 낸 사람을 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '근거를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['생산기술'], '멈춘 LOT 판단');
  if p_opinion = '재투입' and v.process = '열처리' then raise exception '인터락: 열처리는 다른 로에 다시 넣을 수 없습니다 (두 번 열처리) · 폐기 또는 계속을 고르세요'; end if;
  update stop_lot set status = '의견 바꿈' where process_id = v.process_id and status = '배정 대기';
  insert into stop_lot(process_id, lot_id, process, equipment_id, opinion, opinion_by, reason, status)
  values (v.process_id, p_lot, v.process, v.equipment_id, p_opinion, p_worker, btrim(p_reason), case p_opinion when '폐기' then '승인 대기' when '재투입' then '배정 대기' else '계속 진행' end);
  return p_lot || case p_opinion when '폐기' then ' · 폐기 의견 · 다음: [품질] 승인' when '재투입' then ' · 다른 설비로 다시 투입 · 다음: [생산관리] 또는 [반장]이 설비 배정' else ' · 계속 진행 · 설비가 복구되면 이어서 작업' end;
end $$;

-- 그 설비로 보낼 수 있는지 (막히면 이유를 그대로 올린다)
create or replace function fn_stop_target_check(p_lot text, p_equipment text) returns void language plpgsql stable as $$
declare e equipment%rowtype; v text;
begin
  select * into e from equipment where equipment_id = p_equipment;
  if e.equipment_id is null or e.process <> (select process from process_history where lot_id = p_lot and ended_at is null) then raise exception '인터락: %은(는) 이 공정의 설비가 아닙니다', p_equipment; end if;
  if p_equipment = (select equipment_id from process_history where lot_id = p_lot and ended_at is null) then raise exception '인터락: 지금 들어 있는 설비입니다'; end if;
  if e.status = '정지' then raise exception '인터락: % 정지 중', p_equipment; end if;
  perform fn_check_qhold(p_lot);
  perform fn_check_equipment(p_lot, p_equipment);
  perform fn_check_shard(p_equipment); perform fn_check_clean(p_equipment); perform fn_check_sensor(p_equipment);
  select lot_id into v from amr_move where to_equipment = p_equipment and arrived_at is null limit 1;
  if v is not null then raise exception '인터락: AMR이 다른 LOT을 %(으)로 옮기는 중입니다 (%)', p_equipment, v; end if;
end $$;

create or replace function fn_stop_targets(p_lot text) returns table(equipment_id text, name text, ok boolean, why text) language plpgsql stable as $$
declare e record;
begin
  for e in select q.equipment_id as id, q.name as nm from equipment q join process_history p on p.lot_id = p_lot and p.ended_at is null and p.process = q.process where q.equipment_id <> p.equipment_id and (q.active or q.spare) order by q.equipment_id loop
    equipment_id := e.id; name := e.nm;
    begin perform fn_stop_target_check(p_lot, e.id); ok := true; why := null;
    exception when others then ok := false; why := regexp_replace(sqlerrm, '^인터락: ', ''); end;
    return next;
  end loop;
end $$;

create or replace function fn_stop_reassign(p_lot text, p_equipment text, p_worker text) returns text language plpgsql as $$
declare s stop_lot%rowtype; p process_history%rowtype; w worker%rowtype; v_from text; v_to text;
begin
  perform 1 from lot where lot_id = p_lot for update;
  perform 1 from equipment where equipment_id = p_equipment for update;                             -- 같은 설비에 두 LOT을 동시에 배정하지 않게
  select x.* into s from stop_lot x where x.lot_id = p_lot and x.status = '배정 대기' for update;
  if s.id is null then raise exception 'LOT % · 먼저 [생산기술]의 재투입 의견이 필요합니다', p_lot; end if;
  select * into w from worker where worker_id = nullif(btrim(p_worker), '') and active;
  if w.worker_id is null then raise exception '배정하는 사람을 선택하세요'; end if;
  if not (w.dept = '생산관리' or w.role = '반장') then raise exception '권한: 설비 배정은 생산관리 · 반장 담당입니다 (선택한 사람: [%] %)', w.dept, w.role; end if;
  select * into p from process_history where id = s.process_id for update;
  if p.ended_at is not null then raise exception '이미 끝난 작업입니다'; end if;
  if p.status = 'HOLD' then raise exception '인터락: HOLD 중인 LOT입니다 · 재개한 뒤 배정하세요'; end if;
  perform fn_stop_target_check(p_lot, p_equipment);
  select name into v_from from equipment where equipment_id = p.equipment_id; select name into v_to from equipment where equipment_id = p_equipment;
  update process_history set equipment_id = p_equipment, hold_min = hold_min + greatest(0, round(extract(epoch from now() - p.started_at) / 60.0 - hold_min, 1)),      -- 멈춰 있던 시간은 작업시간에서 뺀다
         note = concat_ws(' / ', note, '설비 정지: ' || v_from || ' → ' || v_to || ' 다시 투입') where id = p.id;
  update stop_lot set status = '다시 투입', to_equipment = p_equipment, approved_by = p_worker, approved_at = now(), approve_note = v_to || '에 배정' where id = s.id;
  return p_lot || ' · ' || v_from || ' → ' || v_to || ' 다시 투입 · 지금부터 작업 중';
end $$;

CREATE OR REPLACE FUNCTION public.fn_sim_stop_lot()
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare v record; n int := 0; h int; v_big boolean; v_to text;
begin
  for v in select x.* from v_stop_lot x where exists (select 1 from sim_slot s where s.lot_id = (select box_id from lot where lot_id = x.lot_id)) or exists (select 1 from sim_rework r where r.lot_id = x.lot_id) loop
    begin
      h := abs(hashtext(v.process_id::text));
      v_big := exists (select 1 from alarm a where a.equipment_id = v.equipment_id and a.occurred_at >= v.stop_at - interval '1 minute' and a.message like '%부품 교체%');
      if v.state = '의견 대기' and v_big and v.stop_at < now() - interval '30 minutes' then              -- 큰 고장: 세 번에 두 번은 폐기
        if true then perform fn_stop_opinion(v.lot_id, 'W-501', '폐기', '정지 순간 이송 중이던 셀 손상 우려 · 정상과 구분 어려움');
        else perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '검사 시작 전에 멈춤 · 셀 손상 없음'); end if;
      elsif v.state = '의견 대기' and not v_big and v.stop_at < now() - interval '15 minutes' then       -- 짧은 정지: 확인하고 계속
        perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '짧은 정지 · 셀 손상 없음 확인');
      elsif v.state = '승인 대기' and v.opinion_at < now() - interval '20 minutes' then
        perform fn_stop_approve(v.lot_id, fn_on('품질', now()), true, '표본 확인 · 의견대로 폐기');
      elsif v.state = '설비 배정 대기' and v.opinion_at < now() - interval '20 minutes' then             -- 사람이 안 고르면 빈 설비로, 없는데 복구됐으면 그대로 이어서
        v_to := (select t.equipment_id from fn_stop_targets(v.lot_id) t where t.ok order by t.equipment_id limit 1);
        if v_to is not null then perform fn_stop_reassign(v.lot_id, v_to, 'W-301');
        elsif v.equipment_status <> '정지' then perform fn_stop_opinion(v.lot_id, 'W-501', '계속', '보낼 설비가 없고 원래 설비가 복구됨');
        else continue; end if;
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '멈춘 LOT 처리 실패 %: %', v.lot_id, sqlerrm; end;
  end loop;
  return n;
end $function$;

do $$ declare f text; r text; begin
  foreach f in array array['fn_stop_reassign(text,text,text)', 'fn_stop_target_check(text,text)', 'fn_stop_targets(text)'] loop
    execute 'revoke execute on function ' || f || ' from public';
    foreach r in array array['anon', 'authenticated'] loop
      if exists (select 1 from pg_roles where rolname = r) then execute format('revoke execute on function %s from %I', f, r); end if;
    end loop;
  end loop;
end $$;
