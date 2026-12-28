-- 061 · 자주 멈추는 횡단보도: 안전 담당에게 알리고, 예산이 없을 때도 할 일을 남긴다
--   최근 7일 동안 20번 넘게, 다른 횡단보도 평균의 1.5배 넘게 멈춘 곳 → [안전]에 검토 요청
--   [안전]은 셋 중 하나를 고른다
--     조치함   : 돈이 안 드는 것부터 바로 (바닥 표시, 속도, 시간 나누기) 또는 공사를 마침
--     예산 올림 : 길을 바꾸는 공사가 필요함 → 결과가 나오면 조치함 또는 보류
--     보류     : 예산이 없음 등. 이유, 그동안 할 임시 조치, 다시 볼 날을 모두 적어야 한다 → 그날이 되면 다시 알린다
--   조치 전 7일과 조치 후 7일을 나란히 보여 준다 (예산을 올릴 때 근거로 쓴다)
--   횡단보도가 아닌 AMR 길에 사람이 들어온 것은 여기서 다루지 않는다: 아차사고이므로 보류할 수 없다 (060)

create table if not exists cross_review (
  rv_id      bigint generated always as identity primary key,
  place      text not null,
  opened_at  timestamptz not null default now(),
  week_cnt   int not null,                                                   -- 알린 때의 최근 7일 멈춤
  week_sec   int not null,
  other_avg  numeric not null,                                               -- 다른 횡단보도 평균
  status     text not null default '검토 대기' check (status in ('검토 대기', '예산 대기', '보류', '조치함')),
  note       text,                                                           -- 한 일 · 올린 공사 · 보류한 이유
  interim    text,                                                           -- 보류하는 동안 할 임시 조치
  next_at    date,                                                           -- 보류: 다시 볼 날
  acted_at   timestamptz,                                                    -- 처음 손을 댄 때 (조치 또는 임시 조치)
  decided_by text references worker(worker_id),
  decided_at timestamptz
);
create unique index if not exists ux_cross_review_open on cross_review(place) where status <> '조치함';
create table if not exists cross_review_log (
  log_id bigint generated always as identity primary key,
  rv_id  bigint not null references cross_review(rv_id),
  at     timestamptz not null default now(),
  step   text not null,
  worker_id text references worker(worker_id),
  note   text
);

-- 1. 멈출 때마다 그 횡단보도가 유독 잦은지 본다 ---------------------------------------------------------------
create or replace function fn_cross_check(p_place text) returns bigint language plpgsql as $$
declare v_from timestamptz := now() - interval '7 days'; v_act timestamptz; c int; s int; o numeric; v bigint;
begin
  if exists (select 1 from cross_review where place = p_place and status <> '조치함') then return null; end if;      -- 이미 보고 있는 곳
  select max(acted_at) into v_act from cross_review where place = p_place;
  if v_act > v_from then return null; end if;                                                                         -- 조치한 뒤 7일은 지켜본다
  select count(*), coalesce(sum(sec), 0) into c, s from amr_stop where kind = '횡단보도' and place = p_place and at > v_from;
  select coalesce(avg(n), 0) into o from (select count(*) as n from amr_stop where kind = '횡단보도' and place <> p_place and at > v_from group by place) z;
  if c <= 20 or c <= 1.5 * o then return null; end if;
  insert into cross_review(place, week_cnt, week_sec, other_avg) values (p_place, c, s, round(o, 1)) on conflict do nothing returning rv_id into v;
  if v is not null then insert into cross_review_log(rv_id, step, note) values (v, '알림', format('7일 %s번 · 다른 곳 평균 %s번', c, round(o))); end if;
  return v;
end $$;

-- 2. 정하기 [안전] ---------------------------------------------------------------------------------
create or replace function fn_cross_decide(p_rv bigint, p_worker text, p_choice text, p_note text, p_interim text default null, p_next date default null) returns text language plpgsql as $$
declare r cross_review%rowtype;
begin
  if nullif(btrim(p_worker), '') is null then raise exception '담당자를 선택하세요'; end if;
  perform fn_need_dept(p_worker, array['안전'], '횡단보도 검토');
  if p_choice is null or p_choice not in ('조치함', '예산 올림', '보류') then raise exception '조치함 · 예산 올림 · 보류 중에서 고르세요'; end if;
  select * into r from cross_review where rv_id = p_rv for update;
  if r.rv_id is null then raise exception '검토 #%이(가) 없습니다', p_rv; end if;
  if r.status = '조치함' then raise exception '이미 조치한 곳입니다'; end if;
  if p_choice = '예산 올림' and r.status = '예산 대기' then raise exception '이미 예산을 올렸습니다 · 결과가 나오면 조치함 또는 보류로 정하세요'; end if;
  if coalesce(btrim(p_note), '') = '' then raise exception '%', case p_choice when '조치함' then '무엇을 했는지 입력하세요' when '예산 올림' then '어떤 공사가 필요한지 입력하세요' else '보류하는 이유를 입력하세요' end; end if;
  if p_choice = '보류' then
    if coalesce(btrim(p_interim), '') = '' then raise exception '보류하는 동안 할 임시 조치를 입력하세요 (예: 바닥 표시, 속도 낮춤)'; end if;
    if p_next is null or p_next <= current_date then raise exception '다시 볼 날은 내일 이후로 정하세요'; end if;
    if p_next > current_date + 366 then raise exception '다시 볼 날은 1년 안으로 정하세요'; end if;
  end if;
  update cross_review set status = case p_choice when '예산 올림' then '예산 대기' else p_choice end, note = btrim(p_note), interim = case when p_choice = '보류' then btrim(p_interim) else interim end,
    next_at = case when p_choice = '보류' then p_next end, acted_at = case when p_choice = '조치함' then now() when p_choice = '보류' then coalesce(acted_at, now()) else acted_at end, decided_by = p_worker, decided_at = now() where rv_id = p_rv;
  insert into cross_review_log(rv_id, step, worker_id, note) values (p_rv, p_choice, p_worker, btrim(p_note) || case when p_choice = '보류' then format(' · 그동안: %s · 다시 볼 날 %s', btrim(p_interim), to_char(p_next, 'YYYY-MM-DD')) else '' end);
  return format('%s · %s', r.place, case p_choice when '조치함' then '조치함 · 7일 동안 줄어드는지 지켜봅니다' when '예산 올림' then '예산 대기' else '보류 · ' || to_char(p_next, 'MM/DD') || '에 다시 알립니다' end);
end $$;

-- 3. 멈춤 기록 뒤에 확인을 붙인다 · 가상 공장 ------------------------------------------------------------------
--    가상: 열처리 · 외관검사 사이를 지름길로 많이 건넌다. 임시 조치를 하면 줄지만 다른 곳보다는 여전히 잦다.
create or replace function fn_sim_walk(p_lot text, p_process text, out kind text, out sec int) language plpgsql stable as $$
declare k text := case when p_process = '열처리' then regexp_replace(p_lot, '-\d$', '') else p_lot end || p_process || ':WALK'; u numeric := fn_cell_u(k); v numeric := 0.07;
begin
  if p_process = '외관검사' then v := case when exists (select 1 from cross_review where place = '열처리 · 외관검사 사이' and acted_at is not null) then 0.11 else 0.2 end; end if;
  kind := case when u < 0.0006 then '길에 사람' when u < v then '횡단보도' end;
  sec := case when kind is null then 0 else 8 + abs(hashtext(k)) % 18 end;
end $$;
create or replace function fn_sim_travel(p_lot text, p_process text) returns interval language sql stable as $$          -- 옮기는 데 3 ~ 6분 + 사람을 기다린 시간 (같은 박스는 같이)
  select (3 + abs(hashtext(case when p_process = '열처리' then regexp_replace(p_lot, '-\d$', '') else p_lot end || p_process || ':AMR')) % 4) * interval '1 minute' + (fn_sim_walk(p_lot, p_process)).sec * interval '1 second'
$$;
create or replace function fn_sim_cross() returns void language plpgsql as $$          -- 하루 동안 아무도 안 정하면 가상 안전 담당이 정한다: 예산 올림 → 3일 뒤 예산이 없어 보류
declare r record;
begin
  if extract(hour from now() at time zone 'Asia/Seoul') not between 9 and 17 then return; end if;
  for r in select * from cross_review where status in ('검토 대기', '예산 대기') loop
    if r.status = '검토 대기' and r.opened_at < now() - interval '1 day' then
      perform fn_cross_decide(r.rv_id, 'W-601', '예산 올림', '사람 길을 설비 뒤쪽으로 돌리는 공사');
    elsif r.status = '예산 대기' and r.decided_at < now() - interval '3 days' and (select l.worker_id from cross_review_log l where l.rv_id = r.rv_id order by l.log_id desc limit 1) = 'W-601' then
      perform fn_cross_decide(r.rv_id, 'W-601', '보류', '올해 공사 예산이 없음', '바닥에 멈춤 선을 긋고 교대 시간에는 AMR 속도를 낮춤', current_date + 90);
    end if;
  end loop;
exception when others then raise warning '가상 공장 횡단보도 검토 실패: %', sqlerrm;
end $$;
do $$ declare src text; r text[]; begin
  foreach r slice 1 in array array[
    ['fn_amr_yield(int,text,text,int,text,bigint,timestamptz)', '  return case when v_nm is null', '  if p_kind = ''횡단보도'' then perform fn_cross_check(btrim(p_place)); end if;          -- 유독 잦으면 [안전]에 알린다' || chr(10) || '  return case when v_nm is null', 'fn_cross_check'],
    ['fn_sim_tick()', '  perform fn_sim_clean();', '  perform fn_sim_cross();                                 -- 자주 멈추는 횡단보도 검토' || chr(10) || '  perform fn_sim_clean();', 'fn_sim_cross']] loop
    src := replace(pg_get_functiondef(('public.' || r[1])::regprocedure), chr(13), '');
    continue when position(r[4] in src) > 0;
    if position(r[2] in src) = 0 then raise exception '061: % 에서 고칠 자리를 찾지 못했습니다: %', r[1], left(r[2], 70); end if;
    execute replace(src, r[2], r[3]);
  end loop;
end $$;

-- 4. 조회 -------------------------------------------------------------------------------------
create or replace view v_cross_review with (security_invoker = true) as
select r.rv_id, r.place, r.opened_at, r.week_cnt, r.week_sec, r.other_avg, case when r.status = '보류' and r.next_at <= current_date then '다시 검토' else r.status end as state,
       r.note, r.interim, r.next_at, r.acted_at, w.name as decided_by, r.decided_at, b.n as before_cnt, case when r.acted_at is not null then a.n end as after_cnt,
       case when r.acted_at is not null then least(7, floor(extract(epoch from now() - r.acted_at) / 86400))::int end as after_days, c.n as now_cnt, c.sec as now_sec
from cross_review r left join worker w on w.worker_id = r.decided_by
left join lateral (select count(*)::int as n from amr_stop s where r.acted_at is not null and s.kind = '횡단보도' and s.place = r.place and s.at > r.acted_at - interval '7 days' and s.at <= r.acted_at) b on true
left join lateral (select count(*)::int as n from amr_stop s where r.acted_at is not null and s.kind = '횡단보도' and s.place = r.place and s.at > r.acted_at and s.at <= r.acted_at + interval '7 days') a on true
left join lateral (select count(*)::int as n, coalesce(sum(s.sec), 0)::int as sec from amr_stop s where s.kind = '횡단보도' and s.place = r.place and s.at > now() - interval '7 days') c on true;
create or replace view v_cross_log with (security_invoker = true) as
select l.log_id, l.rv_id, r.place, l.at, l.step, w.name as worker_name, l.note from cross_review_log l join cross_review r using (rv_id) left join worker w on w.worker_id = l.worker_id;
create or replace view v_safety_open with (security_invoker = true) as            -- 지금 막혀 있거나 늦은 것 (046) + 검토할 횡단보도
select '점검 이상' as kind, e.equipment_id || ' · ' || array_to_string(e.ng, ', ') as title, e.state || ' · 작업 시작 막힘' as detail, case e.state when '조치 대기' then '보전' else '제조' end as next_dept, e.at
from v_safety_equipment e where e.state in ('조치 대기', '재점검 대기')
union all
select '아차사고', '#' || n.nm_id || ' ' || n.place || ' · ' || n.kind, case when n.overdue then '기한 ' || to_char(n.due_date, 'MM/DD') || ' 지남' else '위험도 상 · 기한 ' || to_char(n.due_date, 'MM/DD') end, n.next_dept, n.at
from v_near_miss n where n.status <> '완료' and (n.overdue or n.risk = '상')
union all
select '횡단보도', c.place || ' · 최근 7일 ' || c.now_cnt || '번 멈춤', case c.state when '다시 검토' then '보류했던 곳 · 다시 볼 날이 됨' else '다른 곳 평균 ' || round(c.other_avg) || '번 · 길이나 시간을 나눌지 검토' end, '안전', case c.state when '다시 검토' then c.next_at::timestamptz else c.opened_at end
from v_cross_review c where c.state in ('검토 대기', '다시 검토');

-- 5. 외부(anon)는 읽기만 ---------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['cross_review', 'cross_review_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on %I from anon, authenticated', t);
    if not exists (select 1 from pg_policies where tablename = t and policyname = 'dashboard_read') then execute format('create policy dashboard_read on %I for select to anon using (true)', t); end if;
    execute format('grant select on %I to anon', t);
  end loop;
end $$;
grant select on v_cross_review, v_cross_log, v_safety_open to anon;
notify pgrst, 'reload schema';
