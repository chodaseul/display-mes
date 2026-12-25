-- =====================================================================
-- Display MES · 021 · 가상 공장을 더 현장답게 (대기 · HOLD · 설비 정지 · 수주 지연)
--   · 원장은 가공 2시간 전에 들어와 "가공 대기"로 쌓인다
--   · 공정마다 시작이 LOT 별로 0~40분 들쭉날쭉 → 공정 사이 대기 LOT 이 생긴다
--   · HOLD: 외관검사 · 포장검사 · 열처리 중 가끔 품질/설비 사유로 HOLD → 40~90분 뒤 재개
--   · 설비 정지: 가공 · 검사 · 포장 설비가 가끔 멈춤(중 알람) → 20~45분 뒤 재가동
--     정지 중에는 인터락으로 그 호기에 새 작업을 못 넣어 LOT 이 대기로 쌓인다
--   · 수주: 다섯 건 중 한 건은 수량이 많아 납기 안에 다 못 나가고 "지연"이 된다
--   텔레그램 호출은 상 알람만이라 가상 정지는 중 알람으로 둔다
-- 선행: 018 ~ 020. 다시 실행해도 안전하다.
-- =====================================================================

-- 공정 시간표: 뒤 공정과 겹치지 않게 여유를 둔다 (LOT 별 0~40분 지연을 더해도 안 겹침)
create or replace function fn_sim_step(p_process text, out eq_fixed text, out s_off interval, out e_off interval)
language sql immutable as $$
  select e, s, x from (values
    ('가공',      'CUT-01', interval '-5 hours',           interval '-4 hours'),
    ('열처리',    null,     interval '0',                  interval '6 hours'),
    ('외관검사',  'VI-01',  interval '6 hours 10 minutes', interval '7 hours'),
    ('필름포장',  'FP-01',  interval '8 hours 30 minutes', interval '9 hours'),
    ('포장검사',  'PI-01',  interval '10 hours',           interval '12 hours'),
    ('포장·출하', 'PK-01',  interval '12 hours 50 minutes', interval '13 hours 50 minutes')
  ) v(p, e, s, x) where p = p_process
$$;

-- LOT 별 시작 지연 (가공 · 열처리는 계획대로)
do $$
declare src text; j text := ' + case when v_proc in (''가공'',''열처리'') then interval ''0'' else (abs(hashtext(p_lot || v_proc)) % 40) * interval ''1 minute'' end';
begin
  src := pg_get_functiondef('fn_sim_advance(date,int,text,text,timestamptz)'::regprocedure);
  if position('hashtext(p_lot || v_proc)' in src) = 0 then
    src := replace(src, 'v_due := p_start + st.s_off;', 'v_due := p_start + st.s_off' || j || ';');
    src := replace(src, 'v_due := p_start + st.e_off;', 'v_due := p_start + st.e_off' || j || ';');
    execute src;
  end if;
end $$;

-- 5분마다 (018 의 tick 에 원장 대기 · HOLD · 설비 정지 · 수주 수량 변동 추가)
create or replace function fn_sim_tick() returns text language plpgsql as $$
declare
  d date; s int; f int; v_start timestamptz; v_lot text; v_model text; v_order text; sl record;
  n_new int := 0; n_step int := 0; n_err int := 0; v_err text; t record; v_qr text; v_claim bigint; v_eq text;
  v_reason text; v_qty_a int; v_qty_b int;
begin
  perform set_config('timezone', 'Asia/Seoul', true);

  if not exists (select 1 from heat_run where run_date >= current_date - 1) then
    perform fn_sim_catchup_days();
  end if;

  -- 1. 계획 슬롯
  for d in select g::date from generate_series(current_date - 1, current_date + 1, interval '1 day') g loop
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
  for sl in select * from sim_slot where lot_id is null and start_at - interval '7 hours' <= now() order by start_at, furnace loop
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
      update lot set created_at = sl.start_at - interval '7 hours' where lot_id = v_lot;
      update sim_slot set lot_id = v_lot where day = sl.day and seq = sl.seq and furnace = sl.furnace;
      n_new := n_new + 1;
    exception when others then
      n_err := n_err + 1; v_err := sqlerrm;
    end;
  end loop;

  -- 3. HOLD 재개: 40~90분 지난 HOLD
  for t in select p.lot_id from process_history p join sim_slot x using (lot_id)
           where p.ended_at is null and p.status = 'HOLD'
             and p.hold_since < now() - (40 + abs(hashtext(p.lot_id || p.process)) % 50) * interval '1 minute' loop
    begin perform fn_work_resume(t.lot_id); exception when others then null; end;
  end loop;

  -- 4. 진행 중 LOT 을 지금 시각까지 (HOLD 중이면 그 공정에서 멈춰 있음)
  for sl in select x.* from sim_slot x join lot l using (lot_id) where l.status <> '완료' order by x.start_at, x.furnace loop
    begin
      n_step := n_step + fn_sim_advance(sl.day, sl.seq, sl.furnace, sl.lot_id, sl.start_at);
    exception when others then
      n_err := n_err + 1; v_err := sqlerrm;
    end;
  end loop;

  -- 5. 새 HOLD: 하루 3~4건쯤
  if random() < 0.012 then
    select p.lot_id, p.process into t from process_history p join sim_slot x using (lot_id)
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
  update carrier set status = '세척 중', updated_at = now()
  where status = '세척 대기' and updated_at < now() - interval '2 hours';
  update carrier set status = '검사 대기', last_cleaned_at = now(), updated_at = now()
  where status = '세척 중' and updated_at < now() - interval '30 minutes';
  for t in select carrier_id, use_count from carrier where status = '검사 대기' and updated_at < now() - interval '1 hour'
           order by updated_at limit 1 loop
    continue when random() > 0.18;
    insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
    select t.carrier_id, sk, 1.00, case when sk <= 1.00 then '합격' else '불합격' end, now()
    from (select round((0.20 + t.use_count / 250.0 + random() * 0.30)::numeric, 2) sk) z;
    update carrier set status = case when (select result from jig_inspection where carrier_id = t.carrier_id
                                            order by inspected_at desc limit 1) = '합격' then '사용 가능' else '사용 금지' end,
           updated_at = now()
    where carrier_id = t.carrier_id;
  end loop;

  -- 7. 설비 이상: 열처리기 '주의'(온도 편차 경고) / 그 밖의 설비 '정지' → 자동 복구
  update alarm set status = '해제', acked_at = coalesce(acked_at, occurred_at + interval '6 minutes'), acked_by = 'W-101',
         cleared_at = now()
  where source_module = '설비 보전' and grade = '중' and status <> '해제'
    and (message like '%온도 편차 경고' or message like '%정지 ·%')
    and occurred_at < now() - (case when message like '%정지 ·%' then 20 + abs(hashtext(alarm_id::text)) % 25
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
    where status = '가동' and split_part(equipment_id, '-', 1) in ('CUT', 'VI', 'FP', 'PI', 'PK')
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
  if random() < 0.005 and extract(hour from now()) between 6 and 22 then
    select * into t from sim_fault_template order by random() limit 1;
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
end $$;

-- 지금 바로 보이게: 진행 중 LOT 하나 HOLD, 설비 하나 정지
do $$
declare v text;
begin
  select p.lot_id into v from process_history p join sim_slot x using (lot_id)
  where p.ended_at is null and p.status = '진행' and p.process = '포장검사' order by p.lot_id desc limit 1;
  if v is not null and not exists (select 1 from process_history where status = 'HOLD' and ended_at is null) then
    perform fn_work_hold(v, '필름 기포 연속 발생 · 자재 LOT 확인');
  end if;
  if not exists (select 1 from equipment where status = '정지') then
    insert into alarm(grade, source_module, equipment_id, message, status, occurred_at)
    values ('중', '설비 보전', 'VI-02', '외관검사기 2호기 정지 · 비전 카메라 응답 없음', '발생', now());
    update equipment set status = '정지', updated_at = now() where equipment_id = 'VI-02';
    insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
    values ('VI-02', '가동', '정지', '비전 카메라 응답 없음', now());
  end if;
end $$;
select fn_sim_tick();
