/*
 * Display MES · 관제 모니터링
 * Supabase REST(공개 키, 읽기 전용)로 10초마다 읽는다. 무엇이든 누르면 오른쪽 상세 창이 열린다.
 *   ① 오늘 생산 (출하 · 계획 대비 · 재공 · 수율 · Loss · 설비 · 알람)
 *   화면: 종합 / 설비 관제 / 품질 / 환경 · 청소 / 알람 · 보전 (주소 끝 #line 처럼 바로 열 수 있다)
 *   ② 공정 라인 (공정마다 설비 상태 램프 · 진행/대기 LOT · 오늘 처리량, LOT 진행률까지)
 *      + B급 재작업 루프 · 지그 순환 루프
 *   ③ 누적 출하 추세 (오늘 · 어제 · 계획) · 지금 봐야 할 것
 *   ④ 회차별 불량률 · 설비 보전 MTTR · 알람 호출
 */
(() => {
  const cfg = window.DISPLAY_MES_CONFIG || {};
  const BASE = (cfg.supabaseUrl || "").replace(/\/$/, "") + "/rest/v1/";
  const H = { apikey: cfg.supabaseKey, Authorization: "Bearer " + cfg.supabaseKey };
  const REFRESH = Math.max(cfg.refreshMs || 10000, 10000);   // 10초보다 자주 부르지 않는다
  // 공정별 설비 (대수 · 전용 모델 · 표준 시간은 DB 의 v_equipment 에서 읽어 채운다)
  const LINE = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"].map((p) => ({ p, eq: [], min: 60, wide: p === "열처리" }));
  const mshort = (m) => (m ? m.replace("DP-", "") : "공용");
  const mcls = (m) => (m === "DP-A100" ? "ma" : m === "DP-B200" ? "mb" : "mc");
  const dead = (e) => e.active === false && !e.spare;                     // 보유했지만 안 쓰는 설비
  const standby = (e) => e.active === false;                               // 예비 대기 · 투입 준비 중 (아직 LOT 을 못 넣는다)
  const spareOf = (id) => S.spare.find((x) => x.equipment_id === id);
  function setLine(eq) {
    LINE.forEach((L) => {
      const own = eq.filter((e) => e.process === L.p && !dead(e));
      if (!own.length) return;
      L.eq = own.map((e) => e.equipment_id); L.min = own[0].std_min || L.min;
    });
  }
  const dueTxt = (d) => { if (!d) return "-"; const n = Math.round((new Date(d) - new Date(kstDate(0))) / 864e5); return `${d.slice(5)} (${n < 0 ? `${-n}일 지남` : n === 0 ? "오늘" : `D-${n}`})`; };
  const PROCESSES = LINE.map((x) => x.p);
  const JIG = [
    ["사용 중", "var(--s-use)"], ["세척 대기", "var(--s-wash)"], ["세척 중", "var(--s-washing)"],
    ["검사 대기", "var(--s-insp)"], ["사용 가능", "var(--s-ok)"], ["사용 금지", "var(--s-ban)"],
    ["수리 중", "var(--vio)"], ["폐기", "#3A4757"],
  ];
  const JIG_COLOR = Object.fromEntries(JIG);
  const LAMP = { "가동": "ok", "주의": "warn", "정지": "bad" };
  const $ = (id) => document.getElementById(id);
  const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
  const enc = encodeURIComponent;
  const fmt = (n) => (n == null ? "-" : Number(n).toLocaleString("ko-KR"));
  const sum = (a, f) => a.reduce((s, x) => s + (+f(x) || 0), 0);
  const median = (a) => { if (!a.length) return 0; const s = a.slice().sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
  const avg = (a) => (a.length ? a.reduce((x, y) => x + y, 0) / a.length : 0);
  const t = (iso) => {
    if (!iso) return "-";
    return new Date(iso).toLocaleString("ko-KR", { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Asia/Seoul" });
  };
  const hm = (iso) => new Date(iso).toLocaleTimeString("ko-KR", { hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Asia/Seoul" });
  const mins = (a, b) => Math.round(((b ? new Date(b) : new Date()) - new Date(a)) / 6e4);
  const dur = (m) => (m >= 1440 ? `${Math.floor(m / 1440)}일 ${Math.floor((m % 1440) / 60)}시간` : m >= 60 ? `${Math.floor(m / 60)}시간${m % 60 ? ` ${m % 60}분` : ''}` : `${m}분`);
  const kstDate = (offsetDays = 0) => new Date(Date.now() + 9 * 3600e3 + offsetDays * 864e5).toISOString().slice(0, 10);
  const kstStart = (offsetDays = 0) => new Date(kstDate(offsetDays) + "T00:00:00+09:00").toISOString();
  const kstHour = (iso) => { const d = new Date(new Date(iso).getTime() + 9 * 3600e3); return d.getUTCHours() + d.getUTCMinutes() / 60; };
  const nowHour = () => kstHour(new Date().toISOString());
  // 생산일 = 08시 ~ 다음 날 08시
  const prodDay = (off = 0) => new Date(Date.now() + 1 * 3600e3 + off * 864e5).toISOString().slice(0, 10);     // UTC+9 에서 8시간을 뺀 날짜
  const prodStart = (off = 0) => new Date(prodDay(off) + "T08:00:00+09:00").toISOString();
  const prodHour = (iso, off = 0) => (new Date(iso) - new Date(prodStart(off))) / 3600e3;                        // 생산일 시작부터 몇 시간
  const hh = (i) => String((8 + i) % 24).padStart(2, "0");

  async function rest(path) {
    const r = await fetch(BASE + path, { headers: H, signal: AbortSignal.timeout(15000) });
    if (!r.ok) throw new Error(r.status + " " + path.split("?")[0]);
    return r.json();
  }

  let S = null, RAW = null, busy = false, again = false;
  // ---------------------------------------------------------------- 제품 고르기: 종합 · 품질은 그 제품만, 설비 관제는 라인 사양만 거른다 (설비는 두 제품이 같이 쓴다)
  let mdl = ""; try { mdl = sessionStorage.getItem("mdl") || ""; } catch (e) { /* 저장 못 해도 그대로 쓴다 */ }
  const MDL_TABS = ["home", "line", "quality"];
  const scoped = () => mdl && tab !== "line" && MDL_TABS.includes(tab);
  function pick(R) {
    const only = (k) => (R[k] || []).filter((x) => !x.model_id || x.model_id === mdl), own = (id) => { const e = R.eq.find((x) => x.equipment_id === id); return !e || !e.models || e.models === mdl; };
    const lotM = {}; R.queue.forEach((q) => { lotM[q.lot_id] = q.model_id; if (q.box_id) lotM[q.box_id] = q.model_id; });
    const byLot = (k) => (R[k] || []).filter((x) => !lotM[x.lot_id] || lotM[x.lot_id] === mdl);          // 모델 칸이 없는 것은 LOT으로 찾는다
    const keys = ["queue", "done", "doneToday", "doneYday", "bwait", "rlots", "stopl", "makeup", "repack", "plan", "planh", "pland", "late", "erpdiff", "insp", "holds"];
    return { ...R, ...Object.fromEntries(keys.map((k) => [k, only(k)])), ...Object.fromEntries(["delay", "shard", "near", "port", "move", "rejo", "heats"].map((k) => [k, byLot(k)])), eq: R.eq.filter((e) => own(e.equipment_id)) };
  }
  function renderModels() {
    $("models").hidden = !MDL_TABS.includes(tab);
    const all = [...new Set(((RAW && RAW.plan) || []).map((r) => r.model_id).concat(mdl || []))].filter(Boolean).sort();
    $("models").innerHTML = `<small>제품</small><span class="seg">${["", ...all].map((m) => `<button data-m="${m}" class="${m === mdl ? "on" : ""}" aria-pressed="${m === mdl}">${m ? mshort(m) : "전체"}</button>`).join("")}</span>`;
    $("models").querySelectorAll("button").forEach((b) => (b.onclick = () => { mdl = b.dataset.m; try { sessionStorage.setItem("mdl", mdl); } catch (e) { /* 무시 */ } render(); if (busy) again = true; else tick(); }));
  }
  // ---------------------------------------------------------------- 화면(탭): 종합 → 골라서 상세
  const VIEWS = {
    home: { n: "종합", h: "" },
    line: { n: "설비 관제", h: "설비마다 지금 무엇을 하고 있나" },
    quality: { n: "품질", h: "어디서 불량이 나고, 무엇이 묶여 있나" },
    env: { n: "환경 · 청소", h: "열처리 온도, 습도, 청소가 품질에 어떻게 이어지나" },
    alarm: { n: "알람 · 보전", h: "누가 부름을 받았고, 고치는 데 얼마나 걸리나" },
  };
  let tab = VIEWS[location.hash.slice(1)] ? location.hash.slice(1) : "home";
  const SPEC = () => "v_line_spec?select=*&order=model_id,ord";
  const EXTRA = {                                                       // 그 화면을 볼 때만 부르는 조회
    home: { spec: SPEC },
    line: { spec: SPEC, leadt: () => "v_lead_time?select=*&order=model_id", leadp: () => "v_lead_process?select=model_id,process,work_min,wait_min",
      sched: () => "v_job_change?select=id,equipment_id,name,process,from_model,to_model,status,kind,plan_at,done_at,jc_min,shift,crew,late_min,overlap,reason&kind=eq." + enc("계획") + "&plan_at=gte." + enc(new Date(Date.now() - 2 * 864e5).toISOString()) + "&status=neq." + enc("취소") + "&order=plan_at&limit=12" },
    quality: {
      insp: () => "v_defect_kind?select=model_id,defect_code,n&day=gte." + kstDate(-5),
      codes: () => "defect_code?select=defect_code,name",
      rejr: () => "v_reject_robot?select=*&order=equipment_id",
      claimv: () => "v_claim_summary?select=claim_id,received_at,lot_id,customer_id,defect_name,status,suspect_cells,in_house,open_holds&status=neq." + enc("종결") + "&order=received_at.desc&limit=20",
    },
    alarm: {
      robots: () => "v_robot?select=equipment_id,name,picks,pad_missed,missed_7d,dropped_7d,vacuum_7d,per_10k,need_pad,stopped,stop_min_7d&order=equipment_id",
    },
    env: {
      envr: () => "env_reading?select=read_at,temp_c,humidity&order=read_at.desc&limit=24",
      envd: () => "v_env_daily?select=day,humidity,cells,film,film_pct&order=day.desc&limit=14",
      dotage: () => "v_dot_by_clean_age?select=equipment_id,day_no,runs,cells,dots",
      temps: () => "sensor_reading?select=equipment_id,read_at,dev&read_at=gte." + enc(new Date(Date.now() - 24 * 3600e3).toISOString()) + "&order=read_at.desc&limit=1000",
      tstat: () => "v_sensor_status?select=equipment_id,name,read_at,dev,warn_dev,limit_dev,state,lots&order=equipment_id",
      tev: () => "v_sensor_event?select=event_id,name,opened_at,peak_dev,lots,state,next_dept,fixed_by,fix_note,released_by,release_reason&order=event_id.desc&limit=5",
    },
  };
  const extraAt = {};
  const EMPTY = Object.fromEntries(Object.values(EXTRA).flatMap((o) => Object.keys(o)).map((k) => [k, []]));
  let workers = {};

  // 조회 하나가 실패해도 나머지는 그린다: 실패한 것은 S.fail 에 이름을 남기고 빈 값으로 둔다
  const SRC_NAME = { eq: "설비", jigs: "지그", queue: "재공 LOT", heats: "열처리", done: "작업 실적", daily: "일별 실적",
    alarms: "알람", stops: "정지 손실", resp: "알람 응답", calls: "알람 호출", furnace: "회차별 불량률", bwait: "B급 대기",
    rlots: "REWORK LOT", faults: "고장 접수", claims: "클레임", holds: "품질 HOLD", repack: "재포장", safety: "안전", match: "정합성", caught: "정합성", shard: "파편 제거", near: "인접 셀 확인", port: "설비 배출구", move: "AMR 운반", amr: "AMR", pause: "가상 공장", rejo: "자동 배출", rejr: "자동 배출", clean: "청소 주기", spare: "예비 설비", stopl: "멈춘 LOT", makeup: "보충 투입", erpdiff: "ERP 대조", ysplit: "셀 · 포장 수율", entry: "입력 방법", plan: "생산계획", late: "생산 지연", delay: "지연 담당", planh: "시간당 목표", pland: "날짜별 계획",
    insp: "불량 기록", jobc: "잡체인지", sched: "잡체인지 스케줄", recipe: "열처리 조건", duty: "당직", spec: "라인 사양", leadt: "리드타임", leadp: "리드타임", codes: "불량 코드", claimv: "클레임", envr: "온습도", envd: "일별 온습도", dotage: "청소 후 이물", temps: "열처리 온도", tstat: "열처리 온도", tev: "온도 이탈", robots: "로봇이 놓친 셀" };
  async function load() {
    const today = prodStart(0), yday = prodStart(-1);
    const fail = {};
    const Q = {
      eq: "v_equipment?select=equipment_id,name,process,status,models,std_min,kind,active,spare&order=equipment_id",
      jigs: "carrier?select=carrier_id,status,use_count&order=carrier_id",
      queue: "v_work_queue?select=lot_id,model_id,process,work_status,equipment_id,worker_name,started_at,elapsed_min,good_cells,hold_min,qhold,qhold_claims,due_date,queue_no,lot_type,ready_at,film_wait,film_limit,box_id,jig_no,sheet_count",
      heats: "heat_run?select=heat_run_id,equipment_id,seq,lot_id,started_at,temp_set&ended_at=is.null",
      done: "v_work_done?select=lot_id,model_id,process,equipment_id,in_qty,loss_qty,out_qty,ended_at&ended_at=gte." + enc(yday),
      daily: (scoped() ? `v_daily_model?model_id=eq.${mdl}&` : "v_daily_output?") + "select=day,input_cells,shipped,yield_pct,defects,breaks,scrapped,b_grade&day=gte." + kstDate(-8) + "&order=day",
      alarms: "alarm?select=alarm_id,grade,source_module,equipment_id,carrier_id,lot_id,message,status,call_level,occurred_at,acked_at&status=neq." + enc("해제") + "&order=occurred_at.desc",
      stops: "v_stop_loss?select=shift,stop_minutes,lost_cells,run_at&run_at=not.is.null",
      resp: "v_alarm_response?select=shift,ack_minutes&grade=eq." + enc("상") + "&acked_at=not.is.null",
      calls: "alarm?select=alarm_id,grade,equipment_id,message,status,call_level,occurred_at,acked_at&call_off=is.false&is_test=is.false&message=not.like." + enc("[시험]*") + "&grade=eq." + enc("상") + "&order=occurred_at.desc&limit=4",
      furnace: (scoped() ? `v_defect_by_furnace_model?model_id=eq.${mdl}&` : "v_defect_by_furnace_seq?") + "select=furnace,seq,cells,defects,defect_pct,refreshed_at&seq=lte.3",
      bwait: "v_bgrade_wait?select=model_id,cells,oldest,ready,to_full,due_at,overdue,age_days&order=model_id",
      rlots: "v_rework_lot?select=lot_id,model_id,status,created_at,cells,scanned,shipped,bgrade_again,scrapped,from_lots,carrier_id,early_by,early_reason&order=created_at.desc&limit=12",
      faults: "fault_report?select=report_id,equipment_id,comment,category,team,urgency,reported_at,status,safety,human,safety_words,alarm_id,acted_at&status=neq." + enc("완료") + "&order=human.desc,safety.desc,reported_at.desc&limit=40",
      claims: "claim?select=claim_id,status,received_at,cause_type&status=neq." + enc("종결"),
      holds: "v_quality_hold?select=hold_id,claim_id,reason,lot_id,model_id,lot_status,kind,cells,held_at&released_at=is.null&order=held_at.desc",
      recipe: "v_furnace_recipe?select=equipment_id,model_id,temp_set",
      duty: "v_duty_now?select=call_level,shift,crew,name&order=call_level",
      jobc: "v_job_change?select=id,equipment_id,name,from_model,to_model,reason,ordered_at,in_lot,took_min,jc_min&status=eq." + enc("교체 대기"),
      spare: "v_spare?select=equipment_id,name,process,state,next_dept,reason,approved_at,pm_at,qa_at,main_id,main_name,main_status,main_stop_at,prep_min",
      stopl: "v_stop_lot?select=process_id,lot_id,model_id,process,equipment_id,equipment_name,stop_at,cells,state,next_dept,reason&order=stop_at",
      makeup: "v_makeup?select=id,order_no,model_id,scrap_lot_id,cells,status,plan_date,due_date,remaining,wip&status=in.(" + enc("계획 대기") + "," + enc("계획됨") + ")&order=id",
      repack: "v_repack?select=repack_id,order_no,model_id,new_qty,reason,requested_at,requested_by,old_n,cells,old_boxes&status=eq." + enc("지시") + "&order=requested_at",
      match: "v_match?select=ord,name,rule,checked,bad,unit,sample,kind&order=ord",
      caught: "v_match_caught?select=wrong_cell,wrong_bin,robot_fail,count_diff,lost,misread",
      shard: "v_shard?select=shard_id,equipment_id,name,lot_id,missed,opened_at,stop_min&cleaned_at=is.null&order=opened_at",
      near: "v_recheck?select=process_id,lot_id,equipment_id,equipment_name,missed_spot,shard_open&result=is.null&order=process_id",
      port: "v_port?select=lot_id,equipment_id,equipment_name,status,wrong_jig,wait_min&done_at=is.null&order=opened_at",
      move: "v_move?select=lot_id,code,amr_no,to_equipment,to_name,wrong_name,status&arrived_at=is.null&issue_at=not.is.null&status=in.(%22잘못 온 곳%22,%22못 읽음%22)&order=issue_at",
      amr: "v_amr?select=*&order=amr_no",
      walk: "v_amr_stop?select=lots,to_process,kind,sec&lots=not.is.null&at=gte." + enc(new Date(Date.now() - 864e5).toISOString()),
      pause: "v_sim_pause?select=until_at&active=is.true",
      rejo: "v_reject?select=lot_id,equipment_id,equipment_name,qr_code,defect_name,bin,status,ordered_at&status=in.(" + enc("실패") + "," + enc("오배출") + ")&order=ordered_at",
      safety: "v_safety_open?select=kind,title,detail,next_dept,at&order=at",
      erpdiff: "v_erp_diff?select=item,model_id,mes_qty,erp_qty,diff,failed_tx,checked_at&order=item",
      ysplit: (scoped() ? `v_yield_model?model_id=eq.${mdl}&` : "v_yield_split?") + "select=day,cell_yield,pack_yield,cell_in,cell_ok,pack_in,pack_ok&day=gte." + kstDate(-8) + "&order=day",
      plan: "v_plan_today?select=process,model_id,plan_lots,plan_cells,target_now,actual&order=model_id",
      late: "v_plan_late?select=lot_id,model_id,process,late_min&late=is.true&lot_id=not.is.null&order=late_min.desc",
      planh: "v_plan_hourly?select=h,process,model_id,target,actual&day=eq." + prodDay(0) + "&order=h",
      pland: "v_plan_day?select=plan_date,model_id,lots,makeup_lots,frozen&plan_date=gte." + prodDay(0) + "&order=plan_date,model_id",
      delay: "v_delay?select=alarm_id,lot_id,process,late_min,step,next_dept,passed_by,acted_by,action&status=neq." + enc("해제"),
      entry: "v_entry_ratio?select=process,entries,hand,hand_pct",
      clean: "v_clean_status?select=equipment_id,name,cycle_days,age_days,state,last_cleaned,delay_by,delay_until,delay_reason&order=equipment_id",
    };
    const at = tab;
    const xk = Object.keys(EXTRA[at] || {}), due = Date.now() - (extraAt[at] || 0) > 60000;      // 상세 화면 집계는 천천히 바뀌므로 1분에 한 번만 (실패하면 바로 다시)
    if (due) xk.forEach((k) => (Q[k] = EXTRA[at][k]()));
    const keys = Object.keys(Q);
    const res = await Promise.all(keys.map((k) => rest(Q[k]).catch((e) => { fail[k] = String(e.message || e); return []; })));
    const D = Object.fromEntries(keys.map((k, i) => [k, res[i]]));
    if (due && xk.length) extraAt[at] = xk.some((k) => fail[k]) ? 0 : Date.now();
    if (keys.every((k) => fail[k])) throw new Error("모든 조회 실패 · " + fail.eq);
    if (!Object.keys(workers).length) {
      try { const w = await rest("worker?select=worker_id,name,role"); workers = Object.fromEntries(w.map((x) => [x.worker_id, x])); } catch (e) { fail.workers = String(e.message || e); }
    }
    const qLots = [...new Set(D.queue.map((q) => q.box_id).filter(Boolean))];
    const lotHeat = qLots.length ? await rest("heat_run?select=lot_id,equipment_id&lot_id=in.(" + qLots.map((x) => `"${x}"`).join(",") + ")").catch(() => []) : [];
    const ids = D.calls.map((a) => a.alarm_id);
    const callRows = ids.length ? await rest("alarm_call?select=alarm_id,call_level,worker_id,sent_at,responded_at&alarm_id=in.(" + ids.join(",") + ")").catch(() => []) : [];
    const t0 = new Date(today).getTime();                     // 시각은 글자가 아니라 시간값으로 비교 (+09:00 / Z 섞임)
    const doneToday = D.done.filter((d) => new Date(d.ended_at).getTime() >= t0);
    const doneYday = D.done.filter((d) => new Date(d.ended_at).getTime() < t0);
    D.recipe.forEach((r) => { const e = D.eq.find((x) => x.equipment_id === r.equipment_id); if (e) { e.models = r.model_id; e.recipe = Math.round(r.temp_set); } });      // 열처리기는 지금 걸린 조건의 모델로 본다
    setLine(D.eq);
    RAW = { ...EMPTY, ...Object.fromEntries(Object.keys(EMPTY).map((k) => [k, (RAW && RAW[k]) || []])), ...D, loaded: { ...((RAW && RAW.loaded) || {}), [at]: true }, lotHeat, doneToday, doneYday, callRows, fail, at: new Date() };
    S = scoped() ? pick(RAW) : RAW;
  }

  // 카드 하나만 "불러오기 실패"
  const failed = (...ks) => ks.filter((k) => S.fail[k]);
  const failBox = (ks) => `<div class="loadfail">⚠ 불러오기 실패 · ${ks.map((k) => SRC_NAME[k] || k).join(" · ")}<small>${esc(S.fail[ks[0]] || "")} · 다음 갱신 때 다시 시도</small></div>`;
  function part(elId, deps, fn) {
    const f = failed(...deps);
    if (f.length) { const el = $(elId); if (el) el.innerHTML = failBox(f); return; }
    try { fn(); } catch (e) { console.warn("[Display MES] " + elId, e); const el = $(elId); if (el) el.innerHTML = `<div class="loadfail">⚠ 그리기 실패<small>${esc(e.message)}</small></div>`; }
  }

  function render() {
    renderModels();
    if (!RAW) return;
    S = scoped() ? pick(RAW) : RAW;
    $("viewHint").textContent = VIEWS[tab].h + (tab === "line" && mdl ? ` · 라인 사양은 ${mshort(mdl)}만, 공정 라인은 두 제품 모두` : "");
    part("shift", [], renderShift);
    part("tabs", [], renderTabs);
    part("exceptions", [], renderExceptions);
    if (tab !== "home") part("strip", [], renderStrip);
    const extra = EXTRA[tab];
    if (extra && !(S.loaded || {})[tab]) return;                         // 이 화면 데이터가 아직 안 왔다 (곧 온다)
    if (tab === "home") {
      if (S.fail.done) $("trendNote").innerHTML = "";
      part("kpis", [], renderKpis); part("match", ["match", "caught"], renderMatch); part("flow", ["eq", "queue"], renderFlow); part("plan", ["plan", "planh", "late"], renderPlan); part("trend", ["done", "planh"], renderTrend); part("daily", ["daily"], renderDaily);
    } else if (tab === "line") {
      part("spec", ["spec"], renderSpec); part("sched", ["sched"], renderSched); part("line", ["eq", "queue"], renderLine); part("loops", [], renderLoops);
    } else if (tab === "quality") {
      part("quality", ["furnace"], renderQuality); part("defects", ["insp"], renderDefects); part("yield", ["ysplit"], renderYield);
      part("claims", ["claimv"], renderClaims); part("rejr", ["rejr"], renderReject); part("loopsB", [], renderLoopB);
    } else if (tab === "env") {
      part("temps", ["temps", "tstat"], renderTemps); part("tev", ["tev"], renderTempEvents); part("gauge", ["envr"], renderGauge); part("humid", ["envr"], renderHumid); part("cleans", ["clean"], renderCleans);
      part("dotage", ["dotage"], renderDotAge); part("film", ["envd"], renderFilm);
    } else if (tab === "alarm") {
      part("alarms", ["alarms"], renderAlarms); part("robots", ["robots"], renderRobots); part("faults", ["faults"], renderFaults); part("mttr", ["stops", "resp"], renderMttr); part("calls", ["calls"], renderCalls);
    }
  }

  function go(v, push = true) {
    if (!VIEWS[v]) v = "home";
    tab = v;
    if (push && location.hash.slice(1) !== v) history.pushState(null, "", v === "home" ? location.pathname + location.search : "#" + v);
    document.body.dataset.tab = v;
    document.querySelectorAll("[data-v]").forEach((el) => { if (el.tagName === "SECTION") el.hidden = !el.dataset.v.split(" ").includes(v); });
    $("viewTitle").textContent = VIEWS[v].n; $("viewHint").textContent = VIEWS[v].h;
    window.scrollTo(0, 0);
    renderTabs(); render();
    const on = $("tabs").querySelector(".on"); if (on) $("tabs").scrollTo({ left: on.offsetLeft - 60 });       // 폰: 고른 탭이 보이게
    if (v === "line") setView(view);
    if (EXTRA[v]) { if (busy) again = true; else tick(); }                // 그 화면 데이터를 바로 부른다
  }
  // 탭 옆 숫자 = 그 화면에서 지금 봐야 할 것
  const AREA = { "청소": "env", "품질": "quality", "품질 HOLD": "quality", "자동 배출": "quality", "B급": "quality", "B급 3일 경과": "quality", "설비 정지": "line", "파편 정지": "line", "인접 셀 확인": "quality", "배출구": "line", "투입구": "line", "시간 초과": "line", "예비기": "line", "멈춘 LOT": "line", "생산 지연": "line", "대기 초과": "line", "재세정": "line", "HOLD": "line",
    "지그 부족": "line", "지그 병목": "line", "노후 지그": "line" };
  const areaOf = (x) => AREA[x.tag] || (/알람|접수/.test(x.tag) ? "alarm" : "home");
  function renderTabs() {
    const ex = S ? exceptionsList() : [];
    const keep = $("tabs").scrollLeft;
    $("tabs").innerHTML = Object.entries(VIEWS).map(([k, v]) => {
      const mine = ex.filter((x) => areaOf(x) === k), hi = mine.some((x) => x.g === "상");
      return `<a href="${k === "home" ? "./" : "#" + k}" data-k="${k}" ${k === tab ? 'class="on" aria-current="page"' : ""}>${v.n}${k !== "home" && mine.length ? `<i class="${hi ? "hi" : ""}">${mine.length}</i>` : ""}</a>`;
    }).join("");
    $("tabs").scrollLeft = keep;
    $("tabs").querySelectorAll("a").forEach((a) => (a.onclick = (ev) => { if (ev.ctrlKey || ev.metaKey) return; ev.preventDefault(); go(a.dataset.k); }));
  }
  window.addEventListener("popstate", () => go(location.hash.slice(1) || "home", false));

  // ---------------------------------------------------------------- 작은 차트 (막대 · 선) + 말풍선
  const tipOf = (h) => `data-tip="${esc(h)}"`;
  document.addEventListener("pointermove", (ev) => {
    const el = ev.target.closest && ev.target.closest("[data-tip]"), tp = $("ctip");
    if (!el) { tp.style.display = "none"; return; }
    tp.textContent = el.dataset.tip; tp.style.display = "block";
    tp.style.left = Math.min(ev.clientX + 14, innerWidth - tp.offsetWidth - 8) + "px"; tp.style.top = Math.max(8, ev.clientY - tp.offsetHeight - 10) + "px";
  });
  const niceStep = (span, n) => { const r = span / n, p = 10 ** Math.floor(Math.log10(r)); return [1, 2, 2.5, 5, 10].map((k) => k * p).find((k) => k >= r); };
  // rows: [{l, v, tip, hot}] · o: {h, min, ref: {v, l}, f: 값 표시, line}
  function chart(id, rows, o = {}) {
    const el = $(id);
    if (!rows.length) { el.innerHTML = '<div class="empty">아직 자료가 없습니다</div>'; return; }
    const W = Math.max(300, el.clientWidth || 600), H = o.h || 220, P = { l: 54, r: 14, t: 22, b: 26 }, f = o.f || fmt;
    const vs = rows.map((r) => +r.v).concat(o.ref ? [o.ref.v] : []), lo = o.min ?? 0, step = niceStep((Math.max(...vs) - lo) * 1.08 || 1, 4), hi = Math.min(o.max ?? Infinity, lo + step * Math.ceil(((Math.max(...vs) - lo) * 1.04) / step || 1));
    const y = (v) => H - P.b - ((v - lo) / (hi - lo)) * (H - P.t - P.b), bw = (W - P.l - P.r) / rows.length, cx = (i) => P.l + bw * (i + 0.5);
    let g = ""; for (let v = lo; v <= hi + 1e-9; v += step) g += `<line class="ax" x1="${P.l}" x2="${W - P.r}" y1="${y(v)}" y2="${y(v)}"/><text class="tx" x="${P.l - 8}" y="${y(v) + 4}" text-anchor="end">${f(v)}</text>`;
    const every = Math.ceil(rows.length / Math.max(2, Math.floor((W - P.l) / (o.lw || 46))));
    const lab = rows.map((r, i) => (i % every === 0 ? `<text class="tx" x="${cx(i)}" y="${H - 8}" text-anchor="middle">${esc(r.l)}</text>` : "")).join("");
    const ref = o.ref ? `<line class="ref" x1="${P.l}" x2="${W - P.r}" y1="${y(o.ref.v)}" y2="${y(o.ref.v)}"/>${o.ref.l ? `<text class="tx reft" x="${P.l + 4}" y="${y(o.ref.v) - 6}">${esc(o.ref.l)}</text>` : ""}` : "";
    const hit = rows.map((r, i) => `<rect class="hit" x="${P.l + bw * i}" y="${P.t}" width="${bw}" height="${H - P.t - P.b}" ${tipOf(r.tip || `${r.l} · ${f(r.v)}`)}/>`).join("");
    let m;
    if (o.line) {
      const p = rows.map((r, i) => `${i ? "L" : "M"}${cx(i).toFixed(1)},${y(r.v).toFixed(1)}`).join(""), last = rows.length - 1;
      m = `<path class="ln" d="${p}"/>${rows.map((r, i) => (r.hot || i === last || rows.length <= 10 ? `<circle class="pt ${r.hot ? "hot" : ""}" cx="${cx(i)}" cy="${y(r.v)}" r="4"/>` : "")).join("")}
        <text class="val" x="${Math.min(cx(last), W - 24)}" y="${y(rows[last].v) - 10}" text-anchor="middle">${f(rows[last].v)}</text>`;
    } else {
      const w = Math.min(44, bw * 0.62), top = rows.reduce((a, r, i) => (+r.v > +rows[a].v ? i : a), 0);
      m = rows.map((r, i) => { const h = Math.max(0, H - P.b - y(r.v)), q = Math.min(4, h), x = cx(i) - w / 2, b = H - P.b;
        return `<path class="br ${r.hot ? "hot" : ""}" d="M${x},${b}V${b - h + q}Q${x},${b - h} ${x + q},${b - h}H${x + w - q}Q${x + w},${b - h} ${x + w},${b - h + q}V${b}Z"/>`
          + (rows.length <= 8 || i === top || r.show ? `<text class="val" x="${cx(i)}" y="${b - h - 6}" text-anchor="middle">${f(r.v)}</text>` : ""); }).join("");
    }
    el.innerHTML = `<svg viewBox="0 0 ${W} ${H}" width="100%" height="${H}" role="img" aria-label="${esc(rows.map((r) => `${r.l} ${f(r.v)}`).join(", "))}">${g}${lab}${m}${ref}${hit}</svg>`;
  }
  const md = (d) => `${+d.slice(5, 7)}/${+d.slice(8, 10)}`;
  const closedDays = () => S.daily.filter((d) => d.day < kstDate(0)).slice(-7);

  function renderDaily() {
    chart("daily", closedDays().map((d) => ({ l: md(d.day), v: d.shipped, tip: `${md(d.day)} 투입분 · 출하 ${fmt(d.shipped)}셀 · 수율 ${(+d.yield_pct).toFixed(1)}%` })), { h: 250, ref: dayPlan() ? { v: dayPlan() } : null });
  }
  function renderYield() {
    const rows = S.ysplit.filter((d) => d.day < kstDate(0)).slice(-7);
    const one = (id, k, a, b, n) => { const r = rows.filter((d) => d[k] != null); chart(id, r.map((d) => ({ l: md(d.day), v: +d[k], hot: +d[k] < 97.5, tip: `${md(d.day)} · ${n} ${(+d[k]).toFixed(2)}% (${fmt(d[a])} / ${fmt(d[b])}셀)` })),
      { line: true, h: 165, max: 100, min: Math.min(96, Math.floor(Math.min(...r.map((d) => +d[k]), 99))), f: (v) => (+v).toFixed(1) + "%", ref: { v: 97.5, l: "관리 기준 97.5%" } }); };
    one("yield", "cell_yield", "cell_ok", "cell_in", "셀 수율"); one("yield2", "pack_yield", "pack_ok", "pack_in", "포장 수율");
  }
  function renderDefects() {
    const nm = Object.fromEntries(S.codes.map((c) => [c.defect_code, c.name])), n = {};
    S.insp.forEach((x) => (n[x.defect_code] = (n[x.defect_code] || 0) + x.n));
    const rows = Object.entries(n).sort((a, b) => b[1] - a[1]), all = sum(rows, (r) => r[1]), mx = rows.length ? rows[0][1] : 1;
    $("defects").innerHTML = rows.length ? rows.map(([c, v]) => `<div class="row wide" ${tipOf(`${nm[c] || c} · ${fmt(v)}셀 · 전체의 ${Math.round((v / all) * 100)}%`)}><span>${esc(nm[c] || c)}</span><div class="bar"><i style="width:${(v / mx) * 100}%"></i></div><span class="num">${fmt(v)}</span></div>`).join("")
      + `<p>모두 ${fmt(all)}셀 · 가장 많은 것은 <b>${esc(nm[rows[0][0]] || rows[0][0])}</b> ${Math.round((mx / all) * 100)}%</p>` : '<div class="empty">최근 5일 불량 기록이 없습니다</div>';
  }
  function renderClaims() {
    $("claims").innerHTML = S.claimv.length ? `<div class="tw"><table class="t"><tr><th>#</th><th>접수</th><th>불량</th><th>상태</th><th>의심 셀</th><th>사내</th><th>남은 HOLD</th></tr>${S.claimv.map((c) => `<tr class="clk" data-lot="${c.lot_id}"><td>${c.claim_id}</td><td class="nw">${t(c.received_at)}</td><td>${esc(c.defect_name || "-")}</td><td>${c.status}</td><td>${fmt(c.suspect_cells)}</td><td>${fmt(c.in_house)}</td><td style="color:${c.open_holds ? "var(--warn)" : "var(--mut)"}">${c.open_holds || "없음"}</td></tr>`).join("")}</table></div>` : '<div class="empty">종결되지 않은 클레임이 없습니다 ✓</div>';
    $("claims").querySelectorAll("tr[data-lot]").forEach((tr) => (tr.onclick = () => openLot(tr.dataset.lot)));
  }
  function renderAlarms() {
    $("alarms").innerHTML = S.alarms.length ? `<div class="tw"><table class="t"><tr><th>등급</th><th>내용</th><th>발생</th><th>상태</th></tr>${S.alarms.slice(0, 12).map((a) => `<tr class="clk" data-al="${a.alarm_id}"><td><b style="color:var(--${a.grade === "상" ? "bad" : a.grade === "중" ? "warn" : "blue"})">${a.grade}</b></td><td>${esc(a.message)}</td><td class="nw">${t(a.occurred_at)}</td><td class="nw">${a.acked_at ? "확인됨" : a.status}</td></tr>`).join("")}</table></div>` : '<div class="empty">열린 알람이 없습니다 ✓</div>';
    $("alarms").querySelectorAll("tr[data-al]").forEach((tr) => (tr.onclick = () => openAlarm(+tr.dataset.al)));
  }
  function renderFaults() {
    $("faults").innerHTML = S.faults.length ? `<div class="tw"><table class="t"><tr><th>접수</th><th>설비</th><th>내용</th><th>담당</th><th>상태</th></tr>${S.faults.slice(0, 8).map((x) => `<tr class="clk"><td class="nw">${t(x.reported_at)}</td><td>${x.equipment_id || "-"}</td><td>${x.safety ? '<b style="color:var(--bad)">위험</b> ' : ""}${esc(x.comment)}</td><td class="nw">${x.team}</td><td class="nw">${x.status}</td></tr>`).join("")}</table></div>${S.faults.length > 8 ? `<div class="note">외 ${S.faults.length - 8}건 · 누르면 전체</div>` : ""}` : '<div class="empty">처리할 고장 접수가 없습니다 ✓</div>';
    $("faults").querySelectorAll("tr.clk").forEach((tr) => (tr.onclick = () => openFaults()));
  }

  // 환경 · 청소
  const HUM_LIMIT = 55;
  // 열처리기 온도: 설정 온도와의 차이, 최근 24시간
  function renderTemps() {
    const now = Date.now(), W = 360, Hh = 132, P = { l: 34, r: 8, t: 8, b: 20 };
    $("temps").innerHTML = S.tstat.map((s) => {
      const pts = S.temps.filter((r) => r.equipment_id === s.equipment_id).map((r) => [new Date(r.read_at).getTime(), +r.dev]).reverse();
      const top = Math.max(+s.limit_dev + 3, ...pts.map((p) => Math.abs(p[1]) + 1));
      const x = (m) => P.l + (1 - (now - m) / 864e5) * (W - P.l - P.r), y = (v) => P.t + ((top - v) / (2 * top)) * (Hh - P.t - P.b);
      const st = { "정상": "ok", "이탈": "bad" }[s.state] || "warn", rule = (v, c) => `<line x1="${P.l}" x2="${W - P.r}" y1="${y(v)}" y2="${y(v)}" stroke="var(--${c})" stroke-dasharray="4 4" opacity=".7"/>`;
      const tx = (v) => `<text class="tx" x="${P.l - 5}" y="${y(v) + 4}" text-anchor="end">${v > 0 ? "+" : ""}${v}</text>`;
      return `<div class="cl ${st}" data-eq="${s.equipment_id}"><div class="cl-h"><b>${esc(s.name)}</b><span style="color:var(--${st})">${s.state === "조치 대기" ? "조치 대기 · 투입 막힘" : s.state === "이탈" ? "이탈 · 투입 막힘" : s.state}</span></div>
        <div class="v">${s.dev == null ? "-" : (+s.dev > 0 ? "+" : "") + (+s.dev).toFixed(1)}<small>℃ (설정과의 차이)</small></div>
        <svg class="trend tsvg" viewBox="0 0 ${W} ${Hh}" role="img" aria-label="${esc(s.name)} 24시간 온도 차이">${rule(+s.warn_dev, "warn")}${rule(-s.warn_dev, "warn")}${rule(+s.limit_dev, "bad")}${rule(-s.limit_dev, "bad")}
          <line class="ax" x1="${P.l}" x2="${W - P.r}" y1="${y(0)}" y2="${y(0)}"/>${tx(+s.limit_dev)}${tx(0)}${tx(-s.limit_dev)}
          <path d="${pts.map((p, i) => `${i ? "L" : "M"}${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join("")}" fill="none" stroke="var(--blue)" stroke-width="1.8" stroke-linejoin="round"/>
          <text class="tx" x="${P.l}" y="${Hh - 4}">24시간 전</text><text class="tx" x="${W - P.r}" y="${Hh - 4}" text-anchor="end">지금</text></svg>
        <div class="s">${s.lots ? `로 안에 LOT ${s.lots}개` : "비어 있음"} · ${t(s.read_at)} 측정</div></div>`;
    }).join("");
    $("temps").querySelectorAll(".cl").forEach((el) => (el.onclick = () => openEquip(el.dataset.eq)));
  }
  function renderTempEvents() {
    $("tev").innerHTML = S.tev.length ? `<div class="tw"><table class="t"><tr><th>#</th><th>설비</th><th>이탈 판정</th><th>최대 차이</th><th>HOLD</th><th>상태</th><th>보전 조치</th><th>품질 해제</th></tr>${S.tev.map((e) => `<tr><td>${e.event_id}</td><td class="nw">${esc(e.name)}</td><td class="nw">${t(e.opened_at)}</td><td class="nw">${+e.peak_dev > 0 ? "+" : ""}${(+e.peak_dev).toFixed(1)}℃</td><td class="nw">LOT ${e.lots}개</td><td class="nw" style="color:var(--${e.state === "완료" ? "ok" : "warn"})">${e.state}${e.next_dept ? ` [${e.next_dept}]` : ""}</td><td>${esc(e.fix_note || "-")}</td><td>${esc(e.release_reason || "-")}</td></tr>`).join("")}</table></div>` : '<div class="note">온도 이탈 기록이 없습니다</div>';
  }
  function renderGauge() {
    const r = S.envr[0];
    if (!r) { $("gauge").innerHTML = '<div class="empty">측정값이 없습니다</div>'; return; }
    const v = +r.humidity, bad = v >= HUM_LIMIT, lo = 20, hi = 80, a = (x) => Math.PI * (1 - (Math.max(lo, Math.min(hi, x)) - lo) / (hi - lo));
    const pt = (x, rad) => `${(110 + rad * Math.cos(a(x))).toFixed(1)},${(106 - rad * Math.sin(a(x))).toFixed(1)}`, arc = (x0, x1) => `M${pt(x0, 88)}A88,88 0 0 1 ${pt(x1, 88)}`;
    $("envAt").textContent = `${t(r.read_at)} 측정`;
    $("gauge").innerHTML = `<svg viewBox="0 0 220 132" role="img" aria-label="습도 ${v}%"><path class="g0" d="${arc(lo, hi)}"/><path class="g1 ${bad ? "warn" : ""}" d="${arc(lo, v)}"/>
      <line class="glim" x1="${pt(HUM_LIMIT, 74).split(",")[0]}" y1="${pt(HUM_LIMIT, 74).split(",")[1]}" x2="${pt(HUM_LIMIT, 101).split(",")[0]}" y2="${pt(HUM_LIMIT, 101).split(",")[1]}"/>
      <text x="110" y="96" text-anchor="middle" class="gv">${Math.round(v)}%</text><text x="22" y="126" text-anchor="middle" class="tx">${lo}</text><text x="198" y="126" text-anchor="middle" class="tx">${hi}</text></svg>
      <div class="gs"><span class="${bad ? "w" : "o"}">${bad ? "▲ 주의 · 제습기 확인" : "✓ 정상"}</span><span>기준 ${HUM_LIMIT}% 미만</span><span>온도 <b>${(+r.temp_c).toFixed(1)}℃</b></span></div>`;
  }
  function renderHumid() {
    chart("humid", S.envr.slice().reverse().map((r) => ({ l: `${md(new Date(new Date(r.read_at).getTime() + 324e5).toISOString())} ${hm(r.read_at).slice(0, 2)}시`, v: +r.humidity, hot: +r.humidity >= HUM_LIMIT, tip: `${t(r.read_at)} · 습도 ${r.humidity}% · 온도 ${r.temp_c}℃` })),
      { line: true, h: 230, min: 30, lw: 84, f: (v) => Math.round(v) + "%", ref: { v: HUM_LIMIT, l: `주의 ${HUM_LIMIT}%` } });
  }
  function renderCleans() {
    $("cleans").innerHTML = S.clean.map((c) => { const st = c.state === "투입 막힘" ? "bad" : c.state === "정상" ? "ok" : "warn";
      return `<div class="cl ${st}" data-eq="${c.equipment_id}"><div class="cl-h"><b>${esc(c.name)}</b><span style="color:var(--${st})">${c.state}</span></div><div class="v">${Math.floor(c.age_days)}<small>일째 / 주기 ${c.cycle_days}일</small></div><div class="prog"><i style="width:${Math.min(100, (c.age_days / c.cycle_days) * 100)}%;background:var(--${st})"></i></div><div class="s">마지막 청소 ${t(c.last_cleaned)}</div></div>`; }).join("");
    $("cleans").querySelectorAll(".cl").forEach((el) => (el.onclick = () => openEquip(el.dataset.eq)));
  }
  function renderDotAge() {
    const m = {}; S.dotage.forEach((r) => { const k = Math.min(8, r.day_no), x = (m[k] = m[k] || { c: 0, d: 0, n: 0 }); x.c += r.cells; x.d += r.dots; x.n += r.runs; });
    chart("dotage", Object.keys(m).map(Number).sort((a, b) => a - b).map((k) => ({ l: k === 8 ? "8일~" : k + "일", v: (100 * m[k].d) / m[k].c, hot: k >= 7, tip: `청소 후 ${k}일째${k === 8 ? " 이상" : ""} · 이물 ${((100 * m[k].d) / m[k].c).toFixed(2)}% · ${m[k].n}회차 ${fmt(m[k].c)}셀` })), { h: 230, f: (v) => (+v).toFixed(2) + "%" });
  }
  function renderFilm() {
    chart("film", S.envd.filter((d) => d.film_pct != null).reverse().map((d) => ({ l: md(d.day), v: +d.film_pct, hot: +d.humidity >= HUM_LIMIT, tip: `${md(d.day)} · 필름 불량 ${(+d.film_pct).toFixed(2)}% (${d.film}셀) · 평균 습도 ${Math.round(d.humidity)}%` })), { h: 230, f: (v) => (+v).toFixed(2) + "%" });
  }

  // 상세 화면 위쪽 숫자 줄
  function renderStrip() {
    const box = (l, v, cls = "", dep = []) => (failed(...dep).length ? `<div class="sb"><small>${l}</small><b>-</b></div>` : `<div class="sb ${cls}"><small>${l}</small><b>${v}</b></div>`);
    const le = S.eq.filter((e) => PROCESSES.includes(e.process)), on = le.filter((e) => !standby(e)), work = (e) => S.queue.some((q) => q.equipment_id === e.equipment_id && q.work_status !== "대기");
    const n = (st) => on.filter((e) => e.status === st).length, ys = S.ysplit.find((d) => d.day === kstDate(-1));
    const ackN = S.alarms.filter((a) => !a.acked_at).length, h = S.envr[0];
    $("strip").innerHTML = {
      line: () => box("보유 설비", le.length, "", ["eq"]) + box("작업 중", on.filter((e) => e.status !== "정지" && work(e)).length, "ok", ["eq", "queue"]) + box("비어 있음", on.filter((e) => e.status !== "정지" && !work(e)).length, "", ["eq", "queue"])
        + box("주의", n("주의"), n("주의") ? "warn" : "", ["eq"]) + box("정지", n("정지"), n("정지") ? "bad" : "", ["eq"]) + box("예비", le.filter((e) => e.spare && standby(e)).length, "", ["eq"]) + box("미사용", le.filter(dead).length, "", ["eq"]) + box("대기 LOT", S.queue.filter((q) => q.work_status === "대기").length, "", ["queue"]),
      quality: () => box("어제 셀 수율", ys && ys.cell_yield != null ? (+ys.cell_yield).toFixed(1) + "%" : "-", ys && +ys.cell_yield < 97.5 ? "warn" : "ok", ["ysplit"]) + box("어제 포장 수율", ys && ys.pack_yield != null ? (+ys.pack_yield).toFixed(1) + "%" : "-", ys && +ys.pack_yield < 97.5 ? "warn" : "ok", ["ysplit"]) + box("B급 대기", fmt(sum(S.bwait, (x) => x.cells)) + "셀", "", ["bwait"]) + box("진행 중 REWORK LOT", S.rlots.filter((r) => r.status !== "완료").length, "", ["rlots"])
        + box("열린 클레임", S.claims.length, S.claims.length ? "warn" : "ok", ["claims"]) + box("품질 HOLD", fmt(sum(S.holds, (x) => x.cells)) + "셀", S.holds.length ? "warn" : "ok", ["holds"]),
      env: () => box("필름포장실 습도", h ? Math.round(h.humidity) + "%" : "-", h && +h.humidity >= HUM_LIMIT ? "warn" : "ok", ["envr"]) + box("온도", h ? (+h.temp_c).toFixed(1) + "℃" : "-", "", ["envr"])
        + box("청소 밀린 호기", S.clean.filter((c) => c.state === "투입 막힘").length, S.clean.some((c) => c.state === "투입 막힘") ? "bad" : "ok", ["clean"]) + box("하루 안에 청소", S.clean.filter((c) => c.state === "하루 안에 청소").length, "", ["clean"]),
      alarm: () => box("열린 알람", S.alarms.length, S.alarms.some((a) => a.grade === "상") ? "bad" : S.alarms.length ? "warn" : "ok", ["alarms"]) + box("미확인", ackN, ackN ? "warn" : "ok", ["alarms"]) + box("고장 접수 처리 중", S.faults.length, "", ["faults"])
        + box("평균 복구 시간", Math.round(avg(S.stops.map((x) => +x.stop_minutes))) + "분", "", ["stops"]),
    }[tab]();
  }

  // 라인 사양: 제품마다 지나가는 설비 · LOT당 시간 · 부하 · 리드타임
  function renderSpec() {
    const ms = [...new Set(S.spec.map((x) => x.model_id))].filter((m) => !mdl || m === mdl);
    $("spec").innerHTML = ms.map((m) => {
      const rows = S.spec.filter((x) => x.model_id === m), top = Math.max(...rows.map((x) => +x.load_pct)), T = S.leadt.find((x) => x.model_id === m) || {}, P = S.leadp.filter((x) => x.model_id === m);
      const lane = rows.map((x, i) => { const no = x.equipments.split(", ").map((n) => n.replace(/^.* /, "")).join(", "), hot = +x.load_pct === top, n = S.queue.filter((q) => q.process === x.process && q.model_id === m).length;
        return `${i ? '<span class="fa">›</span>' : ""}<button class="ln ${hot ? "hot" : ""}" data-p="${x.process}" ${tipOf(`${x.equipments} · 하루 ${fmt(x.cap_lots)} LOT까지 · 계획 ${fmt(x.plan_lots)} LOT`)}><span class="ln-h"><b>${x.process}</b><em class="md ${x.shared ? "mc" : mcls(m)}">${x.shared ? "공용" : "전용"}</em></span>
          <span class="ln-t">${+x.lot_min}<small>분 / ${x.process === "열처리" ? "회차" : "LOT"}</small></span><span class="s">${esc(no)} · 지금 ${n} LOT</span><span class="prog"><i style="width:${Math.min(100, +x.load_pct)}%"></i></span><span class="s ln-b"><span>부하 ${Math.round(+x.load_pct)}%</span>${hot ? "<b>병목</b>" : ""}</span></button>`; }).join("");
      const seg = []; rows.forEach((x) => { const p = P.find((y) => y.process === x.process); if (p) seg.push([x.process, p.wait_min, 1], [x.process, p.work_min, 0]); });
      const all = sum(seg, (x) => x[1]), mx = Math.max(all, +T.ideal_box || 0) || 1, w = P.slice().sort((a, b) => b.wait_min - a.wait_min)[0];
      return `<div class="lane"><div class="lane-h"><b class="${mcls(m)}">${mshort(m)} 라인</b><span>하루 계획 ${rows[0].plan_lots} LOT (${rows[0].plan_lots / 5} 박스)</span></div><div class="lane-b">${lane}</div>
        <div class="lt"><span>안 멈추면</span><div class="lt-b"><i class="wk" style="width:${(100 * T.ideal_box) / mx}%"></i></div><b>${T.ideal_box ? dur(T.ideal_box) : "-"}</b>
          <span>실제 (7일)</span><div class="lt-b">${seg.map(([p, v, wait]) => (v ? `<i class="${wait ? "wt" : "wk"}" style="width:${(100 * v) / mx}%" ${tipOf(`${p} ${wait ? "앞 대기" : "작업"} ${dur(v)}`)}></i>` : "")).join("")}</div><b>${T.avg_min ? dur(T.avg_min) : "-"}</b></div>
        <div class="tlegend"><span><i style="background:var(--blue);height:9px;width:10px"></i>작업</span><span><i style="background:var(--acc);height:9px;width:10px"></i>대기</span><span>LOT 1개만 보면 ${T.ideal_lot ? dur(T.ideal_lot) : "-"}${w && w.wait_min ? ` · 가장 오래 기다리는 곳은 <b>${w.process}</b> 앞 (평균 ${dur(w.wait_min)})` : ""}</span></div></div>`;
    }).join("") || '<div class="empty">라인 사양이 아직 없습니다</div>';
    $("spec").querySelectorAll(".ln").forEach((el) => (el.onclick = () => openProcess(el.dataset.p)));
  }

  // 잡체인지 스케줄표: 생산계획에서 나온 교체 시각
  function renderSched() {
    $("sched").innerHTML = S.sched.length ? `<div class="tw"><table class="t"><tr><th>예정</th><th>근무</th><th>설비</th><th>바꿀 제품</th><th>담당</th><th>소요</th><th>상태</th></tr>${S.sched.map((r) => {
      const ht = r.process === "열처리", st = r.status === "교체 완료" ? `완료 ${t(r.done_at)}${r.late_min > 15 ? ` · <span style="color:var(--warn)">${dur(r.late_min)} 늦음</span>` : ""}` : r.status === "교체 대기" ? '<b style="color:var(--warn)">지금 할 일</b>' : "예정";
      return `<tr class="clk" data-eq="${r.equipment_id}" title="${esc(r.reason)}"><td class="nw">${t(r.plan_at)}</td><td class="nw">${r.shift} ${r.crew}조</td><td class="nw">${esc(r.name)}</td><td class="nw"><em class="md ${mcls(r.from_model)}">${mshort(r.from_model)}</em> → <em class="md ${mcls(r.to_model)}">${mshort(r.to_model)}</em></td><td class="nw">${ht ? "[제조] 조건" : "[보전] 기구"}</td><td>${r.jc_min}분</td><td class="nw">${st}${r.overlap ? ` · ⚠ ${esc(r.overlap)}와 겹침` : ""}</td></tr>`; }).join("")}</table></div>` : '<div class="empty">이번 계획에는 바꿀 설비가 없습니다</div>';
    $("sched").querySelectorAll("tr[data-eq]").forEach((tr) => (tr.onclick = () => openEquip(tr.dataset.eq)));
  }

  // 종합: 공정 한눈에
  function renderFlow() {
    $("flow").innerHTML = LINE.map((L, i) => {
      const q = S.queue.filter((x) => x.process === L.p), act = q.filter((x) => x.work_status !== "대기"), run = new Set(act.map((x) => x.equipment_id)).size, wait = q.length - act.length;      // 열처리기 1대에 지그 5개가 들어가므로 설비 수로 센다
      const own = S.eq.filter((e) => L.eq.includes(e.equipment_id) && !standby(e)), st = eqStatus(own.map((e) => e.equipment_id)), d = S.doneToday.filter((x) => x.process === L.p);
      const mine = S.spec.filter((x) => !mdl || x.model_id === mdl), sp = mine.find((x) => x.process === L.p), heavy = sp && Math.max(...mine.filter((x) => x.process === L.p).map((x) => +x.load_pct)) === Math.max(...mine.map((x) => +x.load_pct));
      const pct = own.length ? Math.min(100, (run / own.length) * 100) : 0;
      return `${i ? '<span class="fa">›</span>' : ""}<button class="fl ${st === "정지" ? "bad" : st === "주의" ? "warn" : ""}" data-p="${L.p}"><span class="fl-h"><i class="lamp ${st !== "가동" ? LAMP[st] : run ? "ok" : "idle"}"></i>${L.p}</span><b>${run}<small>/ ${own.length}대 작업 중</small></b><span class="prog"><i style="width:${pct}%"></i></span>${sp ? `<span class="s std"><b>${+sp.lot_min}</b>분 / ${L.p === "열처리" ? "회차" : "LOT"}${heavy ? " · <em>병목</em>" : ""}</span>` : ""}<span class="s">대기 ${wait} · 오늘 ${S.fail.done ? "-" : d.length} LOT</span></button>`;
    }).join("");
    $("flow").querySelectorAll(".fl").forEach((el) => (el.onclick = () => openProcess(el.dataset.p)));
  }

  // ---------------------------------------------------------------- 상단 교대
  function renderShift() {
    const h = nowHour(), day = h >= 8 && h < 20;
    const d = S ? S.duty : [], nm = (l) => esc((d.find((x) => x.call_level === l) || {}).name || "-");
    $("shift").innerHTML = `<span>근무 <b>${day ? "주간 08–20" : "야간 20–08"}${d.length ? ` · ${d[0].crew}조` : ""}</b></span><span>1차 <b>${nm(1)}</b></span><span>2차 <b>${nm(2)}</b></span><span>3차 <b>${nm(3)}</b></span>`;
  }

  // ---------------------------------------------------------------- ① 오늘 생산
  function shipped(rows) { return sum(rows.filter((d) => d.process === "포장·출하"), (d) => d.out_qty); }
  const firstShip = () => { const f = S.planh.find((r) => r.process === "포장·출하" && r.target > 0); return f ? hh(f.h) + "시대" : "-"; };
  const planOf = (p, k) => sum(S.plan.filter((r) => r.process === p), (r) => r[k]);
  const dayPlan = () => planOf("포장·출하", "plan_cells");
  const planByNow = () => planOf("포장·출하", "target_now");

  // 로봇이 놓친 셀: 설비별 흡착 패드 상태 (최근 7일)
  function renderRobots() {
    const PAD = 12000;                                                        // 막대 끝 = 1만 2천 번
    $("robots").innerHTML = S.robots.map((r) => { const st = r.stopped || r.need_pad ? "bad" : r.picks >= 9000 ? "warn" : "ok";
      return `<div class="cl ${st}" data-eq="${r.equipment_id}"><div class="cl-h"><b>${esc(r.name)}</b><span style="color:var(--${st})">${r.stopped ? "세움 · 파편 치우는 중" : r.need_pad ? "패드 점검" : r.picks >= 9000 ? "교체 가까움" : "정상"}</span></div>
        <div class="v">${fmt(r.missed_7d)}<small>셀 놓침</small></div><div class="prog"><i style="width:${Math.min(100, (r.picks / PAD) * 100)}%;background:var(--${st})"></i></div>
        <div class="s">이 패드로 ${fmt(r.picks)}번 집음<br>떨어뜨림 ${r.dropped_7d} · 흡착 실패 ${r.vacuum_7d} · 멈춤 ${fmt(r.stop_min_7d)}분</div></div>`; }).join("");
    $("robots").querySelectorAll(".cl").forEach((el) => (el.onclick = () => openEquip(el.dataset.eq)));
  }
  // 정합성: 설비가 직접 센 실물 = 전산 (최근 7일). 전산끼리 비교한 것은 따로 묶는다
  function renderMatch() {
    const real = S.match.filter((m) => m.kind === "실물"), sys = S.match.filter((m) => m.kind !== "실물"), c = S.caught[0] || {};
    const n = sum(real, (m) => m.checked), bad = sum(real, (m) => m.bad), pct = n ? (Math.floor(((n - bad) / n) * 1e4) / 100).toFixed(2) + "%" : "-";
    const box = (m) => `<div class="sb ${m.bad ? "bad" : m.checked ? "ok" : ""}" title="${esc(m.rule)}"><small>${m.name}</small><b>${m.bad ? `${fmt(m.bad)}건 다름` : m.checked ? "일치" : "-"}</b><span>${m.checked ? `${fmt(m.checked)} ${m.unit}` : "비교할 것 없음"}</span></div>`;
    const sb = sum(sys, (m) => m.bad), sn = sum(sys, (m) => m.checked);
    $("match").innerHTML = `<div class="sb mhero ${bad ? "bad" : n ? "ok" : ""}"><small>실물 = 전산</small><b>${pct}</b><span>${n ? `설비가 직접 센 ${fmt(n)} LOT 중 ${bad ? `${fmt(bad)}개 다름` : "어긋난 것 0"}` : "아직 센 LOT 없음"}</span></div>`
      + real.map(box).join("") + `<div class="sb"><small>실물 불일치 검출</small><b>${fmt((c.count_diff || 0) + (c.wrong_cell || 0) + (c.wrong_bin || 0))}건</b><span>없어진 셀 ${c.lost || 0} · 엉뚱한 셀 ${(c.wrong_cell || 0) + (c.wrong_bin || 0)}</span></div>`
      + `<div class="sb ${sb ? "bad" : sn ? "ok" : ""}"><small>전산끼리 비교</small><b>${sb ? `${fmt(sb)}건 다름` : sn ? "일치" : "-"}</b><span>공정 · 박스 · ERP ${fmt(sn)}건</span></div>`;
    $("match").querySelectorAll(".sb").forEach((el) => (el.onclick = openMatch));
  }
  async function openMatch() {
    loading("Match", "정합성 · 실물 = 전산");
    const rows = await rest("v_match_bad?select=*&order=at.desc&limit=50"), nm = Object.fromEntries(S.match.map((m) => [m.ord, m.name])), c = S.caught[0] || {};
    drawer("Match", "정합성 · 실물 = 전산", `<div class="note">실물은 설비가 직접 셉니다. 외관검사 · 필름포장은 지그 사진, 포장검사 · 포장·출하와 배출함은 QR입니다. 전산과 다르면 그 LOT을 바로 HOLD 하고, [제조]가 다시 센 뒤 [품질]이 풉니다. 지금은 가상 설비가 셉니다.</div>
      <div><h3>맞춰 보는 것</h3><table class="t"><tr><th>방법</th><th>곳</th><th>규칙</th><th>맞춰 본 수</th><th>결과</th></tr>${S.match.map((m) => `<tr><td class="nw">${m.kind}</td><td class="nw">${m.name}</td><td>${esc(m.rule)}</td><td class="nw">${fmt(m.checked)} ${m.unit}</td><td class="nw" style="color:var(--${m.bad ? "bad" : m.checked ? "ok" : "mut"})">${m.bad ? m.bad + "건 다름" : m.checked ? "일치" : "-"}</td></tr>`).join("")}</table></div>
      <div><h3>어긋난 것</h3>${rows.length ? `<table class="t"><tr><th>곳</th><th>LOT / 박스</th><th>공정</th><th>전산</th><th>확인한 수</th><th>시각</th></tr>${rows.map((x) => `<tr><td class="nw">${nm[x.ord]}</td><td class="nw">${esc(x.key)}</td><td>${esc(x.place)}</td><td>${fmt(x.sys_qty)}</td><td>${fmt(x.real_qty)}</td><td class="nw">${t(x.at)}</td></tr>`).join("")}</table>` : '<div class="note">어긋난 것이 없습니다 ✓</div>'}</div>
      ${kv([["정말 없어진 셀", (c.lost || 0) + "셀"], ["잘못 읽음", (c.misread || 0) + "건"], ["엉뚱한 셀 · 다른 함", ((c.wrong_cell || 0) + (c.wrong_bin || 0)) + "셀"]])}`);
  }
  function renderKpis() {
    const out = shipped(S.doneToday), plan = planByNow();
    const rate = plan ? Math.round((out / plan) * 100) : null;
    const wipCells = sum(S.queue, (q) => q.good_cells);
    const running = S.queue.filter((q) => q.work_status === "진행").length;
    const hold = S.queue.filter((q) => q.work_status === "HOLD" || q.qhold).length;
    const ys = S.ysplit.find((d) => d.day === kstDate(-1));
    const hand = S.entry.find((d) => d.process === "전체");
    const lossToday = sum(S.doneToday, (d) => d.loss_qty);
    const inToday = sum(S.doneToday.filter((d) => d.process === "가공"), (d) => d.in_qty);
    const lineEq = S.eq.filter((e) => PROCESSES.includes(e.process) && !standby(e));        // 입고대 · 세정기 · 쉬는 예비기는 빼고 센다
    const warn = S.eq.filter((e) => e.status === "주의").length, stop = S.eq.filter((e) => e.status === "정지").length;
    const openHi = S.alarms.filter((a) => a.grade === "상").length;
    $("dayHint").textContent = `생산일 ${prodDay(0)} (08시 ~ 다음 날 08시) · 계획 ${planOf("포장·출하", "plan_lots")} 박스 · ${fmt(dayPlan())}셀`;
    const k = [
      { l: "오늘 출하", dep: ["done", "plan"], v: `${fmt(out)}<small>셀</small>`, cls: "hero",
        s: plan ? `지금까지 목표 <b>${fmt(plan)}</b> · 달성 <b>${rate}%</b>` : `하루 계획 <b>${fmt(dayPlan())}</b> · 첫 출하 예정 ${firstShip()}`,
        bar: dayPlan() ? Math.min(100, (out / dayPlan()) * 100) : 0, go: () => openShipments() },
      { l: "재공 (라인 안)", dep: ["queue"], v: `${fmt(wipCells)}<small>셀</small>`, s: `LOT ${S.queue.length}개 · 진행 <b>${running}</b>${hold ? ` · <b style="color:var(--warn)">HOLD ${hold}</b>` : ""}`, go: () => openProcess(null) },
      { l: "어제 셀 수율", dep: ["ysplit"], v: ys && ys.cell_yield != null ? `${(+ys.cell_yield).toFixed(1)}<small>%</small>` : "-", cls: ys && +ys.cell_yield < 97.5 ? "warn" : "ok",
        s: `어제 포장 수율 <b>${ys && ys.pack_yield != null ? (+ys.pack_yield).toFixed(1) + "%" : "-"}</b>`, go: () => go("quality") },
      { l: "오늘 Loss", dep: ["done"], v: `${fmt(lossToday)}<small>셀</small>`, cls: lossToday && inToday && lossToday / inToday > 0.025 ? "warn" : "",
        s: `폐기 · 파손 · 투입 대비 <b>${inToday ? ((lossToday / inToday) * 100).toFixed(2) : "0.00"}%</b>`, go: () => openShipments() },
      { l: "설비 가동", dep: ["eq"], v: `${lineEq.filter((e) => e.status !== "정지").length}<small>/ ${lineEq.length}</small>`, cls: stop ? "bad" : warn ? "warn" : "ok",
        s: stop ? `<b style="color:var(--bad)">정지 ${stop}대</b>` : warn ? `<b style="color:var(--warn)">주의 ${warn}대</b> · 나머지 정상` : "모두 정상 가동",
        go: () => { const e = S.eq.find((x) => x.status !== "가동"); e ? openEquip(e.equipment_id) : go("line"); } },
      { l: "열린 알람", dep: ["alarms"], v: S.alarms.length, cls: openHi ? "bad" : S.alarms.length ? "warn" : "ok",
        s: `상 <b>${openHi}</b> · 중·하 <b>${S.alarms.length - openHi}</b>`, go: () => S.alarms[0] && openAlarm(S.alarms[0].alarm_id) },
      { l: "수동 입력 비율", dep: ["entry"], v: hand && hand.hand_pct != null ? `${(+hand.hand_pct).toFixed(1)}<small>%</small>` : "-", cls: hand && +hand.hand_pct > 5 ? "warn" : "ok",
        s: `최근 7일 · 입력 <b>${hand ? fmt(hand.entries) : 0}</b>건`, go: () => openEntry() },
    ];
    $("kpis").innerHTML = k.map((x, i) => failed(...x.dep).length ? `<div class="kpi" data-i="${i}"><div class="l">${x.l}</div>${failBox(failed(...x.dep))}</div>` : `<div class="kpi ${x.cls || ""}" data-i="${i}"><div class="l">${x.l}</div><div class="v">${x.v}</div><div class="s">${x.s}</div>
      ${x.bar != null ? `<div class="prog ${rate >= 95 ? "ok" : ""}"><i style="width:${x.bar}%"></i></div>` : ""}</div>`).join("");
    $("kpis").querySelectorAll(".kpi").forEach((el) => (el.onclick = () => { const x = k[+el.dataset.i]; if (!failed(...x.dep).length) x.go(); }));
  }

  // ---------------------------------------------------------------- ② 공정 라인
  function eqStatus(ids) {
    const st = ids.map((id) => (S.eq.find((e) => e.equipment_id === id) || {}).status || "가동");
    return st.includes("정지") ? "정지" : st.includes("주의") ? "주의" : "가동";
  }
  // LOT = 지그 1개. 같은 박스의 지그가 같은 자리에 있으면 화면에서는 한 줄로 묶는다
  const boxOf = (id) => (/^L-\d{6}-\d+-\d$/.test(id || "") ? id.slice(0, -2) : id);
  const stdMin = (w, L) => (L.p === "열처리" || !w ? L.min : L.min * (w.lot_type === "REWORK" ? 0.25 : (w.sheet_count || 50) / 50));     // 표준시간은 박스(500셀) 기준, 열처리만 회차 기준
  function byBox(list) {
    const m = new Map();
    list.forEach((x) => { const k = [x.jig_no ? x.box_id : x.lot_id, x.process, x.work_status, x.equipment_id || "", x.qhold ? 1 : 0].join("|"); (m.get(k) || m.set(k, []).get(k)).push(x); });
    return [...m.values()].map((g) => g[0].jig_no ? { ...g[0], lot_id: g[0].box_id, n: g.length, label: `${g[0].box_id} <small class="jg">지그 ${g.map((x) => x.jig_no).sort().join("·")}</small>`,
      good_cells: sum(g, (x) => x.good_cells || x.sheet_count * 10), queue_no: Math.min(...g.map((x) => x.queue_no || 1e9)) % 1e9 || null, elapsed_min: g[0].elapsed_min == null ? null : Math.max(...g.map((x) => x.elapsed_min)),
      ready_at: g.map((x) => x.ready_at).filter(Boolean).sort()[0] || null } : { ...g[0], n: 1, label: g[0].lot_id });
  }
  function renderLine() {
    const parts = [];
    LINE.forEach((L, i) => {
      const nextLot = S.queue.filter((x) => x.process === L.p && x.work_status === "대기").sort((a, b) => (a.due_date || "9").localeCompare(b.due_date || "9") || a.queue_no - b.queue_no)[0];
      const q = S.queue.filter((x) => x.process === L.p);
      const run = q.filter((x) => x.work_status === "진행"), wait = q.filter((x) => x.work_status === "대기"), hold = q.filter((x) => x.work_status === "HOLD");
      const inside = sum(run.concat(hold), (x) => x.good_cells || (x.sheet_count || 0) * 10);
      const d = S.doneToday.filter((x) => x.process === L.p);
      const st = eqStatus(L.eq), cls = st === "정지" ? "bad" : st === "주의" ? "warn" : "";
      if (i > 0) {
        const busy = run.length > 0 || S.queue.some((x) => x.process === LINE[i - 1].p && x.work_status === "진행");
        parts.push(`<div class="conv ${busy ? "run" : ""}"><div class="belt"></div><span class="q ${wait.length ? (byBox(wait).length >= 3 ? "many" : "") : "zero"}" data-w="${L.p}" title="${L.p} 대기 LOT(지그) ${wait.length}개${nextLot ? ` · 다음 ${nextLot.lot_id} · 납기 ${dueTxt(nextLot.due_date)}` : ""}">대기 ${wait.length}</span></div>`);
      }
      const live = L.eq.filter((id) => !standby(S.eq.find((e) => e.equipment_id === id) || {})), nSpare = L.eq.length - live.length, nDead = S.eq.filter((e) => e.process === L.p && dead(e)).length;
      const nOk = live.filter((id) => ((S.eq.find((e) => e.equipment_id === id) || {}).status || "가동") === "가동").length;
      const body = `<div class="rows">${L.eq.map((id) => {
        const e = S.eq.find((x) => x.equipment_id === id) || { status: "가동" };
        const ws = run.concat(hold).filter((x) => x.equipment_id === id), w = ws[0];
        const h = L.p === "열처리" && w ? S.heats.find((x) => x.equipment_id === id) : null;
        const el = w ? Math.max(0, mins(w.started_at)) : 0, sm = stdMin(w, L), pct = Math.min(100, (el / sm) * 100), left = Math.max(0, Math.round(sm - el));
        const lampCls = e.status !== "가동" ? LAMP[e.status] : w ? "ok" : "idle";
        const leftTxt = !w ? "" : w.work_status === "HOLD" ? "HOLD" : left >= 60 ? `${Math.floor(left / 60)}시간 ${left % 60}분 남음` : left ? `${left}분 남음` : "곧 종료";
        return `<div class="mr ${standby(e) ? "standby " : ""}${e.status === "가동" ? "" : LAMP[e.status]}" data-eq="${id}" title="${esc(e.name || id)} · ${e.status}${h ? " · 설정 " + h.temp_set + "℃" : ""}">
          <div class="mr-h"><i class="lamp ${lampCls}"></i><b>${id.slice(-1)}호기</b><em class="md ${mcls(e.models)}">${e.spare ? "예비" : mshort(e.models)}</em><span class="lot ${w ? "" : "idle"}">${w ? (h ? boxOf(w.lot_id) : w.lot_id).replace(/^([LR])-\d\d/, "$1-") + (h ? ` · 지그 ${ws.length}개 · ${h.seq}순차` : "") : standby(e) ? (spareOf(id) || {}).state || "예비 대기" : e.status === "가동" ? "비어 있음" : e.status}</span></div>
          <div class="bar">${w ? `<i style="width:${pct}%"></i>` : ""}</div>${w ? `<div class="left">${leftTxt}</div>` : ""}</div>`;
      }).join("")}</div>`;
      parts.push(`<div class="st ${L.wide ? "wide" : ""} ${cls}" data-p="${L.p}">
        <div class="st-h"><div><div class="n">${L.p}</div><div class="e">${run.length + hold.length ? `작업 중 ${run.length + hold.length} LOT · ${fmt(inside)}셀` : "작업 중 없음"}</div></div><span class="e" style="color:${st === "가동" ? "var(--ok)" : st === "주의" ? "var(--warn)" : "var(--bad)"}">${nOk === live.length ? `${live.length}대 정상` : `${live.length - nOk}대 ${st}`}${nSpare ? ` · 예비 ${nSpare}` : ""}${nDead ? ` · 미사용 ${nDead}` : ""}</span></div>
        ${body}
        <div class="st-foot">${S.fail.done ? '<span class="loss">오늘 처리 · 불러오기 실패</span>' : ""}<span${S.fail.done ? " hidden" : ""}>오늘 처리 <b>${d.length}</b> LOT · <b>${fmt(sum(d, (x) => x.out_qty))}</b>셀</span>${sum(d, (x) => x.loss_qty) ? `<span class="loss">Loss ${fmt(sum(d, (x) => x.loss_qty))}</span>` : ""}</div>
      </div>`);
    });
    $("line").innerHTML = parts.join("");
    $("line").querySelectorAll(".st").forEach((el) => (el.onclick = () => openProcess(el.dataset.p)));
    $("line").querySelectorAll(".mr").forEach((el) => (el.onclick = (ev) => { ev.stopPropagation(); openEquip(el.dataset.eq); }));
    $("line").querySelectorAll(".q[data-w]").forEach((el) => (el.onclick = () => openWait(el.dataset.w)));
    update3d();
  }

  // ---------------------------------------------------------------- ② 3D 라인
  // 대기 LOT 이 줄 서는 설비: 정해진 열처리 호기 → 모델 전용 설비 → 공용 (여러 대면 비어 있는 쪽)
  function queueAt(q) {
    const own = S.eq.filter((e) => e.process === q.process && !standby(e) && (!e.models || e.models.split(", ").includes(q.model_id)));
    const h = S.lotHeat.find((x) => x.lot_id === q.box_id);
    if (q.process === "열처리" && h) return h.equipment_id;
    const idle = own.find((e) => !S.queue.some((x) => x.equipment_id === e.equipment_id && x.work_status !== "대기"));
    return (idle || own[0] || {}).equipment_id;
  }
  function update3d() {
    if (!window.Factory3D || !S || !S.eq.length) return;
    window.AMR_STATE = S.amr;
    window.AMR_STOPS = Object.fromEntries(S.walk.flatMap((w) => w.lots.map((l) => [`${l}>${w.to_process}`, w])));      // 사람 먼저 보내고 멈췄던 운반
    const list = [], waits = {};
    S.queue.filter((q) => q.work_status === "대기").forEach((q) => { const id = queueAt(q); if (id) waits[id] = (waits[id] || 0) + 1; });
    LINE.forEach((L) => {
      S.eq.filter((e) => e.process === L.p).forEach((e) => {
        const id = e.equipment_id, ws = S.queue.filter((x) => x.equipment_id === id && x.work_status !== "대기"), w = ws[0];
        const h = L.p === "열처리" && w ? S.heats.find((x) => x.equipment_id === id) : null;
        const el = w ? Math.max(0, mins(w.started_at)) : 0, sm = stdMin(w, L), left = Math.max(0, Math.round(sm - el)), pct = w ? Math.min(100, Math.round((el / sm) * 100)) : 0;
        const st = dead(e) ? "미사용" : standby(e) ? (spareOf(id) || {}).state || "예비 대기" : w && w.work_status === "HOLD" ? "HOLD" : e.status;
        const no = `<b>${id.slice(-1)}호기</b>`, chip = w ? `<em class="md ${mcls(w.model_id)}">${mshort(w.model_id)}</em>${h && w.jig_no ? `<em class="md jn">지그 ${ws.length}</em>` : ""}` : "";
        const line2 = w ? `<small>${st === "HOLD" ? "HOLD" : e.status === "정지" ? `정지 · ${(S.stopl.find((x) => x.lot_id === w.lot_id) || {}).state || "의견 대기"}` : left ? `${dur(left)} 남음` : "곧 종료"}</small>` : "";
        const head = w ? `<span>${no}${chip}<strong>${pct}%</strong></span>${line2}` : `<span>${no}${e.models && !e.spare ? `<em class="md ${mcls(e.models)}">${mshort(e.models)}</em>` : ""}${st === "가동" ? "비어 있음" : st}</span>`;
        list.push({ id, proc: L.p, models: e.models || null, spare: !!e.spare, dead: dead(e), off: standby(e), head, wait: waits[id] || 0, run: !!w && w.work_status === "진행",
          name: `${e.name} · ${dead(e) ? "미사용" : e.spare ? "예비" : e.recipe ? `${mshort(e.models)} 조건 ${e.recipe}℃` : e.models ? mshort(e.models) + " 전용" : "공용"}`, status: st,
          lampCls: standby(e) ? "idle" : e.status !== "가동" ? LAMP[e.status] : w ? (w.work_status === "HOLD" ? "warn" : "ok") : "idle",
          late: !!w && S.late.some((x) => x.lot_id === w.box_id), jigs: w ? (h ? (w.jig_no ? ws.length : 5) : 1) : 0, lot: w ? (h ? boxOf(w.lot_id) : w.lot_id) : null, seq: h ? h.seq : null, pct, left: w ? (st === "HOLD" ? "HOLD 중" : `${dur(el)} 경과 · ${dur(left)} 남음`) : "" });
      });
    });
    const mid = {};
    LINE.forEach((L) => {
      const q = S.queue.filter((x) => x.process === L.p && x.work_status === "대기"), by = {};
      q.forEach((x) => (by[x.model_id] = (by[x.model_id] || 0) + 1));
      mid[L.p] = { n: q.length, html: `<span>대기 <b>${q.length}</b></span>${Object.keys(by).sort().map((m) => `<em class="md ${mcls(m)}">${mshort(m)} ${by[m]}</em>`).join("")}` };
    });
    const locs = {};                                    // LOT마다 지금 자리: 작업 중이면 설비, 아니면 그 공정 앞
    S.queue.forEach((q) => { const run = q.work_status !== "대기" && q.equipment_id; locs[q.lot_id] = { proc: q.process, eq: run ? q.equipment_id : null, z: q.model_id === "DP-B200" ? 2 : -2, qty: q.good_cells || (q.sheet_count || 0) * 10, old: !q.jig_no && q.lot_type !== "REWORK" }; });
    window.Factory3D.update(list, mid, locs);
  }
  const kstDay = (iso) => { const d = new Date(new Date(iso).getTime() + 9 * 3600e3); return `${d.getUTCMonth() + 1}/${d.getUTCDate()}`; };
  // 최근 24시간 재생: 실제로 끝난 작업을 순서대로
  function replay3d() {
    const F = window.Factory3D, btn = $("play3d"), chip = $("clock3d"); if (!F || !S) return;
    if (btn.classList.contains("on")) { F.stop(); return; }
    const T0 = Date.now() - 864e5, D = S.done.filter((d) => PROCESSES.includes(d.process) && new Date(d.ended_at) >= T0).slice().sort((a, b) => new Date(a.ended_at) - new Date(b.ended_at));
    const ev = D.map((d) => {
      const nx = D.find((x) => x.lot_id === d.lot_id && new Date(x.ended_at) > new Date(d.ended_at)), q = S.queue.find((x) => x.lot_id === d.lot_id);
      const to = nx ? { eq: nx.equipment_id, proc: nx.process } : d.process === "포장·출하" ? { out: true } : q && PROCESSES.includes(q.process) ? { eq: q.work_status !== "대기" ? q.equipment_id : null, proc: q.process } : null;
      return to && { at: (new Date(d.ended_at) - T0) / 864e5, lot: d.lot_id, qty: d.out_qty, old: d.lot_id.startsWith("L-") && boxOf(d.lot_id) === d.lot_id, from: { eq: d.equipment_id, proc: d.process }, to };
    }).filter(Boolean);
    if (!ev.length) { chip.hidden = false; chip.textContent = "최근 24시간 동안 끝난 작업이 없습니다"; setTimeout(() => (chip.hidden = true), 2500); return; }
    const ok = F.replay(ev, (u, ship) => { const at = new Date(T0 + u * 864e5).toISOString(); chip.textContent = `${kstDay(at)} ${hm(at)} · 옮긴 LOT ${ev.filter((e) => e.at <= u).length} · 출하 ${ship} LOT`; },
      () => { btn.classList.remove("on"); btn.textContent = "▶ 최근 24시간 재생"; chip.hidden = true; });
    if (ok) { btn.classList.add("on"); btn.textContent = "■ 멈추기"; chip.hidden = false; }
  }
  function setView(v) {
    document.body.classList.toggle("view-3d", v === "3d"); document.body.classList.toggle("view-2d", v === "2d");
    document.querySelectorAll("#viewSeg button").forEach((b) => b.classList.toggle("on", b.dataset.v === v));
    try { localStorage.setItem("dmes-view", v); } catch (e) { /* 저장 못 해도 괜찮음 */ }
    view = v;
    if (v === "3d" && tab === "line" && window.Factory3D) { window.Factory3D.mount($("line3d"), (id) => openEquip(id), (p) => openWait(p)); update3d(); }
  }
  let view = "3d"; try { view = localStorage.getItem("dmes-view") || "3d"; } catch (e) { /* 기본 3D */ }
  document.querySelectorAll("[data-go]").forEach((b) => (b.onclick = () => go(b.dataset.go)));
  document.querySelectorAll("#viewSeg button").forEach((b) => (b.onclick = () => setView(b.dataset.v)));
  $("play3d").onclick = replay3d;
  window.addEventListener("factory3d-ready", () => setView(document.body.classList.contains("view-2d") ? "2d" : "3d"));
  setView(view);

  const ar = '<span class="ar">→</span>';
  function renderLoops() {
    const c = Object.fromEntries(JIG.map(([s]) => [s, S.jigs.filter((j) => j.status === s).length]));
    const ST = { "라인 위": "사용 중", "투입 가능": "사용 가능" };
    const nd = (label, n, color, warn) => `<span class="nd clk ${warn ? "warn" : ""}" data-s="${ST[label] || label}" title="눌러서 ${label} 지그 목록"><i style="background:${color}"></i>${label} <b>${fmt(n)}</b></span>`;
    const fJ = failed("jigs");
    $("loops").innerHTML = `
      <div class="loop" id="loopJ"><span class="tag">지그 순환</span>${fJ.length ? failBox(fJ) : `<span class="pth">
        ${nd("라인 위", c["사용 중"], JIG_COLOR["사용 중"])}${ar}${nd("세척 대기", c["세척 대기"], JIG_COLOR["세척 대기"])}${ar}${nd("세척 중", c["세척 중"], JIG_COLOR["세척 중"])}${ar}
        ${nd("검사 대기", c["검사 대기"], JIG_COLOR["검사 대기"], c["검사 대기"] > 60)}${ar}${nd("투입 가능", c["사용 가능"], JIG_COLOR["사용 가능"], c["사용 가능"] < 50)}
        <span class="ar">·</span>${nd("사용 금지", c["사용 금지"], JIG_COLOR["사용 금지"], c["사용 금지"] > 0)}${ar}${nd("수리 중", c["수리 중"], JIG_COLOR["수리 중"])}
        <span class="ar">·</span>${nd("폐기", c["폐기"], JIG_COLOR["폐기"])}</span>
        <span class="btn">지그 ${fmt(S.jigs.length)}개 보기 →</span>`}</div>`;
    $("loopJ").onclick = () => { if (!fJ.length) openJigFleet(); };
    $("loopJ").querySelectorAll(".nd.clk").forEach((el) => (el.onclick = (ev) => { ev.stopPropagation(); openJigList(el.dataset.s); }));
  }
  // 포장검사 자동 배출: 로봇마다 오늘 (08시부터)
  function renderReject() {
    $("rejr").innerHTML = S.rejr.map((r) => { const st = r.open ? "warn" : "ok", done = r.robot + r.hand;
      return `<div class="cl ${st}" data-eq="${r.equipment_id}"><div class="cl-h"><b>${esc(r.name)}</b><span style="color:var(--${st})">${r.open ? `사람 확인 ${r.open}셀` : "정상"}</span></div>
        <div class="v">${fmt(done)}<small>셀 배출 확인</small></div><div class="prog"><i style="width:${r.orders ? (r.robot / r.orders) * 100 : 0}%;background:var(--ok)"></i></div>
        <div class="s">로봇 ${r.robot} · 사람 ${r.hand} · 다시 집음 ${r.retried}<br>B급함 ${r.bgrade} · 폐기함 ${r.scrap}${r.lot_id ? ` · 검사 중 ${r.lot_id}` : ""}</div></div>`; }).join("");
    $("rejr").querySelectorAll(".cl").forEach((el) => (el.onclick = () => openEquip(el.dataset.eq)));
  }
  function renderLoopB() {
    const cl = S.eq.find((e) => e.equipment_id === "CL-01") || { status: "가동" };
    const bw = sum(S.bwait, (x) => x.cells), ready = S.bwait.filter((x) => x.ready || x.overdue);
    const open = S.rlots.filter((r) => r.status !== "완료");
    const rShip = sum(S.doneToday.filter((d) => d.lot_id.startsWith("R-") && d.process === "포장·출하"), (d) => d.out_qty);
    const fB = failed("bwait", "rlots");
    $("loopsB").innerHTML = `
      <div class="loop" id="loopB"><span class="tag">B급 재작업</span>${fB.length ? failBox(fB) : `<span class="pth">
        <span class="nd">포장검사 B급</span>${ar}<span class="nd ${ready.length ? "warn" : ""}">B급 대기 <b>${fmt(bw)}</b>셀${S.bwait.length ? ` <span class="muted">(${S.bwait.map((x) => `${x.model_id.slice(-4)} ${x.cells}/100`).join(" · ")})</span>` : ""}</span>${ar}
        <span class="nd"><i class="lamp ${LAMP[cl.status]}"></i>REWORK LOT <b>${open.length}</b>개${open.length ? ` <span class="muted">(${open.map((r) => r.status).join(" · ")})</span>` : ""}</span>${ar}
        <span class="nd">재작업 출하 · 오늘 <b>${S.fail.done ? "-" : fmt(rShip)}</b>셀</span></span><span class="btn">REWORK LOT 보기 →</span>`}</div>`;
    $("loopB").onclick = () => { if (!fB.length) openRework(); };
  }

  // ---------------------------------------------------------------- ③ 추세
  function cumulative(rows, off = 0) {
    const pts = rows.filter((d) => d.process === "포장·출하").map((d) => [prodHour(d.ended_at, off), +d.out_qty || 0]).sort((a, b) => a[0] - b[0]);
    let acc = 0; const out = [[0, 0]];
    pts.forEach(([h, v]) => { out.push([h, acc]); acc += v; out.push([h, acc]); });
    return { pts: out, total: acc };
  }
  function renderTrend() {
    const W = Math.max(320, $("trend").clientWidth || 860), Hh = 250, P = { l: 52, r: 18, t: 14, b: 30 };
    const today = cumulative(S.doneToday), yday = cumulative(S.doneYday, -1);
    const now = prodHour(new Date().toISOString());
    today.pts.push([now, today.total]); yday.pts.push([24, yday.total]);
    const plan = [[0, 0]]; let acc = 0;
    S.planh.filter((r) => r.process === "포장·출하" && r.target > 0).forEach((r) => { plan.push([r.h + 1, acc]); acc += r.target; plan.push([r.h + 1, acc]); }); plan.push([24, acc]);
    const maxY = Math.max(dayPlan(), yday.total, today.total) * 1.08;
    const x = (h) => P.l + (h / 24) * (W - P.l - P.r), y = (v) => Hh - P.b - (v / maxY) * (Hh - P.t - P.b);
    const path = (pts) => pts.map((p, i) => `${i ? "L" : "M"}${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join("");
    const step = Math.max(500, Math.ceil(maxY / 4 / 500) * 500);
    const grid = [0, 1, 2, 3, 4].map((k) => k * step).filter((v) => v <= maxY).map((v) => { return `<line class="ax" x1="${P.l}" x2="${W - P.r}" y1="${y(v)}" y2="${y(v)}"/><text class="tx" x="${P.l - 8}" y="${y(v) + 4}" text-anchor="end">${fmt(v)}</text>`; }).join("");
    const xt = (W < 520 ? [0, 6, 12, 18, 24] : [0, 3, 6, 9, 12, 15, 18, 21, 24]).map((h) => `<text class="tx" x="${x(h)}" y="${Hh - 10}" text-anchor="middle">${hh(h)}시</text>`).join("");
    const area = path(today.pts) + `L${x(now)},${y(0)}L${x(0)},${y(0)}Z`;
    $("trend").innerHTML = `<svg viewBox="0 0 ${W} ${Hh}" role="img" aria-label="누적 출하">${grid}${xt}
      <path class="plan" d="${path(plan)}"/><path class="yday" d="${path(yday.pts)}"/>
      <path class="today-a" d="${area}"/><path class="today" d="${path(today.pts)}"/>
      <line class="nowl" x1="${x(now)}" x2="${x(now)}" y1="${P.t}" y2="${Hh - P.b}"/>
      <circle cx="${x(now)}" cy="${y(today.total)}" r="5" fill="var(--acc)"/>
      <text class="tx" x="${Math.min(x(now) + 8, W - 90)}" y="${y(today.total) - 10}" style="fill:var(--ink);font-weight:700;font-size:13px">${fmt(today.total)}셀</text></svg>
      <div class="tlegend"><span><i style="background:var(--acc)"></i>오늘</span><span><i style="background:#6C819A"></i>어제 (${fmt(yday.total)}셀)</span><span><i style="background:#3E5670"></i>계획 (시간당 목표 누적)</span></div>`;
    const gap = today.total - planByNow();
    $("trendNote").innerHTML = planByNow() ? (gap >= 0 ? `계획보다 <b style="color:var(--ok)">+${fmt(gap)}셀</b>` : `계획보다 <b style="color:var(--warn)">${fmt(gap)}셀</b>`) : "";
  }

  // ---------------------------------------------------------------- ③ 예외
  function exceptionsList() {
    const ex = [];
    const lost = failed("alarms", "eq", "queue", "faults", "bwait", "jigs", "holds", "furnace", "clean");
    if (lost.length) ex.push({ g: "중", tag: "불러오기 실패", t: lost.map((k) => SRC_NAME[k]).join(" · "), d: "이 항목은 지금 목록에 빠져 있습니다 · 다음 갱신 때 다시 시도", go: () => {}, rank: -1 });
    S.alarms.filter((a) => a.source_module === "생산계획").forEach((a) => ex.push({ g: a.grade, tag: "생산 지연", t: a.message.replace("생산 지연 · ", ""), d: ((x) => x && x.next_dept ? `${x.next_dept === "[생산관리]" ? `다음 [생산관리] · ${x.process || "공정"} 파트장에게 전달` : `${x.passed_by} 전달 → 다음 [제조] 반장 현장 조절`}` : x && x.action ? `${x.acted_by} 조절: ${x.action} · 따라잡는 중` : `${t(a.occurred_at)}부터 · 따라잡으면 자동 해제`)(S.delay.find((x) => x.alarm_id === a.alarm_id)), go: () => openLot(a.lot_id), rank: 2 }));
    S.alarms.filter((a) => a.message.startsWith("표준시간 초과")).forEach((a) => ex.push({ g: a.grade, tag: "시간 초과", t: a.message.replace("표준시간 초과 · ", "").replace(" · 종료 확인 필요", ""), d: "이유를 모름 · 다음은 [제조] 끝났으면 종료 스캔", go: () => openLot(a.lot_id), rank: 1 }));
    S.alarms.filter((a) => a.source_module !== "생산계획" && !a.message.startsWith("표준시간 초과") && !S.rejo.some((r) => a.message.endsWith(r.qr_code))).forEach((a) => ex.push({ g: a.grade, tag: a.grade + " 알람", t: a.message,
      d: `${a.equipment_id || a.carrier_id || a.source_module} · ${t(a.occurred_at)} · ${a.acked_at ? "확인됨 · 조치 중" : a.call_level ? a.call_level + "차 호출 · 응답 대기 " + mins(a.occurred_at) + "분" : mins(a.occurred_at) + "분째"}`,
      go: () => openAlarm(a.alarm_id), rank: a.message.startsWith("[인명]") ? -2 : a.grade === "상" ? 0 : a.grade === "중" ? 2 : 5 }));
    S.spare.forEach((r) => {
      const go = () => openEquip(r.equipment_id);
      if (r.state !== "예비 대기") ex.push({ g: "중", tag: "예비기", t: `${r.name} · ${r.state}`, d: r.state === "투입 중" ? `${r.main_name} 대신 가동 · ${r.main_status === "정지" ? "주 설비 정지 중" : "주 설비 복구됨 · [생산관리] 예비 대기 전환"}` : `다음은 [${r.next_dept}] · 사유 ${r.reason}`, go, rank: 1 });
      else if (r.main_status === "정지") ex.push({ g: "중", tag: "예비기", t: `${r.name} 투입 검토 [생산관리]`, d: `${r.main_name} 정지 ${r.main_stop_at ? mins(r.main_stop_at) + "분째" : ""} · 준비에 약 ${r.prep_min}분, 그보다 오래 걸릴 고장이면 승인`, go, rank: 1 });
    });
    (S.jobc || []).forEach((r) => ex.push({ g: "중", tag: "잡체인지", t: `${r.name} · ${mshort(r.from_model)} → ${mshort(r.to_model)}`, d: `${r.in_lot ? `${r.in_lot} 작업이 끝나면 ` : "다음은 "}${r.equipment_id.startsWith("HT") ? "[제조] 조건 변경" : "[보전] 기구 교체"}${r.in_lot ? "" : ` · 약 ${r.jc_min}분`} · 지시 ${dur(Math.max(0, r.took_min))}째 · 그동안 투입 막힘`, go: () => openEquip(r.equipment_id), rank: 2 }));
    S.stopl.filter((r) => r.state !== "계속 진행").forEach((r) => ex.push({ g: "중", tag: "멈춘 LOT", t: `${r.lot_id} · ${r.equipment_name} 안에 ${fmt(r.cells)}셀`,
      d: r.state === "승인 대기" ? `[생산기술] 폐기 의견 → [품질] 승인 대기 · ${r.reason}` : r.state === "설비 배정 대기" ? `[생산기술] 다른 설비로 다시 투입 → [생산관리 · 반장] 설비 배정 대기 · ${r.reason}` : `[생산기술] 의견 대기 (폐기 / 계속 / 재투입)${r.stop_at ? ` · ${dur(Math.max(0, mins(r.stop_at)))}째` : ""}`, go: () => openEquip(r.equipment_id), rank: 1 }));
    S.safety.filter((r) => !r.detail.startsWith("조치 대기")).forEach((r) => ex.push({ g: r.kind === "횡단보도" ? "하" : "중", tag: r.kind, t: r.title, d: `${r.detail} · 다음은 [${r.next_dept}] · ${t(r.at)}`, go: () => openSafety(r), rank: r.kind === "횡단보도" ? 4 : 1 }));
    S.match.filter((m) => m.bad && m.kind !== "실물" && m.name !== "ERP").forEach((m) => ex.push({ g: "상", tag: "정합성", t: `${m.name} · ${fmt(m.bad)}건 다름`, d: `${m.rule} · ${m.sample}`, go: () => openMatch(), rank: 0 }));
    S.shard.forEach((r) => ex.push({ g: "상", tag: "파편 정지", t: `${r.name} · 파편 치우기 ${r.stop_min}분째`, d: `${r.lot_id} · ${r.missed} · 다음은 [제조] 치우고 확인`, go: () => openEquip(r.equipment_id), rank: 0 }));
    S.move.forEach((r) => ex.push({ g: r.wrong_name ? "하" : "중", tag: "투입구", t: r.wrong_name ? `${r.code} · 다른 설비에 내려놓음 (${r.wrong_name})` : `${r.to_name} · ${r.code} 바코드를 못 읽음`, d: r.wrong_name ? `AMR ${r.amr_no}이 다시 실어 ${r.to_name}로 가는 중` : `${r.lot_id} · 다음은 [제조] 바코드 직접 찍기`, go: () => openEquip(r.to_equipment), rank: r.wrong_name ? 2 : 1 }));
    S.port.forEach((r) => ex.push({ g: "중", tag: "배출구", t: `${r.equipment_name} · ${r.status === "다름" ? `다른 지그가 읽힘 (${r.wrong_jig})` : "지그 바코드를 못 읽음"}`, d: `${r.lot_id} · ${r.wait_min}분째 · 다음은 [제조] 지그 직접 찍기`, go: () => openEquip(r.equipment_id), rank: 1 }));
    Object.values(S.near.reduce((o, r) => ((o[r.process_id] = o[r.process_id] || { ...r, n: 0 }).n++, o), {})).forEach((r) => ex.push({ g: "중", tag: "인접 셀 확인", t: `${r.lot_id} · 다시 볼 옆 셀 ${r.n}개`, d: `${r.equipment_name} · ${r.missed_spot} 깨짐 · 다음은 ${r.shard_open ? "[제조] 파편 치우기" : "[품질] 확인"}`, go: () => openEquip(r.equipment_id), rank: 1 }));
    S.rejo.forEach((r) => ex.push({ g: "중", tag: "자동 배출", t: `${r.lot_id} · ${r.status === "실패" ? "로봇이 못 뺀 셀" : "잘못 뺀 셀"} ${r.qr_code}`, d: `${r.equipment_name} · ${r.defect_name} → ${r.bin} · 다음은 [제조] 꺼내고 스캔 · ${t(r.ordered_at)}`, go: () => openLot(r.lot_id), rank: 1 }));
    S.repack.forEach((r) => ex.push({ g: "중", tag: "재포장", t: `${r.order_no} · ${r.old_n}박스 ${fmt(r.cells)}셀 → 박스당 ${r.new_qty}셀`, d: `상차 막힘 · 다음은 [제조] 이전 박스 스캔 · ${t(r.requested_at)} 지시`, go: () => openRepack(r), rank: 2 }));
    S.erpdiff.forEach((r) => ex.push({ g: "중", tag: "ERP 차이", t: `${r.item} ${mshort(r.model_id)} · MES ${fmt(r.mes_qty)} / ERP ${fmt(r.erp_qty)}`,
      d: `차이 ${r.diff > 0 ? "+" : ""}${fmt(r.diff)}${r.failed_tx ? ` · 전송 실패 ${r.failed_tx}건 → [재고 · ERP 대조 관리]에서 재전송` : " · 원인 확인 필요"} · ${t(r.checked_at)} 대조`, go: () => openErp(), rank: 1 }));
    byBox(S.queue.filter((q) => q.film_wait != null && q.film_wait > q.film_limit)).forEach((q) => ex.push({ g: "중", tag: "대기 초과", t: `${q.lot_id} · 외관검사 뒤 ${dur(q.film_wait)}째`,
      d: `제한 ${q.film_limit}분 초과 · 필름포장 막힘 → 재세정 후 바로 필름포장`, go: () => openWait("필름포장"), rank: 1 }));
    byBox(S.queue.filter((q) => q.process === "세정" && q.lot_type === "정규")).forEach((q) => ex.push({ g: "하", tag: "재세정", t: `${q.lot_id} · 재세정 ${q.work_status}`, d: "끝나면 재검사 없이 필름포장", go: () => openLot(q.lot_id), rank: 4 }));
    S.makeup.forEach((m) => ex.push({ g: m.status === "계획 대기" ? "중" : "하", tag: "보충 투입", t: `${m.order_no} · 폐기 ${fmt(m.cells)}셀 보충 · ${m.status === "계획 대기" ? "계획 대기 [생산관리]" : `${md(m.plan_date)} 투입 예정`}`,
      d: `${m.scrap_lot_id} 폐기분 · 납기 ${dueTxt(m.due_date)}`, go: () => openMakeup(m), rank: m.status === "계획 대기" ? 2 : 4 }));
    S.eq.filter((e) => e.status === "정지").forEach((e) => ex.push({ g: "상", tag: "설비 정지", t: `${e.name} 정지`, d: "정지 손실 발생 중", go: () => openEquip(e.equipment_id), rank: 1 }));
    byBox(S.queue.filter((q) => q.work_status === "HOLD" && !q.qhold)).forEach((q) => ex.push({ g: "중", tag: "HOLD", t: `${q.lot_id} · ${q.process} HOLD`, d: `${q.equipment_id || ""} · 경과 ${q.elapsed_min}분`, go: () => openLot(q.lot_id), rank: 2 }));
    [...new Set(S.holds.map((h) => h.reason))].forEach((id) => {
      const hs = S.holds.filter((h) => h.reason === id), lots = new Set(hs.filter((h) => h.kind === "LOT").map((h) => h.lot_id)).size;
      ex.push({ g: "중", tag: "품질 HOLD", t: `${id} · ${id.startsWith("클레임") ? "사내 의심" : id.startsWith("수량") ? `${hs[0].lot_id} 실물이 전산과 다름 ·` : "로에 있던"} ${fmt(sum(hs, (h) => h.cells))}셀 HOLD`, d: `${lots ? `LOT ${lots}개 작업 · 출하 막힘` : "B급 대기 셀 재작업 막힘"} · ${t(hs[hs.length - 1].held_at)}부터 · ${id.startsWith("수량") ? "[제조] 다시 세기 → [품질] 해제" : "[품질] 해제 대기"}`, go: () => openHolds(), rank: 1 });
    });
    S.clean.filter((c) => c.state !== "정상").forEach((c) => ex.push({ g: c.state === "투입 막힘" ? "상" : "중", tag: "청소", t: `${c.name} · ${c.state === "투입 막힘" ? "청소가 밀려 투입 막힘" : c.state}`,
      d: `청소 후 ${Math.floor(c.age_days)}일째 · 주기 ${c.cycle_days}일${c.delay_by ? ` · 승인 ${c.delay_by}: ${c.delay_reason}` : c.state === "투입 막힘" ? " · 청소 또는 [품질] 미루기 승인" : ""}`, go: () => openEquip(c.equipment_id), rank: c.state === "투입 막힘" ? 1 : 3 }));
    const openAl = new Set(S.alarms.map((a) => a.alarm_id));
    S.faults.filter((f) => (f.safety && !openAl.has(f.alarm_id)) || (!f.safety && +f.urgency >= 0.7)).slice(0, 4).forEach((f) => ex.push({ g: f.safety ? "상" : "중", tag: f.human ? "인명 접수" : f.safety ? "위험 접수" : "긴급 고장 접수", t: f.comment,
      d: `${f.equipment_id || "-"} · ${f.status} · ${f.category} → ${f.team} · ${t(f.reported_at)}${f.safety ? " · " + f.safety_words.join(", ") : ` · 긴급도 ${Math.round(f.urgency * 100)}%`}`, go: () => openFaults(), rank: f.human ? -2 : f.safety ? 1 : 2 }));
    S.bwait.filter((x) => x.ready).forEach((x) => ex.push({ g: "하", tag: "B급", t: `${x.model_id} B급 대기 ${x.cells}셀 · REWORK LOT 구성 가능`, d: `가장 오래 기다린 셀 ${ago(x.oldest)} · 현장 화면 [B급 · REWORK LOT 입력]에서 구성`, go: () => openRework(), rank: 4 }));
    S.bwait.filter((x) => x.overdue).forEach((x) => ex.push({ g: "중", tag: "B급 3일 경과", t: `${x.model_id} · ${x.cells}/100셀 · 가장 오래된 셀 ${x.age_days}일째`, d: `100셀까지 ${x.to_full}셀 남음 · 먼저 돌리려면 [생산관리] 승인 + 사유`, go: () => openRework(), rank: 3 }));
    const free = S.jigs.filter((j) => j.status === "사용 가능").length, insp = S.jigs.filter((j) => j.status === "검사 대기").length;
    if (S.fail.jigs) { /* 지그 수를 모르면 판단하지 않는다 */ }
    else if (free < 50) ex.push({ g: "상", tag: "지그 부족", t: `투입 가능 지그 ${free}개`, d: "세척 · 검사를 먼저 돌려야 가공 가능", go: () => openJigFleet("검사 대기"), rank: 1 });
    else if (insp > 60) ex.push({ g: "하", tag: "지그 병목", t: `검사 대기 지그 ${insp}개`, d: `틀어짐 검사가 밀림 · 투입 가능 ${free}개 (원장 박스 ${Math.floor(free / 5)}개분)`, go: () => openJigFleet("검사 대기"), rank: 4 });
    const worn = S.jigs.filter((j) => j.status === "사용 중" && j.use_count >= 150);
    if (worn.length) ex.push({ g: "하", tag: "노후 지그", t: `사용 150회↑ 지그 ${worn.length}개 투입 중`, d: "파손 위험 8배 · " + worn.slice(0, 4).map((j) => j.carrier_id).join(", "), go: () => openJig(worn[0].carrier_id), rank: 4 });
    const hot = S.furnace.slice().sort((a, b) => b.defect_pct - a.defect_pct)[0];
    const rest = avg(S.furnace.filter((f) => f !== hot).map((f) => +f.defect_pct));
    if (hot && +hot.defect_pct > rest * 2) ex.push({ g: "중", tag: "품질", t: `${hot.furnace} ${hot.seq}순차 외관 불량 ${(+hot.defect_pct).toFixed(2)}%`, d: `다른 회차 평균 ${rest.toFixed(2)}%의 ${(hot.defect_pct / rest).toFixed(1)}배 · 클레임 조사 중 ${S.claims.length}건`, go: () => openFurnace(hot.furnace, hot.seq), rank: 3 });
    return ex.sort((a, b) => a.rank - b.rank || "상중하".indexOf(a.g) - "상중하".indexOf(b.g));
  }
  function renderExceptions() {
    const ex = exceptionsList().filter((x) => tab === "home" || areaOf(x) === tab);
    $("excard").hidden = tab === "alarm" || (tab !== "home" && !ex.length);                    // 상세 화면에서는 그 화면 것만, 없으면 카드째 숨긴다
    $("exCount").textContent = ex.length;
    $("exCount").className = "badge" + (ex.some((x) => x.g === "상") ? "" : " zero");
    $("exceptions").innerHTML = ex.length ? ex.map((x, i) => `<div class="ex g${x.g}" data-i="${i}"><span class="tg">${x.tag}</span><div style="min-width:0"><div class="t">${esc(x.t)}</div><div class="d">${esc(x.d)}</div></div></div>`).join("")
      : '<div class="empty">조치가 필요한 항목이 없습니다 ✓</div>';
    $("exceptions").querySelectorAll(".ex").forEach((el) => (el.onclick = () => ex[+el.dataset.i].go()));
  }

  // ---------------------------------------------------------------- ④ 품질 · 보전 · 호출
  function renderQuality() {
    const rows = S.furnace.slice().sort((a, b) => (a.furnace + a.seq).localeCompare(b.furnace + b.seq));
    const max = Math.max(1, ...rows.map((r) => +r.defect_pct));
    const hot = rows.slice().sort((a, b) => b.defect_pct - a.defect_pct)[0];
    const rest = avg(rows.filter((r) => r !== hot).map((r) => +r.defect_pct));
    $("quality").innerHTML = rows.map((r) => `<div class="row ${r === hot && +hot.defect_pct > rest * 2 ? "hot" : ""}" data-f="${r.furnace}" data-s="${r.seq}"><span>${r.furnace} · ${r.seq}순차</span><div class="bar"><i style="width:${(+r.defect_pct / max) * 100}%"></i></div><span class="num">${(+r.defect_pct).toFixed(2)}%</span></div>`).join("")
      + (hot && +hot.defect_pct > rest * 2 ? `<p><em>${hot.furnace} ${hot.seq}순차</em>만 다른 회차의 ${(hot.defect_pct / rest).toFixed(1)}배 → 저녁 순차 온도 안정성 점검, 백쉽은 "열처리 회차" 기준으로 범위 확인</p>` : "");
    $("quality").querySelectorAll(".row").forEach((el) => (el.onclick = () => openFurnace(el.dataset.f, +el.dataset.s)));
  }

  function renderMttr() {
    const by = (s) => S.stops.filter((x) => x.shift === s);
    const m = (arr) => avg(arr.map((x) => +x.stop_minutes));
    const day = m(by("주간")), night = m(by("야간")), all = m(S.stops);
    const ackD = median(S.resp.filter((x) => x.shift === "주간").map((x) => +x.ack_minutes));
    const ackN = median(S.resp.filter((x) => x.shift === "야간").map((x) => +x.ack_minutes));
    const lost = Math.round(sum(S.stops, (x) => x.lost_cells));
    const mx = Math.max(ackD, ackN, 1);
    $("mttr").innerHTML = `<div class="big"><div><small>MTTR 전체</small><b>${Math.round(all)}분</b></div><div><small>주간</small><b>${Math.round(day)}분</b></div><div class="n"><small>야간</small><b>${Math.round(night)}분</b></div></div>
      <div class="mini"><div class="row"><span title="중앙값">응답 · 주간</span><div class="bar"><i style="width:${(ackD / mx) * 100}%;background:var(--blue)"></i></div><span class="num">${Math.round(ackD)}분</span></div>
      <div class="row"><span title="중앙값">응답 · 야간</span><div class="bar"><i style="width:${(ackN / mx) * 100}%;background:var(--warn)"></i></div><span class="num">${Math.round(ackN)}분</span></div></div>
      <p>정지 ${fmt(S.stops.length)}회 · 정지 손실 <em>${fmt(lost)}셀</em> · 응답은 중앙값 · 야간이 <em>${Math.round(ackN - ackD)}분</em> 늦음 → 1차 무응답이면 2차 자동 호출</p>`;
  }

  function renderCalls() {
    if (!S.calls.length) { $("calls").innerHTML = '<div class="empty">상 알람 호출 기록이 없습니다</div>'; return; }
    $("calls").innerHTML = S.calls.map((a) => {
      const rows = S.callRows.filter((c) => c.alarm_id === a.alarm_id);
      const steps = [1, 2, 3].map((l) => {
        const c = rows.find((r) => r.call_level === l);
        const cls = c ? (c.responded_at ? "ack" : "sent") : "";
        const who = c ? (workers[c.worker_id] || {}).name || c.worker_id : "";
        return `<span class="${cls}">${l}차${who ? " · " + esc(who) : ""}${c && c.responded_at ? " ✓" : ""}</span>`;
      }).join("");
      return `<div class="call" data-id="${a.alarm_id}"><div class="t"><span>#${a.alarm_id} ${esc(a.message)}</span><span class="muted">${t(a.occurred_at)}</span></div><div class="steps">${steps}</div></div>`;
    }).join("");
    $("calls").querySelectorAll(".call").forEach((el) => (el.onclick = () => openAlarm(+el.dataset.id)));
  }

  // ---------------------------------------------------------------- 상세 창
  function drawer(kind, title, html) {
    $("dKind").textContent = kind; $("dTitle").textContent = title; $("dBody").innerHTML = html;
    $("drawer").classList.add("on"); $("scrim").classList.add("on"); $("drawer").setAttribute("aria-hidden", "false");
  }
  function closeDrawer() { $("drawer").classList.remove("on"); $("scrim").classList.remove("on"); $("drawer").setAttribute("aria-hidden", "true"); }
  $("dClose").onclick = closeDrawer; $("scrim").onclick = closeDrawer;
  document.addEventListener("keydown", (e) => e.key === "Escape" && closeDrawer());
  const kv = (pairs) => `<div class="kv">${pairs.map(([k, v]) => `<div><small>${k}</small><b>${v}</b></div>`).join("")}</div>`;
  const loading = (kind, title) => drawer(kind, title, '<div class="note">불러오는 중…</div>');
  function bindLots() { $("dBody").querySelectorAll("tr[data-lot]").forEach((tr) => (tr.onclick = () => openLot(tr.dataset.lot))); }

  function openShipments() {
    const rows = S.doneToday.slice().sort((a, b) => new Date(b.ended_at) - new Date(a.ended_at));
    const by = PROCESSES.map((p) => { const d = rows.filter((x) => x.process === p); return [p, d.length, sum(d, (x) => x.in_qty), sum(d, (x) => x.loss_qty), sum(d, (x) => x.out_qty)]; });
    drawer("Today", "오늘 공정별 실적", `${kv([["출하", fmt(shipped(S.doneToday)) + "셀"], ["목표 (지금까지)", fmt(planByNow()) + "셀"], ["Loss", fmt(sum(rows, (x) => x.loss_qty)) + "셀"]])}
      <table class="t"><tr><th>공정</th><th>LOT</th><th>In</th><th>Loss</th><th>Out</th></tr>${by.map((r) => `<tr class="clk" data-p="${r[0]}"><td>${r[0]}</td><td>${r[1]}</td><td>${fmt(r[2])}</td><td>${fmt(r[3])}</td><td>${fmt(r[4])}</td></tr>`).join("")}</table>
      <div><h3>최근 끝난 작업</h3><table class="t"><tr><th>종료</th><th>LOT</th><th>공정</th><th>설비</th><th>Out</th></tr>${rows.slice(0, 20).map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td>${hm(r.ended_at)}</td><td>${r.lot_id}</td><td>${r.process}</td><td>${r.equipment_id || "-"}</td><td>${fmt(r.out_qty)}</td></tr>`).join("")}</table></div>`);
    bindLots();
    $("dBody").querySelectorAll("tr[data-p]").forEach((tr) => (tr.onclick = () => openProcess(tr.dataset.p)));
  }

  function openDaily() {
    const rows = S.daily.filter((d) => d.day < kstDate(0)).reverse();
    drawer("Daily", "일별 마감 실적", `<table class="t"><tr><th>일자</th><th>투입</th><th>출하</th><th>B급 살림</th><th>외관 불량</th><th>파손</th><th>폐기</th><th>수율</th></tr>
      ${rows.map((d) => `<tr><td>${d.day}</td><td>${fmt(d.input_cells)}</td><td>${fmt(d.shipped)}</td><td>${fmt(d.b_grade)}</td><td>${fmt(d.defects)}</td><td>${fmt(d.breaks)}</td><td>${fmt(d.scrapped)}</td><td>${(+d.yield_pct).toFixed(2)}%</td></tr>`).join("")}</table>
      <div class="note">수율 = 출하 ÷ 투입 · B급으로 재작업해 살린 셀은 출하에 포함 · 열처리 투입일 기준</div>`);
  }

  async function openFurnace(furnace, seq) {
    loading("Heat run", `${furnace} · ${seq}순차`);
    const runs = await rest(`heat_run?select=heat_run_id,run_date,lot_id,started_at,ended_at&equipment_id=eq.${enc(furnace)}&seq=eq.${seq}&order=run_date.desc&limit=14`);
    const f = S.furnace.find((x) => x.furnace === furnace && x.seq === seq) || {};
    drawer("Heat run", `${furnace} · ${seq}순차`, `${kv([["최근 30일 셀", fmt(f.cells)], ["외관 불량", fmt(f.defects)], ["불량률", (+f.defect_pct || 0).toFixed(2) + "%"]])}
      <div><h3>최근 회차</h3><table class="t"><tr><th>일자</th><th>회차</th><th>원장 박스</th><th>투입</th><th>종료</th></tr>${runs.map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td>${r.run_date}</td><td>${r.heat_run_id}</td><td>${r.lot_id}</td><td>${r.started_at ? hm(r.started_at) : "-"}</td><td>${r.ended_at ? hm(r.ended_at) : "진행 중"}</td></tr>`).join("")}</table></div>
      <div class="note">반품이 들어오면 현장 화면 [클레임 · 반품 관리]에서 "열처리 회차" 기준으로 같은 회차 셀을 묶어 봅니다.</div>`);
    bindLots();
  }

  function openRework() {
    const bw = S.bwait, rl = S.rlots;
    drawer("B급", "B급 대기 · REWORK LOT", `${kv([["B급 대기", fmt(sum(bw, (x) => x.cells)) + "셀"], ["진행 중 REWORK LOT", rl.filter((r) => r.status !== "완료").length + "개"], ["구성 조건", "100셀 (지그 1개)"]])}
      <div class="note">포장검사 B급(얼룩 · 이물 · 필름 불량)은 새 QR 없이 B급 대기로 분리 → 원래 LOT은 기다리지 않고 출하 → 같은 모델끼리 100셀을 채워 REWORK LOT(R-YYMMDD-NN) → 이전 QR 스캔 · 지그 1개 → 세정 → 필름포장(새 QR) → 포장검사 → 출하. 출하 수량은 원래 LOT의 수주로. 100셀 전에 돌리는 것은 예외라 [생산관리] 승인과 사유가 남습니다.</div>
      <div><h3>B급 대기 (모델별)</h3>${bw.length ? `<table class="t"><tr><th>모델</th><th>셀</th><th>가장 오래</th><th>상태</th></tr>${bw.map((x) => `<tr><td>${x.model_id}</td><td>${fmt(x.cells)}</td><td>${t(x.oldest)} (${ago(x.oldest)})</td><td>${x.ready ? '<b style="color:var(--warn)">구성 가능</b>' : `${x.cells}/100 · ${x.to_full}셀 남음${x.overdue ? ` · <b style="color:var(--warn)">${x.age_days}일째</b>` : ""}`}</td></tr>`).join("")}</table>` : '<div class="note">B급 대기 셀 없음</div>'}</div>
      <div><h3>REWORK LOT</h3>${rl.length ? `<table class="t"><tr><th>LOT</th><th>모델</th><th>공정</th><th>셀</th><th>스캔</th><th>출하</th><th>다시 B급</th><th>폐기</th><th>원래 LOT</th><th>100셀 전 승인</th></tr>${rl.map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td><b>${r.lot_id}</b></td><td class="nw">${r.model_id}</td><td class="nw">${r.status}</td><td>${r.cells}</td><td>${r.scanned}</td><td>${r.shipped}</td><td>${r.bgrade_again}</td><td>${r.scrapped}</td><td>${esc(r.from_lots || "-")}</td><td>${r.early_by ? esc(r.early_by + " · " + r.early_reason) : "-"}</td></tr>`).join("")}</table>` : '<div class="note">아직 구성된 REWORK LOT이 없습니다</div>'}</div>`);
    bindLots();
  }
  async function openHolds() {
    loading("품질 HOLD", "품질 확인 대기 LOT · 셀");
    const [rows, past] = await Promise.all([
      rest("v_quality_hold?select=*&released_at=is.null&order=held_at.desc,lot_id"),
      rest("v_quality_hold?select=*&released_at=not.is.null&order=released_at.desc&limit=15")]);
    drawer("품질 HOLD", "품질 확인 대기 LOT · 셀", `${kv([["HOLD 중", rows.length + "건"], ["셀", fmt(sum(rows, (r) => r.cells)) + "셀"], ["원인", new Set(rows.map((r) => r.reason)).size + "건"]])}
      <div class="note">클레임을 접수하면 의심 셀 중 사내 재공이, 열처리 온도가 벗어나면 로에 있던 LOT이 자동으로 HOLD 됩니다. LOT HOLD는 작업 시작 · 스캔 · 출하가 막히고, 셀 HOLD(B급 대기)는 REWORK LOT 구성에서 빠집니다. 해제는 [품질] 승인 + 사유.</div>
      <div><h3>지금 HOLD</h3>${rows.length ? `<table class="t"><tr><th>원인</th><th>LOT</th><th>구분</th><th>공정</th><th>셀</th><th>HOLD 시작</th></tr>${rows.map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td class="nw">${r.reason}</td><td><b>${r.lot_id}</b></td><td>${r.kind === "LOT" ? (r.lot_type === "REWORK" ? "REWORK LOT" : "LOT") : "B급 대기 셀"}</td><td>${r.lot_status}</td><td>${fmt(r.cells)}</td><td>${t(r.held_at)}</td></tr>`).join("")}</table>` : '<div class="note">HOLD 중인 것이 없습니다</div>'}</div>
      <div><h3>해제 이력</h3>${past.length ? `<table class="t"><tr><th>원인</th><th>LOT</th><th>셀</th><th>해제</th><th>승인자</th><th>사유</th></tr>${past.map((r) => `<tr><td class="nw">${r.reason}</td><td>${r.lot_id}</td><td>${fmt(r.cells)}</td><td>${t(r.released_at)}</td><td>${esc(r.released_by || "-")}</td><td>${esc(r.release_reason)}</td></tr>`).join("")}</table>` : '<div class="note">해제 이력 없음</div>'}</div>`);
    bindLots();
  }
  function openFaults() {
    const f = S.faults, n = (st) => f.filter((x) => x.status === st).length;
    drawer("고장 접수", "미완료 고장 접수", `${kv([["접수", n("접수") + "건"], ["조치 중", n("조치 중") + "건"], ["위험 신호", f.filter((x) => x.safety).length + "건"]])}
      <div class="note">사람 다침 · 끼임 · 감전 · 쓰러짐이 맨 앞에 옵니다. 이 넷과 타는 냄새 · 가스 냄새 · 연기 · 불꽃 · 누출은 분류 · 긴급도와 상관없이 상 알람 + 당직 호출입니다. 완료된 접수는 여기서 빠집니다.</div>
      ${f.length ? `<table class="t"><tr><th>접수</th><th>상태</th><th>설비</th><th>내용</th><th>분류 → 담당</th><th>긴급도</th></tr>${f.map((x) => `<tr class="clk" data-eq="${x.equipment_id || ""}"><td class="nw">${t(x.reported_at)}</td><td class="nw" style="color:${x.status === "접수" ? "var(--warn)" : "var(--ok)"}">${x.status}</td><td>${x.equipment_id || "-"}</td><td>${x.safety ? `<b style="color:var(--bad)">[${x.safety_words.join(" · ")}]</b> ` : ""}${esc(x.comment)}</td><td>${x.category} → ${x.team}</td><td>${Math.round((+x.urgency || 0) * 100)}%</td></tr>`).join("")}</table>` : '<div class="note">남은 접수가 없습니다</div>'}`);
    $("dBody").querySelectorAll("tr[data-eq]").forEach((tr) => (tr.onclick = () => tr.dataset.eq && openEquip(tr.dataset.eq)));
  }
  const ago = (iso) => { if (!iso) return "-"; const m = mins(iso); return m < 60 ? `${m}분 전` : m < 1440 ? `${Math.floor(m / 60)}시간 전` : `${Math.floor(m / 1440)}일 전`; };
  async function openJigList(status) {
    loading("Jig", `${status} 지그`);
    const rows = await rest(`v_jig_status?select=*&status=eq.${enc(status)}&order=status_since.asc`);
    const longest = rows[0];
    const NOTE = {
      "사용 금지": "틀어짐 검사 불합격 → 즉시 격리 · [생산기술]이 수리/폐기 결정 · 폐기는 [생산관리] 최종 승인",
      "수리 중": "[생산기술]이 수리로 결정 → 보전 수리실 · 끝나면 [품질] 재검사",
      "폐기": "[생산관리] 승인으로 폐기된 지그 · 같은 수만큼 새 지그가 입고 검사로 들어옴",
      "검사 대기": "세척은 끝났고 치수(틀어짐) 검사를 기다리는 중 · 오래 기다린 지그가 위",
      "세척 대기": "필름포장 뒤 지그에서 셀을 내리고 세척을 기다리는 중",
      "세척 중": "세정기(CL-01)에서 세척 중 · 약 30분",
      "사용 가능": "검사 합격 · 가공에 바로 투입 가능 (사용 횟수 적은 지그부터 씀)",
      "사용 중": "셀을 싣고 라인 위에 있는 지그",
    };
    drawer("Jig", `${status} 지그 ${fmt(rows.length)}개`, `${kv([["개수", fmt(rows.length)], ["가장 오래", longest ? `${longest.carrier_id} · ${ago(longest.status_since)}` : "-"], ["평균 사용 횟수", rows.length ? Math.round(avg(rows.map((r) => r.use_count))) + "회" : "-"]])}
      <div class="note">${NOTE[status] || ""}</div>
      ${rows.length ? `<table class="t"><tr><th>지그</th><th>모델</th><th>지금 위치</th><th>이 상태가 된 때</th><th>마지막 사용</th><th>사용</th><th>판정 · 처리</th></tr>
        ${rows.map((r) => `<tr class="clk" data-j="${r.carrier_id}"><td><b>${r.carrier_id}</b></td>
          <td>${r.model_now ? `<b>${r.model_now}</b><br><span class="muted" style="margin:0">적용 중</span>` : r.last_model ? `${r.last_model}<br><span class="muted" style="margin:0">마지막 적용</span>` : "-"}</td>
          <td>${esc(r.location || "-")}</td>
          <td>${t(r.status_since)}<br><span class="muted" style="margin:0">${ago(r.status_since)}</span></td>
          <td>${r.last_lot ? `${r.last_lot}${r.last_furnace ? " · " + r.last_furnace : ""}<br><span class="muted" style="margin:0">${t(r.last_used_at)}</span>` : "-"}</td>
          <td>${r.use_count}회${r.use_count >= 150 ? " ⚠" : ""}</td>
          <td><span style="color:${r.last_result === "불합격" ? "var(--bad)" : "var(--ink2)"}">${r.skew_mm != null ? (+r.skew_mm).toFixed(2) + "mm" : "-"}${r.last_result ? " · " + r.last_result : ""}</span>
            ${r.inspector ? `<br><span class="muted" style="margin:0">점검 ${esc(r.inspector)}</span>` : ""}
            ${r.disp_status ? `<br><b style="color:${r.disp_status.includes("대기") ? "var(--warn)" : "var(--ink2)"}">${r.disp_status}</b>` : ""}
            ${r.decided_by ? `<br><span class="muted" style="margin:0">결정 ${esc(r.decided_by)} · ${r.decision}</span>` : ""}
            ${r.scrap_approver ? `<br><span class="muted" style="margin:0">폐기 승인 ${esc(r.scrap_approver)} · ${t(r.scrap_approved_at)}</span>` : ""}</td></tr>`).join("")}</table>` : '<div class="note">해당 지그가 없습니다</div>'}`);
    $("dBody").querySelectorAll("tr[data-j]").forEach((tr) => (tr.onclick = () => openJig(tr.dataset.j)));
  }

  function openJigFleet(filter = null) {
    let f = filter;
    const draw = () => {
      const n = S.jigs.length;
      const cnt = Object.fromEntries(JIG.map(([s]) => [s, S.jigs.filter((j) => j.status === s).length]));
      drawer("Jig", `지그 ${fmt(n)}개`, `<div class="stackbar">${JIG.map(([s, c]) => cnt[s] ? `<span title="${s} ${cnt[s]}" style="width:${(cnt[s] / n) * 100}%;background:${c}"></span>` : "").join("")}</div>
        <div class="jlegend">${JIG.map(([s, c]) => `<span data-s="${s}" class="${f && f !== s ? "off" : ""}"><i style="background:${c}"></i>${s} <b>${cnt[s]}</b></span>`).join("")}<span data-s="" class="${f ? "" : "off"}">⟲ 전체</span></div>
        <div class="jiggrid">${S.jigs.map((j) => `<i data-id="${j.carrier_id}" title="${j.carrier_id} · ${j.status} · 사용 ${j.use_count}회" class="${j.use_count >= 150 ? "worn" : ""} ${f && j.status !== f ? "dim" : ""}" style="background:${JIG_COLOR[j.status] || "#555"}"></i>`).join("")}</div>
        <div class="note">칸 하나 = 지그 1개 · 흰 테두리 = 사용 150회↑ (파손 위험) · 누르면 좌석판</div>`);
      $("dBody").querySelectorAll(".jlegend span").forEach((el) => (el.onclick = () => { f = el.dataset.s && f !== el.dataset.s ? el.dataset.s : null; draw(); }));
      $("dBody").querySelector(".jiggrid").onclick = (ev) => { const id = ev.target.dataset && ev.target.dataset.id; if (id) openJig(id); };
    };
    draw();
  }

  async function openJig(id) {
    loading("Jig", id);
    const [[j], seats, insp, brk] = await Promise.all([
      rest(`v_jig_status?select=*&carrier_id=eq.${enc(id)}`),
      rest(`v_carrier_seats?select=row_no,col_no,cell_id,lot_id&carrier_id=eq.${enc(id)}`),
      rest(`jig_inspection?select=inspected_at,skew_mm,result,model_id,inspector_id&carrier_id=eq.${enc(id)}&order=inspected_at.desc&limit=5`),
      rest(`break_log?select=occurred_at,row_no,col_no,cell_id,equipment_id&carrier_id=eq.${enc(id)}&order=occurred_at.desc&limit=5`),
    ]);
    const occ = Object.fromEntries(seats.map((s) => [`${s.row_no}-${s.col_no}`, s.cell_id]));
    let grid = '<div class="h"></div>' + [...Array(10)].map((_, c) => `<div class="h">${c + 1}</div>`).join("");
    for (let r = 1; r <= 10; r++) {
      grid += `<div class="h">${r}</div>`;
      for (let c = 1; c <= 10; c++) { const cid = occ[`${r}-${c}`]; grid += cid ? `<div class="c" title="${cid}">${cid.split("-").slice(-2).join("-")}</div>` : `<div class="c e" title="빈 좌석">·</div>`; }
    }
    const lot = seats[0] && seats[0].lot_id;
    drawer("Jig", id, `${kv([["상태", `<span style="color:${JIG_COLOR[j.status]}">${j.status}</span>`], ["지금 위치", esc(j.location || "-")], ["이 상태가 된 때", `${t(j.status_since)} (${ago(j.status_since)})`]])}
      ${kv([["적용 모델", j.model_now ? `${j.model_now} (적용 중)` : j.last_model ? `${j.last_model} (마지막)` : "-"], ["마지막 사용", j.last_lot ? `${j.last_lot} · ${j.last_furnace || "-"}` : "-"], ["마지막 사용 시각", t(j.last_used_at)]])}
      ${j.last_result ? kv([["최근 검사", `${(+j.skew_mm).toFixed(2)}mm · <span style="color:${j.last_result === "불합격" ? "var(--bad)" : "var(--ok)"}">${j.last_result}</span>${j.inspected_model ? ` · ${j.inspected_model} 적용 후` : ""}`], ["판정 [품질]", esc(j.inspector || "-")], ["처리", j.disp_status ? `<span style="color:${j.disp_status.includes("대기") ? "var(--warn)" : "var(--ink2)"}">${j.disp_status}</span>` : (j.last_result === "합격" ? "판정으로 종료" : "-")]]) : ""}
      ${j.decided_by ? kv([["결정 [생산기술]", `${esc(j.decided_by)} · ${j.decision}<br><span class="muted" style="margin:0">${t(j.decided_at)}</span>`], ["수리 [보전]", j.repaired_by ? `${esc(j.repaired_by)}<br><span class="muted" style="margin:0">${t(j.repaired_at)}</span>` : "-"], ["폐기 승인 [생산관리]", j.scrap_approver ? `${esc(j.scrap_approver)}<br><span class="muted" style="margin:0">${t(j.scrap_approved_at)}</span>` : (j.decision === "폐기" ? '<span style="color:var(--warn)">승인 대기</span>' : "-")]]) : ""}
      ${kv([["사용 횟수", `${j.use_count}회${j.use_count >= 150 ? " ⚠" : ""}`], ["검사 시각", t(j.last_inspected_at)], ["기준", "틀어짐 1.00mm 이하"]])}
      ${seats.length ? `<div><h3>좌석판 · LOT <a href="#" id="jLot" style="color:var(--acc)">${lot}</a> · 셀 ${seats.length}/100</h3><div class="seat">${grid}</div><div class="note" style="margin-top:6px">행 = 원장 · 열 = 원장 안 위치 · 주황 점선 = 파손으로 비게 된 좌석</div></div>` : '<div class="note">지금은 셀이 앉아 있지 않은 지그입니다.</div>'}
      <div><h3>틀어짐 검사 (기준 1.00mm)</h3>${insp.length ? `<table class="t"><tr><th>시각</th><th>모델</th><th>틀어짐</th><th>판정</th><th>판정자 [품질]</th></tr>${insp.map((i) => `<tr><td>${t(i.inspected_at)}</td><td>${i.model_id || "-"}</td><td>${(+i.skew_mm).toFixed(2)}mm</td><td style="color:${i.result === "합격" ? "var(--ok)" : "var(--bad)"}">${i.result}</td><td>${esc((workers[i.inspector_id] || {}).name || i.inspector_id || "-")}</td></tr>`).join("")}</table>` : '<div class="note">기록 없음</div>'}</div>
      <div><h3>파손 이력</h3>${brk.length ? `<table class="t"><tr><th>시각</th><th>좌석</th><th>설비</th><th>셀</th></tr>${brk.map((b) => `<tr><td>${t(b.occurred_at)}</td><td>${b.row_no}-${b.col_no}</td><td>${b.equipment_id || "-"}</td><td>${b.cell_id || "-"}</td></tr>`).join("")}</table>` : '<div class="note">파손 없음</div>'}</div>`);
    const a = $("jLot"); if (a) a.onclick = (e) => { e.preventDefault(); openLot(lot); };
  }

  function spareSteps(id) {
    const r = spareOf(id) || {}, on = (v) => (v ? `<b style="color:var(--ok)">✓ ${t(v)}</b>` : '<span style="color:var(--mut)">아직</span>');
    return `<div><h3>예비 설비 투입 순서 · 지금 ${r.state || "예비 대기"}</h3><table class="t"><tr><th>순서</th><th>담당</th><th>완료</th></tr>
      <tr><td>1 투입 승인</td><td>[생산관리]</td><td>${on(r.approved_at)}</td></tr><tr><td>2 PM</td><td>[보전]</td><td>${on(r.state === "PM 대기" ? null : r.pm_at)}</td></tr>
      <tr><td>3 시료 확인 · 승인</td><td>[품질]</td><td>${on(r.qa_at)}</td></tr></table>${r.reason ? `<div class="note">사유 · ${esc(r.reason)}</div>` : ""}</div>`;
  }

  async function openEquip(id) {
    const e = S.eq.find((x) => x.equipment_id === id) || { name: id };
    loading("Equipment", e.name);
    const [ev, al, fr] = await Promise.all([
      rest(`equipment_event?select=occurred_at,from_status,to_status,reason&equipment_id=eq.${enc(id)}&order=occurred_at.desc&limit=10`),
      rest(`alarm?select=alarm_id,grade,message,status,occurred_at,acked_at&equipment_id=eq.${enc(id)}&order=occurred_at.desc&limit=6`),
      rest(`fault_report?select=comment,category,team,urgency,reported_at,status&equipment_id=eq.${enc(id)}&order=reported_at.desc&limit=5`),
    ]);
    const cur = S.queue.filter((q) => q.equipment_id === id && q.work_status !== "대기");
    const d = S.doneToday.filter((x) => x.equipment_id === id);
    drawer("Equipment", `${e.name} (${id})`, `${kv([["상태", standby(e) ? `<span style="color:var(--mut)">${dead(e) ? "미사용" : (spareOf(id) || {}).state || "예비 대기"}</span>` : `<span style="color:var(--${LAMP[e.status] || "ok"})">${e.status}</span>`], ["공정", `${e.process} · ${dead(e) ? "안 씀" : e.spare ? "예비" : e.recipe ? `${mshort(e.models)} 조건 ${e.recipe}℃` : e.models ? mshort(e.models) + " 전용" : "공용"}`], ["오늘 처리", `${d.length} LOT · ${fmt(sum(d, (x) => x.out_qty))}셀`]])}
      ${S.stopl.filter((r) => r.equipment_id === id).map((r) => `<div><h3>멈춘 설비 안의 LOT · ${r.state}</h3><div class="note">${r.lot_id} · ${fmt(r.cells)}셀 · ${r.next_dept ? `다음은 [${r.next_dept}] ${r.state === "승인 대기" ? "폐기 승인" : r.state === "설비 배정 대기" ? "보낼 설비 배정" : "의견 (폐기 / 계속 / 재투입)"}` : "복구되면 이어서 작업"}${r.reason ? `<br>근거 · ${esc(r.reason)}` : ""}</div></div>`).join("")}
      ${e.spare ? spareSteps(id) : dead(e) ? '<div class="note">보유한 설비지만 지금 구성(12대)에서는 쓰지 않습니다 · LOT을 넣으면 DB가 막습니다</div>' : ""}
      ${cur.length ? `<div><h3>작업 중</h3><table class="t"><tr><th>LOT</th><th>상태</th><th>작업자</th><th>경과</th></tr>${byBox(cur).map((c) => `<tr class="clk" data-lot="${c.lot_id}"><td class="nw">${c.label}</td><td>${c.work_status}</td><td>${c.worker_name || "-"}</td><td>${dur(c.elapsed_min)}</td></tr>`).join("")}</table></div>` : '<div class="note">지금 작업 중인 LOT 없음</div>'}
      <div><h3>알람</h3>${al.length ? `<table class="t"><tr><th>#</th><th>등급</th><th>내용</th><th>상태</th><th>발생</th></tr>${al.map((a) => `<tr class="clk" data-al="${a.alarm_id}"><td>${a.alarm_id}</td><td>${a.grade}</td><td>${esc(a.message)}</td><td>${a.status}</td><td>${t(a.occurred_at)}</td></tr>`).join("")}</table>` : '<div class="note">알람 없음</div>'}</div>
      <div><h3>현장 고장 접수</h3>${fr.length ? `<table class="t"><tr><th>접수</th><th>상태</th><th>내용</th><th>분류 → 담당</th><th>긴급도</th></tr>${fr.map((f) => `<tr><td>${t(f.reported_at)}</td><td>${f.status}</td><td>${esc(f.comment)}</td><td>${f.category} → ${f.team}</td><td>${Math.round((+f.urgency || 0) * 100)}%</td></tr>`).join("")}</table>` : '<div class="note">접수 없음</div>'}</div>
      <div><h3>상태 변경 이력</h3>${ev.length ? `<table class="t"><tr><th>시각</th><th>변경</th><th>사유</th></tr>${ev.map((x) => `<tr><td>${t(x.occurred_at)}</td><td>${x.from_status || "-"} → ${x.to_status}</td><td>${esc(x.reason || "")}</td></tr>`).join("")}</table>` : '<div class="note">이력 없음</div>'}</div>`);
    bindLots();
    $("dBody").querySelectorAll("tr[data-al]").forEach((tr) => (tr.onclick = () => openAlarm(+tr.dataset.al)));
  }

  const gone = (f) => rest(`lot_cancel?select=lot_id,reason&${f}`).catch(() => []);                  // 입고를 취소한 LOT (표가 아직 없으면 빈 것으로)
  async function openLot(id) {
    loading("LOT", id);
    const all = await rest(`lot?select=lot_id,model_id,order_no,status,hold,created_at,box_id,jig_no&or=(lot_id.eq.${enc(id)},box_id.eq.${enc(id)})&order=lot_id`);
    if (all.length && all[0].lot_id !== id) return openBox(id, all);
    const [[l], hist, cells, [off]] = await Promise.all([
      Promise.resolve(all),
      rest(`v_work_done?select=process,equipment_id,worker_name,started_at,ended_at,work_min,in_qty,loss_qty,out_qty&lot_id=eq.${enc(id)}&order=started_at`),
      rest(`cell?select=status&lot_id=eq.${enc(id)}`),
      gone(`lot_id=eq.${enc(id)}`),
    ]);
    const q = S.queue.find((x) => x.lot_id === id);
    const cnt = {}; cells.forEach((c) => (cnt[c.status] = (cnt[c.status] || 0) + 1));
    drawer("LOT", id, `${kv([["모델 · 수주", `${l.model_id} · ${l.order_no || "-"}`], ["현재 공정", `${off ? `입고 취소 (${esc(off.reason)})` : l.status}${q ? " · " + (q.qhold ? "품질 HOLD (" + q.qhold_claims + ")" : q.work_status) : ""}`], ["입고", t(l.created_at)]])}
      ${l.jig_no ? `<div class="note">원장 박스 <a href="#" id="lBox" style="color:var(--acc)">${l.box_id}</a>의 ${l.jig_no}번 지그 · 셀 ID는 박스 · 지그 · 행 · 열</div>` : ""}
      ${kv([["정상·출하", fmt((cnt["정상"] || 0) + (cnt["출하"] || 0))], ["불량 (판정 전)", fmt(cnt["불량"] || 0)], ["파손·폐기", fmt((cnt["파손"] || 0) + (cnt["폐기"] || 0))]])}
      <div><h3>공정 이력</h3>${hist.length ? `<table class="t"><tr><th>공정</th><th>설비</th><th>작업자</th><th>시작</th><th>분</th><th>In</th><th>Loss</th><th>Out</th></tr>${hist.map((h) => `<tr><td>${h.process}</td><td>${h.equipment_id || "-"}</td><td>${esc(h.worker_name || "-")}</td><td>${t(h.started_at)}</td><td>${h.work_min ?? "-"}</td><td>${fmt(h.in_qty)}</td><td>${fmt(h.loss_qty)}</td><td>${fmt(h.out_qty)}</td></tr>`).join("")}</table>` : '<div class="note">끝난 공정이 아직 없습니다</div>'}</div>`);
    const b = $("lBox"); if (b) b.onclick = (e) => { e.preventDefault(); openLot(l.box_id); };
  }
  // 원장 박스: 지그 5개(LOT 5개)가 지금 어디에 있는지
  async function openBox(id, lots) {
    const [load, done, [bx], off] = await Promise.all([
      rest(`v_heat_run_load?select=lot_id,equipment_id,seq,slot_no,carrier_id,cells,breaks,defects&box_id=eq.${enc(id)}`),
      rest(`v_work_done?select=lot_id,process,out_qty,loss_qty,started_at,ended_at&lot_id=in.(${lots.map((x) => `"${x.lot_id}"`).join(",")})`),
      rest(`raw_box?select=cust_box_no&box_id=eq.${enc(id)}`),
      gone(`box_id=eq.${enc(id)}`),
    ]);
    const P = PROCESSES.map((p) => ({ p, d: done.filter((x) => x.process === p) })).filter((x) => x.d.length), mn = (a, k, f) => a.map((x) => x[k]).sort((x, y) => f * (new Date(x) - new Date(y)))[0];
    const live = lots.length - off.length;
    drawer("원장 박스", id, `${kv([["고객 박스 번호", bx ? bx.cust_box_no : "-"], ["모델 · 수주", `${lots[0].model_id} · ${lots[0].order_no || "-"}`], ["LOT (지그)", `${live}개${off.length ? ` · 입고 취소 ${off.length}개` : ""}`], ["입고", t(lots[0].created_at)]])}
      <div><h3>LOT별 비교</h3><table class="t"><tr><th>LOT</th><th>지금 공정</th><th>열처리</th><th>지그</th><th>파손</th><th>외관 불량</th></tr>${lots.map((l) => { const h = load.find((x) => x.lot_id === l.lot_id) || {}, q = S.queue.find((x) => x.lot_id === l.lot_id);
        return `<tr class="clk" data-lot="${l.lot_id}"><td class="nw">${l.lot_id}</td><td>${off.some((x) => x.lot_id === l.lot_id) ? "입고 취소" : l.status}${q ? " · " + (q.qhold ? "품질 HOLD" : q.work_status) : ""}</td><td class="nw">${h.equipment_id ? `${h.equipment_id} ${h.seq}순차${h.slot_no ? ` · ${h.slot_no}번 자리` : ""}` : "-"}</td><td>${h.carrier_id || "-"}</td><td>${h.cells ? fmt(h.breaks) : "-"}</td><td>${h.cells ? fmt(h.defects) : "-"}</td></tr>`; }).join("")}</table></div>
      <div><h3>공정 이력 (LOT ${live}개 합계)</h3>${P.length ? `<table class="t"><tr><th>공정</th><th>끝난 LOT</th><th>첫 시작</th><th>마지막 종료</th><th>Loss</th><th>Out</th></tr>${P.map((x) => `<tr><td>${x.p}</td><td>${x.d.length} / ${live}</td><td>${t(mn(x.d, "started_at", 1))}</td><td>${x.d.length === live ? t(mn(x.d, "ended_at", -1)) : "-"}</td><td>${fmt(sum(x.d, (y) => y.loss_qty))}</td><td>${fmt(sum(x.d, (y) => y.out_qty))}</td></tr>`).join("")}</table>` : '<div class="note">끝난 공정이 아직 없습니다</div>'}</div>`);
    bindLots();
  }

  // 공정 앞에 서 있는 LOT: 몇 시간째인지 · 다음에 어디로 들어가는지
  function openErp() {
    drawer("ERP", "MES · ERP 수량 대조", `<table class="t"><tr><th>재고</th><th>모델</th><th>MES</th><th>ERP</th><th>차이</th><th>전송 실패</th></tr>${S.erpdiff.map((r) => `<tr><td>${r.item}</td><td>${mshort(r.model_id)}</td><td>${fmt(r.mes_qty)}</td><td>${fmt(r.erp_qty)}</td><td><b style="color:var(--warn)">${r.diff > 0 ? "+" : ""}${fmt(r.diff)}</b></td><td>${r.failed_tx || "-"}</td></tr>`).join("")}</table>
      <div class="note">매일 00:10에 실물(셀을 직접 센 수)과 ERP가 받은 전송의 합을 맞춰 봅니다. 재전송은 현장 화면 [재고 · ERP 대조 관리]에서 하고, 같은 건은 두 번 들어가지 않습니다.</div>`);
  }
  let planP = "포장·출하";
  function renderPlan() {
    const now = prodHour(new Date().toISOString()), rows = S.plan.filter((r) => r.process === planP);
    if (!$("planT")) $("plan").innerHTML = `<div class="plang"><div><div id="planT"></div><div id="planD" class="pland"></div></div>
      <div><div id="planC" class="chart"></div><div class="tlegend"><span><i style="background:var(--blue);height:9px;width:10px"></i>실적</span><span><i style="background:var(--acc)"></i>목표 (투입 계획 + 공정 표준시간)</span></div></div></div>`;
    $("planSeg").innerHTML = PROCESSES.map((p) => `<button data-p="${p}" class="${p === planP ? "on" : ""}">${p}</button>`).join("");
    $("planSeg").querySelectorAll("button").forEach((b) => (b.onclick = () => { planP = b.dataset.p; renderPlan(); }));
    const T = (k) => sum(rows, (r) => r[k]), all = { model_id: "합계", plan_lots: T("plan_lots"), plan_cells: T("plan_cells"), target_now: T("target_now"), actual: T("actual") };
    const lateOf = (r) => S.late.filter((x) => x.process === planP && (r === all || x.model_id === r.model_id)).length;
    const st = (r) => { const n = lateOf(r); return n ? ["warn", `지연 ${n} 박스`] : !r.target_now && !r.actual ? ["wait", "예정"] : r.actual < r.target_now * 0.97 ? ["wait", "진행 중"] : ["ok", "정상"]; };
    $("planT").innerHTML = `<table class="t plan-t"><tr><th>제품</th><th>계획</th><th>지금 목표</th><th>실적</th><th>하루 달성</th><th>상태</th></tr>${rows.concat([all]).map((r) => { const [c, l] = st(r), p = r.plan_cells ? (r.actual / r.plan_cells) * 100 : 0;
      return `<tr class="${r === all ? "sum" : ""}"><td>${r === all ? "합계" : mshort(r.model_id)}</td><td>${r.plan_lots} 박스<small>${fmt(r.plan_cells)}</small></td><td>${fmt(r.target_now)}</td><td><b>${fmt(r.actual)}</b></td><td><div class="prog ${p >= 95 ? "ok" : ""}"><i style="width:${Math.min(100, p)}%"></i></div>${p.toFixed(0)}%</td><td><span class="pst ${c}">${l}</span></td></tr>`; }).join("")}</table>`;
    const H = Array.from({ length: 24 }, (_, h) => { const x = S.planh.filter((r) => r.process === planP && r.h === h); return { h, t: sum(x, (r) => r.target), a: sum(x, (r) => r.actual) }; });
    const W = Math.max(300, $("planC").clientWidth || 640), Hh = 210, P = { l: 46, r: 8, t: 20, b: 24 }, mx = Math.max(500, ...H.map((x) => Math.max(x.t, x.a))) * 1.1, bw = (W - P.l - P.r) / 24;
    const y = (v) => Hh - P.b - (v / mx) * (Hh - P.t - P.b), step = niceStep(mx, 4), ev = bw < 22 ? 3 : 1;
    let g = ""; for (let v = 0; v <= mx; v += step) g += `<line class="ax" x1="${P.l}" x2="${W - P.r}" y1="${y(v)}" y2="${y(v)}"/><text class="tx" x="${P.l - 7}" y="${y(v) + 4}" text-anchor="end">${fmt(v)}</text>`;
    $("planC").innerHTML = `<svg viewBox="0 0 ${W} ${Hh}" width="100%" height="${Hh}" role="img" aria-label="${planP} 시간당 목표와 실적">${g}${H.map((x) => { const X = P.l + bw * x.h, w = Math.max(4, bw * 0.6), late = x.h + 1 <= now && x.t && x.a < x.t * 0.97;
      return `${x.a ? `<rect class="pa" x="${X + (bw - w) / 2}" y="${y(x.a)}" width="${w}" height="${Hh - P.b - y(x.a)}" rx="3"/>${bw >= 22 ? `<text class="val" x="${X + bw / 2}" y="${y(Math.max(x.a, x.t)) - 6}" text-anchor="middle">${fmt(x.a)}</text>` : ""}` : ""}${x.t ? `<line class="pt" x1="${X + 1}" x2="${X + bw - 1}" y1="${y(x.t)}" y2="${y(x.t)}"/>` : ""}${x.h % ev === 0 ? `<text class="tx" x="${X + bw / 2}" y="${Hh - 7}" text-anchor="middle">${hh(x.h)}</text>` : ""}<rect class="hit" x="${X}" y="${P.t}" width="${bw}" height="${Hh - P.t - P.b}" ${tipOf(`${hh(x.h)}시대 · 목표 ${fmt(x.t)} · 실적 ${x.h <= now ? fmt(x.a) : "-"}`)}/>`; }).join("")}
      <line class="nowl" x1="${P.l + bw * Math.min(24, now)}" x2="${P.l + bw * Math.min(24, now)}" y1="${P.t}" y2="${Hh - P.b}"/></svg>`;
    const by = {}; S.pland.forEach((r) => { (by[r.plan_date] ||= []).push(r); });
    $("planD").innerHTML = Object.entries(by).slice(0, 4).map(([d, r], i) => `<span class="${i ? "" : "on"}"><small>${i ? md(d) : "오늘 " + md(d)}${r[0].frozen ? " · 확정" : ""}</small><b>${sum(r, (x) => x.lots + x.makeup_lots)} 박스</b><small>${r.map((x) => `${mshort(x.model_id)} ${x.lots + x.makeup_lots}`).join(" · ")}</small></span>`).join("");
  }
  function openEntry() {
    const all = S.entry.find((d) => d.process === "전체");
    drawer("Entry", "입력 방법별 비율 · 최근 7일", `<table class="t"><tr><th>공정</th><th>입력</th><th>수동 입력</th><th>비율</th></tr>${PROCESSES.concat(["세정"]).map((p) => S.entry.find((d) => d.process === p)).filter(Boolean).concat(all ? [all] : []).map((r) => `<tr><td>${r.process}</td><td>${fmt(r.entries)}</td><td>${fmt(r.hand)}</td><td>${(+r.hand_pct).toFixed(1)}%</td></tr>`).join("")}</table>
      <div class="note">작업 시작 · 종료는 LOT 바코드 스캔, 불량은 검사기가 셀별(지그 좌석 / QR)로 보냅니다. 손으로 넣을 때는 사유가 있어야 저장됩니다.</div>`);
  }
  function openMakeup(m) {
    drawer("Make-up", `${m.order_no} 보충 투입`, `${kv([["폐기한 LOT", m.scrap_lot_id], ["폐기 셀", fmt(m.cells)], ["상태", m.status]])}
      ${kv([["납기", dueTxt(m.due_date)], ["수주 잔량", fmt(m.remaining)], ["그중 재공", fmt(m.wip)]])}
      <div class="note">${m.status === "계획 대기" ? "다음은 [생산관리] · 현장 화면 [생산계획 관리]에서 다음 계획에 넣습니다" : `${md(m.plan_date)} 계획에 보충 투입 추가됨 · 그날 [원장 입고 입력]에서 같은 수주 번호로 입고합니다`}</div>`);
  }
  function openSafety(r) {
    drawer("Safety", r.kind, `${kv([["내용", esc(r.title)], ["다음 담당", "[" + esc(r.next_dept) + "]"], ["시각", t(r.at)]])}<div class="note">${esc(r.detail)}</div>
      <div class="note">현장 화면 ${r.kind === "점검 이상" ? "[작업 전 확인 입력]에서 [보전]이 조치하고 다시 점검하면 작업을 시작할 수 있습니다" : r.kind === "횡단보도" ? "[보행자 안전 관리]에서 [안전]이 정합니다: 조치함 · 예산 올림 · 보류(그동안 할 임시 조치와 다시 볼 날 필수)" : "[아차사고 · 개선 조치 관리]에서 진행합니다"}</div>`);
  }
  function openRepack(r) {
    drawer("Repack", `${r.order_no} 재포장`, `${kv([["지금", r.old_n + "박스"], ["바뀐 뒤", Math.ceil(r.cells / r.new_qty) + "박스"], ["셀", fmt(r.cells)]])}
      ${kv([["박스당 (새)", r.new_qty + "셀"], ["지시", esc(r.requested_by)], ["지시시각", t(r.requested_at)]])}
      <div class="note">${esc(r.reason)}</div><div class="note">대상 박스 · ${esc(r.old_boxes)}</div>
      <div class="note">다음은 [제조] · 현장 화면 [출하 작업 입력]에서 이전 박스를 찍으면 새 번호가 나옵니다. 셀 ID · QR · LOT은 바뀌지 않습니다</div>`);
  }
  function openWait(p) {
    const q = S.queue.filter((x) => x.process === p && x.work_status === "대기").map((x) => ({ ...x, w: x.ready_at ? Math.max(0, mins(x.ready_at)) : 0 }))
      .sort((a, b) => (a.due_date || "9").localeCompare(b.due_date || "9") || b.w - a.w);
    const long = q.slice().sort((a, b) => b.w - a.w)[0];
    const plan = p === "열처리" ? "열처리는 정해진 순차 시각에 투입합니다" : "비는 설비로 납기 급한 LOT부터 들어갑니다";
    const g = byBox(q).map((x) => ({ ...x, w: x.ready_at ? Math.max(0, mins(x.ready_at)) : 0 }));
    drawer("Waiting", `${p} 앞 대기`, `${kv([["대기 LOT (지그)", q.length + "개"], ["대기 셀", fmt(sum(g, (x) => x.good_cells))], ["가장 오래", long ? dur(long.w) : "-"]])}
      ${q.length ? `<div class="tw" style="max-height:none"><table class="t"><tr><th>순번</th><th>LOT</th><th>모델</th><th>셀</th><th>대기 시간</th><th>납기</th><th>들어갈 설비</th></tr>${g.map((x) => `<tr class="clk" data-lot="${x.lot_id}"><td>${x.queue_no || "-"}</td><td class="nw">${x.label}</td><td>${mshort(x.model_id)}</td><td>${fmt(x.good_cells)}</td><td class="nw"><b style="color:${x.w >= (x.film_wait != null ? x.film_limit : 120) ? "var(--warn)" : "var(--ink)"}">${dur(x.w)}</b></td><td class="nw">${dueTxt(x.due_date)}</td><td class="nw">${x.qhold ? `<span style="color:var(--warn)">품질 HOLD ${x.qhold_claims}</span>` : queueAt(x) || "-"}</td></tr>`).join("")}</table></div>` : '<div class="empty">지금 기다리는 LOT이 없습니다 ✓</div>'}
      <div class="note">${plan} · 순번은 모델별 ${p === "필름포장" && q[0] ? ` · 외관검사 뒤 ${q[0].film_limit}분을 넘기면 재세정` : " · 2시간 넘게 기다리면 노란색"}</div>`);
    bindLots();
  }

  function openProcess(p) {
    const q = S.queue.filter((x) => !p || x.process === p).sort((a, b) => PROCESSES.indexOf(a.process) - PROCESSES.indexOf(b.process) || (a.work_status === "대기") - (b.work_status === "대기")
      || (a.due_date || "9").localeCompare(b.due_date || "9") || (a.queue_no || 0) - (b.queue_no || 0));
    const eqs = p ? S.eq.filter((e) => e.process === p) : [];
    const d = S.doneToday.filter((x) => !p || x.process === p);
    drawer("Process", p || "라인 안 LOT 전체", `${kv([["진행", q.filter((x) => x.work_status === "진행").length], ["대기", q.filter((x) => x.work_status === "대기").length], ["오늘 처리", `${d.length} LOT`]])}
      ${eqs.length ? `<div class="note">설비 ${eqs.filter((e) => !standby(e)).length}대 · ${eqs.map((e) => `${e.equipment_id.slice(-1)}호기 ${e.spare ? `예비 (${(spareOf(e.equipment_id) || {}).state || "예비 대기"})` : mshort(e.models) + (e.models ? " 전용" : "")}`).join(" / ")} · 표준 ${eqs[0].std_min || "-"}분 · 줄이 서면 납기 급한 LOT부터</div>` : ""}
      ${q.length ? `<table class="t"><tr><th>LOT</th><th>모델</th><th>공정</th><th>상태</th><th>설비</th><th>납기</th><th>셀</th><th>경과</th></tr>${byBox(q).map((x) => `<tr class="clk" data-lot="${x.lot_id}"><td class="nw">${x.label}</td><td>${x.model_id}</td><td>${x.process}</td><td style="color:${x.qhold || x.work_status === "HOLD" ? "var(--warn)" : x.work_status === "진행" ? "var(--ok)" : "var(--mut)"}">${x.qhold ? "품질 HOLD " + x.qhold_claims : x.work_status}</td><td>${x.equipment_id || (x.queue_no ? `${x.queue_no}번째` : "-")}</td><td class="nw">${dueTxt(x.due_date)}</td><td>${fmt(x.good_cells)}</td><td>${x.elapsed_min != null ? dur(x.elapsed_min) : x.ready_at ? dur(Math.max(0, mins(x.ready_at))) + " 대기" : "-"}</td></tr>`).join("")}</table>` : '<div class="note">지금 이 공정에 LOT 이 없습니다</div>'}
      ${d.length ? `<div><h3>오늘 끝난 작업</h3><table class="t"><tr><th>종료</th><th>LOT</th><th>설비</th><th>In</th><th>Loss</th><th>Out</th></tr>${d.sort((a, b) => new Date(b.ended_at) - new Date(a.ended_at)).map((x) => `<tr class="clk" data-lot="${x.lot_id}"><td>${hm(x.ended_at)}</td><td>${x.lot_id}</td><td>${x.equipment_id || "-"}</td><td>${fmt(x.in_qty)}</td><td>${fmt(x.loss_qty)}</td><td>${fmt(x.out_qty)}</td></tr>`).join("")}</table></div>` : ""}`);
    bindLots();
  }

  async function openAlarm(id) {
    loading("Alarm", "#" + id);
    const [[a], calls] = await Promise.all([
      rest(`alarm?select=*&alarm_id=eq.${id}`),
      rest(`alarm_call?select=call_level,worker_id,sent_at,responded_at&alarm_id=eq.${id}&order=call_level`),
    ]);
    drawer("Alarm", `#${id} ${a.message}`, `${kv([["등급", a.grade], ["상태", a.status], ["호출 단계", a.call_level ? a.call_level + "차" : "-"]])}
      ${kv([["발생", t(a.occurred_at)], ["확인", t(a.acked_at)], ["응답", a.acked_at ? mins(a.occurred_at, a.acked_at) + "분" : `대기 ${mins(a.occurred_at)}분`]])}
      <div><h3>호출 기록 (텔레그램)</h3>${calls.length ? `<table class="t"><tr><th>단계</th><th>당직자</th><th>호출</th><th>응답</th><th>대기</th></tr>${calls.map((c) => { const w = workers[c.worker_id] || {}; return `<tr><td>${c.call_level}차</td><td>${esc(w.name || c.worker_id)}</td><td>${t(c.sent_at)}</td><td>${c.responded_at ? t(c.responded_at) : "-"}</td><td>${mins(c.sent_at, c.responded_at)}분</td></tr>`; }).join("")}</table>` : '<div class="note">호출 기록 없음 (상 알람만 텔레그램 호출)</div>'}</div>
      ${a.equipment_id ? `<div><a href="#" id="aEq" style="color:var(--acc)">설비 ${a.equipment_id} 상세 보기 →</a></div>` : ""}
      <div class="note">확인 · 해제는 텔레그램 ✅ 버튼이나 현장 화면(알람 · 호출)에서 합니다. 관제 화면은 읽기 전용입니다.</div>`);
    const e = $("aEq"); if (e) e.onclick = (ev) => { ev.preventDefault(); openEquip(a.equipment_id); };
  }

  // ---------------------------------------------------------------- 루프
  function badge(ok, msg) {
    const el = $("src");
    el.className = "chip " + (ok ? "live" : "err");
    el.textContent = ok ? `● LIVE · ${S.at.toLocaleTimeString("ko-KR", { hour12: false, timeZone: "Asia/Seoul" })} 갱신${Object.keys(S.fail).length ? ` · ${Object.keys(S.fail).length}개 실패` : ""}` : "● 연결 실패";
    el.title = msg || (ok ? Object.entries(S.fail).map(([k, v]) => `${SRC_NAME[k] || k}: ${v}`).join("\n") : "");
  }
  async function tick() {
    if (busy || (document.hidden && S)) return;             // 앞 조회가 안 끝났거나 탭이 가려져 있으면 건너뛴다 (DB에 조회가 쌓이지 않게)
    busy = true;
    try { await load(); render(); badge(true); }
    catch (e) { console.warn("[Display MES]", e); badge(false, String(e.message || e)); }
    finally { busy = false; if (again) { again = false; tick(); } }
  }
  document.addEventListener("visibilitychange", () => { if (!document.hidden) tick(); });
  setInterval(() => ($("clock").textContent = new Date().toLocaleTimeString("ko-KR", { hour12: false, timeZone: "Asia/Seoul" })), 1000);
  if (!cfg.supabaseUrl || !cfg.supabaseKey) { $("src").textContent = "config.js 에 Supabase 주소·공개 키가 없습니다"; $("src").className = "chip err"; return; }
  go(tab, false);
  if (!EXTRA[tab]) tick();
  setInterval(tick, REFRESH);
  let rz; window.addEventListener("resize", () => { clearTimeout(rz); rz = setTimeout(render, 200); });
})();
