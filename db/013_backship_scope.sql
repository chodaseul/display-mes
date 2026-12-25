-- =====================================================================
-- Display MES · 013 · 백쉽 조회 (기준 · 기간을 바꿔가며 의심 범위 보기)
--   반품 셀 하나를 찍고, 기준과 기간을 바꿔가며 같이 의심할 셀을 본다
--     원장   : 기간 안에 입고된 같은 모델 원장 LOT 전부
--     열처리기: 기간 안에 같은 열처리기에서 돌린 셀 전부
--     포장   : 기간 안에 필름포장(첫 QR 발번)한 셀 전부
--     지그   : 기간 안에 반품 셀과 같은 지그에 앉았던 셀 전부
--   보고 나서 그 조건 그대로 클레임으로 접수할 수 있다
-- 다시 실행해도 안전하다.
-- =====================================================================

alter table claim add column if not exists scope_basis text;
alter table claim add column if not exists scope_from date;
alter table claim add column if not exists scope_to date;
alter table claim drop constraint if exists claim_cause_type_check;
alter table claim add constraint claim_cause_type_check check (cause_type in ('원장','열처리','포장','지그','기타'));

-- 반품 셀의 기준 날짜 (화면 기본 기간을 잡을 때 씀)
create or replace function fn_backship_anchor(p_qr text)
returns table(cell_id text, lot_id text, model_id text, furnace text, lot_date date, heat_date date, pack_date date, jigs text)
language sql stable as $$
  select c.cell_id, c.lot_id, l.model_id, h.equipment_id, l.created_at::date, h.run_date,
         (select min(q2.issued_at)::date from qr_history q2 where q2.cell_id = c.cell_id),
         (select string_agg(distinct s.carrier_id, ', ') from slot_history s where s.cell_id = c.cell_id)
  from qr_history q join cell c using (cell_id) join lot l using (lot_id)
  left join heat_run h on h.heat_run_id = c.heat_run_id
  where q.qr_code = p_qr
$$;

-- 기준 · 기간별 의심 셀
create or replace function fn_backship_scope(p_qr text, p_basis text, p_from date, p_to date)
returns table(cell_id text, lot_id text, heat_run_id text, furnace text, cell_status text, basis_date date)
language plpgsql stable as $$
#variable_conflict use_column
declare a record;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  if p_from > p_to then raise exception '시작일이 종료일보다 늦습니다'; end if;

  if p_basis = '원장' then
    return query
      select c.cell_id, c.lot_id, c.heat_run_id, h.equipment_id, c.status, l.created_at::date
      from lot l join cell c using (lot_id) left join heat_run h on h.heat_run_id = c.heat_run_id
      where l.model_id = a.model_id and l.created_at::date between p_from and p_to;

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

  else
    raise exception '기준은 원장 · 열처리기 · 포장 · 지그 중 하나입니다';
  end if;
end $$;

-- 본 조건 그대로 클레임 접수
create or replace function fn_claim_open_scoped(p_qr text, p_defect text, p_basis text, p_from date, p_to date, p_desc text default null)
returns bigint language plpgsql as $$
declare a record; v_id bigint; v_cause text;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  v_cause := case p_basis when '열처리기' then '열처리' else p_basis end;
  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description, scope_basis, scope_from, scope_to)
  values (p_qr, a.cell_id, a.lot_id, (select customer_id from qr_history where qr_code = p_qr), p_defect, v_cause, p_desc,
          p_basis, p_from, p_to)
  returning claim_id into v_id;
  insert into claim_cell(claim_id, cell_id, lot_id, heat_run_id, status_at_claim)
  select v_id, s.cell_id, s.lot_id, s.heat_run_id, s.cell_status from fn_backship_scope(p_qr, p_basis, p_from, p_to) s
  on conflict do nothing;
  return v_id;
end $$;
