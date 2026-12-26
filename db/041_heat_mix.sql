-- 041 열처리 회차 섞기: 기본은 같은 원장 박스의 지그만 한 회차에 넣는다.
--   예외 = 고객이 승인한 제품. [품질]이 승인 근거를 적어야 풀리고, 언제든 거둘 수 있다. 모델이 다르면 예외도 없다.
--   어느 지그가 로 안의 몇 번 자리에 있었는지 회차마다 남긴다.
create table if not exists heat_run_lot (
  heat_run_id text not null references heat_run on delete cascade, lot_id text not null references lot on delete cascade,
  slot_no smallint check (slot_no between 1 and 5), loaded_at timestamptz not null default now(),
  primary key (heat_run_id, lot_id), unique (heat_run_id, slot_no));
create index if not exists ix_heat_run_lot_lot on heat_run_lot(lot_id);
insert into heat_run_lot(heat_run_id, lot_id, slot_no, loaded_at)          -- 지난 기록: 자리를 적지 않던 때라 비워 둔다
  select distinct on (c.heat_run_id, c.lot_id) c.heat_run_id, c.lot_id, null::smallint, h.started_at from cell c join heat_run h using (heat_run_id) on conflict do nothing;

create table if not exists mix_approval (
  id bigint generated always as identity primary key, customer_id text not null references customer, basis text not null check (btrim(basis) <> ''),
  approved_by text not null references worker, approved_at timestamptz not null default now(),
  revoked_by text references worker, revoked_at timestamptz, revoke_reason text);
create unique index if not exists mix_approval_live on mix_approval(customer_id) where revoked_at is null;

create or replace function fn_mix_ok(p_model text) returns boolean language sql stable as $$
  select exists (select 1 from mix_approval a join model m using (customer_id) where m.model_id = p_model and a.revoked_at is null) $$;

create or replace function fn_mix_set(p_customer text, p_worker text, p_allow boolean, p_note text) returns text language plpgsql as $$
begin
  perform fn_need_dept(p_worker, array['품질'], '열처리 회차 섞기 예외');
  if coalesce(btrim(p_note), '') = '' then raise exception '%', case when p_allow then '고객 승인 근거를 적으세요 (문서 번호 · 승인 날짜 등)' else '예외를 거두는 이유를 적으세요' end; end if;
  if not exists (select 1 from customer where customer_id = p_customer) then raise exception '등록되지 않은 고객입니다: %', p_customer; end if;
  if p_allow then
    if exists (select 1 from mix_approval where customer_id = p_customer and revoked_at is null) then raise exception '이미 예외가 등록된 고객입니다'; end if;
    insert into mix_approval(customer_id, basis, approved_by) values (p_customer, btrim(p_note), p_worker);
    return p_customer || ' · 같은 모델이면 다른 박스의 지그를 한 회차에 넣을 수 있습니다';
  end if;
  update mix_approval set revoked_by = p_worker, revoked_at = now(), revoke_reason = btrim(p_note) where customer_id = p_customer and revoked_at is null;
  if not found then raise exception '등록된 예외가 없습니다'; end if;
  return p_customer || ' · 예외를 거뒀습니다 · 다음 회차부터 섞지 않습니다';
end $$;

-- 한 회차에 넣을 지그: 같은 박스 → (예외 고객이면) 지그가 모자란 다른 박스, 5개까지
create or replace function fn_sim_heat_load(p_lot text) returns text[] language sql stable as $$
  with me as (select * from lot where lot_id = p_lot),
  w as (select b.*, (b.box_id = me.box_id) as mine, count(*) over (partition by b.box_id) as n
        from lot b, me where b.model_id = me.model_id and b.status = '열처리' and not fn_lot_qhold(b.lot_id)
          and not exists (select 1 from process_history p where p.lot_id = b.lot_id and p.ended_at is null)
          and not exists (select 1 from lot s where s.box_id = b.box_id and s.status = '가공'))
  select coalesce(array_agg(lot_id order by mine desc, box_id, lot_id), array[p_lot])
  from (select * from w where mine or (n < 5 and jig_no is not null and fn_mix_ok(model_id)) order by mine desc, box_id, lot_id limit 5) x $$;

-- 회차에 같이 들어간 지그
create or replace view v_heat_run_load with (security_invoker = true) as
select x.heat_run_id, h.equipment_id, h.run_date, h.seq, h.started_at, h.ended_at, x.slot_no, x.lot_id, l.box_id, l.jig_no, l.model_id, l.status as now_at,
       (select s.carrier_id from cell c join slot_history s using (cell_id) where c.lot_id = x.lot_id order by s.valid_from limit 1) as carrier_id,
       n.cells, n.breaks, n.defects
from heat_run_lot x join heat_run h using (heat_run_id) join lot l on l.lot_id = x.lot_id
cross join lateral (select count(*)::int as cells, count(*) filter (where c.status = '파손')::int as breaks,
  count(*) filter (where exists (select 1 from inspection i where i.cell_id = c.cell_id and i.process = '외관검사' and i.result = '불량'))::int as defects
  from cell c where c.lot_id = x.lot_id) n;

create or replace view v_heat_run_dot with (security_invoker = true) as
 SELECT h.heat_run_id,
    h.equipment_id,
    h.run_date,
    h.seq,
    h.lot_id,
    h.started_at,
    h.clean_age,
    h.clean_cycle,
    h.clean_delay_id,
    h.clean_age > h.clean_cycle::numeric AS late,
    a.cells,
    COALESCE(d.n, 0::bigint)::integer AS dots,
    round(100.0 * COALESCE(d.n, 0::bigint)::numeric / NULLIF(a.cells, 0)::numeric, 3) AS dot_pct
   FROM heat_run h
     JOIN agg_heat_run a ON a.heat_run_id = h.heat_run_id
     LEFT JOIN ( SELECT c.heat_run_id,
            count(DISTINCT c.cell_id) AS n
           FROM inspection i
             JOIN cell c ON c.cell_id = i.cell_id
          WHERE i.process = '외관검사'::text AND i.result = '불량'::text AND i.defect_code = 'DOT'::text
          GROUP BY c.heat_run_id) d ON d.heat_run_id = h.heat_run_id
  WHERE h.clean_age IS NOT NULL AND (EXISTS ( SELECT 1
           FROM process_history p
             JOIN heat_run_lot b ON b.lot_id = p.lot_id
          WHERE b.heat_run_id = h.heat_run_id AND p.process = '외관검사'::text AND p.ended_at IS NOT NULL));

create or replace view v_defect_by_furnace_seq with (security_invoker = true) as
 SELECT h.equipment_id AS furnace,
    h.seq,
    sum(a.cells - a.breaks)::integer AS cells,
    sum(a.defects_live)::integer AS defects,
    round(100.0 * sum(a.defects_live)::numeric / NULLIF(sum(a.cells - a.breaks), 0)::numeric, 2) AS defect_pct,
    max(a.refreshed_at) AS refreshed_at
   FROM agg_heat_run a
     JOIN heat_run h ON h.heat_run_id = a.heat_run_id
  WHERE NOT (EXISTS ( SELECT 1
           FROM heat_run_lot x JOIN lot l ON l.lot_id = x.lot_id WHERE x.heat_run_id = h.heat_run_id AND l.status <> '완료'::text)) AND h.run_date >= (CURRENT_DATE - 30)
  GROUP BY h.equipment_id, h.seq
  ORDER BY h.equipment_id, h.seq;

create or replace view v_jig_status with (security_invoker = true) as
 SELECT c.carrier_id,
    c.status,
    c.use_count,
        CASE
            WHEN c.status = '사용 금지'::text THEN COALESCE(ji.inspected_at, c.updated_at)
            ELSE c.updated_at
        END AS status_since,
        CASE c.status
            WHEN '사용 중'::text THEN ('라인 위 · '::text || COALESCE(l.status, ''::text)) || COALESCE((' ('::text || cur.equipment_id) || ')'::text, ''::text)
            WHEN '세척 대기'::text THEN '세척 대기존'::text
            WHEN '세척 중'::text THEN '세정기 (CL-01)'::text
            WHEN '검사 대기'::text THEN
            CASE
                WHEN c.use_count = 0 AND lu.lot_id IS NULL THEN '입고 검사 대기 (새 지그)'::text
                ELSE '치수(틀어짐) 검사 대기존'::text
            END
            WHEN '사용 가능'::text THEN '투입 대기 랙'::text
            WHEN '사용 금지'::text THEN '격리 랙'::text
            WHEN '수리 중'::text THEN '보전 수리실'::text
            WHEN '폐기'::text THEN '폐기 (반출)'::text
            ELSE NULL::text
        END AS location,
    lu.lot_id AS last_lot,
    lu.used_at AS last_used_at,
    h.equipment_id AS last_furnace,
    ji.skew_mm,
    ji.limit_mm,
    ji.result AS last_result,
    ji.inspected_at AS last_inspected_at,
        CASE
            WHEN c.status = '사용 중'::text THEN l.model_id
            ELSE NULL::text
        END AS model_now,
    l.model_id AS last_model,
    ji.model_id AS inspected_model,
    wi.name AS inspector,
        CASE
            WHEN c.status = '사용 금지'::text AND (d.id IS NULL OR (d.status = ANY (ARRAY['반려'::text, '수리 완료'::text])) OR d.decided_at < ji.inspected_at) THEN '처리 결정 대기'::text
            WHEN c.status = '수리 중'::text THEN '수리 중'::text
            WHEN c.status = '사용 금지'::text AND d.status = '폐기 승인 대기'::text THEN '폐기 승인 대기'::text
            WHEN c.status = '폐기'::text THEN '폐기 완료'::text
            ELSE NULL::text
        END AS disp_status,
    d.id AS disp_id,
    d.decision,
    d.reason AS disp_reason,
    wd.name AS decided_by,
    d.decided_at,
    wr.name AS repaired_by,
    d.done_at AS repaired_at,
    wa.name AS scrap_approver,
    d.approved_at AS scrap_approved_at
   FROM carrier c
     LEFT JOIN LATERAL ( SELECT x.lot_id,
            s.valid_from AS used_at
           FROM slot_history s
             JOIN cell x USING (cell_id)
          WHERE s.carrier_id = c.carrier_id
          ORDER BY s.valid_from DESC
         LIMIT 1) lu ON true
     LEFT JOIN lot l ON l.lot_id = lu.lot_id
     LEFT JOIN LATERAL ( SELECT heat_run.equipment_id
           FROM heat_run JOIN heat_run_lot x ON x.heat_run_id = heat_run.heat_run_id
          WHERE x.lot_id = lu.lot_id
          ORDER BY heat_run.started_at DESC
         LIMIT 1) h ON true
     LEFT JOIN LATERAL ( SELECT process_history.equipment_id
           FROM process_history
          WHERE process_history.lot_id = lu.lot_id AND process_history.ended_at IS NULL
         LIMIT 1) cur ON c.status = '사용 중'::text
     LEFT JOIN LATERAL ( SELECT j.id,
            j.skew_mm,
            j.limit_mm,
            j.result,
            j.inspected_at,
            j.model_id,
            j.inspector_id
           FROM jig_inspection j
          WHERE j.carrier_id = c.carrier_id
          ORDER BY j.inspected_at DESC
         LIMIT 1) ji ON true
     LEFT JOIN LATERAL ( SELECT x.id,
            x.carrier_id,
            x.inspection_id,
            x.decision,
            x.reason,
            x.decided_by,
            x.decided_at,
            x.status,
            x.done_by,
            x.done_at,
            x.approved_by,
            x.approved_at,
            x.reject_reason
           FROM jig_disposition x
          WHERE x.carrier_id = c.carrier_id
          ORDER BY x.id DESC
         LIMIT 1) d ON true
     LEFT JOIN worker wi ON wi.worker_id = ji.inspector_id
     LEFT JOIN worker wd ON wd.worker_id = d.decided_by
     LEFT JOIN worker wr ON wr.worker_id = d.done_by
     LEFT JOIN worker wa ON wa.worker_id = d.approved_by;

create or replace view v_trace with (security_invoker = true) as
 SELECT q.qr_code,
    q.status AS qr_status,
    c.cell_id,
    c.lot_id,
    c.sheet_no,
    c.pos,
    c.status AS cell_status,
    h.heat_run_id,
    h.equipment_id AS furnace,
    h.run_date,
    h.seq,
    l.model_id,
    m.customer_id,
    c.current_lot_id,
    ( SELECT string_agg(rc.rlot_id, ' → '::text ORDER BY rc.assigned_at) AS string_agg
           FROM rework_lot_cell rc
          WHERE rc.cell_id = c.cell_id) AS rework_lots,
    l.box_id,
    l.jig_no,
    x.slot_no AS furnace_slot,
    ( SELECT count(DISTINCT b.box_id) FROM heat_run_lot y JOIN lot b ON b.lot_id = y.lot_id WHERE y.heat_run_id = c.heat_run_id)::integer AS run_boxes
   FROM qr_history q
     JOIN cell c USING (cell_id)
     JOIN lot l USING (lot_id)
     JOIN model m USING (model_id)
     LEFT JOIN heat_run h ON h.heat_run_id = c.heat_run_id
     LEFT JOIN heat_run_lot x ON x.heat_run_id = c.heat_run_id AND x.lot_id = c.lot_id;

CREATE OR REPLACE FUNCTION public.fn_check_equipment(p_lot text, p_equipment text)
 RETURNS void
 LANGUAGE plpgsql
AS $function$
declare v_model text; v_proc text; v_ok text; v_busy text;
begin
  select model_id, status into v_model, v_proc from lot where lot_id = p_lot;
  if exists (select 1 from equipment where equipment_id = p_equipment and spare and not active) then
    raise exception '인터락: %은(는) 예비 설비 (%) · [생산관리] 승인 → [보전] PM → [품질] 승인 뒤 투입', p_equipment, (select state from v_spare where equipment_id = p_equipment);
  end if;
  if not (select active from equipment where equipment_id = p_equipment) then
    raise exception '인터락: % 은(는) 지금 쓰지 않는 설비', p_equipment;
  end if;
  if exists (select 1 from model_equipment where equipment_id = p_equipment)
     and not exists (select 1 from model_equipment where equipment_id = p_equipment and model_id = v_model) then
    select string_agg(m.equipment_id, ', ' order by m.equipment_id) into v_ok
    from model_equipment m join equipment e using (equipment_id) where m.model_id = v_model and e.process = v_proc and e.active;
    raise exception '인터락: 모델 %은(는) % 투입 불가 · 전용 설비 %', v_model, p_equipment, coalesce(v_ok, '없음');
  end if;
  select lot_id into v_busy from process_history                  -- 하루 넘게 열려 있는 작업은 방치로 보고 막지 않는다
  where equipment_id = p_equipment and ended_at is null and started_at > now() - interval '24 hours'
    and not (v_proc = '열처리' and exists (select 1 from heat_run h where h.equipment_id = p_equipment and h.ended_at is null))   -- 열린 회차에 합류할 수 있는지는 fn_start_heat_run 이 판단한다
  limit 1;
  if v_busy is not null then raise exception '인터락: % 작업 중 (LOT %)', p_equipment, v_busy; end if;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_start_heat_run(p_lot text, p_equipment text, p_temp numeric DEFAULT 450)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare
  v_model text; v_seq int; v_run text; v_bad text; v_box text; v_at timestamptz; v_slot int; v_first text; v_fm text;
begin
  select model_id, box_id into v_model, v_box from lot where lot_id = p_lot;
  select h.heat_run_id, h.started_at, h.lot_id into v_run, v_at, v_first from heat_run h where h.equipment_id = p_equipment and h.ended_at is null
    and exists (select 1 from heat_run_lot x join process_history p on p.lot_id = x.lot_id and p.process = '열처리' and p.ended_at is null where x.heat_run_id = h.heat_run_id)
  order by h.started_at desc limit 1;
  if v_run is null then perform fn_check_clean(p_equipment);
  elsif fn_now() - v_at > interval '30 minutes' then raise exception '인터락: 회차 %은(는) 이미 열처리 중입니다 · 다음 회차에 넣으세요', v_run;
  else
    perform 1 from heat_run where heat_run_id = v_run for update;
    select count(*) + 1 into v_slot from heat_run_lot where heat_run_id = v_run;
    if v_slot > 5 then raise exception '인터락: 회차 %은(는) 지그 5개가 다 찼습니다', v_run; end if;
    if v_first <> v_box then                                       -- 다른 박스의 지그: 기본은 섞지 않는다
      select model_id into v_fm from raw_box where box_id = v_first;
      if v_fm <> v_model then raise exception '인터락: 다른 모델은 한 회차에 섞을 수 없습니다 (% · %)', v_fm, v_model; end if;
      if not fn_mix_ok(v_model) then
        raise exception '인터락: 다른 박스의 지그는 섞지 않는 것이 기본입니다 (회차 % = 박스 %) · 고객 승인이 있으면 [품질]이 예외를 등록하세요', v_run, v_first;
      end if;
    end if;
  end if;
  if v_model is null then raise exception 'LOT % 없음', p_lot; end if;

  if not exists (select 1 from model_equipment where model_id = v_model and equipment_id = p_equipment) then
    raise exception '인터락: 모델 %은(는) % 투입 불가', v_model, p_equipment;
  end if;

  select string_agg(distinct c.carrier_id, ',') into v_bad
  from slot_history h join carrier c using (carrier_id)
  join cell x on x.cell_id = h.cell_id
  where x.lot_id = p_lot and h.valid_to is null and c.status in ('사용 금지','검사 대기','세척 대기');
  if v_bad is not null then
    raise exception '인터락: 지그 % 상태 불가 (세척·검사 전이거나 사용 금지)', v_bad;
  end if;

  if v_run is null then                                            -- 박스의 첫 지그가 회차를 만들고, 나머지 지그는 그 회차에 합류
  select coalesce(max(seq), 0) + 1 into v_seq
  from heat_run where equipment_id = p_equipment and run_date = current_date;
  v_run := p_equipment || '-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_seq::text, 2, '0');

  insert into heat_run(heat_run_id, equipment_id, run_date, seq, lot_id, temp_set)
  values (v_run, p_equipment, current_date, v_seq, v_box, p_temp);
  end if;
  insert into heat_run_lot(heat_run_id, lot_id, slot_no) values (v_run, p_lot, coalesce(v_slot, 1)) on conflict do nothing;      -- 로 안의 자리
  update cell set heat_run_id = v_run, current_process = '열처리' where lot_id = p_lot and status = '정상';
  update lot set status = '열처리' where lot_id = p_lot;
  return v_run;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_work_end(p_lot text, p_defects jsonb DEFAULT '{}'::jsonb, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare
  v_id bigint; v_proc text; v_in int; v_out int; v_loss int; v_bq int; v_start timestamptz; k text; v_extra text := ''; v_next text;
begin
  select id, process, in_qty, started_at into v_id, v_proc, v_in, v_start
  from process_history where lot_id = p_lot and ended_at is null;
  if v_id is null then raise exception '작업 중이 아니다. 먼저 작업 시작'; end if;
  if (select status from process_history where id = v_id) = 'HOLD' then raise exception 'HOLD 중. 재개 후 종료'; end if;
  if fn_stop_since(v_id) is not null and not exists (select 1 from stop_lot where process_id = v_id and status = '승인 대기') then
    raise exception '인터락: 작업 중에 설비가 멈췄던 LOT · [생산기술] 의견(계속 / 폐기)이 있어야 종료할 수 있습니다';
  end if;
  if exists (select 1 from stop_lot where process_id = v_id and status = '승인 대기') then raise exception '인터락: 폐기 의견이 올라간 LOT · [품질] 승인 또는 반려 뒤에 종료'; end if;

  if v_proc = '가공' then
    v_out := fn_load_cells(p_lot);
    v_extra := format(' · 셀 %s개 생성 · 지그 %s개 배정', v_out, ceil(v_out / 100.0));
  end if;
  if coalesce(p_defects, '{}'::jsonb) <> '{}'::jsonb then
    raise exception '불량은 개수로 넣을 수 없습니다 · 검사기가 셀별(지그 좌석 / QR)로 보냅니다';
  end if;
  if v_proc in ('외관검사', '포장검사') and not exists (select 1 from insp_run where process_id = v_id) and coalesce(current_setting('mes.src', true), '') = '스캔' then
    raise exception '검사기 결과가 아직 없습니다';
  end if;
  perform fn_entry(p_lot, v_proc, '종료', coalesce(nullif(current_setting('mes.worker', true), ''), (select worker_id from process_history where id = v_id)));

  if v_proc = '열처리' then
    update heat_run h set ended_at = now() where h.heat_run_id = (select heat_run_id from cell where lot_id = p_lot and heat_run_id is not null limit 1) and h.ended_at is null
      and not exists (select 1 from process_history x join heat_run_lot b on b.lot_id = x.lot_id where b.heat_run_id = h.heat_run_id and x.process = '열처리' and x.ended_at is null and x.status <> 'HOLD' and x.lot_id <> p_lot);   -- 마지막 지그가 나오면 회차 종료
  elsif v_proc = '필름포장' then
    v_extra := ' · QR ' || fn_film_pack_lot(p_lot) || '개 발번 · 지그 세척 대기로';
  elsif v_proc = '포장·출하' then
    v_extra := ' · 출하 ' || fn_ship_lot(p_lot) || '셀';
  end if;

  select count(*) into v_out from cell where current_lot_id = p_lot and status in ('정상', '리워크', '출하');
  v_bq := 0;
  if v_proc = '포장검사' then        -- B급은 포장검사에서만 생긴다
    select count(*) into v_bq from cell where current_lot_id = p_lot and status = 'B급 대기' and bgrade_at >= v_start;
  end if;
  v_loss := greatest(v_in - v_out - v_bq, 0);
  update process_history set ended_at = now(), status = '완료', out_qty = v_out, loss_qty = v_loss, bgrade_qty = v_bq,
         note = concat_ws(' / ', note, p_note)
  where id = v_id;

  v_next := fn_next_process_lot(p_lot, v_proc);
  update lot set status = v_next where lot_id = p_lot;
  update cell set current_process = v_next where current_lot_id = p_lot and status in ('정상', '리워크');
  return v_proc || ' 종료 · In ' || v_in || ' / Loss ' || v_loss || case when v_bq > 0 then ' / B급 분리 ' || v_bq else '' end
         || ' / Out ' || v_out || v_extra;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_stop_approve(p_lot text, p_worker text, p_ok boolean, p_note text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare s stop_lot%rowtype; p process_history%rowtype; v_n int := 0; v_carriers text[]; v_left int; v_order text;
begin
  perform 1 from lot where lot_id = p_lot for update;
  select x.* into s from stop_lot x where x.lot_id = p_lot and x.status = '승인 대기' for update;
  if s.id is null then raise exception 'LOT % · 먼저 [생산기술] 폐기 의견이 필요합니다', p_lot; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '승인자를 선택하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '확인 내용을 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], 'LOT 폐기 승인');
  if not coalesce(p_ok, false) then
    update stop_lot set status = '계속 진행', approved_by = p_worker, approved_at = now(), approve_note = btrim(p_note) where id = s.id;
    return p_lot || ' · 폐기 반려 · 복구되면 이어서 작업';
  end if;
  perform fn_check_qhold(p_lot);                                 -- 클레임 조사 중인 LOT 은 폐기하지 않는다
  select * into p from process_history where id = s.process_id;
  select array_agg(distinct h.carrier_id) into v_carriers
  from slot_history h join cell c using (cell_id) where c.current_lot_id = p_lot and h.valid_to is null;
  if s.process = '가공' then
    v_n := p.in_qty;                                             -- 셀이 되기 전 (원장 상태)
  else
    update cell set status = '폐기' where current_lot_id = p_lot and status in ('정상', '리워크');      -- 사유는 stop_lot 에 남는다 (검사 불량 아님)
    get diagnostics v_n = row_count;
  end if;
  update slot_history h set valid_to = now() from cell c where c.cell_id = h.cell_id and c.current_lot_id = p_lot and h.valid_to is null;
  update carrier set status = '세척 대기', updated_at = now() where carrier_id = any(v_carriers);
  update heat_run h set ended_at = now() where h.heat_run_id = (select heat_run_id from cell where lot_id = p_lot and heat_run_id is not null limit 1) and h.ended_at is null
      and not exists (select 1 from process_history x join heat_run_lot b on b.lot_id = x.lot_id where b.heat_run_id = h.heat_run_id and x.process = '열처리' and x.ended_at is null and x.status <> 'HOLD' and x.lot_id <> p_lot);   -- 마지막 지그가 나오면 회차 종료
  update process_history set hold_min = hold_min + case when hold_since is null then 0 else round(extract(epoch from now() - hold_since) / 60.0, 1) end, hold_since = null,
         ended_at = now(), status = '완료', out_qty = 0, loss_qty = v_n, note = concat_ws(' / ', note, '설비 정지 폐기') where id = s.process_id;
  update lot set status = '완료', hold = false, hold_reason = null where lot_id = p_lot;
  update stop_lot set status = '폐기 완료', approved_by = p_worker, approved_at = now(), approve_note = btrim(p_note), scrapped = v_n where id = s.id;
  select order_no into v_order from lot where lot_id = p_lot;
  if v_order is not null and v_n > 0 then
    insert into makeup(stop_id, scrap_lot_id, order_no, model_id, cells) select s.id, p_lot, v_order, model_id, v_n from lot where lot_id = p_lot;
  end if;
  return p_lot || ' · ' || v_n || '셀 폐기' || case when v_order is not null then ' · 수주 ' || v_order || ' 보충 투입 → [생산관리] 다음 계획에 넣기' else '' end;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_furnace_mates(p_lot text, p_reason text)
 RETURNS text[]
 LANGUAGE sql
 STABLE
AS $function$
  select case when coalesce(p_reason, '') like '품질 HOLD%' then '{}'::text[] else coalesce(array_agg(b.lot_id), '{}') end
  from heat_run_lot a join heat_run_lot b on b.heat_run_id = a.heat_run_id
  join process_history p on p.lot_id = b.lot_id and p.process = '열처리' and p.ended_at is null
  where a.lot_id = p_lot and exists (select 1 from process_history x where x.lot_id = p_lot and x.process = '열처리' and x.ended_at is null)
$function$;

CREATE OR REPLACE FUNCTION public.fn_plan_set(p_date date, p_model text, p_lots integer, p_worker text, p_reason text, p_approver text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare v_old int; v_in int; v_left int; v_cap int; v_frozen boolean := fn_plan_frozen(p_date);
begin
  perform fn_need_dept(p_worker, array['생산관리'], '생산계획 변경');
  if coalesce(btrim(p_reason), '') = '' then raise exception '계획을 바꾸는 사유를 적으세요'; end if;
  if p_date < fn_prod_day(now()) then raise exception '지난 날짜의 계획은 바꿀 수 없습니다'; end if;
  select count(*), count(lot_id), count(*) filter (where lot_id is null and start_at - interval '5 hours' > now()) into v_cap, v_in, v_left
  from v_plan_slot_seat where day = p_date and model_id = p_model;
  if v_cap = 0 or p_date > fn_plan_until() then raise exception '% 계획은 아직 발행 전입니다 (매주 금요일 14시에 다음 주 계획 발행)', p_date; end if;
  if p_lots > v_cap then raise exception '% 하루 최대 % 박스입니다 (전용 열처리기 × 3순차)', p_model, v_cap; end if;
  if p_lots < v_in then raise exception '이미 % 박스를 투입했습니다 · 그보다 적게 바꿀 수 없습니다', v_in; end if;
  if p_lots > v_in + v_left then raise exception '남은 투입 자리가 %개입니다 · 최대 % 박스까지 가능합니다', v_left, v_in + v_left; end if;
  select lots into v_old from prod_plan where plan_date = p_date and model_id = p_model for update;
  if v_old = p_lots then raise exception '지금 계획과 같습니다 (% 박스)', p_lots; end if;
  if v_frozen then
    if nullif(btrim(p_approver), '') is null then raise exception '확정 구간(오늘 · 내일)입니다 · [제조] 반장 승인이 있어야 바꿀 수 있습니다'; end if;
    perform fn_need_dept(p_approver, array['제조'], '확정 구간 변경 승인');
    if (select role from worker where worker_id = p_approver) <> '반장' then raise exception '확정 구간 변경은 [제조] 반장이 승인합니다'; end if;
  end if;
  insert into prod_plan(plan_date, model_id, lots, set_by, note) values (p_date, p_model, p_lots, p_worker, btrim(p_reason))
  on conflict (plan_date, model_id) do update set lots = excluded.lots, set_by = excluded.set_by, set_at = now(), note = excluded.note;
  insert into prod_plan_log(plan_date, model_id, old_lots, new_lots, set_by, reason, frozen, approved_by)
  values (p_date, p_model, v_old, p_lots, p_worker, btrim(p_reason), v_frozen, case when v_frozen then p_approver end);
  perform fn_plan_build(p_date);
  return format('%s %s 계획 %s → %s 박스%s', p_date, p_model, coalesce(v_old::text, '-'), p_lots, case when v_frozen then ' (확정 구간 · 반장 승인)' else '' end);
end $function$;

CREATE OR REPLACE FUNCTION public.fn_backship_scope(p_qr text, p_basis text, p_from date, p_to date)
 RETURNS TABLE(cell_id text, lot_id text, heat_run_id text, furnace text, cell_status text, basis_date date)
 LANGUAGE plpgsql
 STABLE
AS $function$
#variable_conflict use_column
declare a record;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  if p_from > p_to then raise exception '시작일이 종료일보다 늦습니다'; end if;

  if p_basis = '원장 박스' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, l.created_at::date
      from lot l join cell c using (lot_id) left join heat_run h on h.heat_run_id = c.heat_run_id
      where l.box_id = (select x.box_id from lot x where x.lot_id = a.lot_id);
  elsif p_basis = '원장' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, l.created_at::date
      from lot l join cell c using (lot_id) left join heat_run h on h.heat_run_id = c.heat_run_id
      where l.model_id = a.model_id and l.lot_type = '정규' and l.created_at::date between p_from and p_to;
  elsif p_basis = '열처리 회차' then
    if a.furnace is null then raise exception '이 셀은 열처리 기록이 없습니다'; end if;
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, h.run_date
      from heat_run h join cell c on c.heat_run_id = h.heat_run_id
      where h.equipment_id = a.furnace and h.seq = a.heat_seq and h.run_date between p_from and p_to;
  elsif p_basis = '열처리기' then
    if a.furnace is null then raise exception '이 셀은 열처리 기록이 없습니다'; end if;
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, h.run_date
      from heat_run h join cell c on c.heat_run_id = h.heat_run_id
      where h.equipment_id = a.furnace and h.run_date between p_from and p_to;
  elsif p_basis = '포장' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, f.d
      from (select q.cell_id cid, min(q.issued_at)::date d from qr_history q group by q.cell_id) f
      join cell c on c.cell_id = f.cid left join heat_run h on h.heat_run_id = c.heat_run_id
      where f.d between p_from and p_to;
  elsif p_basis = '지그' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, min(s.valid_from)::date
      from slot_history s join cell c on c.cell_id = s.cell_id left join heat_run h on h.heat_run_id = c.heat_run_id
      where s.carrier_id in (select s2.carrier_id from slot_history s2 where s2.cell_id = a.cell_id)
        and s.valid_from::date between p_from and p_to
      group by c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status;
  elsif p_basis = 'REWORK LOT' then
    if a.rework_lots is null then raise exception '이 셀은 REWORK LOT을 거치지 않았습니다'; end if;
    return query
      select distinct on (c.cell_id) c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, rc.assigned_at::date
      from rework_lot_cell rc join cell c on c.cell_id = rc.cell_id left join heat_run h on h.heat_run_id = c.heat_run_id
      where rc.rlot_id in (select x.rlot_id from rework_lot_cell x where x.cell_id = a.cell_id)
        and rc.assigned_at::date between p_from and p_to
      order by c.cell_id, rc.assigned_at;
  else
    raise exception '기준은 원장 박스 · 원장 · 열처리 회차 · 열처리기 · 포장 · 지그 · REWORK LOT 중 하나입니다';
  end if;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_claim_open_scoped(p_qr text, p_defect text, p_basis text, p_from date, p_to date, p_desc text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
AS $function$
declare a record; v_id bigint; v_cause text;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  v_cause := case when p_basis like '열처리%' then '열처리' when p_basis = 'REWORK LOT' then '재작업' when p_basis = '원장 박스' then '원장' else p_basis end;
  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description, scope_basis, scope_from, scope_to)
  values (p_qr, a.cell_id, a.lot_id, (select customer_id from qr_history where qr_code = p_qr), p_defect, v_cause, p_desc,
          p_basis, p_from, p_to)
  returning claim_id into v_id;
  insert into claim_cell(claim_id, cell_id, lot_id, heat_run_id, status_at_claim)
  select v_id, s.cell_id, s.lot_id, s.heat_run_id, s.cell_status from fn_backship_scope(p_qr, p_basis, p_from, p_to) s
  on conflict do nothing;
  perform fn_claim_hold(v_id);
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_flow()
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare f record; s record; q record; n int := 0; v_bad text[] := '{}'; v_block text[] := '{}'; v_id bigint; i int := 0;
begin
  perform set_config('mes.src', '스캔', true);
  -- REWORK LOT: 만들어지고 10분 뒤 이전 QR 을 전부 스캔
  for q in select c.current_lot_id as lot_id, c.current_qr from sim_rework r join lot l using (lot_id) join cell c on c.current_lot_id = l.lot_id
           where l.status = '세정' and r.created_at < now() - interval '10 minutes' and c.status = 'B급 대기' and c.current_qr is not null
             and not fn_lot_qhold(l.lot_id) loop
    begin perform fn_rework_scan(q.lot_id, q.current_qr); exception when others then v_bad := v_bad || q.lot_id; end;
  end loop;

  loop
    i := i + 1; exit when i > 3000;
    -- 가장 먼저 끝날 작업 (설비가 멈춰 있으면 끝나지 않는다)
    select p.lot_id, p.process, p.id,
           greatest(p.started_at + fn_sim_min(p.lot_id, p.process) + coalesce(p.hold_min, 0) * interval '1 minute',
                    case when e.updated_at > p.started_at then e.updated_at end, (select max(k.opinion_at) from stop_lot k where k.process_id = p.id)) as t
      into f
    from process_history p join lot l using (lot_id) join equipment e on e.equipment_id = p.equipment_id
    where p.ended_at is null and p.status = '진행' and e.status <> '정지' and not exists (select 1 from stop_lot k where k.process_id = p.id and k.status = '승인 대기') and fn_stop_since(p.id) is null and not (p.lot_id = any(v_bad))
      and (exists (select 1 from sim_slot x where x.lot_id = l.box_id) or exists (select 1 from sim_rework r where r.lot_id = p.lot_id))
    order by 4 limit 1;

    -- 가장 먼저 시작할 수 있는 (LOT, 설비). 같은 설비 앞에 줄이 섰으면 납기 → 도착 순서
    select w.lot_id, w.process, m.equipment_id, greatest(w.ready, m.free_at, w.plan_at) as t
      into s
    from (select l.lot_id, l.model_id, l.status as process, case when l.status = '열처리' then (select max(fn_lot_ready(b.lot_id)) from lot b where b.box_id = l.box_id and b.status = '열처리') else fn_lot_ready(l.lot_id) end as ready, fn_lot_due(l.lot_id) as due,
                 case l.status when '열처리' then x.start_at when '세정' then l.created_at + interval '10 minutes' end as plan_at, case when l.status = '열처리' then x.furnace end as furnace
          from lot l left join sim_slot x on x.lot_id = l.box_id
          where l.status <> '완료'
            and not (l.status = '열처리' and exists (select 1 from lot b where b.box_id = l.box_id and b.status = '가공'))       -- 박스의 지그가 다 모이면 로에 넣는다 and not (l.lot_id = any(v_bad)) and not fn_lot_qhold(l.lot_id)
            and (x.lot_id is not null or exists (select 1 from sim_rework r where r.lot_id = l.lot_id))
            and not exists (select 1 from process_history p where p.lot_id = l.lot_id and p.ended_at is null)
            and not (l.lot_type = 'REWORK' and l.status = '세정'
                     and exists (select 1 from cell c where c.current_lot_id = l.lot_id and c.status = 'B급 대기'))) w
    join (select e.equipment_id, e.process, greatest(e.updated_at, (select max(p.ended_at) from process_history p where p.equipment_id = e.equipment_id),
                 (select max(c.cleaned_at) + interval '30 minutes' from clean_log c where c.equipment_id = e.equipment_id)) as free_at
          from equipment e
          where e.active and e.status <> '정지' and not (e.equipment_id = any(v_block))
            and not exists (select 1 from process_history p where p.equipment_id = e.equipment_id and p.ended_at is null
                              and p.started_at > now() - interval '24 hours')) m on m.process = w.process
    where (w.furnace is null or w.furnace = m.equipment_id)
      and (not exists (select 1 from model_equipment d where d.equipment_id = m.equipment_id)
           or exists (select 1 from model_equipment d where d.equipment_id = m.equipment_id and d.model_id = w.model_id))
    order by 4, w.due nulls last, w.ready, w.lot_id, m.free_at limit 1;

    if s.lot_id is not null and s.t <= now() and (f.lot_id is null or s.t < f.t) then
      begin
        perform set_config('mes.at', s.t::text, true);
        if s.process = '필름포장' and coalesce(fn_film_wait(s.lot_id), 0) > fn_film_limit() then      
          perform fn_reclean_send(s.lot_id); perform set_config('mes.at', '', true); n := n + 1; continue;
        end if;
        for q in select u.lot_id from unnest(case when s.process = '열처리' then fn_sim_heat_load(s.lot_id) else array[s.lot_id] end) with ordinality u(lot_id, o) order by o loop
          perform fn_work_start(q.lot_id, s.equipment_id, case when extract(hour from s.t) between 8 and 19 then 'W-001' else 'W-002' end);
          update process_history set started_at = s.t where lot_id = q.lot_id and ended_at is null;
        end loop;
        perform set_config('mes.at', '', true);
        if s.process = '열처리' then update heat_run set started_at = s.t where heat_run_id = (select heat_run_id from cell where lot_id = s.lot_id and heat_run_id is not null limit 1); end if;
        n := n + 1;
      exception when others then
        if sqlerrm like '%청소가%' or sqlerrm like '%작업 중%' then v_block := v_block || s.equipment_id; else v_bad := v_bad || s.lot_id; end if;
        raise warning '가상 공장 시작 실패 % %: %', s.lot_id, s.equipment_id, sqlerrm;
      end;
    elsif f.lot_id is not null and f.t <= now() then
      begin
        v_id := f.id;
        perform fn_sim_finish(f.lot_id, f.process);
        update process_history set ended_at = f.t where id = v_id;
        if f.process = '열처리' then update heat_run set ended_at = f.t where heat_run_id = (select heat_run_id from cell where lot_id = f.lot_id and heat_run_id is not null limit 1) and ended_at is not null; end if;
        n := n + 1;
      exception when others then
        v_bad := v_bad || f.lot_id;
        raise warning '가상 공장 종료 실패 % %: %', f.lot_id, f.process, sqlerrm;
      end;
    else exit;
    end if;
  end loop;
  perform set_config('mes.src', '', true);
  return n;
end $function$;

grant select on heat_run_lot, mix_approval, v_heat_run_load, v_trace, v_heat_run_dot, v_defect_by_furnace_seq, v_jig_status to anon;

-- 외부(anon)는 읽기만: 승인 · 회차 기록을 밖에서 써 넣을 수 없게
do $$ declare t text; begin
  foreach t in array array['raw_box', 'heat_run_lot', 'mix_approval'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on %I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
notify pgrst, 'reload schema';
