-- =====================================================================
-- Display MES · 017 · 백쉽 기준 "열처리 회차" 추가
--   열처리 이상이면 반품 셀과 같은 열처리 회차(같은 호기 · 같은 순차)를 본다
--     기간 = 그날 하루  → 그 회차 하나 (셀 500개)
--     기간을 넓히면     → 같은 호기 · 같은 순차를 며칠치 (예: 2호기 3순차만 1주일)
--   열처리기 기준은 "그 호기 전체"로 남겨 둔다 (넓게 볼 때)
-- 다시 실행해도 안전하다.
-- =====================================================================

drop function if exists fn_backship_anchor(text) cascade;
create function fn_backship_anchor(p_qr text)
returns table(cell_id text, lot_id text, model_id text, furnace text, lot_date date, heat_date date, pack_date date, jigs text,
              heat_seq int, heat_run_id text)
language sql stable as $$
  select c.cell_id, c.lot_id, l.model_id, h.equipment_id, l.created_at::date, h.run_date,
         (select min(q2.issued_at)::date from qr_history q2 where q2.cell_id = c.cell_id),
         (select string_agg(distinct s.carrier_id, ', ') from slot_history s where s.cell_id = c.cell_id),
         h.seq::int, h.heat_run_id
  from qr_history q join cell c using (cell_id) join lot l using (lot_id)
  left join heat_run h on h.heat_run_id = c.heat_run_id
  where q.qr_code = p_qr
$$;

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

  else
    raise exception '기준은 원장 · 열처리 회차 · 열처리기 · 포장 · 지그 중 하나입니다';
  end if;
end $$;

create or replace function fn_claim_open_scoped(p_qr text, p_defect text, p_basis text, p_from date, p_to date, p_desc text default null)
returns bigint language plpgsql as $$
declare a record; v_id bigint; v_cause text;
begin
  select * into a from fn_backship_anchor(p_qr);
  if a.cell_id is null then raise exception 'QR %을 찾을 수 없습니다', p_qr; end if;
  v_cause := case when p_basis like '열처리%' then '열처리' else p_basis end;
  insert into claim(qr_code, cell_id, lot_id, customer_id, defect_code, cause_type, description, scope_basis, scope_from, scope_to)
  values (p_qr, a.cell_id, a.lot_id, (select customer_id from qr_history where qr_code = p_qr), p_defect, v_cause, p_desc,
          p_basis, p_from, p_to)
  returning claim_id into v_id;
  insert into claim_cell(claim_id, cell_id, lot_id, heat_run_id, status_at_claim)
  select v_id, s.cell_id, s.lot_id, s.heat_run_id, s.cell_status from fn_backship_scope(p_qr, p_basis, p_from, p_to) s
  on conflict do nothing;
  return v_id;
end $$;

-- 매주 생기는 가상 클레임도 "열처리 회차" 기준으로
do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_day(date)'::regprocedure);
  if position('''SCR'', ''열처리기''' in src) > 0 then
    execute replace(src, '''SCR'', ''열처리기''', '''SCR'', ''열처리 회차''');
  end if;
end $$;

-- 이미 만들어진 가상 클레임의 의심 범위를 회차 기준으로 다시 묶기
do $$
declare c record;
begin
  for c in select claim_id, qr_code, scope_from, scope_to from claim
           where scope_basis = '열처리기' and description = '고객 입고검사에서 스크래치 발견' loop
    delete from claim_cell where claim_id = c.claim_id;
    insert into claim_cell(claim_id, cell_id, lot_id, heat_run_id, status_at_claim)
    select c.claim_id, s.cell_id, s.lot_id, s.heat_run_id, s.cell_status
    from fn_backship_scope(c.qr_code, '열처리 회차', c.scope_from, c.scope_to) s;
    update claim set scope_basis = '열처리 회차' where claim_id = c.claim_id;
  end loop;
end $$;
