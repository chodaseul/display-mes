-- =====================================================================
-- Display MES · 008 · A급 / B급 판정 (불량 코드별 처리 규칙)
--   B급 = 셀은 살릴 수 있는 불량 → 재작업 후 새 QR
--         · 포장 불량(기포 · 주름 · 들뜸)      → 필름 재포장
--         · 셀 표면 오염(얼룩 · 이물)          → 세정 → 필름 재포장
--   폐기 = 셀 자체가 손상된 불량 (파손 · 이 나감 · 스크래치) → 재작업 없이 폐기
--   + 기존 규칙 유지: 재작업 2회 초과 시 폐기
-- 다시 실행해도 안전하다.
-- =====================================================================

alter table defect_code add column if not exists disposition text;
alter table defect_code add column if not exists rework_route text;
alter table defect_code drop constraint if exists defect_code_disposition_check;
alter table defect_code add constraint defect_code_disposition_check
  check (disposition is null or disposition in ('B급','폐기'));

insert into defect_code (defect_code, name, process, severity, disposition, rework_route) values
  ('BRK','파손',            '열처리',   '상', '폐기', null),
  ('CHP','이 나감 (칩핑)',  '외관검사', '상', '폐기', null),
  ('SCR','스크래치',        '외관검사', '중', '폐기', null),
  ('DOT','이물',            '외관검사', '중', 'B급',  '세정 → 필름 재포장'),
  ('STN','얼룩',            '포장검사', '하', 'B급',  '세정 → 필름 재포장'),
  ('FBB','필름 기포',       '포장검사', '하', 'B급',  '필름 재포장'),
  ('FWR','필름 주름',       '포장검사', '하', 'B급',  '필름 재포장'),
  ('FLF','필름 들뜸',       '포장검사', '하', 'B급',  '필름 재포장'),
  ('FLM','필름 불량 (기타)','포장검사', '하', 'B급',  '필름 재포장')
on conflict (defect_code) do update
  set name = excluded.name, process = excluded.process, severity = excluded.severity,
      disposition = excluded.disposition, rework_route = excluded.rework_route;

-- 포장검사 불량 처리: 판정이 '폐기'인 불량이면 재작업 없이 폐기, 'B급'이면 기존대로 새 QR
create or replace function fn_rework_or_scrap(p_cell text, p_defect text)
returns text language plpgsql as $$
declare v_disp text; v_name text; v_old text;
begin
  select disposition, name into v_disp, v_name from defect_code where defect_code = p_defect;
  if v_disp is null then raise exception '불량 코드 %의 판정(B급/폐기)이 없습니다', p_defect; end if;
  if not exists (select 1 from cell where cell_id = p_cell) then raise exception '셀 %이 없습니다', p_cell; end if;

  insert into inspection(cell_id, process, result, defect_code) values (p_cell, '포장검사', '불량', p_defect);

  if v_disp = '폐기' then
    select qr_code into v_old from qr_history where cell_id = p_cell and status = '유효';
    update cell set status = '폐기', current_qr = null where cell_id = p_cell;
    if v_old is not null then
      update qr_history set status = '대체됨', replaced_at = now() where qr_code = v_old;
    end if;
    return '폐기: ' || v_name;
  end if;

  return fn_issue_qr(p_cell, p_defect);   -- B급 → 재작업 후 새 QR (2회 초과 시 fn_issue_qr 가 폐기)
end $$;

-- 불량 코드별 판정 · 실적 (분석 · 화면용)
create or replace view v_defect_disposition as
select d.defect_code, d.name, d.disposition, d.rework_route,
       count(i.id)::int as found,
       count(distinct i.cell_id) filter (where c.status = '폐기')::int as scrapped_cells
from defect_code d
left join inspection i on i.defect_code = d.defect_code and i.result = '불량'
left join cell c on c.cell_id = i.cell_id
group by d.defect_code, d.name, d.disposition, d.rework_route;

grant select on v_defect_disposition to anon;
