-- 040 지그 LOT: 원장 박스 1개를 지그 5개로 나누고, 지그 1개(100셀)가 LOT 1개가 되어 흐른다
--   원장 박스  L-261227-02        원장 50장 (raw_box)
--   LOT        L-261227-02-3      그 박스의 3번 지그 · 원장 10장 · 100셀
--   셀 ID      L-261227-02-3-07-04  3번 지그 7행 4열 (처음 앉은 자리. 지금 자리는 slot_history)
-- 이미 만들어진 LOT은 그대로 두고 끝까지 흘려보낸다 (박스 = LOT 1개로 본다).
-- sim_slot · prod_plan_slot · heat_run · makeup.new_lot_id 의 LOT 칸은 이제 원장 박스 번호다.

create table if not exists raw_box (
  box_id text primary key, model_id text not null references model, order_no text, sheet_count int not null default 50, received_at timestamptz not null default now());
alter table lot add column if not exists box_id text;
alter table lot add column if not exists jig_no smallint;
insert into raw_box(box_id, model_id, order_no, sheet_count, received_at)
  select lot_id, model_id, order_no, sheet_count, created_at from lot where lot_type = '정규' on conflict do nothing;
update lot set box_id = lot_id where lot_type = '정규' and box_id is null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'lot_box_fk') then
    alter table lot add constraint lot_box_fk foreign key (box_id) references raw_box, add constraint lot_box_jig_uq unique (box_id, jig_no),
      add constraint lot_box_ck check (lot_type <> '정규' or box_id is not null);
  end if;
end $$;
create index if not exists ix_lot_box on lot(box_id);
alter table sim_slot drop constraint if exists sim_slot_lot_id_fkey, add constraint sim_slot_lot_id_fkey foreign key (lot_id) references raw_box on delete cascade;
alter table heat_run drop constraint if exists heat_run_lot_id_fkey, add constraint heat_run_lot_id_fkey foreign key (lot_id) references raw_box;
alter table makeup drop constraint if exists makeup_new_lot_id_fkey, add constraint makeup_new_lot_id_fkey foreign key (new_lot_id) references raw_box;

-- 원장 박스 입고 → 지그 수만큼 LOT 을 만든다
create or replace function fn_receive_box(p_model text, p_order text, p_jigs int default 5) returns text language plpgsql as $$
declare v_n int; v_box text;
begin
  if p_jigs not between 1 and 5 then raise exception '원장 박스 하나는 지그 1~5개로 나눕니다'; end if;
  select count(*) + 1 into v_n from raw_box where received_at::date = current_date;
  loop
    v_box := 'L-' || to_char(current_date, 'YYMMDD') || '-' || lpad(v_n::text, 2, '0');
    exit when not exists (select 1 from raw_box where box_id = v_box) and not exists (select 1 from lot where lot_id = v_box);
    v_n := v_n + 1;
  end loop;
  insert into raw_box(box_id, model_id, order_no, sheet_count) values (v_box, p_model, p_order, p_jigs * 10);
  insert into lot(lot_id, model_id, order_no, status, sheet_count, box_id, jig_no)
  select v_box || '-' || g, p_model, p_order, '가공', 10, v_box, g from generate_series(1, p_jigs) g;
  return v_box;
end $$;
create or replace function fn_receive_lot(p_model text, p_order text default null) returns text language sql as $$ select fn_receive_box(p_model, p_order, 5) $$;

-- 가공이 끝나면 셀이 지그에 앉는다: 원장 1장 = 지그 1행, 원장 안 위치 = 열
create or replace function fn_load_cells(p_lot text) returns int language plpgsql as $$
declare l lot%rowtype; v_carriers text[]; v_need int; s int; p int; v_sheet int; v_cell text;
begin
  if exists (select 1 from cell where lot_id = p_lot) then return 0; end if;
  select * into l from lot where lot_id = p_lot;
  v_need := ceil(l.sheet_count / 10.0);
  select array_agg(carrier_id order by carrier_id) into v_carriers
  from (select carrier_id from carrier where status = '사용 가능' order by use_count, carrier_id limit v_need) c;
  if coalesce(array_length(v_carriers, 1), 0) < v_need then
    raise exception '인터락: 사용 가능한 지그가 %개 미만. 지그 세척·검사를 먼저', v_need;
  end if;
  for s in 1..l.sheet_count loop
    v_sheet := (coalesce(l.jig_no, 1) - 1) * 10 + s;                -- 박스 안에서 몇 번째 원장인가
    insert into sheet values (p_lot, v_sheet) on conflict do nothing;
    for p in 1..10 loop
      v_cell := p_lot || '-' || lpad(s::text, 2, '0') || '-' || lpad(p::text, 2, '0');
      insert into cell(cell_id, lot_id, sheet_no, pos) values (v_cell, p_lot, v_sheet, p);
      insert into slot_history(cell_id, carrier_id, row_no, col_no) values (v_cell, v_carriers[(s - 1) / 10 + 1], (s - 1) % 10 + 1, p);
    end loop;
  end loop;
  update carrier set status = '사용 중', use_count = use_count + 1, updated_at = now() where carrier_id = any(v_carriers);
  return l.sheet_count * 10;
end $$;

-- 같은 로에 들어가 있는 지그 LOT (품질 HOLD 는 그 LOT 만 멈추므로 비운다)
create or replace function fn_furnace_mates(p_lot text, p_reason text) returns text[] language sql stable as $$
  select case when coalesce(p_reason, '') like '품질 HOLD%' then '{}'::text[] else coalesce(array_agg(b.lot_id), '{}') end
  from lot a join lot b on b.box_id = a.box_id
  join process_history p on p.lot_id = b.lot_id and p.process = '열처리' and p.ended_at is null
  where a.lot_id = p_lot and exists (select 1 from process_history x where x.lot_id = p_lot and x.process = '열처리' and x.ended_at is null)
$$;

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
           FROM process_history p JOIN lot b ON b.lot_id = p.lot_id
          WHERE b.box_id = h.lot_id AND p.process = '외관검사'::text AND p.ended_at IS NOT NULL));

create or replace view v_defect_by_furnace_seq with (security_invoker = true) as
 SELECT h.equipment_id AS furnace,
    h.seq,
    sum(a.cells - a.breaks)::integer AS cells,
    sum(a.defects_live)::integer AS defects,
    round(100.0 * sum(a.defects_live)::numeric / NULLIF(sum(a.cells - a.breaks), 0)::numeric, 2) AS defect_pct,
    max(a.refreshed_at) AS refreshed_at
   FROM agg_heat_run a
     JOIN heat_run h ON h.heat_run_id = a.heat_run_id
  WHERE NOT (EXISTS ( SELECT 1 FROM lot l WHERE l.box_id = h.lot_id AND l.status <> '완료'::text)) AND h.run_date >= (CURRENT_DATE - 30)
  GROUP BY h.equipment_id, h.seq
  ORDER BY h.equipment_id, h.seq;

create or replace view v_yield_split with (security_invoker = true) as
 WITH c AS (
         SELECT max(p.ended_at)::date AS day,
            p.lot_id,
            max(l.sheet_count) * 10 AS in_cells,
            COALESCE(max(p.out_qty) FILTER (WHERE p.process = '외관검사'::text), 0) AS ok
           FROM process_history p
             JOIN lot l USING (lot_id)
          WHERE l.lot_type = '정규'::text AND (p.process = ANY (ARRAY['가공'::text, '열처리'::text, '외관검사'::text])) AND p.ended_at IS NOT NULL
          GROUP BY p.lot_id
         HAVING bool_or(p.process = '외관검사'::text) OR bool_or(p.out_qty = 0)
        ), bad AS (
         SELECT c.lot_id,
            count(DISTINCT i.cell_id)::integer AS n
           FROM inspection i
             JOIN cell c USING (cell_id)
          WHERE i.process = '포장검사'::text AND i.result = '불량'::text
          GROUP BY c.lot_id
        ), f AS (
         SELECT max(p.ended_at)::date AS day,
            p.lot_id,
            max(p.in_qty) FILTER (WHERE p.process = '필름포장'::text) AS in_cells,
            COALESCE(max(p.out_qty + p.bgrade_qty) FILTER (WHERE p.process = '포장검사'::text AND p.out_qty > 0), 0) AS passed
           FROM process_history p
             JOIN lot l USING (lot_id)
          WHERE l.lot_type = '정규'::text AND (p.process = ANY (ARRAY['필름포장'::text, '포장검사'::text])) AND p.ended_at IS NOT NULL
          GROUP BY p.lot_id
         HAVING bool_or(p.process = '포장검사'::text) OR bool_or(p.out_qty = 0)
        )
 SELECT d.day,
    a.in_cells AS cell_in,
    a.ok AS cell_ok,
    round(100.0 * a.ok::numeric / NULLIF(a.in_cells, 0)::numeric, 2) AS cell_yield,
    b.in_cells AS pack_in,
    b.ok AS pack_ok,
    round(100.0 * b.ok::numeric / NULLIF(b.in_cells, 0)::numeric, 2) AS pack_yield
   FROM ( SELECT c.day
           FROM c
        UNION
         SELECT f.day
           FROM f) d
     LEFT JOIN ( SELECT c.day,
            sum(c.in_cells)::integer AS in_cells,
            sum(c.ok)::integer AS ok
           FROM c
          GROUP BY c.day) a USING (day)
     LEFT JOIN ( SELECT f.day,
            sum(f.in_cells)::integer AS in_cells,
            sum(
                CASE
                    WHEN f.passed = 0 THEN 0
                    ELSE f.in_cells - COALESCE(bad.n, 0)
                END)::integer AS ok
           FROM f
             LEFT JOIN bad USING (lot_id)
          GROUP BY f.day) b USING (day);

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
           FROM heat_run
          WHERE heat_run.lot_id = l.box_id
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

create or replace view v_plan_late with (security_invoker = true) as
 SELECT DISTINCT ON (s.plan_date, s.no) s.plan_date,
    s.no,
    s.model_id,
    s.lot_id,
    s.process,
    s.end_at,
    floor(EXTRACT(epoch FROM now() - s.end_at) / 60::numeric)::integer AS late_min,
    (EXTRACT(epoch FROM now() - s.end_at) / 60::numeric) >= fn_plan_late_min()::numeric AS late
   FROM prod_plan_slot s
  WHERE s.plan_date >= (fn_prod_day(now()) - 2) AND s.end_at < now() AND (s.lot_id IS NOT NULL OR s.plan_date >= fn_prod_day(now())) AND (s.lot_id IS NULL OR EXISTS ( SELECT 1 FROM lot b
          WHERE b.box_id = s.lot_id AND b.status <> '완료'::text AND NOT EXISTS ( SELECT 1 FROM process_history h
                  WHERE h.lot_id = b.lot_id AND h.process = s.process AND h.ended_at IS NOT NULL)))
  ORDER BY s.plan_date, s.no, s.end_at;

create or replace view v_makeup with (security_invoker = true) as
 SELECT m.id,
    m.scrap_lot_id,
    m.order_no,
    m.model_id,
    m.cells,
    m.status,
    m.created_at,
    w.name AS planned_by,
    m.planned_at,
    m.plan_date,
    m.note,
    m.new_lot_id,
    l.status AS new_lot_status,
    o.due_date,
    o.order_qty,
    o.shipped,
    o.wip,
    o.remaining
   FROM makeup m
     JOIN v_order_progress o USING (order_no)
     LEFT JOIN worker w ON w.worker_id = m.planned_by
     LEFT JOIN LATERAL ( SELECT b.status FROM lot b WHERE b.box_id = m.new_lot_id ORDER BY (b.status = '완료'::text), b.lot_id LIMIT 1) l ON true;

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
    l.jig_no
   FROM qr_history q
     JOIN cell c USING (cell_id)
     JOIN lot l USING (lot_id)
     JOIN model m USING (model_id)
     LEFT JOIN heat_run h ON h.heat_run_id = c.heat_run_id;

create or replace view v_work_queue with (security_invoker = true) as
 SELECT l.lot_id,
    l.model_id,
    l.status AS process,
        CASE
            WHEN p.id IS NULL THEN '대기'::text
            ELSE p.status
        END AS work_status,
    p.equipment_id,
    p.worker_id,
    w.name AS worker_name,
    p.started_at,
    p.in_qty,
    p.hold_min,
    round(EXTRACT(epoch FROM now() - p.started_at) / 60.0)::integer AS elapsed_min,
    (( SELECT count(*) AS count
           FROM cell c
          WHERE c.current_lot_id = l.lot_id AND ((c.status = ANY (ARRAY['정상'::text, '리워크'::text])) OR l.lot_type = 'REWORK'::text AND c.status = 'B급 대기'::text)))::integer AS good_cells,
    l.created_at,
    l.lot_type,
    q.claims IS NOT NULL AS qhold,
    q.claims AS qhold_claims,
    d.due AS due_date,
        CASE
            WHEN p.id IS NULL THEN d.ready
            ELSE NULL::timestamp with time zone
        END AS ready_at,
        CASE
            WHEN p.id IS NULL THEN row_number() OVER (PARTITION BY l.status, l.model_id, (p.id IS NULL) ORDER BY d.due, d.ready, l.lot_id)
            ELSE NULL::bigint
        END::integer AS queue_no,
        CASE
            WHEN p.id IS NULL AND l.status = '필름포장'::text AND l.lot_type = '정규'::text THEN fn_film_wait(l.lot_id)
            ELSE NULL::integer
        END AS film_wait,
    fn_film_limit() AS film_limit,
    l.box_id,
    l.jig_no,
    l.sheet_count
   FROM lot l
     LEFT JOIN process_history p ON p.lot_id = l.lot_id AND p.ended_at IS NULL
     LEFT JOIN worker w ON w.worker_id = p.worker_id
     LEFT JOIN LATERAL ( SELECT string_agg('#'::text || h.claim_id, ', '::text ORDER BY h.claim_id) AS claims
           FROM quality_hold h
          WHERE h.lot_id = l.lot_id AND h.kind = 'LOT'::text AND h.released_at IS NULL) q ON true
     LEFT JOIN LATERAL ( SELECT fn_lot_due(l.lot_id) AS due,
            fn_lot_ready(l.lot_id) AS ready) d ON true
  WHERE l.status <> '완료'::text;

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
    and not (v_proc = '열처리' and lot_id in (select b.lot_id from lot a join lot b on b.box_id = a.box_id where a.lot_id = p_lot))   -- 같은 박스의 지그는 한 회차에 같이 들어간다
  limit 1;
  if v_busy is not null then raise exception '인터락: % 작업 중 (LOT %)', p_equipment, v_busy; end if;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_start_heat_run(p_lot text, p_equipment text, p_temp numeric DEFAULT 450)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare
  v_model text; v_seq int; v_run text; v_bad text; v_box text; v_at timestamptz;
begin
  select model_id, box_id into v_model, v_box from lot where lot_id = p_lot;
  select heat_run_id, started_at into v_run, v_at from heat_run where lot_id = v_box and equipment_id = p_equipment and ended_at is null;
  if v_run is null then perform fn_check_clean(p_equipment);
  elsif fn_now() - v_at > interval '30 minutes' then raise exception '인터락: 회차 %은(는) 이미 열처리 중입니다 · 다음 회차에 넣으세요', v_run; end if;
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
  update cell set heat_run_id = v_run, current_process = '열처리' where lot_id = p_lot and status = '정상';
  update lot set status = '열처리' where lot_id = p_lot;
  return v_run;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_work_start(p_lot text, p_equipment text, p_worker text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare v_proc text; v_type text; v_in int; v_tag text; v_wait int; v_jigs int;
begin
  perform fn_check_qhold(p_lot);
  select status, lot_type into v_proc, v_type from lot where lot_id = p_lot;
  if v_proc is null then raise exception 'LOT % 없음', p_lot; end if;
  if v_proc = '완료' then raise exception 'LOT %은(는) 이미 완료', p_lot; end if;
  if exists (select 1 from process_history where lot_id = p_lot and ended_at is null) then
    raise exception 'LOT %은(는) 이미 작업 중', p_lot;
  end if;
  if not exists (select 1 from equipment where equipment_id = p_equipment and process = v_proc) then
    raise exception '인터락: % 은(는) % 설비가 아니다', p_equipment, v_proc;
  end if;
  if (select status from equipment where equipment_id = p_equipment) = '정지' then
    raise exception '인터락: % 정지 중', p_equipment;
  end if;
  perform fn_check_equipment(p_lot, p_equipment);
  if v_proc = '필름포장' and v_type = '정규' and fn_film_wait(p_lot) > fn_film_limit() then
    raise exception '인터락: 외관검사 뒤 %분이 지났습니다 (제한 %분) · 재세정 후 필름포장', fn_film_wait(p_lot), fn_film_limit();
  end if;
  if v_type = 'REWORK' and v_proc = '세정' then
    select count(*) into v_wait from cell where current_lot_id = p_lot and status = 'B급 대기';
    if v_wait > 0 then raise exception '인터락: 이전 QR 스캔 · 지그 좌석 배정이 안 된 셀이 %개 있다', v_wait; end if;
  end if;

  if v_proc = '가공' then
    select sheet_count * 10, ceil(sheet_count / 10.0) into v_in, v_jigs from lot where lot_id = p_lot;
    if not exists (select 1 from cell where lot_id = p_lot)
       and (select count(*) from carrier where status = '사용 가능') < v_jigs then
      raise exception '인터락: 사용 가능한 지그가 %개 미만. 가공을 끝내도 실을 지그가 없다', v_jigs;
    end if;
  else
    select count(*) into v_in from cell where current_lot_id = p_lot and status in ('정상', '리워크');
  end if;

  if v_proc = '열처리' and not exists (select 1 from cell where lot_id = p_lot and heat_run_id is not null) then
    v_tag := fn_start_heat_run(p_lot, p_equipment);
  end if;

  insert into process_history(lot_id, process, equipment_id, in_qty, worker_id, status)
  values (p_lot, v_proc, p_equipment, v_in, p_worker, '진행');
  perform fn_entry(p_lot, v_proc, '시작', p_worker);
  update cell set current_process = v_proc where current_lot_id = p_lot and status in ('정상', '리워크');
  return v_proc || ' 시작' || coalesce(' · 열처리 태그 ' || v_tag, '');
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
      and not exists (select 1 from process_history x join lot b on b.lot_id = x.lot_id where b.box_id = h.lot_id and x.process = '열처리' and x.ended_at is null and x.status <> 'HOLD' and x.lot_id <> p_lot);   -- 마지막 지그가 나오면 회차 종료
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
      and not exists (select 1 from process_history x join lot b on b.lot_id = x.lot_id where b.box_id = h.lot_id and x.process = '열처리' and x.ended_at is null and x.status <> 'HOLD' and x.lot_id <> p_lot);   -- 마지막 지그가 나오면 회차 종료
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

CREATE OR REPLACE FUNCTION public.fn_scan(p_code text, p_worker text, p_equipment text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare l lot%rowtype; p process_history%rowtype; v_eq text; v text; v_n int;
begin
  select * into l from lot where lot_id = upper(btrim(p_code)) for update;
  if l.lot_id is null then raise exception '등록되지 않은 LOT 바코드입니다: %', btrim(p_code); end if;
  if nullif(btrim(p_worker), '') is null then raise exception '작업자를 먼저 선택하세요'; end if;
  if l.status = '완료' then raise exception 'LOT %은(는) 이미 끝난 LOT입니다', l.lot_id; end if;
  perform set_config('mes.src', '스캔', true); perform set_config('mes.reason', '', true); perform set_config('mes.worker', p_worker, true);
  select * into p from process_history where lot_id = l.lot_id and ended_at is null;
  if p.id is not null then                                     -- 작업 중 → 종료
    if p.started_at > now() - interval '1 minute' then raise exception '방금 시작한 작업입니다 · 두 번 찍힌 것으로 보고 끝내지 않았습니다'; end if;
    if p.status <> 'HOLD' and fn_stop_since(p.id) is null then v_n := fn_virtual_inspector(l.lot_id); end if;
    v := '■ 종료 · ' || l.lot_id || ' · ' || fn_work_end(l.lot_id);
  else                                                         -- 대기 → 시작
    v_eq := nullif(btrim(p_equipment), '');
    if l.status = '열처리' then v_eq := coalesce((select h.equipment_id from heat_run h where h.lot_id = l.box_id and h.ended_at is null limit 1), v_eq); end if;   -- 같은 박스의 지그가 들어간 로
    if v_eq is null or not exists (select 1 from equipment where equipment_id = v_eq and process = l.status) then      -- 비어 있는 설비를 알아서 고른다
      select e.equipment_id into v_eq from equipment e
      where e.process = l.status and e.active and e.status <> '정지'
        and not exists (select 1 from process_history h where h.equipment_id = e.equipment_id and h.ended_at is null and h.started_at > now() - interval '24 hours')
        and (not exists (select 1 from model_equipment m where m.equipment_id = e.equipment_id)
             or exists (select 1 from model_equipment m where m.equipment_id = e.equipment_id and m.model_id = l.model_id))
        and not exists (select 1 from v_clean_status c where c.equipment_id = e.equipment_id and c.state = '투입 막힘')
      order by e.equipment_id limit 1;
      if v_eq is null then raise exception '% 공정에 지금 비어 있는 설비가 없습니다', l.status; end if;
    end if;
    v := '▶ 시작 · ' || l.lot_id || ' · ' || (select name from equipment where equipment_id = v_eq) || ' · ' || fn_work_start(l.lot_id, v_eq, p_worker);
  end if;
  perform set_config('mes.src', '', true); perform set_config('mes.worker', '', true);
  return v;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_semi_in(p_lot text)
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare v_n int;
begin
  insert into semi_lot(semi_id, lot_id, carrier_id, qty)
  select 'S' || substr(p_lot, 2) || case when (select jig_no from lot where lot_id = p_lot) is null then '-' || row_number() over (order by h.carrier_id) else '' end, p_lot, h.carrier_id, count(*)
  from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null
  where c.current_lot_id = p_lot and c.status = '정상' group by h.carrier_id
  on conflict (lot_id, carrier_id) do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_virtual_inspector(p_lot text)
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare p process_history%rowtype; v_items jsonb; v_p numeric; v_dot numeric; v_film numeric; v_n int;
begin
  select * into p from process_history where lot_id = p_lot and ended_at is null;
  if p.id is null or p.process not in ('열처리', '외관검사', '포장검사') or exists (select 1 from insp_run where process_id = p.id) then return 0; end if;
  if p.process = '열처리' then                    -- 설비가 파손 좌표를 보낸다 · 150회 넘은 지그에서 많다
    select jsonb_agg(jsonb_build_object('jig', h.carrier_id, 'row', h.row_no, 'col', h.col_no, 'code', 'BRK')) into v_items
    from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null join carrier r on r.carrier_id = h.carrier_id
    where c.current_lot_id = p_lot and c.status = '정상' and fn_cell_u(c.cell_id || ':H') < case when r.use_count >= 150 then 0.012 else 0.0015 end;
  elsif p.process = '외관검사' then               -- 1.0% (2호기 3순차 +3.2%) · 이물은 청소가 밀리면 늘어난다
    select 0.010 + case when equipment_id = 'HT-02' and seq = 3 then 0.032 else 0 end into v_p from heat_run where heat_run_id = (select heat_run_id from cell where lot_id = p_lot and heat_run_id is not null limit 1);
    v_p := coalesce(v_p, 0.010); v_dot := fn_sim_dot_factor(p_lot);
    select jsonb_agg(jsonb_build_object('jig', x.carrier_id, 'row', x.row_no, 'col', x.col_no,
                                        'code', case when x.u < 0.45 * v_p then 'SCR' when x.u < 0.60 * v_p then 'CHP' else 'DOT' end)) into v_items
    from (select h.carrier_id, h.row_no, h.col_no, fn_cell_u(c.cell_id || ':V') as u
          from cell c join slot_history h on h.cell_id = c.cell_id and h.valid_to is null where c.current_lot_id = p_lot and c.status = '정상') x
    where x.u < (0.60 + 0.40 * v_dot) * v_p;
  else                                             -- 포장검사: QR 을 읽는다 · 습도가 높으면 늘어난다
    v_film := 0.006 * fn_sim_film_factor();
    select jsonb_agg(jsonb_build_object('qr', x.current_qr, 'code', (array['FBB','FLF','FWR','STN','FLM','DOT'])[1 + floor(fn_cell_u(x.k || ':C') * 6)::int])) into v_items
    from (select c.current_qr, c.cell_id || ':P' || (select count(*) from rework w where w.cell_id = c.cell_id) as k
          from cell c where c.current_lot_id = p_lot and c.status = '정상' and c.current_qr is not null) x
    where fn_cell_u(x.k) < v_film;
  end if;
  v_n := coalesce(jsonb_array_length(v_items), 0);
  perform fn_defect_report(p_lot, v_items, '설비');
  insert into insp_run(process_id, lot_id, process, cells, defects) values (p.id, p_lot, p.process, p.in_qty, v_n);
  return v_n;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_dot_factor(p_lot text)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  select least(4, 1 + 0.4 * greatest(0, coalesce((select clean_age from heat_run where heat_run_id = (select heat_run_id from cell where lot_id = p_lot and heat_run_id is not null limit 1)), 0) - 4))
$function$;

CREATE OR REPLACE FUNCTION public.fn_claim_open(p_qr text, p_defect text, p_cause text, p_desc text DEFAULT NULL::text)
 RETURNS bigint
 LANGUAGE plpgsql
AS $function$
declare
  v_cell text; v_lot text; v_cust text; v_run text; v_furnace text; v_rdate date; v_pdate date; v_id bigint;
begin
  select q.cell_id, c.lot_id, q.customer_id, c.heat_run_id into v_cell, v_lot, v_cust, v_run
  from qr_history q join cell c using (cell_id) where q.qr_code = p_qr;
  if v_cell is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;

  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description)
  values (p_qr, v_cell, v_lot, v_cust, p_defect, p_cause, p_desc)
  returning claim_id into v_id;

  if p_cause = '원장' then
    insert into claim_cell select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status from cell c join lot l using (lot_id) where l.box_id = (select box_id from lot where lot_id = v_lot);      -- 원장이 원인이면 같은 박스의 지그 LOT 전부

  elsif p_cause = '열처리' then
    select equipment_id, run_date into v_furnace, v_rdate from heat_run where heat_run_id = v_run;
    if v_furnace is null then raise exception '셀 %의 열처리 기록이 없습니다', v_cell; end if;
    insert into claim_cell
    select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status
    from cell c join heat_run h on h.heat_run_id = c.heat_run_id
    where h.equipment_id = v_furnace and h.run_date = v_rdate;

  elsif p_cause = '포장' then
    select min(issued_at)::date into v_pdate from qr_history where cell_id = v_cell;
    insert into claim_cell
    select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status
    from cell c
    where c.cell_id in (select cell_id from qr_history group by cell_id having min(issued_at)::date = v_pdate);

  else
    insert into claim_cell select v_id, c.cell_id, c.lot_id, c.heat_run_id, c.status from cell c where c.cell_id = v_cell;
  end if;

  perform fn_claim_hold(v_id);
  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_qhold_release(p_hold bigint, p_worker text, p_reason text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare h quality_hold%rowtype; v_left int; v_since timestamptz;
begin
  select * into h from quality_hold where hold_id = p_hold for update;
  if h.hold_id is null then raise exception 'HOLD %이(가) 없습니다', p_hold; end if;
  if h.released_at is not null then raise exception '이미 해제된 HOLD 입니다'; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '해제 승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '해제 사유를 입력하세요'; end if;
  perform fn_need_dept(p_worker, array['품질'], '품질 HOLD 해제');
  update quality_hold set released_at = now(), released_by = p_worker, release_reason = btrim(p_reason) where hold_id = p_hold;

  if h.kind = '셀' then return h.lot_id || ' · B급 대기 셀 HOLD 해제'; end if;
  select count(*) into v_left from quality_hold where lot_id = h.lot_id and kind = 'LOT' and released_at is null;
  if v_left > 0 then return h.lot_id || ' · 해제 (다른 클레임 HOLD ' || v_left || '건 남음)'; end if;
  if exists (select 1 from process_history where lot_id = h.lot_id and ended_at is null and status = 'HOLD')
     and (select hold_reason from lot where lot_id = h.lot_id) like '품질 HOLD%' then
    perform fn_work_resume(h.lot_id);
  end if;
  -- 가상 공장: 멈춰 있던 시간만큼 다음 공정 시각을 미룬다 (HOLD 중에 작업한 기록이 생기지 않게)
  select min(held_at) into v_since from quality_hold where lot_id = h.lot_id and kind = 'LOT' and released_at >= h.held_at;
  update sim_slot   set start_at   = start_at   + (now() - v_since) where lot_id = (select box_id from lot where lot_id = h.lot_id);
  update sim_rework set created_at = created_at + (now() - v_since) where lot_id = h.lot_id;
  return h.lot_id || ' · HOLD 해제 · 작업 가능';
end $function$;

CREATE OR REPLACE FUNCTION public.fn_work_hold(p_lot text, p_reason text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
begin
  update process_history set status = 'HOLD', hold_since = now(),
         note = concat_ws(' / ', note, 'HOLD: ' || coalesce(p_reason, '사유 없음'))
  where ended_at is null and status = '진행' and (lot_id = p_lot or lot_id = any(fn_furnace_mates(p_lot, p_reason)));
  if not found then raise exception '진행 중인 작업이 아니다'; end if;
  update lot set hold = true, hold_reason = p_reason where lot_id = p_lot or lot_id = any(fn_furnace_mates(p_lot, p_reason));
  return 'HOLD';
end $function$;

CREATE OR REPLACE FUNCTION public.fn_work_resume(p_lot text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
begin
  perform fn_check_qhold(p_lot);
  if not exists (select 1 from process_history where lot_id = p_lot and ended_at is null and status = 'HOLD') then raise exception 'HOLD 상태가 아니다'; end if;
  update process_history
     set status = '진행', hold_min = hold_min + round(extract(epoch from now() - hold_since) / 60.0, 1), hold_since = null
  where ended_at is null and status = 'HOLD' and (lot_id = p_lot or lot_id = any(fn_furnace_mates(p_lot, '')) and not fn_lot_qhold(lot_id));
  update lot set hold = false, hold_reason = null where lot_id = p_lot or lot_id = any(fn_furnace_mates(p_lot, '')) and not fn_lot_qhold(lot_id);
  return '재개';
end $function$;

CREATE OR REPLACE FUNCTION public.fn_makeup_receive(p_id bigint)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare m makeup%rowtype; v_lot text;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status <> '계획됨' then raise exception '계획에 넣은 보충 건만 입고할 수 있습니다 (지금: %)', m.status; end if;
  v_lot := fn_receive_box(m.model_id, m.order_no, greatest(1, least(5, ceil(m.cells / 100.0)::int)));
  update makeup set status = '투입 완료', new_lot_id = v_lot, received_at = now() where id = p_id;
  return v_lot;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_makeup_plan(p_id bigint, p_worker text, p_date date, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare m makeup%rowtype; v_due date;
begin
  select * into m from makeup where id = p_id for update;
  if m.id is null then raise exception '보충 건 %이(가) 없습니다', p_id; end if;
  if m.status not in ('계획 대기', '계획됨') then raise exception '이미 처리된 보충 건입니다 (%)', m.status; end if;
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  if p_date is null or p_date < current_date then raise exception '투입일은 오늘부터 고를 수 있습니다'; end if;
  perform fn_need_dept(p_worker, array['생산관리'], '보충 투입 계획');
  if (select status from v_order_progress where order_no = m.order_no) = '취소' then raise exception '취소된 수주입니다 (%)', m.order_no; end if;
  update makeup set status = '계획됨', planned_by = p_worker, planned_at = now(), plan_date = p_date, note = nullif(btrim(p_note), '') where id = p_id;
  select due_date into v_due from sales_order where order_no = m.order_no;
  return m.order_no || ' · ' || to_char(p_date, 'MM-DD') || ' 계획에 보충 투입 추가' || case when p_date >= v_due then ' · 납기(' || to_char(v_due, 'MM-DD') || ')를 넘길 수 있음 → 고객 협의' else '' end;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_delay_pass(p_alarm bigint, p_worker text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare a alarm%rowtype; v_proc text;
begin
  perform fn_need_dept(p_worker, array['생산관리'], '생산 지연 전달');
  select * into a from alarm where alarm_id = p_alarm and source_module = '생산계획' for update;
  if a.alarm_id is null then raise exception '생산 지연 알람이 아닙니다'; end if;
  if a.status = '해제' then raise exception '이미 따라잡아 해제된 지연입니다'; end if;
  if exists (select 1 from delay_action where alarm_id = p_alarm) then raise exception '이미 전달했습니다'; end if;
  v_proc := coalesce((select process from v_plan_late where lot_id = a.lot_id order by late_min desc limit 1), (select status from lot where box_id = a.lot_id and status <> '완료' limit 1));
  insert into delay_action(alarm_id, lot_id, process, passed_by) values (p_alarm, a.lot_id, v_proc, p_worker);
  update alarm set status = '조치 중', acked_at = coalesce(acked_at, now()), acked_by = coalesce(acked_by, p_worker) where alarm_id = p_alarm;
  return format('%s · %s 파트장에게 전달 · 다음은 [제조] 반장 현장 조절', a.lot_id, v_proc);
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_stop_lot()
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare v record; n int := 0; h int; v_big boolean;
begin
  for v in select x.* from v_stop_lot x where exists (select 1 from sim_slot s where s.lot_id = (select box_id from lot where lot_id = x.lot_id)) or exists (select 1 from sim_rework r where r.lot_id = x.lot_id) loop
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
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_makeup()
 RETURNS integer
 LANGUAGE plpgsql
AS $function$
declare m record; n int := 0; v_lot text; v_f text; v_at timestamptz;
begin
  for m in select x.* from makeup x where x.status in ('계획 대기', '계획됨') and exists (select 1 from sim_slot s where s.lot_id = (select box_id from lot where lot_id = x.scrap_lot_id)) loop
    begin
      if m.status = '계획 대기' and m.created_at < now() - interval '30 minutes' then
        perform fn_makeup_plan(m.id, 'W-301', current_date + 1, '폐기 LOT ' || m.scrap_lot_id || ' 보충');
      elsif m.status = '계획됨' and now() >= m.plan_date + time '02:00' then                    -- 열처리 07시 목표, 가공 4시간 + 여유 1시간
        v_f := case when m.model_id = 'DP-B200' then 'HT-03' else 'HT-01' end;
        v_at := greatest(m.plan_date + time '07:00', now() + interval '4 hours');
        v_lot := fn_makeup_receive(m.id);
        insert into sim_slot(day, seq, furnace, lot_id, start_at)
        select v_at::date, greatest(3, coalesce(max(seq), 3)) + 1, v_f, v_lot, v_at from sim_slot where day = v_at::date and furnace = v_f;
      else continue;
      end if;
      n := n + 1;
    exception when others then raise warning '보충 투입 실패 %: %', m.id, sqlerrm; end;
  end loop;
  return n;
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_tick()
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare
  d date; s int; f int; v_start timestamptz; v_lot text; v_model text; v_order text; sl record;
  n_new int := 0; n_step int := 0; n_err int := 0; v_err text; t record; v_qr text; v_claim bigint; v_eq text;
  v_reason text; v_qty_a int; v_qty_b int;
begin
  perform set_config('timezone', 'Asia/Seoul', true);



  -- 1. 계획 슬롯
  for d in select g::date from generate_series(greatest(current_date - 7, least(current_date - 1, coalesce((select max(run_date) from heat_run) + 1, current_date - 1))), current_date + 9, interval '1 day') g loop
    continue when exists (select 1 from heat_run h where h.run_date = d
                            and not exists (select 1 from sim_slot x where x.lot_id = h.lot_id));
    for s in 1..3 loop
      for f in 1..3 loop
        v_start := d + time '01:00' + (s - 1) * interval '8 hours'
                   + ((abs(hashtext(d::text || s || f)) % 50) * interval '1 minute');
        insert into sim_slot(day, seq, furnace, start_at) values (d, s, 'HT-0' || f, v_start)
        on conflict do nothing;
      end loop;
    end loop;
  end loop;

  -- 2. 원장 입고: 가공 2시간 전 (가공 대기로 쌓임)
  perform fn_plan_daily();
  for sl in select * from sim_slot where lot_id is null and start_at - interval '5 hours' <= now() and fn_plan_slot_ok(day, seq, furnace) order by start_at, furnace loop
    v_model := case when sl.furnace = 'HT-03' then 'DP-B200' else 'DP-A100' end;
    v_order := 'SO-' || to_char(sl.day, 'MMDD') || case when sl.furnace = 'HT-03' then '-B' else '-A' end;
    v_qty_a := 2850 + case when abs(hashtext(sl.day::text || 'A')) % 5 = 0 then 600 else 0 end;   -- 다섯 건 중 한 건은 많이 → 지연
    v_qty_b := 1425 + case when abs(hashtext(sl.day::text || 'B')) % 5 = 0 then 400 else 0 end;
    insert into sales_order(order_no, customer_id, model_id, order_qty, due_date, created_at)
    values ('SO-' || to_char(sl.day, 'MMDD') || '-A', 'CUST-A', 'DP-A100', v_qty_a, sl.day + 2, sl.day - 2 + time '14:00'),
           ('SO-' || to_char(sl.day, 'MMDD') || '-B', 'CUST-B', 'DP-B200', v_qty_b, sl.day + 2, sl.day - 2 + time '15:30')
    on conflict (order_no) do nothing;
    begin
      v_lot := fn_receive_lot(v_model, v_order);
      update lot set created_at = sl.start_at - interval '5 hours' where box_id = v_lot;
      update sim_slot set lot_id = v_lot where day = sl.day and seq = sl.seq and furnace = sl.furnace;
      n_new := n_new + 1;
    exception when others then
      n_err := n_err + 1; v_err := sqlerrm;
    end;
  end loop;

  -- 3. HOLD 재개: 40~90분 지난 HOLD
  for t in select p.lot_id from process_history p join lot l using (lot_id) join sim_slot x on x.lot_id = l.box_id
           where p.ended_at is null and p.status = 'HOLD'
             and p.hold_since < now() - (40 + abs(hashtext(p.lot_id || p.process)) % 50) * interval '1 minute' loop
    begin perform fn_work_resume(t.lot_id); exception when others then null; end;
  end loop;

  -- 4. 진행 중 LOT 을 지금 시각까지 (HOLD 중이면 그 공정에서 멈춰 있음)
  perform fn_sim_clean();
  perform fn_sim_spare();
  perform fn_sim_stop_lot();
  perform fn_sim_makeup();
  n_step := fn_sim_flow();
  perform fn_plan_alarm();

  -- 5. 새 HOLD: 하루 3~4건쯤
  if random() < 0.012 then
    select p.lot_id, p.process into t from process_history p join lot l using (lot_id) join sim_slot x on x.lot_id = l.box_id
    where p.ended_at is null and p.status = '진행' and p.process in ('열처리', '외관검사', '포장검사')
      and coalesce(p.note, '') not like '%HOLD%'
    order by random() limit 1;
    if t.lot_id is not null then
      v_reason := case t.process
        when '열처리'   then (array['로 내 온도 편차 · 정비 확인 대기', '열전대 값 튐 · 보전 점검 대기'])[1 + floor(random() * 2)::int]
        when '외관검사' then (array['불량률 기준 초과 · 품질 판정 대기', '원장 이물 의심 · 샘플 재검사'])[1 + floor(random() * 2)::int]
        else                 (array['필름 기포 연속 발생 · 자재 LOT 확인', 'QR 판독 오류 · 라벨 재출력 대기'])[1 + floor(random() * 2)::int]
      end;
      begin perform fn_work_hold(t.lot_id, v_reason); exception when others then null; end;
    end if;
  end if;

  -- 6. 지그 세척 · 검사
  perform fn_sim_rework();
  perform fn_sim_fault();
  perform fn_sim_claim();
  update carrier set status = '세척 중', updated_at = now()
  where status = '세척 대기' and updated_at < now() - interval '2 hours';
  update carrier set status = '검사 대기', last_cleaned_at = now(), updated_at = now()
  where status = '세척 중' and updated_at < now() - interval '30 minutes';
  for t in select carrier_id, use_count from carrier where status = '검사 대기' and updated_at < now() - interval '1 hour'
           order by updated_at limit 1 loop
    continue when random() > 0.18;
    perform fn_inspect_carrier(t.carrier_id, round((0.20 + t.use_count / 250.0 + random() * 0.30)::numeric, 2), 1.00,
                                case fn_shift_of(now()) when '주간' then 'W-401' else 'W-402' end);
  end loop;

  -- 7. 설비 이상: 열처리기 '주의'(온도 편차 경고) / 그 밖의 설비 '정지' → 자동 복구
  update alarm set status = '해제', acked_at = coalesce(acked_at, occurred_at + interval '6 minutes'), acked_by = 'W-101',
         cleared_at = now()
  where source_module = '설비 보전' and grade = '중' and status <> '해제'
    and (message like '%온도 편차 경고' or message like '%정지 ·%')
    and occurred_at < now() - (case when message like '%부품 교체%' then 240 + abs(hashtext(alarm_id::text)) % 240 when message like '%정지 ·%' then 20 + abs(hashtext(alarm_id::text)) % 25
                                    else 30 + abs(hashtext(alarm_id::text)) % 30 end) * interval '1 minute';
  with back as (
    update equipment e set status = '가동', updated_at = now()
    where e.status in ('주의', '정지') and e.equipment_id <> 'RCV-01'
      and not exists (select 1 from alarm a where a.equipment_id = e.equipment_id and a.status <> '해제')
    returning e.equipment_id, e.status as was
  )
  insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
  select equipment_id, case when equipment_id like 'HT-%' then '주의' else '정지' end, '가동', '조치 완료', now() from back;

  if random() < 0.007 then
    v_eq := 'HT-0' || (1 + floor(random() * 3))::int;
    if (select status from equipment where equipment_id = v_eq) = '가동' then
      insert into alarm(grade, source_module, equipment_id, message, status, occurred_at)
      values ('중', '설비 보전', v_eq, '열처리 ' || right(v_eq, 1) || '호기 온도 편차 경고', '발생', now());
      update equipment set status = '주의', updated_at = now() where equipment_id = v_eq;
      insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
      values (v_eq, '가동', '주의', '온도 편차', now());
    end if;
  end if;
  if random() < 0.008 then
    select equipment_id, name into t from equipment
    where status = '가동' and active and split_part(equipment_id, '-', 1) in ('CUT', 'VI', 'FP', 'PI', 'PK')
    order by random() limit 1;
    if t.equipment_id is not null then
      v_reason := case split_part(t.equipment_id, '-', 1)
        when 'CUT' then (array['로봇 무언정지', '흡착 패드 진공 저하'])[1 + floor(random() * 2)::int]
        when 'VI'  then (array['비전 카메라 응답 없음', '조명 밝기 이상'])[1 + floor(random() * 2)::int]
        when 'FP'  then (array['필름 걸림', '필름 롤 교체'])[1 + floor(random() * 2)::int]
        when 'PI'  then (array['QR 리더 통신 끊김', '판정 PC 재부팅'])[1 + floor(random() * 2)::int]
        else            (array['라벨 프린터 용지 걸림', '컨베이어 센서 오감지'])[1 + floor(random() * 2)::int]
      end;
      insert into alarm(grade, source_module, equipment_id, message, status, occurred_at)
      values ('중', '설비 보전', t.equipment_id, t.name || ' 정지 · ' || v_reason, '발생', now());
      update equipment set status = '정지', updated_at = now() where equipment_id = t.equipment_id;
      insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
      values (t.equipment_id, '가동', '정지', v_reason, now());
    end if;
  end if;

  -- 8. 현장 고장 접수
  perform fn_sim_jig_disposition();
  if random() < 0.005 and extract(hour from now()) between 6 and 22 then
    select * into t from sim_fault_template where cardinality(fn_fault_safety(comment)) = 0 and equipment_id in (select equipment_id from equipment where active) order by random() limit 1;
    perform fn_fault_report(t.equipment_id, t.comment, t.urgency);
  end if;

  -- 9. 월요일 10:30 클레임
  if extract(dow from current_date) = 1 and now()::time >= time '10:30'
     and not exists (select 1 from claim where received_at::date = current_date and description = '고객 입고검사에서 스크래치 발견') then
    select q.qr_code into v_qr
    from heat_run h join cell x on x.heat_run_id = h.heat_run_id join qr_history q on q.qr_code = x.current_qr
    where h.run_date = current_date - 5 and h.equipment_id = 'HT-02' and h.seq = 3 and x.status = '출하'
    order by random() limit 1;
    if v_qr is not null then
      v_claim := fn_claim_open_scoped(v_qr, 'SCR', '열처리 회차', current_date - 5, current_date - 5, '고객 입고검사에서 스크래치 발견');
    end if;
  end if;

  return format('새 LOT %s · 공정 진행 %s%s', n_new, n_step, case when n_err > 0 then ' · 오류 ' || n_err || ' (' || v_err || ')' else '' end);
end $function$;

CREATE OR REPLACE FUNCTION public.fn_sim_min(p_lot text, p_process text)
 RETURNS interval
 LANGUAGE sql
 STABLE
AS $function$
  select (s.std_min * (0.85 + (abs(hashtext(case when p_process = '열처리' then coalesce(l.box_id, p_lot) else p_lot end || p_process)) % 31) / 100.0)                              -- ±15%
          * case when l.lot_type = 'REWORK' and p_process <> '세정' then 0.25
                 when l.lot_type = '정규' and p_process <> '열처리' then l.sheet_count / 50.0 else 1 end) * interval '1 minute'  -- 100셀
  from process_std s, lot l where s.process = p_process and l.lot_id = p_lot
$function$;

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
        for q in select b.lot_id from lot b where b.lot_id = s.lot_id or (s.process = '열처리' and b.box_id = (select box_id from lot where lot_id = s.lot_id) and b.status = '열처리'
                   and not fn_lot_qhold(b.lot_id) and not exists (select 1 from process_history p where p.lot_id = b.lot_id and p.ended_at is null)) order by 1 loop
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

grant select on raw_box, lot, v_work_queue, v_trace, v_plan_late, v_makeup, v_heat_run_dot, v_defect_by_furnace_seq, v_yield_split, v_jig_status to anon;
notify pgrst, 'reload schema';
