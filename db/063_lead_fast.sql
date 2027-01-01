-- =========================================================
-- 063. 리드타임 조회를 가볍게
--   · 작업이력을 LOT으로 찾는 색인이 없어서 LOT마다 표 전체를 훑었다 (관제에서 시간 초과)
--   · 최근에 출하한 LOT부터 골라 그 이력만 읽는다
-- =========================================================
create index if not exists ix_process_lot on process_history (lot_id, started_at);
create index if not exists ix_process_ended on process_history (process, ended_at);

create or replace view v_lead_lot with (security_invoker = true) as
select l.lot_id, l.box_id, l.model_id, h.started_at, h.ended_at, round(extract(epoch from h.ended_at - h.started_at) / 60)::int as lead_min, round(h.work_min)::int as work_min
from (select p.lot_id, min(p.started_at) as started_at, max(p.ended_at) filter (where p.process = '포장·출하') as ended_at, sum(extract(epoch from p.ended_at - p.started_at) / 60) as work_min, bool_and(p.ended_at is not null) as done
      from process_history p where p.lot_id in (select x.lot_id from process_history x where x.process = '포장·출하' and x.ended_at > now() - interval '30 days') group by p.lot_id) h
  join lot l using (lot_id)
where h.done and l.lot_type = '정규' and l.status = '완료' and l.jig_no is not null;

create or replace view v_lead_process with (security_invoker = true) as
with p as (select h.lot_id, h.process, h.started_at, h.ended_at, lag(h.ended_at) over (partition by h.lot_id order by h.started_at) as prev_end
           from process_history h where h.lot_id in (select x.lot_id from process_history x where x.process = '포장·출하' and x.ended_at > now() - interval '7 days'))
select l.model_id, p.process, count(*)::int as lots, round(avg(extract(epoch from p.ended_at - p.started_at) / 60))::int as work_min, round(avg(greatest(0, extract(epoch from p.started_at - p.prev_end) / 60)))::int as wait_min
from p join lot l using (lot_id) where p.process <> '세정' and l.lot_type = '정규' and l.status = '완료' and l.jig_no is not null group by 1, 2;

create or replace view v_lead_time with (security_invoker = true) as
with a as (select model_id, count(*)::int as lots, round(avg(lead_min))::int as avg_min, min(lead_min) as min_min, max(lead_min) as max_min, round(avg(work_min))::int as work_min
           from v_lead_lot where ended_at > now() - interval '7 days' group by 1)
select m.model_id, fn_lead_ideal(m.model_id, 1) as ideal_lot, fn_lead_ideal(m.model_id, 5) as ideal_box, a.lots, a.avg_min, a.min_min, a.max_min, a.work_min from model m left join a using (model_id);
analyze process_history;
