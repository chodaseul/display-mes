-- =====================================================================
-- Display MES · 029 · 청소 주기에 근거 붙이기 + 필름포장실 온습도
--   문제: 열처리기실 청소 주기에 근거가 없고, 밀려도 그냥 투입한다 → 이물 불량이 튄다
--   · 청소 기록을 남기고, 열처리 투입마다 "청소 후 며칠째" 를 같이 적는다
--   · 주기가 지나면 열처리 투입을 막는다 (인터락)
--       청소하면 풀린다 / 급하면 [품질] 이 사유를 쓰고 하루 미룰 수 있다 (연속 2번까지)
--       답이 없으면 계속 막힌다 · 미룬 채 들어간 회차에는 '청소 지연 투입' 표시가 남는다
--   · 이물률이 청소 후 며칠째부터 오르는지 보고, 손실이 가장 작은 주기를 계산한다 → [품질] 이 승인하면 바뀐다
--   · 필름포장실 온습도(가상)와 필름 불량(기포 · 들뜸 · 주름)을 같이 본다
--   ※ 온습도와 과거 청소 기록은 가상 데이터다. 과거 기록은 지우지 않고 수량 · 상태도 바꾸지 않는다.
--      청소가 밀린 회차의 '이미 폐기된' 스크래치 셀 일부의 불량 이름만 이물로 바꿔 경향을 심었다 (1회)
-- 다시 실행해도 안전하다.
-- =====================================================================
set local lock_timeout = '20s';

-- 1. 표 ---------------------------------------------------------------------
create table if not exists clean_plan (             -- 지금 주기
  equipment_id text primary key references equipment(equipment_id),
  cycle_days   int not null check (cycle_days between 1 and 30),
  updated_at   timestamptz not null default now()
);
create table if not exists clean_plan_log (         -- 주기를 누가 · 왜 바꿨나
  id bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  old_days int, new_days int not null,
  approved_by text references worker(worker_id), reason text not null, changed_at timestamptz not null default now()
);
create table if not exists clean_log (
  id bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  cleaned_at timestamptz not null default now(),
  gap_days numeric(5,1),                            -- 앞 청소부터 며칠 만인지
  cycle_days int,                                   -- 그때 정해져 있던 주기
  worker_id text references worker(worker_id), note text
);
create index if not exists ix_clean_log_eq on clean_log(equipment_id, cleaned_at desc);
create table if not exists clean_delay (            -- 미루기 승인
  id bigint generated always as identity primary key,
  equipment_id text not null references equipment(equipment_id),
  requested_by text not null references worker(worker_id),
  approved_by  text not null references worker(worker_id),
  reason text not null check (btrim(reason) <> ''),
  overdue_days numeric(5,1) not null,
  approved_at timestamptz not null default now(), valid_until timestamptz not null
);
create table if not exists env_reading (            -- 방 온습도 (가상 · 나중에 센서 값이 들어올 자리)
  room text not null, read_at timestamptz not null, temp_c numeric(4,1) not null, humidity numeric(4,1) not null,
  source text not null default '가상', primary key (room, read_at)
);
alter table heat_run add column if not exists clean_age      numeric(5,1);      -- 투입할 때 청소 후 며칠째였나
alter table heat_run add column if not exists clean_cycle    int;               -- 그때 주기
alter table heat_run add column if not exists clean_delay_id bigint references clean_delay(id);

insert into clean_plan(equipment_id, cycle_days) values ('HT-01', 7), ('HT-02', 7), ('HT-03', 7) on conflict do nothing;

-- 2. 상태 · 인터락 --------------------------------------------------------------
create or replace view v_clean_status with (security_invoker = true) as
select p.equipment_id, e.name, p.cycle_days, l.cleaned_at as last_cleaned,
       round((extract(epoch from now() - l.cleaned_at) / 86400)::numeric, 1) as age_days,
       l.cleaned_at + make_interval(days => p.cycle_days) as due_at,
       now() > l.cleaned_at + make_interval(days => p.cycle_days) as overdue,
       d.valid_until as delay_until, d.approver as delay_by, d.reason as delay_reason,
       (select count(*) from clean_delay x where x.equipment_id = p.equipment_id and x.approved_at > l.cleaned_at)::int as delay_count,
       case when now() <= l.cleaned_at + make_interval(days => p.cycle_days) - interval '1 day' then '정상'
            when now() <= l.cleaned_at + make_interval(days => p.cycle_days) then '하루 안에 청소'
            when d.valid_until is not null then '미루기 승인됨' else '투입 막힘' end as state
from clean_plan p join equipment e using (equipment_id)
left join lateral (select cleaned_at from clean_log c where c.equipment_id = p.equipment_id order by cleaned_at desc limit 1) l on true
left join lateral (select x.valid_until, w.name as approver, x.reason from clean_delay x join worker w on w.worker_id = x.approved_by
                   where x.equipment_id = p.equipment_id and x.valid_until > now() and x.approved_at > l.cleaned_at
                   order by x.id desc limit 1) d on true;

create or replace function fn_check_clean(p_equipment text) returns void language plpgsql as $$
declare s record;
begin
  select * into s from v_clean_status where equipment_id = p_equipment;
  if s.state = '투입 막힘' then
    raise exception '인터락: % 청소가 %일 밀렸습니다 (청소 후 %일째 · 주기 %일) · 청소하거나 [품질] 미루기 승인 후 투입',
      p_equipment, round(s.age_days - s.cycle_days, 1), s.age_days, s.cycle_days;
  end if;
end $$;

do $$
declare src text;
begin
  src := replace(pg_get_functiondef('fn_start_heat_run(text,text,numeric)'::regprocedure), chr(13), '');   -- 윈도우 줄바꿈 제거
  if position('fn_check_clean' in src) = 0 then
    src := regexp_replace(src, E'\nbegin\n', E'\nbegin\n  perform fn_check_clean(p_equipment);\n');
    if position('fn_check_clean' in src) = 0 then raise exception 'fn_start_heat_run 패치 실패'; end if;
    execute src;
  end if;
end $$;

-- 투입 기록에 "청소 후 며칠째 · 미루기 승인 번호" 를 자동으로 남긴다
create or replace function trg_heat_run_clean() returns trigger language plpgsql as $$
declare v_at timestamptz := coalesce(new.started_at, now()); v_last timestamptz;
begin
  if not exists (select 1 from clean_plan where equipment_id = new.equipment_id) then return new; end if;
  select max(cleaned_at) into v_last from clean_log where equipment_id = new.equipment_id and cleaned_at <= v_at;
  if v_last is null then return new; end if;
  new.clean_age := round((extract(epoch from v_at - v_last) / 86400)::numeric, 1);
  new.clean_cycle := (select cycle_days from clean_plan where equipment_id = new.equipment_id);
  if new.clean_age > new.clean_cycle then
    new.clean_delay_id := (select id from clean_delay where equipment_id = new.equipment_id and approved_at > v_last
                             and v_at between approved_at and valid_until order by id desc limit 1);
  end if;
  return new;
end $$;
drop trigger if exists heat_run_clean on heat_run;
create trigger heat_run_clean before insert on heat_run for each row execute function trg_heat_run_clean();

-- 3. 청소 · 미루기 승인 · 주기 변경 ----------------------------------------------------
create or replace function fn_clean_done(p_equipment text, p_worker text, p_note text default null) returns text language plpgsql as $$
declare v_last timestamptz; v_gap numeric; v_cyc int;
begin
  perform fn_need_dept(p_worker, array['제조', '보전'], '열처리기실 청소');
  select cycle_days into v_cyc from clean_plan where equipment_id = p_equipment;
  if v_cyc is null then raise exception '%은(는) 청소 주기 관리 대상이 아닙니다', p_equipment; end if;
  if exists (select 1 from heat_run where equipment_id = p_equipment and ended_at is null) then
    raise exception '% 열처리 진행 중 · 끝난 뒤 청소하세요', p_equipment;
  end if;
  select max(cleaned_at) into v_last from clean_log where equipment_id = p_equipment;
  v_gap := round((extract(epoch from now() - v_last) / 86400)::numeric, 1);
  insert into clean_log(equipment_id, gap_days, cycle_days, worker_id, note) values (p_equipment, v_gap, v_cyc, p_worker, nullif(btrim(p_note), ''));
  return format('%s 청소 완료 · %s일 만 (주기 %s일)', p_equipment, coalesce(v_gap::text, '-'), v_cyc);
end $$;

create or replace function fn_clean_delay(p_equipment text, p_requester text, p_approver text, p_reason text) returns text language plpgsql as $$
declare s record;
begin
  perform pg_advisory_xact_lock(hashtext('clean_delay' || p_equipment));
  select * into s from v_clean_status where equipment_id = p_equipment;
  if s.equipment_id is null then raise exception '%은(는) 청소 주기 관리 대상이 아닙니다', p_equipment; end if;
  if not s.overdue then raise exception '%은(는) 아직 주기 안입니다 (청소 후 %일째 · 주기 %일)', p_equipment, s.age_days, s.cycle_days; end if;
  if s.delay_until is not null then raise exception '이미 %까지 미루기 승인됨', to_char(s.delay_until, 'MM-DD HH24:MI'); end if;
  if s.delay_count >= 2 then raise exception '연속 2번 미뤘습니다. 더는 못 미룹니다 · 청소 후 투입하세요'; end if;
  if nullif(btrim(p_requester), '') is null or nullif(btrim(p_approver), '') is null then raise exception '요청자와 승인자를 선택하세요'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception '미루는 사유를 입력하세요'; end if;
  perform fn_need_dept(p_requester, array['제조', '생산관리'], '청소 미루기 요청');
  perform fn_need_dept(p_approver, array['품질'], '청소 미루기 승인');
  insert into clean_delay(equipment_id, requested_by, approved_by, reason, overdue_days, valid_until)
  values (p_equipment, p_requester, p_approver, btrim(p_reason), s.age_days - s.cycle_days, now() + interval '1 day');
  return format('%s 하루 미루기 승인 (%s/2번째) · 투입 LOT에 청소 지연 표시', p_equipment, s.delay_count + 1);
end $$;

create or replace function fn_clean_cycle_set(p_equipment text, p_days int, p_approver text, p_reason text) returns text language plpgsql as $$
declare v_old int;
begin
  perform fn_need_dept(p_approver, array['품질'], '청소 주기 변경 승인');
  if coalesce(btrim(p_reason), '') = '' then raise exception '주기를 바꾸는 근거를 입력하세요'; end if;
  select cycle_days into v_old from clean_plan where equipment_id = p_equipment for update;
  if v_old is null then raise exception '%은(는) 청소 주기 관리 대상이 아닙니다', p_equipment; end if;
  if v_old = p_days then raise exception '지금 주기와 같습니다 (%일)', v_old; end if;
  update clean_plan set cycle_days = p_days, updated_at = now() where equipment_id = p_equipment;
  insert into clean_plan_log(equipment_id, old_days, new_days, approved_by, reason) values (p_equipment, v_old, p_days, p_approver, btrim(p_reason));
  return format('%s 청소 주기 %s일 → %s일', p_equipment, v_old, p_days);
end $$;

-- 4. 과거 기록 채우기 (1회): 근거 없는 주기 = 4~11일 사이로 들쭉날쭉 ------------------------------
do $$
declare q text; t timestamptz; g numeric; v_prev timestamptz; v_end timestamptz := now() - interval '2 days'; k int;
begin
  if exists (select 1 from clean_log) then return; end if;
  foreach q in array array['HT-01', 'HT-02', 'HT-03'] loop
    t := (select min(run_date) from heat_run)::timestamptz - interval '3 days' + interval '8 hours 20 minutes'; v_prev := null; k := 0;
    while t < v_end loop
      insert into clean_log(equipment_id, cleaned_at, gap_days, cycle_days, worker_id, note)
      values (q, t, round((extract(epoch from t - v_prev) / 86400)::numeric, 1), 7,
              (array['W-201', 'W-202'])[1 + k % 2], '가상 기록');
      v_prev := t; k := k + 1;
      g := 4 + abs(hashtext(q || k::text)) % 8;                      -- 4 ~ 11일
      t := t + g * interval '1 day';
    end loop;
  end loop;
  update heat_run h set clean_cycle = 7,
         clean_age = round((extract(epoch from h.started_at - (select max(cleaned_at) from clean_log c
                     where c.equipment_id = h.equipment_id and c.cleaned_at <= h.started_at)) / 86400)::numeric, 1)
  where h.started_at is not null;
  -- 경향 심기: 청소 후 4일이 지난 회차에서, 이미 폐기된 스크래치 셀 일부의 불량 이름을 이물로
  update inspection i set defect_code = 'DOT'
  from cell c join heat_run h on h.heat_run_id = c.heat_run_id
  where i.cell_id = c.cell_id and i.process = '외관검사' and i.result = '불량' and i.defect_code = 'SCR' and c.status = '폐기'
    and h.clean_age > 4 and (abs(hashtext(i.cell_id)) % 100) < least(80, (h.clean_age - 4) * 16);
end $$;

-- 하루 필름 불량 (포장검사가 끝난 날 기준 · LOT 단위로 모아 날짜로)
create or replace view v_film_daily with (security_invoker = true) as
select p.day, sum(p.in_qty)::int as cells, coalesce(sum(f.n), 0)::int as film
from (select lot_id, max(ended_at)::date as day, max(in_qty) as in_qty from process_history
      where process = '포장검사' and ended_at is not null and lot_id not like 'R-%' group by lot_id) p
left join (select c.lot_id, count(distinct c.cell_id) n from inspection i join cell c on c.cell_id = i.cell_id
           where i.process = '포장검사' and i.result = '불량' and i.defect_code in ('FBB','FLF','FWR','FLM') group by c.lot_id) f using (lot_id)
group by p.day;

-- 필름포장실 온습도: 그날 필름 불량률을 따라가게 만든 가상 값 (하루 8번)
do $$
begin
  if exists (select 1 from env_reading) then return; end if;
  insert into env_reading(room, read_at, temp_c, humidity)
  with d as (
    select day, cells::numeric as n, film::numeric as f from v_film_daily
  ), z as (select day, (f / n - avg(f / n) over ()) / nullif(stddev(f / n) over (), 0) as z from d where n > 0)
  select '필름포장실', g, round((22.5 + 0.8 * sin(extract(hour from g) / 24 * 6.283) + random() * 0.6)::numeric, 1),
         round(greatest(32, least(72, 50 + 4.5 * coalesce(z.z, 0) + (abs(hashtext('h' || g::date::text)) % 100 - 50) / 7.0
                + 2.5 * sin(extract(hour from g) / 24 * 6.283) + (random() - 0.5) * 5))::numeric, 1)
  from generate_series((select min(run_date) from heat_run)::timestamptz, now(), interval '3 hours') g left join z on z.day = g::date
  on conflict do nothing;
end $$;

-- 5. 분석 뷰 ------------------------------------------------------------------
-- 회차별 이물 (외관검사가 끝난 회차)
create or replace view v_heat_run_dot with (security_invoker = true) as
select h.heat_run_id, h.equipment_id, h.run_date, h.seq, h.lot_id, h.started_at, h.clean_age, h.clean_cycle, h.clean_delay_id,
       h.clean_age > h.clean_cycle as late, a.cells,
       coalesce(d.n, 0)::int as dots, round(100.0 * coalesce(d.n, 0) / nullif(a.cells, 0), 3) as dot_pct
from heat_run h
join agg_heat_run a on a.heat_run_id = h.heat_run_id
left join (select c.heat_run_id, count(distinct c.cell_id) n from inspection i join cell c on c.cell_id = i.cell_id
           where i.process = '외관검사' and i.result = '불량' and i.defect_code = 'DOT' group by 1) d on d.heat_run_id = h.heat_run_id
where h.clean_age is not null and exists (select 1 from process_history p where p.lot_id = h.lot_id and p.process = '외관검사' and p.ended_at is not null);

create or replace view v_dot_by_clean_age with (security_invoker = true) as
select equipment_id, least(floor(clean_age), 10)::int as day_no, count(*)::int as runs, sum(cells)::int as cells, sum(dots)::int as dots,
       round(100.0 * sum(dots) / nullif(sum(cells), 0), 2) as dot_pct
from v_heat_run_dot group by 1, 2;

-- 주기별 하루 손실 = (청소 1회 손실 + 그 주기 동안 더 버린 이물 셀) ÷ 주기. 가장 작은 주기가 권장
--   기준 이물률 = 청소 후 0~2일째 평균. p_clean_loss = 청소 1회에 잃는 셀 (현장에서 정하는 값)
create or replace function fn_clean_recommend(p_equipment text default null, p_clean_loss numeric default 15)
returns table(cycle_days int, extra_dots numeric, loss_per_day numeric, best boolean) language sql stable as $$
  with r as (select * from v_heat_run_dot where p_equipment is null or equipment_id = p_equipment),
  base as (select sum(dots)::numeric / nullif(sum(cells), 0) as b from r where clean_age < 3),
  day as (select g as d, (select sum(dots)::numeric / nullif(sum(cells), 0) from r where floor(least(clean_age, 10)) = g) as rate,
                 (select count(*) from r where floor(least(clean_age, 10)) = g) as runs from generate_series(0, 10) g),
  per as (select sum(cells)::numeric / nullif(count(distinct (equipment_id, run_date)), 0) as cells_day from r),
  ex as (select d, greatest(0, coalesce(rate, 0) - (select b from base)) * (select cells_day from per) as e from day),
  c as (select t as cyc, (select sum(e) from ex where d < t) as x from generate_series(2, 11) t
        where (select runs from day where d = t - 1) >= 3)
  select cyc, round(x, 1), round((p_clean_loss + x) / cyc, 2), (p_clean_loss + x) / cyc = min((p_clean_loss + x) / cyc) over () from c order by 1
$$;

create or replace view v_env_daily with (security_invoker = true) as
select e.day, e.humidity, e.temp_c, f.cells, f.film, round(100.0 * f.film / nullif(f.cells, 0), 2) as film_pct
from (select read_at::date as day, round(avg(humidity), 1) as humidity, round(avg(temp_c), 1) as temp_c from env_reading where room = '필름포장실' group by 1) e
left join v_film_daily f on f.day = e.day;

-- 6. 가상 공장 ----------------------------------------------------------------
-- 이물 배수: 청소 후 4일부터 하루에 40%씩 (최대 4배) / 필름 배수: 습도 55% 위로 5%p 마다 +40%
create or replace function fn_sim_dot_factor(p_lot text) returns numeric language sql stable as $$
  select least(4, 1 + 0.4 * greatest(0, coalesce((select clean_age from heat_run where lot_id = p_lot order by started_at desc limit 1), 0) - 4))
$$;
create or replace function fn_sim_film_factor() returns numeric language sql stable as $$
  select least(3, 1 + 0.08 * greatest(0, coalesce((select humidity from env_reading where room = '필름포장실' order by read_at desc limit 1), 50) - 55))
$$;

create or replace function fn_sim_clean() returns int language plpgsql as $$
declare s record; n int := 0; v_t timestamptz;
begin
  -- 온습도: 3시간마다 (앞 값에서 조금씩 움직임)
  select max(read_at) into v_t from env_reading where room = '필름포장실';
  if v_t is null or v_t <= now() - interval '3 hours' then
    insert into env_reading(room, read_at, temp_c, humidity)
    select '필름포장실', date_trunc('hour', now()), round((22.5 + random())::numeric, 1),
           round(greatest(32, least(72, 0.85 * coalesce((select humidity from env_reading where room = '필름포장실' order by read_at desc limit 1), 50)
                 + 0.15 * 50 + (random() - 0.5) * 9))::numeric, 1)
    on conflict do nothing;
  end if;
  for s in select * from v_clean_status where overdue or state = '하루 안에 청소' loop
    begin
      if exists (select 1 from heat_run where equipment_id = s.equipment_id and ended_at is null) then continue; end if;
      if s.state = '투입 막힘' and s.delay_count < 1 and abs(hashtext(s.equipment_id || s.last_cleaned::text)) % 3 = 0 then
        perform fn_clean_delay(s.equipment_id, 'W-201', 'W-401', '납기 임박 LOT 우선 투입');           -- 세 번에 한 번은 미룬다
      elsif s.overdue and s.delay_until is null then
        perform fn_clean_done(s.equipment_id, 'W-201', '가상 공장');
      end if;
      n := n + 1;
    exception when others then raise warning '가상 청소 실패 %: %', s.equipment_id, sqlerrm; end;
  end loop;
  return n;
end $$;

do $$
declare src text;
begin
  src := pg_get_functiondef('fn_sim_tick()'::regprocedure);
  if position('fn_sim_clean()' in src) = 0 then                       -- 투입보다 먼저 청소 판단
    src := replace(src, '  for sl in select x.* from sim_slot x join lot l', E'  perform fn_sim_clean();\n  for sl in select x.* from sim_slot x join lot l');
    if position('fn_sim_clean()' in src) = 0 then raise exception 'fn_sim_tick 패치 실패'; end if;
    execute src;
  end if;
  src := pg_get_functiondef('fn_sim_advance(date,integer,text,text,timestamptz)'::regprocedure);
  if position('fn_sim_dot_factor' in src) = 0 then
    src := replace(src, 'c := greatest(v_vis - a - b, 0);', 'c := round(greatest(v_vis - a - b, 0) * fn_sim_dot_factor(p_lot))::int;');
    src := regexp_replace(src, '\* 0\.006\s+\* \(0\.5', '* 0.006 * fn_sim_film_factor() * (0.5');
    if position('fn_sim_dot_factor' in src) = 0 or position('fn_sim_film_factor' in src) = 0 then raise exception 'fn_sim_advance 패치 실패'; end if;
    execute src;
  end if;
end $$;

do $$
declare t text;
begin
  foreach t in array array['clean_plan','clean_plan_log','clean_log','clean_delay','env_reading'] loop
    execute format('grant select on public.%I to anon', t);
    execute format('alter table public.%I enable row level security', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'dashboard_read') then
      execute format('create policy dashboard_read on public.%I for select to anon using (true)', t);
    end if;
  end loop;
end $$;
grant select on v_clean_status, v_film_daily, v_heat_run_dot, v_dot_by_clean_age, v_env_daily to anon;
