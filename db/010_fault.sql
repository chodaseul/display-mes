-- =====================================================================
-- Display MES · 010 · 고장 코멘트 자동 분류 (설비 / MES / 네트워크)
--   현장이 쓴 고장 문장 → 키워드 규칙으로 원인 분류 → 담당 팀 지정
--     설비     → 정비팀        (예: "로봇이 무언정지했어요", "로봇 멈춤")
--     MES      → MES 담당      (예: "팝업창 떴어요", "바코드 스캔이 안 돼요")
--     네트워크 → 전산팀        (예: "데이터가 안 올라가요 · 설비 HMI에 안 올라감")
--   분류가 틀리면 사람이 고치고, 고친 비율로 규칙 정확도를 본다.
-- 다시 실행해도 안전하다.
-- =====================================================================

create table if not exists fault_rule (
  keyword   text primary key,
  category  text not null check (category in ('설비','MES','네트워크')),
  weight    smallint not null default 1               -- 문장이 더 분명하게 가리키는 말일수록 크게
);

insert into fault_rule (keyword, category, weight) values
  -- 설비
  ('로봇','설비',2), ('무언정지','설비',3), ('멈춤','설비',1), ('멈췄','설비',1), ('정지','설비',1),
  ('센서','설비',2), ('히터','설비',2), ('온도','설비',1), ('모터','설비',2), ('진공','설비',2),
  ('흡착','설비',2), ('벨트','설비',2), ('걸림','설비',1), ('끼임','설비',2), ('이상음','설비',2), ('소음','설비',1),
  -- MES
  ('팝업','MES',3), ('오류창','MES',3), ('화면','MES',1), ('로그인','MES',2), ('바코드','MES',2),
  ('스캔','MES',2), ('실적','MES',2), ('버튼','MES',1), ('프로그램','MES',2), ('수량이','MES',1), ('lot','MES',1),
  -- 네트워크 (설비 ↔ MES 연동 포함)
  ('안올라','네트워크',3), ('안 올라','네트워크',3), ('전송','네트워크',2), ('통신','네트워크',3),
  ('연결','네트워크',2), ('네트워크','네트워크',3), ('와이파이','네트워크',3), ('서버','네트워크',2),
  ('끊김','네트워크',2), ('끊겼','네트워크',2), ('hmi','네트워크',2), ('데이터','네트워크',1)
on conflict (keyword) do update set category = excluded.category, weight = excluded.weight;

create table if not exists fault_report (
  report_id     bigint generated always as identity primary key,
  equipment_id  text references equipment(equipment_id),
  comment       text not null,
  category      text check (category in ('설비','MES','네트워크','미분류')),
  team          text,
  matched       text[],
  corrected_category text check (corrected_category in ('설비','MES','네트워크')),
  reported_at   timestamptz not null default now()
);

create or replace function fn_fault_team(p_category text) returns text language sql immutable as $$
  select case p_category when '설비' then '정비팀' when 'MES' then 'MES 담당' when '네트워크' then '전산팀' else '반장 확인' end
$$;

-- 문장 → 분류 (점수가 가장 높은 분류, 동점이면 네트워크 > MES > 설비 순으로 더 구체적인 쪽)
create or replace function fn_classify_fault(p_text text)
returns table(category text, team text, matched text[]) language sql stable as $$
  with hit as (
    select r.category, r.keyword, r.weight from fault_rule r
    where position(lower(r.keyword) in lower(p_text)) > 0
  ), score as (
    select h.category, sum(h.weight) s, array_agg(h.keyword order by h.weight desc) kws from hit h group by h.category
  ), best as (
    select * from score
    order by s desc, case category when '네트워크' then 1 when 'MES' then 2 else 3 end
    limit 1
  )
  select coalesce(b.category, '미분류'), fn_fault_team(coalesce(b.category, '미분류')), coalesce(b.kws, '{}')
  from (select 1) one left join best b on true
$$;

-- 고장 접수: 분류해서 저장하고 "분류 · 담당 (키워드)" 를 돌려준다
create or replace function fn_fault_report(p_equipment text, p_comment text)
returns text language plpgsql as $$
declare c record;
begin
  if coalesce(trim(p_comment), '') = '' then raise exception '고장 내용을 입력하세요'; end if;
  select * into c from fn_classify_fault(p_comment);
  insert into fault_report(equipment_id, comment, category, team, matched)
  values (p_equipment, trim(p_comment), c.category, c.team, c.matched);
  return c.category || ' → ' || c.team ||
         case when array_length(c.matched, 1) > 0 then ' (키워드: ' || array_to_string(c.matched, ', ') || ')' else '' end;
end $$;

-- 사람이 분류를 고침 → 정확도 통계에 반영
create or replace function fn_fault_correct(p_report bigint, p_category text)
returns text language plpgsql as $$
begin
  update fault_report set corrected_category = nullif(p_category, category), team = fn_fault_team(p_category)
  where report_id = p_report;
  if not found then raise exception '고장 접수 %이 없습니다', p_report; end if;
  return p_category;
end $$;

-- 분류별 건수 · 규칙 정확도 (사람이 고친 비율)
create or replace view v_fault_stats as
select coalesce(corrected_category, category) as final_category,
       fn_fault_team(coalesce(corrected_category, category)) as team,
       count(*)::int as reports,
       count(*) filter (where corrected_category is null)::int as auto_correct,
       round(100.0 * count(*) filter (where corrected_category is null) / nullif(count(*), 0), 1) as accuracy_pct
from fault_report group by 1;

-- 시연용 예시 (비어 있을 때만)
do $$
begin
  if not exists (select 1 from fault_report) then
    perform fn_fault_report('CUT-01', '로봇이 무언정지했어요');
    perform fn_fault_report('FP-01',  '로봇 멈춤 · 재시작해도 안 움직여요');
    perform fn_fault_report('VI-01',  '팝업창 떴어요 · 확인 눌러도 계속 떠요');
    perform fn_fault_report('HT-02',  '데이터가 안 올라가요 (설비 HMI에 안 올라간다고 뜸)');
    perform fn_fault_report('PI-01',  '바코드 스캔이 안 돼요');
    perform fn_fault_report('HT-01',  '히터 온도가 계속 올라가요');
    perform fn_fault_report('PK-01',  '서버 연결이 끊겼다고 나와요');
    perform fn_fault_report('CL-01',  '이상한 소리가 나요');
  end if;
end $$;

do $$
declare t text;
begin
  foreach t in array array['fault_rule','fault_report'] loop
    execute format('grant select on public.%I to anon', t);
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_fault_stats to anon;
alter view v_fault_stats set (security_invoker = true);
