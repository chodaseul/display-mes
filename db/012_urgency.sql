-- =====================================================================
-- Display MES · 012 · 고장 코멘트 긴급도 (감성분석 · 글자 단위 LSTM)
--   긴급도는 Streamlit 화면에서 LSTM 모델(streamlit/urgency.py)로 계산해서 함께 저장한다.
--   0.7 이상 = 긴급 · 0.4 이상 = 주의 · 그 아래 = 보통
-- 다시 실행해도 안전하다.
-- =====================================================================

alter table fault_report add column if not exists urgency numeric(4,3);

create or replace function fn_urgency_label(p numeric) returns text language sql immutable as $$
  select case when p is null then '-' when p >= 0.7 then '긴급' when p >= 0.4 then '주의' else '보통' end
$$;

-- 긴급도까지 받는 고장 접수 (기존 2개 인자 함수는 그대로 둔다)
create or replace function fn_fault_report(p_equipment text, p_comment text, p_urgency numeric)
returns text language plpgsql as $$
declare v text;
begin
  v := fn_fault_report(p_equipment, p_comment);
  update fault_report set urgency = p_urgency
  where report_id = (select max(report_id) from fault_report where comment = trim(p_comment));
  return v || ' · 긴급도 ' || fn_urgency_label(p_urgency) || ' ' || round(coalesce(p_urgency, 0) * 100) || '%';
end $$;

-- 시연용: 기존 예시의 긴급도 + 급한 문장 3개 (모델로 계산한 값)
update fault_report set urgency = 0.001 where comment = '로봇이 무언정지했어요' and urgency is null;
update fault_report set urgency = 0.099 where comment = '로봇 멈춤 · 재시작해도 안 움직여요' and urgency is null;
update fault_report set urgency = 0.002 where comment = '팝업창 떴어요 · 확인 눌러도 계속 떠요' and urgency is null;
update fault_report set urgency = 0.002 where comment = '데이터가 안 올라가요 (설비 HMI에 안 올라간다고 뜸)' and urgency is null;
update fault_report set urgency = 0.004 where comment = '바코드 스캔이 안 돼요' and urgency is null;
update fault_report set urgency = 0.000 where comment = '히터 온도가 계속 올라가요' and urgency is null;
update fault_report set urgency = 0.001 where comment = '서버 연결이 끊겼다고 나와요' and urgency is null;
update fault_report set urgency = 0.003 where comment = '이상한 소리가 나요' and urgency is null;
do $$
begin
  if not exists (select 1 from fault_report where comment like '또 로봇 멈췄어요!!%') then
    perform fn_fault_report('CUT-01', '또 로봇 멈췄어요!! 벌써 세 번째예요 빨리 와주세요', 1.0);
    perform fn_fault_report('HT-02',  '데이터가 안 올라가요 라인 전체 멈췄어요 급해요', 1.0);
    perform fn_fault_report('HT-01',  '열처리기 알람 울려요 타는 냄새 나요!!', 1.0);
  end if;
end $$;
