-- =====================================================================
-- Display MES · 015 · 매일 돌아가는 가상 공장
--   하루치 생산을 만드는 함수(fn_sim_day)를 따로 두고
--     ① 비어 있는 날짜를 한 번에 채우고 (fn_sim_catchup)
--     ② 매일 00:05 에 어제 하루치를 마감 + 오늘 진행 중인 LOT 을 새로 띄운다 (pg_cron)
--   그래서 화면을 언제 열어도 "오늘"의 데이터가 있다.
--
--   함께 바로잡은 로직
--     · 외관검사 불량을 셀 '현재 상태'가 아니라 검사 이력으로 센다
--       (B급으로 살려 출하했거나 폐기한 셀도 불량으로 집계되도록)
--     · 외관 불량 판정: 스크래치·이 나감 → 폐기, 이물 → 세정 후 재포장(B급 출하)
--     · 포장검사 재작업 코드: 필름 기포 · 들뜸 · 주름 · 얼룩 · 기타
--     · 날마다 수주(SO-MMDD-A/B) · 고장 접수 · 클레임도 함께 생긴다
-- 선행: 001 ~ 014. 다시 실행해도 안전하다.
-- =====================================================================

-- 조회가 느려지지 않도록
create index if not exists ix_insp_cell    on inspection(cell_id);
create index if not exists ix_qr_cell      on qr_history(cell_id);
create index if not exists ix_slot_cell    on slot_history(cell_id);
create index if not exists ix_cell_heatrun on cell(heat_run_id);
create index if not exists ix_heatrun_date on heat_run(run_date);

-- 현장 고장 접수 문장 예시 (긴급도는 LSTM 모델로 미리 계산한 값)
create table if not exists sim_fault_template (
  id serial primary key, equipment_id text references equipment(equipment_id), comment text not null, urgency numeric(4,3)
);
insert into sim_fault_template(equipment_id, comment, urgency)
select * from (values
  ('CUT-01', '로봇이 무언정지했어요', 0.001),
  ('CUT-01', '로봇 멈춤 · 재시작해도 안 움직여요', 0.099),
  ('VI-01',  '팝업창 떴어요 · 확인 눌러도 계속 떠요', 0.002),
  ('PI-01',  '데이터가 안 올라가요 (설비 HMI에 안 올라간다고 뜸)', 0.002),
  ('PK-01',  '바코드 스캔이 안 돼요', 0.004),
  ('HT-02',  '히터 온도가 계속 올라가요', 0.000),
  ('FP-01',  '서버 연결이 끊겼다고 나와요', 0.001),
  ('CL-01',  '이상한 소리가 나요', 0.003),
  ('FP-01',  '필름이 자꾸 걸려요', 0.010),
  ('VI-01',  '실적 수량이 실물이랑 안 맞아요', 0.005),
  ('CUT-01', '또 로봇 멈췄어요!! 벌써 세 번째예요 빨리 와주세요', 1.000),
  ('HT-01',  '열처리기 알람 울려요 타는 냄새 나요!!', 1.000)
) v(e, c, u)
where not exists (select 1 from sim_fault_template);

-- ---------------------------------------------------------------------
-- 진행 중(미완료) LOT 정리: 매일 새 "오늘"을 띄우기 전에 어제의 진행 중 LOT 을 걷어낸다
-- ---------------------------------------------------------------------
create or replace function fn_sim_clear_live() returns int language plpgsql as $$
declare v_lots text[]; v_n int;
begin
  select array_agg(lot_id) into v_lots from lot where status <> '완료';
  if v_lots is null then return 0; end if;
  update carrier set status = '사용 가능', updated_at = now()
  where status = '사용 중'
    and carrier_id in (select s.carrier_id from slot_history s join cell c using (cell_id) where c.lot_id = any(v_lots));
  delete from claim_cell where lot_id = any(v_lots);
  delete from claim where lot_id = any(v_lots);
  delete from rework where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  delete from inspection where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  delete from break_log where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  update qr_history set replaced_by = null where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  update cell set current_qr = null where lot_id = any(v_lots);
  delete from qr_history where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  delete from slot_history where cell_id in (select cell_id from cell where lot_id = any(v_lots));
  delete from process_history where lot_id = any(v_lots);
  delete from cell where lot_id = any(v_lots);
  delete from heat_run where lot_id = any(v_lots);
  delete from sheet where lot_id = any(v_lots);
  delete from lot where lot_id = any(v_lots);
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- ---------------------------------------------------------------------
-- 하루치 생산: 3순차 × 열처리 3대 = LOT 9개 (셀 4,500개)
-- 심어둔 문제(분석 화면에서 찾을 것)는 005 와 같다
--   ① 2호기 3순차 외관 불량 ↑  ② 야간 알람 응답 지연  ③ 150회 넘은 지그 파손 ↑
-- ---------------------------------------------------------------------
create or replace function fn_sim_day(p_day date) returns text language plpgsql as $$
declare
  s int; f int; i int; k int; n_base int; n_jigs int;
  v_eq text; v_model text; v_cust text; v_lot text; v_run text; v_prefix text; v_len int; v_order text;
  v_start timestamptz; v_lotno int := 0; v_jigs text[];
  r record; v_old text; v_new text; v_code text;
  v_hour int; v_ack int; v_lvl int; v_alarm bigint; v_occ timestamptz; v_clear timestamptz; v_night boolean;
  t record; v_qr text; v_claim bigint;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  if exists (select 1 from heat_run h join lot l using (lot_id) where h.run_date = p_day and l.status = '완료') then
    return p_day || ' 이미 있음';
  end if;
  if p_day >= current_date then raise exception '오늘(%) 이후는 하루치를 마감할 수 없습니다', current_date; end if;

  select count(*) into n_base from lot;
  select count(*) into n_jigs from carrier;

  -- 수주: 모델별 하루 한 건 (이틀 전 접수, 이틀 뒤 납기)
  insert into sales_order(order_no, customer_id, model_id, order_qty, due_date, created_at)
  values ('SO-' || to_char(p_day, 'MMDD') || '-A', 'CUST-A', 'DP-A100', 2850, p_day + 2, p_day - 2 + time '14:00'),
         ('SO-' || to_char(p_day, 'MMDD') || '-B', 'CUST-B', 'DP-B200', 1425, p_day + 2, p_day - 2 + time '15:30')
  on conflict (order_no) do nothing;

  for s in 1..3 loop
    for f in 1..3 loop
      v_lotno := v_lotno + 1;
      v_eq    := 'HT-0' || f;
      v_model := case when f = 3 then 'DP-B200' else 'DP-A100' end;
      v_cust  := case when f = 3 then 'CUST-B' else 'CUST-A' end;
      v_order := 'SO-' || to_char(p_day, 'MMDD') || case when f = 3 then '-B' else '-A' end;
      v_prefix:= case when f = 3 then 'B-' else 'A' || to_char(p_day, 'YYMMDD') end;
      v_len   := case when f = 3 then 8 else 6 end;
      v_start := (p_day + time '01:00' + (s - 1) * interval '8 hours') + random() * interval '90 minutes';
      v_lot   := 'L-' || to_char(p_day, 'YYMMDD') || '-' || lpad(v_lotno::text, 2, '0');
      v_run   := v_eq || '-' || to_char(p_day, 'YYMMDD') || '-' || lpad(s::text, 2, '0');

      select array_agg(carrier_id order by g) into v_jigs
      from (select g, (select carrier_id from carrier order by carrier_id offset ((n_base + v_lotno - 1) * 5 + g) % n_jigs limit 1) carrier_id
              from generate_series(0, 4) g) x;
      update carrier set use_count = use_count + 1 where carrier_id = any(v_jigs);

      insert into lot(lot_id, model_id, order_no, status, created_at)
      values (v_lot, v_model, v_order, '완료', v_start - interval '5 hours');
      insert into sheet select v_lot, g from generate_series(1, 50) g;
      insert into heat_run(heat_run_id, equipment_id, run_date, seq, lot_id, temp_set, started_at, ended_at)
      values (v_run, v_eq, p_day, s, v_lot, 450, v_start, v_start + interval '6 hours');

      insert into cell(cell_id, lot_id, sheet_no, pos, status, current_process, heat_run_id, created_at)
      select v_lot || '-' || lpad(sh::text, 2, '0') || '-' || lpad(p::text, 2, '0'), v_lot, sh, p,
             case when rr.r1 < (case when j.use_count >= 150 then 0.012 else 0.0015 end) then '파손'
                  when rr.r2 < 0.010 + (case when f = 2 and s >= 3 then 0.032 else 0 end) then '불량'
                  else '정상' end,
             '포장·출하', v_run, v_start - interval '4 hours'
      from generate_series(1, 50) sh
      cross join generate_series(1, 10) p
      join (select t2.cid, t2.ord, c.use_count
              from unnest(v_jigs) with ordinality t2(cid, ord) join carrier c on c.carrier_id = t2.cid) j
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

      -- 외관검사 불량 → 스크래치 45% · 이 나감 15% → 폐기 / 이물 40% → 세정 후 재포장(B급)
      insert into inspection(cell_id, process, result, defect_code, inspected_at)
      select cell_id, '외관검사', '불량',
             case when x < 0.45 then 'SCR' when x < 0.60 then 'CHP' else 'DOT' end,
             v_start + interval '7 hours'
      from (select cell_id, random() + 0 * length(cell_id) as x from cell where lot_id = v_lot and status = '불량') q;
      update cell c set status = case when i2.defect_code = 'DOT' then '정상' else '폐기' end
      from inspection i2
      where i2.cell_id = c.cell_id and c.lot_id = v_lot and c.status = '불량' and i2.process = '외관검사';

      -- 필름포장: 실물 셀 QR (B급 셀 포함)
      insert into qr_history(qr_code, cell_id, customer_id, status, issued_at)
      select v_prefix || lpad(nextval('seq_qr')::text, v_len, '0'), cell_id, v_cust, '유효', v_start + interval '9 hours'
      from (select cell_id from cell where lot_id = v_lot and status = '정상' order by sheet_no, pos) x;
      update cell c set current_qr = q.qr_code, status = '출하'
      from qr_history q where q.cell_id = c.cell_id and c.lot_id = v_lot and q.status = '유효';

      -- 포장검사 재작업: 약 0.6% → 새 QR, 다시 불량 30%, 3번째는 폐기
      for r in select cell_id from cell where lot_id = v_lot and status = '출하' and random() < 0.006 loop
        i := 1;
        v_code := (array['FBB','FLF','FWR','STN','FLM'])[1 + floor(random() * 5)::int];
        loop
          select qr_code into v_old from qr_history where cell_id = r.cell_id and status = '유효';
          insert into inspection(cell_id, process, result, defect_code, inspected_at)
          values (r.cell_id, '포장검사', '불량', v_code, v_start + interval '10 hours' + i * interval '30 minutes');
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
          values (r.cell_id, v_code, v_old, v_new, i, v_start + interval '10 hours' + i * interval '40 minutes');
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
    v_occ   := (p_day + make_time(v_hour, floor(random() * 60)::int, 0));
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

  -- 고장 접수: 하루 0~2건 (자동 분류 함수 그대로 통과)
  for k in 1..floor(random() * 3)::int loop
    select * into t from sim_fault_template order by random() limit 1;
    perform fn_fault_report(t.equipment_id, t.comment, t.urgency);
    update fault_report set reported_at = p_day + make_time(6 + floor(random() * 16)::int, floor(random() * 60)::int, 0)
    where report_id = (select max(report_id) from fault_report);
  end loop;

  -- 클레임: 매주 월요일 한 건 (5일 전 2호기 3순차 출하 셀 스크래치 → 열처리 회차 기준 범위, 017 선행)
  if extract(dow from p_day) = 1 then
    select q.qr_code into v_qr
    from heat_run h join cell c on c.heat_run_id = h.heat_run_id join qr_history q on q.qr_code = c.current_qr
    where h.run_date = p_day - 5 and h.equipment_id = 'HT-02' and h.seq = 3 and c.status = '출하'
    order by random() limit 1;
    if v_qr is not null then
      v_claim := fn_claim_open_scoped(v_qr, 'SCR', '열처리 회차', p_day - 5, p_day - 5, '고객 입고검사에서 스크래치 발견');
      update claim set received_at = p_day + time '10:30',
             status = case when p_day < current_date - 7 then '종결' else '조사 중' end,
             root_cause = case when p_day < current_date - 7 then '열처리 2호기 저녁 순차 냉각 구간 이물' end,
             action = case when p_day < current_date - 7 then '3순차 투입 전 챔버 청소 추가, 동일 회차 재검사' end,
             closed_at = case when p_day < current_date - 7 then p_day + 3 + time '17:00' end
      where claim_id = v_claim;
    end if;
  end if;

  return format('%s · LOT 9개 · 셀 4,500개', p_day);
end $$;

-- ---------------------------------------------------------------------
-- 오늘 진행 중인 LOT (실제 작업 함수로 생성 → 관제 화면 지그 좌석판에 보임)
-- ---------------------------------------------------------------------
create or replace function fn_sim_live() returns text language plpgsql as $$
declare v_live text;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  if exists (select 1 from lot where status <> '완료') then return '진행 중 LOT 이미 있음'; end if;
  perform fn_start_heat_run(fn_create_lot('DP-A100', 'SO-' || to_char(current_date, 'MMDD') || '-A'), 'HT-01');
  perform fn_start_heat_run(fn_create_lot('DP-A100', 'SO-' || to_char(current_date, 'MMDD') || '-A'), 'HT-02');
  perform fn_start_heat_run(fn_create_lot('DP-B200', 'SO-' || to_char(current_date, 'MMDD') || '-B'), 'HT-03');
  v_live := fn_create_lot('DP-A100', 'SO-' || to_char(current_date, 'MMDD') || '-A');
  perform fn_start_heat_run(v_live, 'HT-01');
  perform fn_visual_inspect(v_live);
  perform fn_create_lot('DP-A100', 'SO-' || to_char(current_date, 'MMDD') || '-A');
  perform fn_create_lot('DP-B200', 'SO-' || to_char(current_date, 'MMDD') || '-B');
  insert into sales_order(order_no, customer_id, model_id, order_qty, due_date, created_at)
  values ('SO-' || to_char(current_date, 'MMDD') || '-A', 'CUST-A', 'DP-A100', 2850, current_date + 2, current_date - 2 + time '14:00'),
         ('SO-' || to_char(current_date, 'MMDD') || '-B', 'CUST-B', 'DP-B200', 1425, current_date + 2, current_date - 2 + time '15:30')
  on conflict (order_no) do nothing;
  return '오늘 LOT 6개 진행 중';
end $$;

-- ---------------------------------------------------------------------
-- 밀린 날짜 채우기: 마지막 마감일 다음날 ~ 어제
--   p_max: 한 번에 채울 최대 일수 (SQL 편집기 시간 제한 대비)
-- ---------------------------------------------------------------------
create or replace function fn_sim_catchup(p_max int default 400) returns text language plpgsql as $$
declare v_from date; v_day date; n int := 0;
begin
  perform set_config('timezone', 'Asia/Seoul', true);
  select coalesce(max(h.run_date) + 1, current_date - 14) into v_from
  from heat_run h join lot l using (lot_id) where l.status = '완료';
  perform fn_sim_clear_live();
  v_day := v_from;
  while v_day < current_date and n < p_max loop
    perform fn_sim_day(v_day);
    v_day := v_day + 1; n := n + 1;
  end loop;
  if v_day >= current_date then perform fn_sim_live(); end if;
  return format('%s일 채움 (%s ~ %s)%s', n, v_from, v_day - 1,
                case when v_day >= current_date then ' · 오늘 LOT 띄움' else ' · 남은 날짜 있음' end);
end $$;

-- ---------------------------------------------------------------------
-- 예전 데이터 정리: 외관 불량 셀이 '불량' 상태로 멈춰 있던 것 → 폐기 / B급 출하
-- ---------------------------------------------------------------------
do $$
declare r record; v_prefix text; v_len int; v_qr text;
begin
  update cell c set status = '폐기'
  from inspection i, lot l
  where i.cell_id = c.cell_id and l.lot_id = c.lot_id and l.status = '완료'
    and c.status = '불량' and i.process = '외관검사' and i.defect_code in ('SCR','CHP');
  for r in select c.cell_id, l.model_id, h.started_at, h.run_date, m.customer_id
             from cell c join lot l using (lot_id) join heat_run h on h.heat_run_id = c.heat_run_id
             join model m on m.model_id = l.model_id
            where l.status = '완료' and c.status = '불량' loop
    v_prefix := case when r.model_id = 'DP-B200' then 'B-' else 'A' || to_char(r.run_date, 'YYMMDD') end;
    v_len    := case when r.model_id = 'DP-B200' then 8 else 6 end;
    v_qr     := v_prefix || lpad(nextval('seq_qr')::text, v_len, '0');
    insert into qr_history(qr_code, cell_id, customer_id, status, issued_at)
    values (v_qr, r.cell_id, r.customer_id, '유효', r.started_at + interval '11 hours');
    update cell set status = '출하', current_qr = v_qr where cell_id = r.cell_id;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 불량 집계를 검사 이력 기준으로
-- ---------------------------------------------------------------------
create or replace view v_defect_by_furnace_seq with (security_invoker = true) as
with vd as (select distinct cell_id from inspection where process = '외관검사' and result = '불량')
select h.equipment_id as furnace, h.seq,
       count(*)::int as cells,
       count(vd.cell_id)::int as defects,
       round(100.0 * count(vd.cell_id) / nullif(count(*),0), 2) as defect_pct
from cell c join heat_run h on h.heat_run_id = c.heat_run_id
join lot l on l.lot_id = c.lot_id
left join vd on vd.cell_id = c.cell_id
where c.status <> '파손' and l.status = '완료'
group by 1, 2 order by 1, 2;

create or replace view v_daily_output with (security_invoker = true) as
with vd as (select cell_id, max(defect_code) as code from inspection where process = '외관검사' and result = '불량' group by 1)
select h.run_date as day,
       count(distinct h.lot_id)::int as lots,
       count(c.*)::int as input_cells,
       count(*) filter (where c.status = '출하')::int as shipped,
       count(vd.cell_id)::int as defects,
       count(*) filter (where c.status = '파손')::int as breaks,
       count(*) filter (where c.status = '폐기')::int as scrapped,
       round(100.0 * count(*) filter (where c.status = '출하') / nullif(count(c.*),0), 2) as yield_pct,
       count(*) filter (where vd.code = 'DOT' and c.status = '출하')::int as b_grade
from heat_run h join cell c on c.heat_run_id = h.heat_run_id
left join vd on vd.cell_id = c.cell_id
group by 1 order by 1;

create or replace view v_defect_features with (security_invoker = true) as
with first_seat as (
  select distinct on (cell_id) cell_id, carrier_id, row_no, col_no, valid_from
  from slot_history order by cell_id, valid_from
), jig_use as (
  select carrier_id, valid_from,
         count(*) over (partition by carrier_id order by valid_from desc
                        rows between unbounded preceding and 1 preceding) as later_uses
  from (select distinct carrier_id, valid_from from first_seat) x
), vd as (select distinct cell_id from inspection where process = '외관검사' and result = '불량')
select c.cell_id, c.lot_id, h.equipment_id as furnace, h.seq, l.model_id,
       greatest(cr.use_count - coalesce(j.later_uses, 0), 0)::int as jig_use,
       s.row_no, s.col_no, h.run_date,
       c.status,
       (vd.cell_id is not null or c.status = '파손')::int as defect,
       (c.status = '파손')::int as broken,
       (vd.cell_id is not null)::int as visual_defect
from cell c
join lot l using (lot_id)
join heat_run h on h.heat_run_id = c.heat_run_id
join first_seat s using (cell_id)
join jig_use j on j.carrier_id = s.carrier_id and j.valid_from = s.valid_from
join carrier cr on cr.carrier_id = s.carrier_id
left join vd on vd.cell_id = c.cell_id
where l.status = '완료';

grant select on v_defect_by_furnace_seq, v_daily_output, v_defect_features to anon;

-- ---------------------------------------------------------------------
-- 매일 00:05 (한국시간) = 15:05 UTC : 어제 마감 + 오늘 LOT 띄우기
-- ---------------------------------------------------------------------
select cron.unschedule(jobid) from cron.job where jobname = 'display-mes-daily';
select cron.schedule('display-mes-daily', '5 15 * * *', $$select fn_sim_catchup()$$);

-- ---------------------------------------------------------------------
-- 로그 정리: 텔레그램 "새 메시지 있나?" 확인 기록(15초마다)과 예약 작업 실행 기록은 3일만 보관
--   (알람 · 호출 기록은 지우지 않는다) · 매일 00:20 (한국시간)
-- ---------------------------------------------------------------------
create or replace function fn_housekeeping() returns text language plpgsql security definer set search_path = public, cron as $$
declare a int; b int;
begin
  delete from telegram_log where kind = 'poll' and created_at < now() - interval '3 days';
  get diagnostics a = row_count;
  delete from cron.job_run_details where end_time < now() - interval '3 days';
  get diagnostics b = row_count;
  return format('텔레그램 확인 기록 %s줄 · 예약 작업 기록 %s줄 정리', a, b);
end $$;
select cron.unschedule(jobid) from cron.job where jobname = 'display-mes-housekeeping';
select cron.schedule('display-mes-housekeeping', '20 15 * * *', $$select fn_housekeeping()$$);
