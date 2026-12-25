-- =====================================================================
-- Display MES · 007 텔레그램 알람 · 에스컬레이션
-- 선행: 001 ~ 006
-- 다시 돌려도 안전
--
--   상 알람 발생 ─▶ 1차 당직 폰 (확인 버튼)
--        N분 무응답 ─▶ 2차 ─▶ 3차         (N = app_config.escalate_min, 기본 10)
--   [✅ 확인] 버튼 ─▶ alarm.acked_at · alarm_call.responded_at 기록 → 응답 시간 분석에 쓰임
--
--   Supabase 안에서 전부 돈다: pg_net(텔레그램 API 호출) + pg_cron(15초마다 에스컬레이션 · 버튼 확인)
--   토큰 · chat_id 는 이 파일에 넣지 않는다 → SQL Editor에서 app_config 에 따로 넣는다 (맨 아래 안내)
--   시연용: 1·2·3차 모두 같은 폰(내 텔레그램)으로 가고, 메시지에 "누구 차례인지" 표시
-- =====================================================================

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- ---------------------------------------------------------------
-- 1. 설정 (비밀 값) — 관제 화면(anon)은 못 읽는다
-- ---------------------------------------------------------------
create table if not exists app_config (
  key   text primary key,
  value text not null
);
alter table app_config enable row level security;          -- 정책 없음 = anon 접근 불가
revoke all on app_config from anon;

create or replace function fn_cfg(p_key text) returns text language sql stable as $$
  select value from app_config where key = p_key
$$;

create table if not exists telegram_log (
  id          bigint generated always as identity primary key,
  kind        text not null,                 -- send · poll · answer
  alarm_id    bigint,
  call_level  smallint,
  request_id  bigint,                        -- pg_net 요청 번호
  processed   boolean not null default false,
  created_at  timestamptz not null default now()
);

-- ---------------------------------------------------------------
-- 2. 당직자 찾기 · 메시지 보내기
-- ---------------------------------------------------------------
create or replace function fn_shift_now() returns text language sql stable as $$
  select case when extract(hour from now() at time zone 'Asia/Seoul') between 8 and 19 then '주간' else '야간' end
$$;

-- 오늘 당직표가 없으면 가장 최근 당직표를 쓴다
create or replace function fn_duty_worker(p_level int) returns text language sql stable as $$
  select worker_id from duty_roster
  where shift = fn_shift_now() and call_level = p_level
  order by (duty_date = current_date) desc, duty_date desc
  limit 1
$$;

create or replace function fn_tg_api(p_method text, p_body jsonb) returns bigint language plpgsql as $$
declare v_token text := fn_cfg('telegram_token');
begin
  if v_token is null then return null; end if;              -- 설정 전이면 조용히 건너뜀
  return net.http_post(
    url     := 'https://api.telegram.org/bot' || v_token || '/' || p_method,
    body    := p_body,
    headers := '{"Content-Type": "application/json"}'::jsonb);
end $$;

create or replace function fn_tg_send(p_text text, p_markup jsonb default null) returns bigint language plpgsql as $$
declare v_chat text := fn_cfg('telegram_chat_id');
begin
  if v_chat is null then return null; end if;
  return fn_tg_api('sendMessage', jsonb_strip_nulls(jsonb_build_object(
    'chat_id', v_chat, 'text', p_text, 'reply_markup', p_markup)));
end $$;

-- ---------------------------------------------------------------
-- 3. 호출 (1차 · 2차 · 3차)
-- ---------------------------------------------------------------
create or replace function fn_alarm_call(p_alarm bigint, p_level int) returns text language plpgsql as $$
declare
  a alarm%rowtype; v_worker text; v_name text; v_role text; v_req bigint; v_text text; v_prev timestamptz;
begin
  select * into a from alarm where alarm_id = p_alarm for update;      -- 같은 알람을 동시에 호출하지 않도록 잠금
  if a.alarm_id is null or a.acked_at is not null then return '호출 안 함'; end if;
  if exists (select 1 from alarm_call where alarm_id = p_alarm and call_level = p_level) then
    return p_level || '차는 이미 호출됨';                           -- 같은 단계 중복 발송 방지
  end if;
  v_worker := fn_duty_worker(p_level);
  if v_worker is null then return '당직자 없음'; end if;
  select name, role into v_name, v_role from worker where worker_id = v_worker;
  select max(sent_at) into v_prev from alarm_call where alarm_id = p_alarm;

  insert into alarm_call(alarm_id, call_level, worker_id) values (p_alarm, p_level, v_worker)
  on conflict (alarm_id, call_level) do nothing;
  update alarm set call_level = p_level where alarm_id = p_alarm;

  v_text := '🚨 [' || a.grade || ' 알람 · ' || p_level || '차 호출]' || E'\n'
         || a.message || E'\n\n'
         || '설비: ' || coalesce(a.equipment_id, '-') || E'\n'
         || '발생: ' || to_char(a.occurred_at at time zone 'Asia/Seoul', 'MM-DD HH24:MI') || E'\n'
         || '담당: ' || v_name || ' · ' || p_level || '차 당직'
         || case when p_level > 1 then E'\n⚠️ ' || (p_level - 1) || '차 당직 무응답 '
                 || round(extract(epoch from now() - v_prev) / 60.0)::int || '분 → 자동 상향' else '' end;
  v_req := fn_tg_send(v_text, jsonb_build_object('inline_keyboard',
             jsonb_build_array(jsonb_build_array(jsonb_build_object('text', '✅ 확인 (ACK)', 'callback_data', 'ack:' || p_alarm)))));
  insert into telegram_log(kind, alarm_id, call_level, request_id) values ('send', p_alarm, p_level, v_req);
  return p_level || '차 호출 · ' || v_name || case when v_req is null then ' (텔레그램 설정 전)' else '' end;
end $$;

-- 상 알람이 새로 생기면 바로 1차 호출
create or replace function trg_alarm_first_call() returns trigger language plpgsql as $$
begin
  perform fn_alarm_call(new.alarm_id, 1);
  return new;
end $$;
drop trigger if exists alarm_first_call on alarm;
create trigger alarm_first_call after insert on alarm
for each row when (new.grade = '상' and new.status = '발생' and new.acked_at is null)
execute function trg_alarm_first_call();

-- 확인 (텔레그램 버튼 · 화면 버튼 공통)
create or replace function fn_alarm_ack(p_alarm bigint, p_by text default null) returns text language plpgsql as $$
declare a alarm%rowtype; v_by text; v_min numeric;
begin
  select * into a from alarm where alarm_id = p_alarm;
  if a.alarm_id is null then return '알람 없음'; end if;
  if a.acked_at is not null then return '이미 확인됨'; end if;
  v_by := coalesce(p_by, (select worker_id from alarm_call where alarm_id = p_alarm and call_level = a.call_level));
  update alarm set acked_at = now(), acked_by = v_by, status = '조치 중' where alarm_id = p_alarm;
  update alarm_call set responded_at = now() where alarm_id = p_alarm and call_level = a.call_level;
  v_min := round(extract(epoch from now() - a.occurred_at) / 60.0, 1);
  perform fn_tg_send('✅ 알람 #' || p_alarm || ' 확인 · ' || (select name from worker where worker_id = v_by)
                     || ' · 응답 ' || v_min || '분 (' || a.call_level || '차에서 확인)');
  return '확인 · 응답 ' || v_min || '분';
end $$;

-- 조치 완료
create or replace function fn_alarm_clear(p_alarm bigint) returns text language plpgsql as $$
begin
  update alarm set status = '해제', cleared_at = now(), acked_at = coalesce(acked_at, now())
  where alarm_id = p_alarm and status <> '해제';
  if not found then return '이미 해제됨'; end if;
  update equipment set status = '가동', updated_at = now()
  where equipment_id = (select equipment_id from alarm where alarm_id = p_alarm) and status = '정지';
  insert into equipment_event(equipment_id, from_status, to_status, reason)
  select equipment_id, '정지', '가동', '알람 #' || p_alarm || ' 조치 완료' from alarm where alarm_id = p_alarm and equipment_id is not null;
  perform fn_tg_send('🟢 알람 #' || p_alarm || ' 조치 완료 · 설비 재가동');
  return '해제';
end $$;

-- ---------------------------------------------------------------
-- 4. 에스컬레이션 · 버튼 확인 (pg_cron 이 15초마다)
-- ---------------------------------------------------------------
create or replace function fn_escalate() returns integer language plpgsql as $$
declare r record; v_n int := 0; v_min int := coalesce(fn_cfg('escalate_min'), '10')::int;
begin
  for r in
    select a.alarm_id, a.call_level from alarm a
    where a.grade = '상' and a.status = '발생' and a.acked_at is null and a.call_level between 1 and 2
      and (select max(sent_at) from alarm_call c where c.alarm_id = a.alarm_id) < now() - make_interval(mins => v_min)
  loop
    perform fn_alarm_call(r.alarm_id, r.call_level + 1);
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

-- 텔레그램 버튼 누른 것 읽기: 지난번 getUpdates 응답을 처리하고, 새 getUpdates 를 보낸다
create or replace function fn_tg_poll() returns integer language plpgsql as $$
declare
  r record; u jsonb; v_n int := 0; v_offset bigint := coalesce(fn_cfg('tg_offset'), '0')::bigint; v_data text;
begin
  if fn_cfg('telegram_token') is null then return 0; end if;
  for r in
    select l.id, resp.content::jsonb as body
    from telegram_log l join net._http_response resp on resp.id = l.request_id
    where l.kind = 'poll' and not l.processed and resp.status_code = 200
    order by l.id
  loop
    for u in select * from jsonb_array_elements(coalesce(r.body -> 'result', '[]'::jsonb)) loop
      v_offset := greatest(v_offset, (u ->> 'update_id')::bigint + 1);
      v_data := u -> 'callback_query' ->> 'data';
      if v_data like 'ack:%' then
        perform fn_alarm_ack(substr(v_data, 5)::bigint);
        perform fn_tg_api('answerCallbackQuery', jsonb_build_object(
          'callback_query_id', u -> 'callback_query' ->> 'id', 'text', '확인 처리됐습니다'));
        v_n := v_n + 1;
      end if;
    end loop;
    update telegram_log set processed = true where id = r.id;
  end loop;
  insert into app_config values ('tg_offset', v_offset::text) on conflict (key) do update set value = excluded.value;
  -- 오래된 미처리 poll 정리 (응답이 안 온 것)
  update telegram_log set processed = true where kind = 'poll' and not processed and created_at < now() - interval '5 minutes';

  insert into telegram_log(kind, request_id)
  values ('poll', net.http_get(
    url    := 'https://api.telegram.org/bot' || fn_cfg('telegram_token') || '/getUpdates',
    params := jsonb_build_object('offset', v_offset::text, 'timeout', '0', 'allowed_updates', '["callback_query"]')));
  return v_n;
end $$;

-- 예약 작업 (이름이 같으면 덮어쓴다)
select cron.schedule('display-mes-alarm', '15 seconds', $$select fn_escalate(); select fn_tg_poll();$$);

-- ---------------------------------------------------------------
-- 5. 시연: 설비 정지 → 상 알람 (화면의 '알람 테스트' 버튼이 부른다)
-- ---------------------------------------------------------------
create or replace function fn_alarm_test(p_equipment text default 'HT-02', p_msg text default '히터 온도 이탈 · 설비 정지')
returns bigint language plpgsql as $$
declare v_id bigint;
begin
  update equipment set status = '정지', updated_at = now() where equipment_id = p_equipment;
  insert into equipment_event(equipment_id, from_status, to_status, reason) values (p_equipment, '가동', '정지', p_msg);
  insert into alarm(grade, source_module, equipment_id, message)
  values ('상', '설비 보전', p_equipment, p_equipment || ' ' || p_msg) returning alarm_id into v_id;
  return v_id;                                               -- 트리거가 1차 호출을 보낸다
end $$;

-- 관제 화면 읽기 (알람 호출 기록)
grant select on telegram_log to anon;
alter table telegram_log enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'telegram_log' and policyname = 'dashboard_read') then
    create policy dashboard_read on telegram_log for select to anon using (true);
  end if;
end $$;

-- ---------------------------------------------------------------
-- 6. 설정 넣기 — 이 부분은 파일에 저장하지 말고 SQL Editor에서 직접 실행
-- ---------------------------------------------------------------
-- insert into app_config values
--   ('telegram_token',   '봇 토큰'),
--   ('telegram_chat_id', '내 chat_id'),
--   ('escalate_min',     '10')          -- 시연할 땐 '1' 로 줄이면 1분마다 상향
-- on conflict (key) do update set value = excluded.value;
