-- =====================================================================
-- Display MES · 020 · 작업자 소속
--   호출 단계: 1차 [보전] 정비 → 2차 [제조] 반장 → 3차 [생산관리]
--   이름 앞 [ ] 는 직무가 아니라 소속 부서로 표시한다
-- 다시 실행해도 안전하다.
-- =====================================================================

alter table worker add column if not exists dept text;

update worker set dept = case role when '정비' then '보전' when '반장' then '제조' when '관리자' then '생산관리' else '제조' end;
update worker set name = '[' || dept || '] ' || regexp_replace(name, '^\[.*?\]\s*', '')
where name !~ ('^\[' || dept || '\]');
update worker set name = regexp_replace(name, '프로$', '반장') where role = '반장' and name like '%프로';
update worker set name = regexp_replace(name, ' {2,}', ' ', 'g');
