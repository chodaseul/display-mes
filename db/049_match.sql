-- 049 정합성: 실제로 있는 수와 전산의 수가 같은지 다섯 곳에서 계속 맞춰 본다 (최근 7일).
--   ① 배출: 전산에서 뺀 셀 = 배출함에서 QR을 읽은 셀 (LOT마다)
--   ② 공정 안: 들어온 수 = 나간 수 + 폐기 + B급        ③ 공정 사이: 앞 공정에서 나온 수 = 다음 공정에 들어간 수
--   ④ 출하 박스: 박스에 적힌 수 = 담긴 셀 수            ⑤ ERP: MES 재고 = ERP 재고 (매일 00:10 대조)
--   그리고 확인 과정에서 잡아낸 실수(엉뚱한 셀, 다른 함)를 센다.
--   가상 로봇은 100번에 1번쯤 옆 셀을 집는다: 배출함 QR에서 걸리고, 사람이 되돌려 놓아야 LOT이 끝난다.
--   선행: 001 ~ 048. 다시 실행해도 안전하다.
set local lock_timeout = '20s';

create or replace view v_match_bad with (security_invoker = true) as                      -- 어긋난 것 한 건씩
select 1 as ord, p.lot_id as key, p.process as place, p.loss_qty + p.bgrade_qty as sys_qty, coalesce(r.n, 0) as real_qty, p.ended_at as at
from process_history p join insp_run i on i.process_id = p.id
left join lateral (select count(*)::int as n from reject_log x where x.process_id = p.id and x.defect_code is not null and x.status in ('배출 확인', '사람 처리')) r on true
where p.process = '포장검사' and p.ended_at > now() - interval '7 days' and p.started_at >= (select min(ordered_at) from reject_log) and p.loss_qty + p.bgrade_qty <> coalesce(r.n, 0)
union all
select 2, lot_id, process, in_qty, out_qty + loss_qty + bgrade_qty, ended_at from process_history
where ended_at > now() - interval '7 days' and in_qty <> out_qty + loss_qty + bgrade_qty
union all
select 3, lot_id, prev_process || ' → ' || process, prev_out, in_qty, started_at
from (select lot_id, process, in_qty, started_at, lag(out_qty) over w as prev_out, lag(process) over w as prev_process from process_history
      where lot_id in (select lot_id from process_history where started_at > now() - interval '7 days') window w as (partition by lot_id order by started_at, id)) z
where started_at > now() - interval '7 days' and prev_out <> in_qty
union all
select 4, b.box_no, '출하 박스', b.qty, coalesce(x.n, 0), b.packed_at
from ship_box b left join lateral (select sum(cardinality(l.cells))::int as n from ship_box_lot l where l.ship_box_id = b.ship_box_id) x on true
where b.packed_at > now() - interval '7 days' and b.status <> '해체됨' and b.qty <> coalesce(x.n, 0)
union all
select 5, item || ' ' || model_id, 'ERP', erp_qty, mes_qty, checked_at from v_erp_diff;

create or replace view v_match with (security_invoker = true) as
select c.ord, c.name, c.rule, c.checked, coalesce(b.bad, 0) as bad, c.unit, b.sample
from (values
  (1, '불량 배출', '전산에서 뺀 셀 = 배출함에 들어온 셀', (select count(*)::int from process_history p join insp_run i on i.process_id = p.id where p.process = '포장검사' and p.ended_at > now() - interval '7 days' and p.started_at >= (select min(ordered_at) from reject_log)), 'LOT'),
  (2, '공정 안', '들어온 수 = 나간 수 + 폐기 + B급', (select count(*)::int from process_history where ended_at > now() - interval '7 days'), '작업'),
  (3, '공정 사이', '앞 공정에서 나온 수 = 다음 공정에 들어간 수', (select count(*)::int from process_history p where p.started_at > now() - interval '7 days' and exists (select 1 from process_history q where q.lot_id = p.lot_id and q.started_at < p.started_at)), '이동'),
  (4, '출하 박스', '박스에 적힌 수 = 담긴 셀 수', (select count(*)::int from ship_box where packed_at > now() - interval '7 days' and status <> '해체됨'), '박스'),
  (5, 'ERP', 'MES 재고 = ERP 재고', (select count(*)::int from erp_recon where day = (select max(day) from erp_recon)), '품목')) c(ord, name, rule, checked, unit)
left join (select ord, count(*)::int as bad, string_agg(key, ', ' order by at desc) filter (where rn <= 3) as sample from (select *, row_number() over (partition by ord order by at desc) as rn from v_match_bad) y group by ord) b using (ord);

create or replace view v_match_caught with (security_invoker = true) as                   -- 최근 7일에 확인 과정에서 잡아낸 실수
select count(distinct s.reject_id) filter (where s.device = 'M211')::int as wrong_cell, count(distinct s.reject_id) filter (where s.device = 'M212')::int as wrong_bin,
       count(distinct s.reject_id) filter (where s.device = 'M210')::int as robot_fail, max(s.at) filter (where s.device in ('M211', 'M212')) as last_at
from plc_signal s where s.at > now() - interval '7 days' and s.device in ('M210', 'M211', 'M212');

-- 가상 로봇: 100번에 1번쯤 옆 셀을 먼저 집는다 (배출함 QR에서 걸린 뒤 제 셀을 다시 집는다)
create or replace function fn_virtual_reject(p_process bigint) returns int language plpgsql as $$
declare r record; u numeric; v_near text;
begin
  for r in select * from reject_log where process_id = p_process and status = '지시' order by reject_id loop
    u := fn_cell_u(r.cell_id || ':R' || p_process);
    perform fn_plc(r.reject_id, fn_done_at(), 'M200', '요청 받음', 'ON');
    if u < 0.014 then perform fn_reject_miss(r.reject_id); perform fn_reject_miss(r.reject_id); perform fn_reject_miss(r.reject_id); continue; end if;
    if u >= 0.045 and u < 0.055 then
      select c.current_qr into v_near from cell c where c.current_lot_id = r.lot_id and c.status in ('정상', '리워크') and c.current_qr is not null and c.cell_id > r.cell_id
        and not exists (select 1 from reject_log x where x.process_id = p_process and x.cell_id = c.cell_id) order by c.cell_id limit 1;
      if v_near is not null then perform fn_reject_read(r.equipment_id, v_near, r.bin); end if;
    end if;
    if u < 0.045 then perform fn_reject_miss(r.reject_id); end if;
    update reject_log set tries = tries + 1 where reject_id = r.reject_id;
    perform fn_plc(r.reject_id, fn_done_at(), 'M201', '흡착 확인', 'ON');
    perform fn_reject_read(r.equipment_id, r.qr_code, r.bin);
  end loop;
  return fn_reject_open(p_process);
end $$;

grant select on v_match, v_match_bad, v_match_caught to anon;
notify pgrst, 'reload schema';
