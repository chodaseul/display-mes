-- =====================================================================
-- Display MES · 001 공통 기반 (common)
-- 기준: docs/PROJECT_PLAN.md 7장(데이터), 8장(알람 정책)
-- 수치·이름은 전부 가상
-- Supabase SQL Editor에 통째로 붙여넣고 Run 하면 된다 (다시 돌려도 안전)
-- =====================================================================

-- ---------------------------------------------------------------
-- 1. 고객사 · 모델 · 모델별 허용 설비
-- ---------------------------------------------------------------
create table if not exists customer (
  customer_id    text primary key,                 -- 'CUST-A'
  name           text not null,                    -- '고객사 A'
  qr_rule        text not null,                    -- 실물 셀 QR 발번 규칙 (예: 'A{yyMMdd}{seq:6}')
  created_at     timestamptz not null default now()
);

create table if not exists equipment (
  equipment_id   text primary key,                 -- 'HT-01'
  name           text not null,                    -- '열처리 1호기'
  process        text not null check (process in
                 ('원장 입고','가공','열처리','외관검사','필름포장','포장검사','포장·출하','세정')),
  status         text not null default '가동' check (status in ('가동','주의','정지')),
  std_cells_per_hour integer,                      -- 정지 손실 계산용 시간당 기준 생산량 (가상)
  updated_at     timestamptz not null default now()
);

create table if not exists model (
  model_id       text primary key,                 -- 'DP-A100'
  customer_id    text not null references customer(customer_id),
  description    text,
  created_at     timestamptz not null default now()
);

create table if not exists model_equipment (       -- 모델별 허용 설비 (열처리 인터락 근거)
  model_id       text not null references model(model_id),
  equipment_id   text not null references equipment(equipment_id),
  primary key (model_id, equipment_id)
);

-- ---------------------------------------------------------------
-- 2. 불량 코드 · 작업자
-- ---------------------------------------------------------------
create table if not exists defect_code (
  defect_code    text primary key,                 -- 'BRK', 'SCR' ...
  name           text not null,                    -- '파손', '스크래치'
  process        text,                             -- 주로 발견되는 공정
  severity       text not null default '중' check (severity in ('상','중','하'))
);

create table if not exists worker (
  worker_id      text primary key,                 -- 'W-001'
  name           text not null,
  role           text not null check (role in ('작업자','정비','반장','관리자','품질')),
  telegram_chat_id text,                           -- 실제 값은 .env/대시보드에서만. 시드에는 넣지 않음
  active         boolean not null default true
);

-- ---------------------------------------------------------------
-- 3. 설비 상태 이력 (상태가 바뀐 순간만)
-- ---------------------------------------------------------------
create table if not exists equipment_event (
  event_id       bigint generated always as identity primary key,
  equipment_id   text not null references equipment(equipment_id),
  from_status    text,
  to_status      text not null check (to_status in ('가동','주의','정지')),
  reason         text,
  occurred_at    timestamptz not null default now()
);
create index if not exists ix_equipment_event_eq_time on equipment_event(equipment_id, occurred_at desc);

-- ---------------------------------------------------------------
-- 4. 캐리어(지그) — MES 코어와 지그 관리가 같이 씀
-- ---------------------------------------------------------------
create table if not exists carrier (
  carrier_id     text primary key,                 -- 'J-01'
  rows_n         integer not null default 10,      -- 행 = 원장
  cols_n         integer not null default 10,      -- 열 = 원장 안 위치
  use_count      integer not null default 0,
  last_cleaned_at timestamptz,
  status         text not null default '사용 가능' check (status in
                 ('사용 중','세척 대기','검사 대기','사용 가능','사용 금지')),
                 -- 한 바퀴: 사용 중 → (필름포장 후 빈 지그) 세척 대기 → 검사 대기 → 사용 가능 / 사용 금지
  updated_at     timestamptz not null default now()
);

-- ---------------------------------------------------------------
-- 5. 당직표
-- ---------------------------------------------------------------
create table if not exists duty_roster (
  duty_date      date not null,
  shift          text not null check (shift in ('주간','야간')),
  call_level     smallint not null check (call_level in (1,2,3)),   -- 1차 정비 · 2차 반장 · 3차 관리자
  worker_id      text not null references worker(worker_id),
  primary key (duty_date, shift, call_level)
);

-- ---------------------------------------------------------------
-- 6. 알람 + 호출 단계(에스컬레이션)
-- ---------------------------------------------------------------
create table if not exists alarm (
  alarm_id       bigint generated always as identity primary key,
  grade          text not null check (grade in ('상','중','하')),
  source_module  text not null check (source_module in ('MES 코어','설비 보전','지그 관리','품질·출하','공통')),
  equipment_id   text references equipment(equipment_id),
  carrier_id     text references carrier(carrier_id),
  lot_id         text,                             -- 002_mes_core에서 FK 연결
  message        text not null,
  status         text not null default '발생' check (status in ('발생','조치 중','해제')),
  call_level     smallint not null default 0,      -- 현재 호출 단계 (0 = 호출 전)
  occurred_at    timestamptz not null default now(),
  acked_at       timestamptz,
  acked_by       text references worker(worker_id),
  cleared_at     timestamptz,
  re_alarm_count integer not null default 0
);
create index if not exists ix_alarm_open on alarm(status, grade, occurred_at desc);

create table if not exists alarm_call (            -- 단계별 발송·응답 기록 ("누가 언제 안 받았는지")
  alarm_id       bigint not null references alarm(alarm_id) on delete cascade,
  call_level     smallint not null check (call_level in (1,2,3)),
  worker_id      text not null references worker(worker_id),
  sent_at        timestamptz not null default now(),
  responded_at   timestamptz,
  primary key (alarm_id, call_level)
);

-- 응답 시간 보기 (분석 화면용)
create or replace view v_alarm_response as
select a.alarm_id, a.grade, a.equipment_id, a.occurred_at,
       case when extract(hour from a.occurred_at at time zone 'Asia/Seoul') between 8 and 19
            then '주간' else '야간' end as shift,
       a.acked_at,
       extract(epoch from (a.acked_at - a.occurred_at)) / 60.0 as ack_minutes,
       a.call_level as reached_level
from alarm a;

-- =====================================================================
-- 시드 데이터 (가상)
-- =====================================================================
insert into customer values
  ('CUST-A','고객사 A','A{yyMMdd}{seq:6}', default),
  ('CUST-B','고객사 B','B-{seq:8}',        default)
on conflict do nothing;

insert into equipment (equipment_id, name, process, std_cells_per_hour) values
  ('RCV-01','원장 입고대',  '원장 입고', null),
  ('CUT-01','가공기 1호기', '가공',      600),
  ('HT-01', '열처리 1호기', '열처리',    250),
  ('HT-02', '열처리 2호기', '열처리',    250),
  ('HT-03', '열처리 3호기', '열처리',    250),
  ('VI-01', '외관검사기',   '외관검사',  600),
  ('FP-01', '필름포장기',   '필름포장',  600),
  ('PI-01', '포장검사기',   '포장검사',  600),
  ('PK-01', '포장·출하대',  '포장·출하', null),
  ('CL-01', '세정기',       '세정',      300)
on conflict do nothing;

insert into model values
  ('DP-A100','CUST-A','고객사 A 표준 모델', default),
  ('DP-B200','CUST-B','고객사 B 표준 모델', default)
on conflict do nothing;

insert into model_equipment values
  ('DP-A100','HT-01'), ('DP-A100','HT-02'),
  ('DP-B200','HT-03')
on conflict do nothing;

insert into defect_code values
  ('BRK','파손',     '열처리',   '상'),
  ('SCR','스크래치', '외관검사', '중'),
  ('DOT','이물',     '외관검사', '중'),
  ('FLM','필름 불량','포장검사', '하')
on conflict do nothing;

insert into worker (worker_id, name, role) values
  ('W-101','[정비] 김도윤 프로','정비'), ('W-102','[정비] 이준호 프로','정비'),
  ('W-201','[반장] 박지훈 프로','반장'), ('W-202','[반장] 최민재 프로','반장'),
  ('W-301','[관리자] 정하늘 프로','관리자'),
  ('W-001','[작업자] 한서연 프로','작업자'), ('W-002','[작업자] 오세린 프로','작업자')
on conflict do nothing;

-- 지그 20개 (LOT 1개 = 지그 5개, 열처리기 3대 + 예비)
insert into carrier (carrier_id)
select 'J-' || lpad(g::text, 2, '0') from generate_series(1, 20) g
on conflict do nothing;

-- 오늘 당직
insert into duty_roster values
  (current_date,'주간',1,'W-101'), (current_date,'주간',2,'W-201'), (current_date,'주간',3,'W-301'),
  (current_date,'야간',1,'W-102'), (current_date,'야간',2,'W-202'), (current_date,'야간',3,'W-301')
on conflict do nothing;
