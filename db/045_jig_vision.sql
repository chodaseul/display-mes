-- 045 지그 틀어짐 검사에 사진 측정(OpenCV)을 붙인다: 측정 방법, 평균 편차, 자리 100개의 편차를 함께 남긴다.
--   판정 기준(1.00mm)과 권한([품질])은 그대로다. 사진은 저장하지 않고 측정값만 저장한다.
--   선행: 001 ~ 044. 다시 실행해도 안전하다.
alter table jig_inspection add column if not exists method text not null default '측정값 입력';
alter table jig_inspection add column if not exists mean_mm numeric(5,2);
alter table jig_inspection add column if not exists seat_dev real[];                  -- 1행 1열부터 100개 (mm)
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'jig_inspection_method_check') then
    alter table jig_inspection add constraint jig_inspection_method_check
      check (method in ('측정값 입력', '사진 (OpenCV)', '가상 사진 (OpenCV)') and (method = '측정값 입력' or cardinality(seat_dev) = 100));
  end if;
end $$;

create or replace function fn_inspect_photo(p_carrier text, p_seat_dev real[], p_inspector text, p_virtual boolean default false)
returns text language plpgsql as $$
declare v_max numeric; v_res text;
begin
  if nullif(btrim(p_inspector), '') is null then raise exception '점검자를 선택하세요'; end if;
  if coalesce(cardinality(p_seat_dev), 0) <> 100 or exists (select 1 from unnest(p_seat_dev) d where d is null or d < 0 or d > 50) then
    raise exception '자리 100개의 측정값이 필요합니다'; end if;
  select round(max(d)::numeric, 2) into v_max from unnest(p_seat_dev) d;
  v_res := fn_inspect_carrier(p_carrier, v_max, 1.00, p_inspector);                    -- 판정 · 상태 변경 · 알람은 원래 함수가 한다
  update jig_inspection set method = case when p_virtual then '가상 사진 (OpenCV)' else '사진 (OpenCV)' end, seat_dev = p_seat_dev,
         mean_mm = (select round(avg(d)::numeric, 2) from unnest(p_seat_dev) d)
  where id = (select max(id) from jig_inspection where carrier_id = p_carrier);
  return v_res;
end $$;
notify pgrst, 'reload schema';
