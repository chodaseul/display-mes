-- =====================================================================
-- Display MES · 005 가상 2주 운전
-- 선행: 001 ~ 004
-- 실행:  select fn_simulate();            -- 기본: 14일, 지그 600개
--        select fn_simulate(14, 600, 0.42);
-- ⚠ 운영 데이터(LOT·셀·지그·알람 이력)를 지우고 새로 만든다. 기준정보(모델·설비·작업자)는 그대로.
--
-- 일부러 심어둔 문제 (분석 화면에서 찾아낼 것)
--   ① 열처리 2호기는 3순차(저녁 투입)부터 외관 불량률이 높다       → v_defect_by_furnace_seq
--   ② 야간 알람은 응답이 늦어 2·3차 호출까지 간다, 정지 손실도 크다  → v_alarm_response, v_stop_loss
--   ③ 사용 150회 넘은 지그에서 파손이 급증한다                     → v_jig_life_break
--   ④ 세척 뒤 틀어짐 검사가 밀려 '검사 대기' 지그가 쌓여 있다         → v_jig_fleet
-- =====================================================================

create or replace function fn_simulate(p_days int default 14, p_jigs int default 600, p_seed double precision default 0.42)
returns text language plpgsql as $$
declare
  v_today   date;
  v_day     date;
  d int; s int; f int; i int; k int;
  v_eq text; v_model text; v_cust text; v_lot text; v_run text; v_prefix text; v_len int;
  v_start timestamptz; v_lotno int; n_lots int := 0;
  v_jigs text[];
  r record; v_old text; v_new text;
  v_hour int; v_ack int; v_lvl int; v_alarm bigint; v_occ timestamptz; v_clear timestamptz; v_night boolean;
  v_live text; v_cnt int;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  perform setseed(p_seed);
  v_today := current_date;

  -- 0. 운영 데이터 초기화
  truncate table rework, qr_history, inspection, break_log, slot_history, process_history,
                 alarm_call, alarm, equipment_event, jig_inspection, cell, heat_run, sheet, lot, carrier
                 restart identity cascade;
  alter sequence seq_qr restart with 1;
  update equipment set status = '가동', updated_at = now();

  -- 1. 지그: 이미 오래 써온 지그들 (사용 횟수 0~174)
  insert into carrier(carrier_id, use_count, last_cleaned_at, status)
  select 'J-' || lpad(g::text, 4, '0'), floor(random() * 175)::int, now() - random() * interval '2 days', '사용 가능'
  from generate_series(1, p_jigs) g;

  -- 2. 지난 p_days일 운전: 하루 3순차 × 열처리 3대 = LOT 9개
  for d in reverse p_days..1 loop
    v_day := v_today - d;
    v_lotno := 0;
    for s in 1..3 loop
      for f in 1..3 loop
        v_lotno := v_lotno + 1;
        n_lots  := n_lots + 1;
        v_eq    := 'HT-0' || f;
        v_model := case when f = 3 then 'DP-B200' else 'DP-A100' end;
        v_cust  := case when f = 3 then 'CUST-B' else 'CUST-A' end;
        v_prefix:= case when f = 3 then 'B-' else 'A' || to_char(v_day, 'YYMMDD') end;
        v_len   := case when f = 3 then 8 else 6 end;
        v_start := (v_day + time '01:00' + (s - 1) * interval '8 hours') + random() * interval '90 minutes';
        v_lot   := 'L-' || to_char(v_day, 'YYMMDD') || '-' || lpad(v_lotno::text, 2, '0');
        v_run   := v_eq || '-' || to_char(v_day, 'YYMMDD') || '-' || lpad(s::text, 2, '0');

        select array_agg('J-' || lpad((((n_lots - 1) * 5 + g) % p_jigs + 1)::text, 4, '0') order by g)
          into v_jigs from generate_series(0, 4) g;
        update carrier set use_count = use_count + 1 where carrier_id = any(v_jigs);

        insert into lot(lot_id, model_id, order_no, status, created_at)
        values (v_lot, v_model, 'SO-' || to_char(v_day, 'MMDD'), '완료', v_start - interval '5 hours');
        insert into sheet select v_lot, g from generate_series(1, 50) g;
        insert into heat_run(heat_run_id, equipment_id, run_date, seq, lot_id, temp_set, started_at, ended_at)
        values (v_run, v_eq, v_day, s, v_lot, 450, v_start, v_start + interval '6 hours');

        -- 셀 500개: 파손(노후 지그) · 외관 불량(2호기 3순차) · 정상
        insert into cell(cell_id, lot_id, sheet_no, pos, status, current_process, heat_run_id, created_at)
        select v_lot || '-' || lpad(sh::text, 2, '0') || '-' || lpad(p::text, 2, '0'), v_lot, sh, p,
               case when rr.r1 < (case when j.use_count >= 150 then 0.012 else 0.0015 end) then '파손'
                    when rr.r2 < 0.010 + (case when f = 2 and s >= 3 then 0.032 else 0 end) then '불량'
                    else '정상' end,
               '포장·출하', v_run, v_start - interval '4 hours'
        from generate_series(1, 50) sh
        cross join generate_series(1, 10) p
        join (select t.cid, t.ord, c.use_count
                from unnest(v_jigs) with ordinality t(cid, ord) join carrier c on c.carrier_id = t.cid) j
          on j.ord = (sh - 1) / 10 + 1
        cross join lateral (select random() + 0 * sh * p as r1, random() + 0 * sh * p as r2) rr;

        insert into slot_history(cell_id, carrier_id, row_no, col_no, valid_from, valid_to, reason)
        select cell_id, v_jigs[(sheet_no - 1) / 10 + 1], (sheet_no - 1) % 10 + 1, pos,
               v_start - interval '4 hours', v_start + interval '9 hours', '적재'
        from cell where lot_id = v_lot;

        insert into break_log(carrier_id, row_no, col_no, cell_id, equipment_id, shifted_cells, occurred_at)
        select v_jigs[(sheet_no - 1) / 10 + 1], (sheet_no - 1) % 10 + 1, pos, cell_id, v_eq,
               100 - (((sheet_no - 1) % 10) * 10 + pos), v_start + interval '2 hours'
        from cell where lot_id = v_lot and status = '파손';

        insert into inspection(cell_id, process, result, defect_code, inspected_at)
        select cell_id, '외관검사', '불량', (array['SCR','DOT'])[1 + floor(random() * 2)::int], v_start + interval '7 hours'
        from cell where lot_id = v_lot and status = '불량';

        -- 필름포장: 실물 셀 QR
        insert into qr_history(qr_code, cell_id, customer_id, status, issued_at)
        select v_prefix || lpad(nextval('seq_qr')::text, v_len, '0'), cell_id, v_cust, '유효', v_start + interval '9 hours'
        from (select cell_id from cell where lot_id = v_lot and status = '정상' order by sheet_no, pos) x;
        update cell c set current_qr = q.qr_code, status = '출하'
        from qr_history q where q.cell_id = c.cell_id and c.lot_id = v_lot and q.status = '유효';

        -- 포장검사 리워크: 약 0.6% → 새 QR, 다시 불량 30%, 3번째는 폐기
        for r in select cell_id from cell where lot_id = v_lot and status = '출하' and random() < 0.006 loop
          i := 1;
          loop
            select qr_code into v_old from qr_history where cell_id = r.cell_id and status = '유효';
            insert into inspection(cell_id, process, result, defect_code, inspected_at)
            values (r.cell_id, '포장검사', '불량', 'FLM', v_start + interval '10 hours' + i * interval '30 minutes');
            if i = 3 then
              update qr_history set status = '대체됨', replaced_at = v_start + interval '12 hours' where qr_code = v_old;
              update cell set status = '폐기', current_qr = null where cell_id = r.cell_id;
              exit;
            end if;
            v_new := v_prefix || lpad(nextval('seq_qr')::text, v_len, '0');
            update qr_history set status = '대체됨', replaced_at = v_start + interval '10 hours' + i * interval '40 minutes' where qr_code = v_old;
            insert into qr_history(qr_code, cell_id, customer_id, status, issued_at)
            values (v_new, r.cell_id, v_cust, '유효', v_start + interval '10 hours' + i * interval '40 minutes');
            update qr_history set replaced_by = v_new where qr_code = v_old;
            insert into rework(cell_id, defect_code, old_qr, new_qr, rework_no, created_at)
            values (r.cell_id, 'FLM', v_old, v_new, i, v_start + interval '10 hours' + i * interval '40 minutes');
            update cell set current_qr = v_new where cell_id = r.cell_id;
            exit when random() > 0.30;
            i := i + 1;
          end loop;
        end loop;
      end loop;
    end loop;

    -- 열처리 온도 이탈 알람: 하루 1~2건. 야간은 응답이 늦다
    for k in 1..(1 + floor(random() * 2))::int loop
      v_hour  := floor(random() * 24)::int;
      v_night := v_hour < 8 or v_hour >= 20;
      v_occ   := (v_day + make_time(v_hour, floor(random() * 60)::int, 0));
      v_eq    := 'HT-0' || (1 + floor(random() * 3))::int;
      v_ack   := case when v_night then 9 + floor(random() * 32)::int else 2 + floor(random() * 8)::int end;
      v_lvl   := least(3, 1 + v_ack / 10);
      v_clear := v_occ + (v_ack + 15 + floor(random() * 40)::int) * interval '1 minute';
      insert into alarm(grade, source_module, equipment_id, message, status, call_level, occurred_at, acked_at, acked_by, cleared_at, re_alarm_count)
      values ('상', '설비 보전', v_eq, '열처리 ' || right(v_eq, 1) || '호기 온도 이탈', '해제', v_lvl, v_occ,
              v_occ + v_ack * interval '1 minute',
              case v_lvl when 1 then case when v_night then 'W-102' else 'W-101' end
                         when 2 then case when v_night then 'W-202' else 'W-201' end else 'W-301' end,
              v_clear, v_lvl - 1)
      returning alarm_id into v_alarm;
      insert into alarm_call(alarm_id, call_level, worker_id, sent_at, responded_at)
      select v_alarm, l,
             case l when 1 then case when v_night then 'W-102' else 'W-101' end
                    when 2 then case when v_night then 'W-202' else 'W-201' end else 'W-301' end,
             v_occ + (l - 1) * interval '10 minutes',
             case when l = v_lvl then v_occ + v_ack * interval '1 minute' end
      from generate_series(1, v_lvl) l;
      insert into equipment_event(equipment_id, from_status, to_status, reason, occurred_at)
      values (v_eq, '가동', '정지', '온도 이탈', v_occ), (v_eq, '정지', '가동', '조치 완료', v_clear);
    end loop;
  end loop;

  -- 3. 지그 틀어짐 검사 이력: 오래 쓴 지그일수록 틀어짐이 크다
  insert into jig_inspection(carrier_id, skew_mm, limit_mm, result, inspected_at)
  select carrier_id, sk, 1.00, case when sk <= 1.00 then '합격' else '불합격' end,
         now() - (g * 4 + random() * 3) * interval '1 day'
  from (select c.carrier_id, g, round((0.20 + c.use_count / 250.0 + random() * 0.30)::numeric, 2) as sk
          from carrier c cross join generate_series(0, 2) g) x;

  -- 4. 지금 상태: 마지막 검사 불합격 → 사용 금지, 세척 대기 40, 검사 대기 90 (병목)
  update carrier c set status = '사용 금지'
  where (select result from jig_inspection j where j.carrier_id = c.carrier_id order by inspected_at desc limit 1) = '불합격';
  update carrier set status = '세척 대기', last_cleaned_at = now() - interval '1 day'
  where carrier_id in (select carrier_id from carrier where status = '사용 가능' order by random() limit 40);
  update carrier set status = '검사 대기', last_cleaned_at = now() - random() * interval '6 hours'
  where carrier_id in (select carrier_id from carrier where status = '사용 가능' order by random() limit 90);

  -- 5. 오늘 진행 중인 LOT (실제 함수로 생성 → 관제 화면 지그 좌석판에 보임)
  perform fn_start_heat_run(fn_create_lot('DP-A100', 'SO-TODAY'), 'HT-01');
  perform fn_start_heat_run(fn_create_lot('DP-A100', 'SO-TODAY'), 'HT-02');
  perform fn_start_heat_run(fn_create_lot('DP-B200', 'SO-TODAY'), 'HT-03');
  v_live := fn_create_lot('DP-A100', 'SO-TODAY');
  perform fn_start_heat_run(v_live, 'HT-01');
  perform fn_visual_inspect(v_live);
  perform fn_create_lot('DP-A100', 'SO-TODAY');
  perform fn_create_lot('DP-B200', 'SO-TODAY');
  select carrier_id into v_live from v_carrier_seats order by carrier_id limit 1;
  perform fn_break(v_live, 3, 4, 'HT-01');

  -- 지그 관련 열린 알람
  insert into alarm(grade, source_module, carrier_id, message, occurred_at)
  values ('중', '지그 관리', null, '검사 대기 지그 ' || (select count(*) from carrier where status = '검사 대기') || '개 · 투입 가능 지그 부족 예상', now() - interval '25 minutes'),
         ('하', '지그 관리', null, '세척 주기 도래 지그 ' || (select count(*) from carrier where status = '세척 대기') || '개', now() - interval '50 minutes');

  select count(*) into v_cnt from cell;
  return format('완료 · %s일 · LOT %s개 · 셀 %s개 · 지그 %s개', p_days, (select count(*) from lot), v_cnt, p_jigs);
end $$;
