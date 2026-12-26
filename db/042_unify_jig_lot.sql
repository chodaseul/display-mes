-- 042 지그 LOT으로 통일: 040 전에 만든 500셀 LOT을 지그 5개(LOT 5개)로 나눈다.
--   기록을 지우지 않는다. 셀 · QR · 불량 · 클레임 · 출하 · ERP 전송을 같은 내용으로 지그 LOT에 옮기고, 원래 LOT 번호는 원장 박스 번호로 남는다.
--   셀 ID는 새 규칙(박스-지그-행-열)으로 바뀐다. 원장 장수와 위치(sheet_no, pos)는 그대로다.
--   LOT 하나씩 옮기므로 나눠서 실행할 수 있다: select fn_unify_lots(60);  → 남은 수가 0이 될 때까지
create or replace function fn_unify_lot(p_lot text) returns void language plpgsql as $fn$
declare l lot%rowtype; p process_history%rowtype; j int; v_raw int[]; v_bq int[]; v_in int[]; v_out int[]; v_loss int[]; v_new bigint[]; v_d int; v_t interval; v_id bigint; v_a timestamptz; v_b timestamptz; k text; x record; v_sum int; q int; v_has boolean;
begin
  select * into l from lot where lot_id = p_lot and lot_type = '정규' and jig_no is null for update;
  if l.lot_id is null then return; end if;
  if exists (select 1 from ship_cancel c join shipment s using (ship_id) where s.lot_id = p_lot) or exists (select 1 from ship_return r join shipment s using (ship_id) where s.lot_id = p_lot) then
    raise exception '% 은(는) 출하 취소 · 반품 기록이 있어 손으로 확인이 필요합니다', p_lot;
  end if;
  create temp table if not exists um(old_id text primary key, new_id text, jno int, fate text) on commit drop; truncate um;
  insert into um select cell_id, format('%s-%s-%s-%s', p_lot, (sheet_no - 1) / 10 + 1, lpad(((sheet_no - 1) % 10 + 1)::text, 2, '0'), lpad(pos::text, 2, '0')), (sheet_no - 1) / 10 + 1,
         case when current_lot_id <> p_lot or status = 'B급 대기' then 'B급'                                                    -- 셀이 이 LOT에서 빠진 공정
              when status = '파손' then '열처리'
              when status in ('폐기', '불량') then case when exists (select 1 from inspection i where i.cell_id = cell.cell_id and i.process = '포장검사' and i.result = '불량') then '포장검사' else '외관검사' end end
    from cell where lot_id = p_lot;
  v_has := found;

  insert into lot(lot_id, model_id, order_no, sheet_count, status, hold, hold_reason, created_at, lot_type, box_id, jig_no)
  select p_lot || '-' || g, l.model_id, l.order_no, 10, l.status, l.hold, l.hold_reason, l.created_at, '정규', p_lot, g from generate_series(1, 5) g;

  -- 셀과 셀에 달린 기록
  insert into sheet(lot_id, sheet_no) select p_lot || '-' || ((sheet_no - 1) / 10 + 1), sheet_no from sheet where lot_id = p_lot;
  insert into cell(cell_id, lot_id, sheet_no, pos, status, current_process, heat_run_id, current_qr, created_at, current_lot_id, bgrade_at, bgrade_code)
  select m.new_id, p_lot || '-' || m.jno, c.sheet_no, c.pos, c.status, c.current_process, c.heat_run_id, c.current_qr, c.created_at,
         case when c.current_lot_id = p_lot then p_lot || '-' || m.jno else c.current_lot_id end, c.bgrade_at, c.bgrade_code from cell c join um m on m.old_id = c.cell_id;
  foreach k in array array['break_log', 'claim', 'claim_cell', 'inspection', 'qr_history', 'quality_hold_cell', 'rework', 'rework_lot_cell', 'ship_return', 'slot_history'] loop
    execute format('update %I t set cell_id = m.new_id from um m where t.cell_id = m.old_id', k);
  end loop;
  update claim t set lot_id = p_lot || '-' || m.jno from um m where t.cell_id = m.new_id and t.lot_id = p_lot;
  update claim_cell t set lot_id = p_lot || '-' || m.jno from um m where t.cell_id = m.new_id and t.lot_id = p_lot;
  update rework_lot_cell t set from_lot = p_lot || '-' || m.jno from um m where t.cell_id = m.new_id and t.from_lot = p_lot;
  delete from cell where lot_id = p_lot; delete from sheet where lot_id = p_lot;
  update heat_run_lot set slot_no = null where lot_id = p_lot;                                -- 041 뒤에 투입된 LOT은 1번 자리로 적혀 있어 먼저 비운다
  insert into heat_run_lot(heat_run_id, lot_id, slot_no, loaded_at) select h.heat_run_id, p_lot || '-' || g, g, h.loaded_at from heat_run_lot h, generate_series(1, 5) g where h.lot_id = p_lot;
  delete from heat_run_lot where lot_id = p_lot;
  update semi_lot set semi_id = '~' || semi_id where lot_id = p_lot;                    -- 번호 순서가 바뀌는 동안 겹치지 않게
  update semi_lot t set lot_id = y.nl, semi_id = 'S' || substr(y.nl, 2) from (select s.semi_id, p_lot || '-' || f.jno as nl from semi_lot s
    join (select m.jno, (select h.carrier_id from slot_history h where h.cell_id = min(m.new_id) order by h.valid_from, h.id limit 1) as carrier_id from um m group by m.jno) f using (carrier_id) where s.lot_id = p_lot) y where t.semi_id = y.semi_id;

  -- 품질 HOLD: 셀이 속한 지그 LOT으로
  for x in select * from quality_hold where lot_id = p_lot loop
    for j in 1..5 loop
      continue when not exists (select 1 from quality_hold_cell c join um m on m.new_id = c.cell_id where c.hold_id = x.hold_id and m.jno = j);
      insert into quality_hold(claim_id, lot_id, kind, process, held_at, released_at, released_by, release_reason)
      values (x.claim_id, p_lot || '-' || j, x.kind, x.process, x.held_at, x.released_at, x.released_by, x.release_reason) returning hold_id into v_id;
      update quality_hold_cell c set hold_id = v_id from um m where c.hold_id = x.hold_id and m.new_id = c.cell_id and m.jno = j;
    end loop;
    delete from quality_hold where hold_id = x.hold_id;
  end loop;

  -- 공정 이력: 열처리는 같이, 나머지는 지그 하나씩 차례로. 수량은 지그별로 세고 합계는 원래 기록과 같게
  v_out := array[100, 100, 100, 100, 100];
  for p in select * from process_history where lot_id = p_lot order by started_at, id loop
    v_in := v_out; v_new := array[null, null, null, null, null]::bigint[]; v_bq := array[0, 0, 0, 0, 0]; v_loss := v_bq;
    v_d := p.in_qty - (select sum(z) from unnest(v_in) z);                                     -- 공정 사이에서 깨진 셀
    for j in 1..5 loop exit when v_d = 0; q := greatest(-v_in[j], least(100 - v_in[j], v_d)); v_in[j] := v_in[j] + q; v_d := v_d - q; end loop;
    if p.ended_at is not null then
      if p.out_qty = 0 and coalesce(p.loss_qty, 0) > 0 then v_loss := v_in;
      else
        for j in 1..5 loop
          select count(*) filter (where m.fate = p.process), count(*) filter (where m.fate = 'B급' and p.process = '포장검사') into q, v_d from um m where m.jno = j;
          v_bq[j] := v_d;
          v_loss[j] := least(q, v_in[j] - v_bq[j]);
        end loop;
      end if;
      v_d := coalesce(p.bgrade_qty, 0) - (select sum(z) from unnest(v_bq) z);
      for j in 1..5 loop exit when v_d = 0; q := greatest(-v_bq[j], least(v_in[j] - v_bq[j] - v_loss[j], v_d)); v_bq[j] := v_bq[j] + q; v_d := v_d - q; end loop;
      v_d := p.in_qty - p.out_qty - coalesce(p.bgrade_qty, 0) - (select sum(z) from unnest(v_loss) z);
      for j in 1..5 loop exit when v_d = 0; q := greatest(-v_loss[j], least(v_in[j] - v_bq[j] - v_loss[j], v_d)); v_loss[j] := v_loss[j] + q; v_d := v_d - q; end loop;
      if v_d <> 0 then raise exception '% % 수량을 나눌 수 없습니다', p_lot, p.process; end if;
    end if;
    v_t := (p.ended_at - p.started_at) / 5;
    for j in 1..5 loop
      v_out[j] := v_in[j] - v_loss[j] - v_bq[j];
      continue when v_in[j] = 0 and p.in_qty > 0;
      continue when p.ended_at is null and p.process <> '열처리' and j > 1;                    -- 작업 중이던 설비에는 1번 지그만, 나머지는 그 앞에서 대기
      v_a := case when p.process = '열처리' or p.ended_at is null then p.started_at else p.started_at + v_t * (j - 1) end;
      v_b := case when p.process = '열처리' or p.ended_at is null then p.ended_at when j = 5 then p.ended_at else p.started_at + v_t * j end;
      insert into process_history(lot_id, process, equipment_id, in_qty, out_qty, worker_id, started_at, ended_at, status, loss_qty, hold_min, hold_since, note, bgrade_qty)
      values (p_lot || '-' || j, p.process, p.equipment_id, v_in[j], case when p.ended_at is not null then v_out[j] end, p.worker_id, v_a, v_b, p.status, case when p.ended_at is not null then v_loss[j] else p.loss_qty end,
              case when p.process = '열처리' or p.ended_at is null then p.hold_min else round(coalesce(p.hold_min, 0) / 5.0, 1) end, p.hold_since, p.note, case when p.ended_at is not null then v_bq[j] else p.bgrade_qty end) returning id into v_id;
      v_new[j] := v_id;
      insert into insp_run(process_id, lot_id, process, cells, defects, sent_at) select v_id, p_lot || '-' || j, r.process, v_in[j], v_loss[j] + v_bq[j], v_b from insp_run r where r.process_id = p.id;
      -- ERP 전송: 같은 내용을 지그별로
      for x in select * from erp_tx where lot_id = p_lot and tx_key ~ ('^[SE]:' || p.id || '(:|$)') loop
        q := case x.kind when '가공 투입' then -10 when '외관검사 합격' then v_out[j] when '재세정 중 손실' then -(v_in[j] - v_out[j]) when '필름포장 투입' then -v_in[j] when '포장검사 합격' then v_out[j]
                         when 'B급 분리' then v_bq[j] when '출하 확정' then -v_out[j] when '출하 전 폐기' then -(v_in[j] - v_out[j]) end;
        if q is null then raise exception '% 모르는 전송 종류 %', p_lot, x.kind; end if;
        continue when q = 0;
        k := regexp_replace(x.tx_key, '^([SE]:)\d+', '\1' || v_id);
        insert into erp_tx(tx_key, kind, item, model_id, lot_id, qty, status, tries, error, created_at, sent_at) values (k, x.kind, x.item, x.model_id, p_lot || '-' || j, q, x.status, x.tries, x.error, x.created_at, x.sent_at);
        insert into erp_ledger(tx_key, kind, item, model_id, lot_id, qty, received_at) select k, kind, item, model_id, p_lot || '-' || j, q, received_at from erp_ledger where tx_key = x.tx_key;
      end loop;
      if p.process = '포장·출하' and p.ended_at is not null and v_out[j] > 0 then
        insert into shipment(lot_id, order_no, model_id, qty, worker_id, confirmed_at) select p_lot || '-' || j, order_no, model_id, v_out[j], worker_id, v_b from shipment where lot_id = p_lot;
      end if;
    end loop;
    if p.ended_at is not null and (select sum(z) from unnest(v_out) z) <> p.out_qty then raise exception '% % 합계가 다릅니다', p_lot, p.process; end if;
    update stop_lot set process_id = (select min(z) from unnest(v_new) z), lot_id = p_lot || '-1' where process_id = p.id;
    for x in select * from erp_tx where lot_id = p_lot and tx_key ~ ('^[SE]:' || p.id || '(:|$)') loop      -- 나눈 합 = 원래 수량
      select coalesce(sum(qty), 0) into v_sum from erp_tx where lot_id like p_lot || '-_' and kind = x.kind and tx_key in (select regexp_replace(x.tx_key, '^([SE]:)\d+', '\1' || z) from unnest(v_new) z);
      if v_sum <> x.qty and p.ended_at is not null then raise exception '% % 전송 합계 % ≠ %', p_lot, x.kind, v_sum, x.qty; end if;
    end loop;
    delete from erp_ledger where tx_key ~ ('^[SE]:' || p.id || '(:|$)') and lot_id = p_lot; delete from erp_tx where tx_key ~ ('^[SE]:' || p.id || '(:|$)') and lot_id = p_lot;
    if p.ended_at is null and p.process in ('가공', '필름포장') and not exists (select 1 from erp_tx where tx_key ~ ('^S:(' || array_to_string(array(select z from unnest(v_new) z where z is not null), '|') || ')$')) then
      for j in 2..5 loop                                                                     -- ERP 전송을 붙이기 전에 투입된 LOT: 다시 대기로 돌아온 지그를 재고로 알린다
        q := case p.process when '가공' then 10 else v_in[j] end;
        continue when q = 0;
        insert into erp_tx(tx_key, kind, item, model_id, lot_id, qty, status, sent_at) values ('U:' || p_lot || '-' || j, '지그 LOT 전환', case p.process when '가공' then '원장' else '반제품' end, l.model_id, p_lot || '-' || j, q, '완료', now());
        insert into erp_ledger(tx_key, kind, item, model_id, lot_id, qty) select tx_key, kind, item, model_id, lot_id, qty from erp_tx where tx_key = 'U:' || p_lot || '-' || j;
      end loop;
    end if;
    if p.process = '필름포장' and p.ended_at is null then update semi_lot set out_at = null where lot_id in (p_lot || '-2', p_lot || '-3', p_lot || '-4', p_lot || '-5'); end if;      -- 아직 포장기에 안 들어간 지그는 다시 반제품 재고
    delete from insp_run where process_id = p.id; delete from process_history where id = p.id;
  end loop;
  delete from shipment where lot_id = p_lot;

  -- 원장 입고 전송 · 공정 사이 파손 전송
  insert into erp_tx(tx_key, kind, item, model_id, lot_id, qty, status, tries, error, created_at, sent_at)
    select 'RCV:' || p_lot || '-' || g, kind, item, model_id, p_lot || '-' || g, qty / 5, status, tries, error, created_at, sent_at from erp_tx, generate_series(1, 5) g where tx_key = 'RCV:' || p_lot;
  insert into erp_ledger(tx_key, kind, item, model_id, lot_id, qty, received_at)
    select 'RCV:' || p_lot || '-' || g, kind, item, model_id, p_lot || '-' || g, qty / 5, received_at from erp_ledger, generate_series(1, 5) g where tx_key = 'RCV:' || p_lot;
  delete from erp_ledger where tx_key = 'RCV:' || p_lot; delete from erp_tx where tx_key = 'RCV:' || p_lot;
  update erp_tx t set lot_id = p_lot || '-' || m.jno from break_log b join um m on m.new_id = b.cell_id where t.lot_id = p_lot and t.tx_key = 'B:' || b.break_id;
  update erp_ledger t set lot_id = p_lot || '-' || m.jno from break_log b join um m on m.new_id = b.cell_id where t.lot_id = p_lot and t.tx_key = 'B:' || b.break_id;

  insert into entry_log(at, lot_id, process, action, src, worker_id, reason, qty)
    select e.at, p_lot || '-' || g, e.process, e.action, e.src, e.worker_id, e.reason, case when e.action = '불량' then e.qty / 5 + (g <= e.qty % 5)::int else e.qty / 5 end from entry_log e, generate_series(1, 5) g where e.lot_id = p_lot;
  delete from entry_log where lot_id = p_lot;
  insert into film_reclean(lot_id, waited_min, limit_min, at) select p_lot || '-' || g, waited_min, limit_min, at from film_reclean, generate_series(1, 5) g where lot_id = p_lot;
  delete from film_reclean where lot_id = p_lot;
  update makeup set scrap_lot_id = p_lot || '-1' where scrap_lot_id = p_lot;
  delete from lot where lot_id = p_lot;
end $fn$;

create or replace function fn_unify_lots(p_n int) returns text language plpgsql as $fn$
declare r record; n int := 0; v_left int;
begin
  perform pg_advisory_xact_lock(hashtext('fn_sim_tick'));
  set local client_min_messages = warning;
  set local session_replication_role = replica;                          -- 옮기는 동안 재고 전송 · 출하 잠금 트리거를 멈춘다 (이 실행 안에서만)
  for r in select lot_id from lot where lot_type = '정규' and jig_no is null order by created_at limit p_n loop
    perform fn_unify_lot(r.lot_id); n := n + 1;
  end loop;
  select count(*) into v_left from lot where lot_type = '정규' and jig_no is null;
  return format('%s LOT을 지그 LOT으로 나눔 · 남은 %s', n, v_left);
end $fn$;
revoke execute on function fn_unify_lot(text), fn_unify_lots(int) from public;
drop function if exists fn_create_lot(text, text);                          -- 500셀 LOT을 만들던 옛 함수
