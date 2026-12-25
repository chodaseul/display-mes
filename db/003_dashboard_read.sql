-- =====================================================================
-- Display MES · 003 관제 화면 읽기 권한
-- 관제 화면(Vercel)은 공개 키(anon)로 접속한다 → "읽기만" 허용
-- 쓰기(LOT 생성·파손·QR)는 DB 비밀번호를 가진 Streamlit에서만 가능
-- 다시 돌려도 안전
-- =====================================================================

-- 관제 화면이 읽는 테이블: 읽기 권한 + 행 단위 보안(RLS) 읽기 정책
do $$
declare t text;
begin
  foreach t in array array['equipment','carrier','model','model_equipment','lot','heat_run','cell','slot_history','break_log','alarm','duty_roster','worker']
  loop
    execute format('grant select on public.%I to anon', t);
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;

-- 뷰는 읽는 사람 권한으로 실행 (위 정책을 그대로 따름)
alter view public.v_carrier_seats set (security_invoker = true);
grant select on public.v_carrier_seats to anon;

-- 작업자 텔레그램 정보는 관제에 필요 없으므로 컬럼 단위로 막는다
revoke select on public.worker from anon;
grant select (worker_id, name, role, active) on public.worker to anon;
