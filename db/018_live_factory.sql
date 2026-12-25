-- =====================================================================
-- Display MES · 018 · 실시간으로 돌아가는 가상 공장
--   5분마다 fn_sim_tick() 이 "지금 시각에 공장이 있어야 할 모습"까지 한 칸씩 진행한다.
--   진짜 MES 작업 함수(fn_receive_lot · fn_work_start · fn_work_end · fn_rework_or_scrap)를 그대로 쓰므로
--   작업 실적 · 셀 이력 · QR · 지그 좌석이 현장 화면에서 손으로 한 것과 똑같이 쌓인다.
--
--   하루 계획: 3순차 × 열처리 3대 = LOT 9개 (2호기 3순차는 외관 불량이 높게 심어둠)
--     순차 시작(열처리 투입) 01시 · 09시 · 17시 (+0~50분)
--     가공 -5h ~ -4h → 열처리 0 ~ 6h → 외관검사 6h10m ~ 7h → 필름포장 8h30m ~ 9h
--     → 포장검사 9h30m ~ 12h → 포장·출하 12h ~ 13h
--   지그: 필름포장 뒤 세척 대기 → (세척 30분) → 검사 대기 → 틀어짐 검사 → 사용 가능 / 사용 금지
--   설비: 가끔 '주의'(온도 편차 경고, 중 알람) → 30~60분 뒤 자동 해제 · 텔레그램 호출은 하지 않는다
--   현장 고장 접수 · 월요일 클레임도 시간에 맞춰 생긴다
-- 선행: 015 ~ 017. 다시 실행해도 안전하다.
-- =====================================================================

create table if not exists sim_slot (
  day       date not null,
  seq       int  not null,
  furnace   text not null,
  lot_id    text references lot(lot_id) on delete cascade,
  start_at  timestamptz not null,           -- 열처리 투입 예정 시각
  primary key (day, seq, furnace)
);

-- 공정 시간표 (열처리 투입 시각 기준 오프셋)
create or replace function fn_sim_step(p_process text, out eq_fixed text, out s_off interval, out e_off interval)
language sql immutable as $$
  select e, s, x from (values
    ('가공',      'CUT-01', interval '-5 hours',           interval '-4 hours'),
    ('열처리',    null,     interval '0',                  interval '6 hours'),
    ('외관검사',  'VI-01',  interval '6 hours 10 minutes', interval '7 hours'),
    ('필름포장',  'FP-01',  interval '8 hours 30 minutes', interval '9 hours'),
    ('포장검사',  'PI-01',  interval '9 hours 30 minutes', interval '12 hours'),
    ('포장·출하', 'PK-01',  interval '12 hours',           interval '13 hours')
  ) v(p, e, s, x) where p = p_process
$$;

-- 한 LOT 을 지금 시각까지 진행
create or replace function fn_sim_advance(p_day date, p_seq int, p_furnace text, p_lot text, p_start timestamptz)
returns int language plpgsql as $$
declare
  v_proc text; v_open bigint; st record; v_worker text; v_eq text; n int := 0;
  v_brk int; v_vis int; a int; b int; c int; r record; v_code text; v_res text; i int;
  v_due timestamptz;
begin
  v_worker := case p_seq when 2 then 'W-001' else 'W-002' end;
  loop
    select status into v_proc from lot where lot_id = p_lot;
    exit when v_proc is null or v_proc = '완료';
    select * into st from fn_sim_step(v_proc);
    select id into v_open from process_history where lot_id = p_lot and ended_at is null;

    if v_open is null then
      v_due := p_start + st.s_off;
      exit when now() < v_due;
      v_eq := coalesce(st.eq_fixed, p_furnace);
      perform fn_work_start(p_lot, v_eq, v_worker);
      update process_history set started_at = v_due where lot_id = p_lot and ended_at is null;
      if v_proc = '열처리' then update heat_run set started_at = v_due where lot_id = p_lot; end if;
    else
      v_due := p_start + st.e_off;
      exit when now() < v_due;
      if v_proc = '열처리' then
        -- 파손: 150회 넘은 지그에 앉은 셀은 1.2%, 나머지 0.15%
        select round(sum(case when cr.use_count >= 150 then 0.012 else 0.0015 end) + random() - 0.5)::int into v_brk
        from slot_history h join cell x using (cell_id) join carrier cr using (carrier_id)
        where x.lot_id = p_lot and h.valid_to is null and x.status = '정상';
        perform fn_work_end(p_lot, jsonb_build_object('BRK', greatest(coalesce(v_brk, 0), 0)));
        update heat_run set ended_at = v_due where lot_id = p_lot;
      elsif v_proc = '외관검사' then
        -- 외관 불량 1.0% (2호기 3순차는 +3.2%) → 스크래치 45% · 이 나감 15% 폐기 / 이물 40% 세정 후 재포장(B급)
        v_vis := round((select count(*) from cell where lot_id = p_lot and status = '정상')
                       * (0.010 + case when p_furnace = 'HT-02' and p_seq = 3 then 0.032 else 0 end) * (0.6 + random() * 0.8))::int;
        a := round(v_vis * 0.45); b := round(v_vis * 0.15); c := greatest(v_vis - a - b, 0);
        perform fn_work_end(p_lot, jsonb_build_object('SCR', a, 'CHP', b, 'DOT', c));
        update cell x set status = case when i2.defect_code = 'DOT' then '정상' else '폐기' end
        from inspection i2
        where i2.cell_id = x.cell_id and x.lot_id = p_lot and x.status = '불량' and i2.process = '외관검사';
        update process_history set out_qty = out_qty + c, loss_qty = greatest(loss_qty - c, 0)
        where lot_id = p_lot and process = '외관검사';
      elsif v_proc = '포장검사' then
        -- 포장 불량 약 0.6% → B급 재작업(새 QR), 다시 불량이면 또 재작업, 3번째는 폐기
        for r in select cell_id from cell where lot_id = p_lot and status = '정상' and random() < 0.006 loop
          v_code := (array['FBB','FLF','FWR','STN','FLM'])[1 + floor(random() * 5)::int];
          i := 1;
          loop
            v_res := fn_rework_or_scrap(r.cell_id, v_code);
            exit when v_res like '폐기%' or random() > 0.30 or i >= 3;
            i := i + 1;
          end loop;
          update cell set status = '정상' where cell_id = r.cell_id and status = '불량';
        end loop;
        perform fn_work_end(p_lot, '{}'::jsonb);
      else
        perform fn_work_end(p_lot, '{}'::jsonb);
      end if;
      update process_history set ended_at = v_due where id = v_open;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- 5분마다
create or replace function fn_sim_tick() returns text language plpgsql as $$
declare
  d date; s int; f int; v_start timestamptz; v_lot text; v_model text; v_order text; sl record;
  n_new int := 0; n_step int := 0; n_err int := 0; v_err text; t record; v_qr text; v_claim bigint; v_eq text;
begin
  perform set_config('timezone', 'Asia/Seoul', true);

  -- 0. 오래 멈춰 있었으면(하루 이상) 빈 날짜를 하루치 생성으로 메운다
  if not exists (select 1 from heat_run where run_date >= current_date - 1) then
    perform fn_sim_catchup_days();
  end if;

  -- 1. 계획: 어제 ~ 내일 슬롯 등록 (하루치 생성으로 이미 채운 날은 건너뜀)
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

  -- 2. 원장 입고 시각(가공 시작)이 된 슬롯 → LOT 생성
  for sl in select * from sim_slot where lot_id is null and start_at - interval '5 hours' <= now() order by start_at, furnace loop
    v_model := case when sl.furnace = 'HT-03' then 'DP-B200' else 'DP-A100' end;
    v_order := 'SO-' || to_char(sl.day, 'MMDD') || case when sl.furnace = 'HT-03' then '-B' else '-A' end;
    insert into sales_order(order_no, customer_id, model_id, order_qty, due_date, created_at)
    values ('SO-' || to_char(sl.day, 'MMDD') || '-A', 'CUST-A', 'DP-A100', 2850, sl.day + 2, sl.day - 2 + time '14:00'),
           ('SO-' || to_char(sl.day, 'MMDD') || '-B', 'CUST-B', 'DP-B200', 1425, sl.day + 2, sl.day - 2 + time '15:30')
    on conflict (order_no) do nothing;
    begin
      v_lot := fn_receive_lot(v_model, v_order);
      update lot set created_at = sl.start_at - interval '5 hours 10 minutes' where lot_id = v_lot;
      update sim_slot set lot_id = v_lot where day = sl.day and seq = sl.seq and furnace = sl.furnace;
      n_new := n_new + 1;
    exception when others then
      n_err := n_err + 1; v_err := sqlerrm;
    end;
  end loop;

  -- 3. 진행 중 LOT 을 지금 시각까지
  for sl in select x.* from sim_slot x join lot l using (lot_id) where l.status <> '완료' order by x.start_at, x.furnace loop
    begin
      n_step := n_step + fn_sim_advance(sl.day, sl.seq, sl.furnace, sl.lot_id, sl.start_at);
    exception when others then
      n_err := n_err + 1; v_err := sqlerrm;
    end;
  end loop;

  -- 4. 지그: 세척 대기 2시간 넘으면 세척(30분) → 검사 대기 / 검사 대기는 시간당 약 2개씩 틀어짐 검사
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

  -- 5. 설비 '주의': 열처리기 온도 편차 경고 (하루 2번쯤) → 30~60분 뒤 해제
  update alarm set status = '해제', acked_at = coalesce(acked_at, occurred_at + interval '8 minutes'), acked_by = 'W-101',
         cleared_at = now()
  where source_module = '설비 보전' and grade = '중' and status <> '해제' and message like '%온도 편차 경고'
    and occurred_at < now() - (30 + abs(hashtext(alarm_id::text)) % 30) * interval '1 minute';
  with back as (
    update equipment e set status = '가동', updated_at = now()
    where e.status = '주의' and e.equipment_id like 'HT-%'
      and not exists (select 1 from alarm a where a.equipment_id = e.equipment_id and a.status <> '해제')
    returning e.equipment_id
  )
  insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
  select equipment_id, '주의', '가동', '온도 안정', now() from back;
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

  -- 6. 현장 고장 접수 (하루 1~2건)
  if random() < 0.005 and extract(hour from now()) between 6 and 22 then
    select * into t from sim_fault_template order by random() limit 1;
    perform fn_fault_report(t.equipment_id, t.comment, t.urgency);
  end if;

  -- 7. 월요일 10:30 클레임 (5일 전 2호기 3순차 출하 셀 · 열처리 회차 기준)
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

-- 빈 날짜 메우기 (하루치 생성, 진행 중 LOT 은 건드리지 않는 버전)
create or replace function fn_sim_catchup_days() returns text language plpgsql as $$
declare v_from date; v_day date; n int := 0;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  select coalesce(max(run_date) + 1, current_date - 14) into v_from from heat_run;
  v_day := v_from;
  while v_day < current_date - 1 loop
    perform fn_sim_day(v_day);
    perform fn_sim_process_history(v_day);
    v_day := v_day + 1; n := n + 1;
  end loop;
  return format('%s일 채움', n);
end $$;

-- 전환: 아침에 띄워둔 정지 상태 LOT 은 걷고, 지난 지그 알림은 닫고, 5분 주기로
select fn_sim_clear_live();
update alarm set status = '해제', cleared_at = now()
where source_module = '지그 관리' and status <> '해제' and occurred_at < now() - interval '1 day';
select cron.unschedule(jobid) from cron.job where jobname in ('display-mes-daily', 'display-mes-tick');
select cron.schedule('display-mes-tick', '*/5 * * * *', $$select fn_sim_tick()$$);
select fn_sim_tick();
