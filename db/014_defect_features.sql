-- =====================================================================
-- Display MES · 014 · 불량 예측(결정트리) 학습용 데이터
--   셀 하나 = 한 줄. 입력(열처리 호기 · 순차 · 모델 · 그때의 지그 사용 횟수 · 좌석 행·열) → 정답(불량·파손 여부)
--   지그 사용 횟수는 "지금 값"이 아니라 그 셀을 실었을 때의 값으로 되돌려 계산한다
--   (지금 값 - 그 뒤에 그 지그를 쓴 횟수)
-- 다시 실행해도 안전하다.
-- =====================================================================

create or replace view v_defect_features as
with first_seat as (                       -- 셀이 처음 앉은 지그 좌석
  select distinct on (cell_id) cell_id, carrier_id, row_no, col_no, valid_from
  from slot_history order by cell_id, valid_from
), jig_use as (                            -- 지그별 사용 순서 → 그 뒤에 몇 번 더 썼는지
  select carrier_id, valid_from,
         count(*) over (partition by carrier_id order by valid_from desc
                        rows between unbounded preceding and 1 preceding) as later_uses
  from (select distinct carrier_id, valid_from from first_seat) x
)
select c.cell_id, c.lot_id, h.equipment_id as furnace, h.seq, l.model_id,
       greatest(cr.use_count - coalesce(j.later_uses, 0), 0)::int as jig_use,
       s.row_no, s.col_no, h.run_date,
       c.status,
       (c.status in ('불량','파손'))::int as defect,
       (c.status = '파손')::int as broken,
       (c.status = '불량')::int as visual_defect
from cell c
join lot l using (lot_id)
join heat_run h on h.heat_run_id = c.heat_run_id
join first_seat s using (cell_id)
join jig_use j on j.carrier_id = s.carrier_id and j.valid_from = s.valid_from
join carrier cr on cr.carrier_id = s.carrier_id
where l.status = '완료';

grant select on v_defect_features to anon;
alter view v_defect_features set (security_invoker = true);
