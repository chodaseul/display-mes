/*
 * Display MES · 관제 모니터링
 * Supabase REST(공개 키, 읽기 전용)로 10초마다 읽는다. 무엇이든 누르면 오른쪽 상세 창이 열린다.
 *   ① 오늘 생산 (출하 · 계획 대비 · 재공 · 수율 · Loss · 설비 · 알람)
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
  const standby = (e) => e.active === false;                               // 예비 대기 · 투입 준비 중 (아직 LOT 을 못 넣는다)
  const spareOf = (id) => S.spare.find((x) => x.equipment_id === id);
  function setLine(eq) {
    LINE.forEach((L) => {
      const own = eq.filter((e) => e.process === L.p);
      if (!own.length) return;
      L.eq = own.map((e) => e.equipment_id); L.min = own[0].std_min || L.min;
    });
  }
  const dueTxt = (d) => { if (!d) return "-"; const n = Math.round((new Date(d) - new Date(kstDate(0))) / 864e5); return `${d.slice(5)} (${n < 0 ? `${-n}일 지남` : n === 0 ? "오늘" : `D-${n}`})`; };
  const PROCESSES = LINE.map((x) => x.p);
  const SHIP_PER_LOT = 492;                   // LOT 1개 평균 출하 셀 (지난 실적 기준)
  const SHIP_WINDOWS = [7.5, 15.5, 23.5];     // 순차별 출하가 끝나는 대략의 시각 (3·1·2순차)
  const DAY_PLAN = 9 * SHIP_PER_LOT;          // 하루 LOT 9개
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
  const avg = (a) => (a.length ? a.reduce((x, y) => x + y, 0) / a.length : 0);
  const t = (iso) => {
    if (!iso) return "-";
    return new Date(iso).toLocaleString("ko-KR", { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Asia/Seoul" });
  };
  const hm = (iso) => new Date(iso).toLocaleTimeString("ko-KR", { hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Asia/Seoul" });
  const mins = (a, b) => Math.round(((b ? new Date(b) : new Date()) - new Date(a)) / 6e4);
  const kstDate = (offsetDays = 0) => new Date(Date.now() + 9 * 3600e3 + offsetDays * 864e5).toISOString().slice(0, 10);
  const kstStart = (offsetDays = 0) => new Date(kstDate(offsetDays) + "T00:00:00+09:00").toISOString();
  const kstHour = (iso) => { const d = new Date(new Date(iso).getTime() + 9 * 3600e3); return d.getUTCHours() + d.getUTCMinutes() / 60; };
  const nowHour = () => kstHour(new Date().toISOString());

  async function rest(path) {
    const r = await fetch(BASE + path, { headers: H, signal: AbortSignal.timeout(15000) });
    if (!r.ok) throw new Error(r.status + " " + path.split("?")[0]);
    return r.json();
  }

  let S = null;
  let workers = {};

  // 조회 하나가 실패해도 나머지는 그린다: 실패한 것은 S.fail 에 이름을 남기고 빈 값으로 둔다
  const SRC_NAME = { eq: "설비", jigs: "지그", queue: "재공 LOT", heats: "열처리", done: "작업 실적", daily: "일별 실적",
    alarms: "알람", stops: "정지 손실", resp: "알람 응답", calls: "알람 호출", furnace: "회차별 불량률", bwait: "B급 대기",
    rlots: "REWORK LOT", faults: "고장 접수", claims: "클레임", holds: "품질 HOLD", clean: "청소 주기", spare: "예비 설비" };
  async function load() {
    const today = kstStart(0), yday = kstStart(-1);
    const fail = {};
    const Q = {
      eq: "v_equipment?select=equipment_id,name,process,status,models,std_min,kind,active,spare&or=(active.eq.true,spare.eq.true)&order=equipment_id",
      jigs: "carrier?select=carrier_id,status,use_count&order=carrier_id",
      queue: "v_work_queue?select=lot_id,model_id,process,work_status,equipment_id,worker_name,started_at,elapsed_min,good_cells,hold_min,qhold,qhold_claims,due_date,queue_no,lot_type",
      heats: "heat_run?select=heat_run_id,equipment_id,seq,lot_id,started_at,temp_set&ended_at=is.null",
      done: "v_work_done?select=lot_id,process,equipment_id,in_qty,loss_qty,out_qty,ended_at&ended_at=gte." + enc(yday),
      daily: "v_daily_output?select=day,input_cells,shipped,yield_pct,defects,breaks,scrapped,b_grade&day=gte." + kstDate(-8) + "&order=day",
      alarms: "alarm?select=alarm_id,grade,source_module,equipment_id,carrier_id,message,status,call_level,occurred_at,acked_at&status=neq." + enc("해제") + "&order=occurred_at.desc",
      stops: "v_stop_loss?select=shift,stop_minutes,lost_cells,run_at&run_at=not.is.null",
      resp: "v_alarm_response?select=shift,ack_minutes&grade=eq." + enc("상") + "&acked_at=not.is.null",
      calls: "alarm?select=alarm_id,grade,equipment_id,message,status,call_level,occurred_at,acked_at&grade=eq." + enc("상") + "&order=occurred_at.desc&limit=4",
      furnace: "v_defect_by_furnace_seq?select=furnace,seq,cells,defects,defect_pct,refreshed_at",
      bwait: "v_bgrade_wait?select=model_id,cells,oldest,ready,to_full,due_at,overdue,age_days&order=model_id",
      rlots: "v_rework_lot?select=lot_id,model_id,status,created_at,cells,scanned,shipped,bgrade_again,scrapped,from_lots,carrier_id,early_by,early_reason&order=created_at.desc&limit=12",
      faults: "fault_report?select=report_id,equipment_id,comment,category,team,urgency,reported_at,status,safety,safety_words,alarm_id,acted_at&status=neq." + enc("완료") + "&order=reported_at.desc&limit=40",
      claims: "claim?select=claim_id,status,received_at,cause_type&status=neq." + enc("종결"),
      holds: "v_quality_hold?select=hold_id,claim_id,lot_id,lot_status,kind,cells,held_at&released_at=is.null&order=held_at.desc",
      spare: "v_spare?select=equipment_id,name,process,state,next_dept,reason,approved_at,pm_at,qa_at,main_id,main_name,main_status,main_stop_at,prep_min",
      clean: "v_clean_status?select=equipment_id,name,cycle_days,age_days,state,last_cleaned,delay_by,delay_until,delay_reason&order=equipment_id",
    };
    const keys = Object.keys(Q);
    const res = await Promise.all(keys.map((k) => rest(Q[k]).catch((e) => { fail[k] = String(e.message || e); return []; })));
    const D = Object.fromEntries(keys.map((k, i) => [k, res[i]]));
    if (keys.every((k) => fail[k])) throw new Error("모든 조회 실패 · " + fail.eq);
    if (!Object.keys(workers).length) {
      try { const w = await rest("worker?select=worker_id,name,role"); workers = Object.fromEntries(w.map((x) => [x.worker_id, x])); } catch (e) { fail.workers = String(e.message || e); }
    }
    const qLots = D.queue.map((q) => q.lot_id);
    const lotHeat = qLots.length ? await rest("heat_run?select=lot_id,equipment_id&lot_id=in.(" + qLots.map((x) => `"${x}"`).join(",") + ")").catch(() => []) : [];
    const ids = D.calls.map((a) => a.alarm_id);
    const callRows = ids.length ? await rest("alarm_call?select=alarm_id,call_level,worker_id,sent_at,responded_at&alarm_id=in.(" + ids.join(",") + ")").catch(() => []) : [];
    const t0 = new Date(today).getTime();                     // 시각은 글자가 아니라 시간값으로 비교 (+09:00 / Z 섞임)
    const doneToday = D.done.filter((d) => new Date(d.ended_at).getTime() >= t0);
    const doneYday = D.done.filter((d) => new Date(d.ended_at).getTime() < t0);
    setLine(D.eq);
    S = { ...D, lotHeat, doneToday, doneYday, callRows, fail, at: new Date() };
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
    if (!S) return;
    part("shift", [], renderShift);
    part("kpis", [], renderKpis);
    part("line", ["eq", "queue"], renderLine);
    part("loops", [], renderLoops);
    if (S.fail.done) $("trendNote").innerHTML = "";
    part("trend", ["done"], renderTrend);
    part("exceptions", [], renderExceptions);
    part("quality", ["furnace"], renderQuality);
    part("mttr", ["stops", "resp"], renderMttr);
    part("calls", ["calls"], renderCalls);
  }

  // ---------------------------------------------------------------- 상단 교대
  function renderShift() {
    const h = nowHour(), day = h >= 8 && h < 20;
    const on = day ? ["W-101", "W-201"] : ["W-102", "W-202"];
    const nm = (id) => (workers[id] || {}).name || id;
    $("shift").innerHTML = `<span>근무 <b>${day ? "주간 08–20" : "야간 20–08"}</b></span><span>1차 <b>${esc(nm(on[0]))}</b></span><span>2차 <b>${esc(nm(on[1]))}</b></span><span>3차 <b>${esc(nm("W-301"))}</b></span>`;
  }

  // ---------------------------------------------------------------- ① 오늘 생산
  function shipped(rows) { return sum(rows.filter((d) => d.process === "포장·출하"), (d) => d.out_qty); }
  function planByNow() { const h = nowHour(); return SHIP_WINDOWS.filter((w) => h >= w).length * 3 * SHIP_PER_LOT; }

  function renderKpis() {
    const out = shipped(S.doneToday), plan = planByNow();
    const rate = plan ? Math.round((out / plan) * 100) : null;
    const wipCells = sum(S.queue, (q) => q.good_cells);
    const running = S.queue.filter((q) => q.work_status === "진행").length;
    const hold = S.queue.filter((q) => q.work_status === "HOLD" || q.qhold).length;
    const closed = S.daily.filter((d) => d.day < kstDate(0));
    const y = closed[closed.length - 1];
    const y7 = avg(closed.slice(-7).map((d) => +d.yield_pct));
    const lossToday = sum(S.doneToday, (d) => d.loss_qty);
    const inToday = sum(S.doneToday.filter((d) => d.process === "가공"), (d) => d.in_qty);
    const lineEq = S.eq.filter((e) => PROCESSES.includes(e.process) && !standby(e));        // 입고대 · 세정기 · 쉬는 예비기는 빼고 센다
    const warn = S.eq.filter((e) => e.status === "주의").length, stop = S.eq.filter((e) => e.status === "정지").length;
    const openHi = S.alarms.filter((a) => a.grade === "상").length;
    $("dayHint").textContent = `${kstDate(0)} · 일 계획 LOT 9개 · 약 ${fmt(DAY_PLAN)}셀`;
    const k = [
      { l: "오늘 출하", dep: ["done"], v: `${fmt(out)}<small>셀</small>`, cls: "hero",
        s: plan ? `지금까지 계획 <b>${fmt(plan)}</b> · 달성 <b>${rate}%</b>` : "첫 출하 예정 07시 전후",
        bar: Math.min(100, (out / DAY_PLAN) * 100), go: () => openShipments() },
      { l: "재공 (라인 안)", dep: ["queue"], v: `${fmt(wipCells)}<small>셀</small>`, s: `LOT ${S.queue.length}개 · 진행 <b>${running}</b>${hold ? ` · <b style="color:var(--warn)">HOLD ${hold}</b>` : ""}`, go: () => openProcess(null) },
      { l: "어제 수율 (마감)", dep: ["daily"], v: y ? `${(+y.yield_pct).toFixed(1)}<small>%</small>` : "-", cls: y && +y.yield_pct < 97.5 ? "warn" : "ok",
        s: `7일 평균 <b>${y7.toFixed(1)}%</b> · B급 살림 <b>${fmt(y ? y.b_grade : 0)}</b>`, go: () => openDaily() },
      { l: "오늘 Loss", dep: ["done"], v: `${fmt(lossToday)}<small>셀</small>`, cls: lossToday && inToday && lossToday / inToday > 0.025 ? "warn" : "",
        s: `폐기 · 파손 · 투입 대비 <b>${inToday ? ((lossToday / inToday) * 100).toFixed(2) : "0.00"}%</b>`, go: () => openShipments() },
      { l: "설비 가동", dep: ["eq"], v: `${lineEq.filter((e) => e.status !== "정지").length}<small>/ ${lineEq.length}</small>`, cls: stop ? "bad" : warn ? "warn" : "ok",
        s: stop ? `<b style="color:var(--bad)">정지 ${stop}대</b>` : warn ? `<b style="color:var(--warn)">주의 ${warn}대</b> · 나머지 정상` : "모두 정상 가동",
        go: () => { const e = S.eq.find((x) => x.status !== "가동"); e ? openEquip(e.equipment_id) : $("line").scrollIntoView({ behavior: "smooth" }); } },
      { l: "열린 알람", dep: ["alarms"], v: S.alarms.length, cls: openHi ? "bad" : S.alarms.length ? "warn" : "ok",
        s: `상 <b>${openHi}</b> · 중·하 <b>${S.alarms.length - openHi}</b>`, go: () => S.alarms[0] && openAlarm(S.alarms[0].alarm_id) },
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
  function renderLine() {
    const parts = [];
    LINE.forEach((L, i) => {
      const nextLot = S.queue.filter((x) => x.process === L.p && x.work_status === "대기").sort((a, b) => (a.due_date || "9").localeCompare(b.due_date || "9") || a.queue_no - b.queue_no)[0];
      const q = S.queue.filter((x) => x.process === L.p);
      const run = q.filter((x) => x.work_status === "진행"), wait = q.filter((x) => x.work_status === "대기"), hold = q.filter((x) => x.work_status === "HOLD");
      const inside = sum(run.concat(hold), (x) => x.good_cells);
      const d = S.doneToday.filter((x) => x.process === L.p);
      const st = eqStatus(L.eq), cls = st === "정지" ? "bad" : st === "주의" ? "warn" : "";
      if (i > 0) {
        const busy = run.length > 0 || S.queue.some((x) => x.process === LINE[i - 1].p && x.work_status === "진행");
        parts.push(`<div class="conv ${busy ? "run" : ""}"><div class="belt"></div><span class="q ${wait.length ? (wait.length >= 3 ? "many" : "") : "zero"}" title="${L.p} 대기 LOT${nextLot ? ` · 다음 ${nextLot.lot_id} · 납기 ${dueTxt(nextLot.due_date)}` : ""}">대기 ${wait.length}</span></div>`);
      }
      const live = L.eq.filter((id) => !standby(S.eq.find((e) => e.equipment_id === id) || {})), nSpare = L.eq.length - live.length;
      const nOk = live.filter((id) => ((S.eq.find((e) => e.equipment_id === id) || {}).status || "가동") === "가동").length;
      const body = `<div class="rows">${L.eq.map((id) => {
        const e = S.eq.find((x) => x.equipment_id === id) || { status: "가동" };
        const w = run.concat(hold).find((x) => x.equipment_id === id);
        const h = L.p === "열처리" && w ? S.heats.find((x) => x.lot_id === w.lot_id) : null;
        const el = w ? Math.max(0, mins(w.started_at)) : 0, pct = Math.min(100, (el / L.min) * 100), left = Math.max(0, L.min - el);
        const lampCls = e.status !== "가동" ? LAMP[e.status] : w ? "ok" : "idle";
        const leftTxt = !w ? "" : w.work_status === "HOLD" ? "HOLD" : left >= 60 ? `${Math.floor(left / 60)}시간 ${left % 60}분 남음` : left ? `${left}분 남음` : "곧 종료";
        return `<div class="mr ${standby(e) ? "standby " : ""}${e.status === "가동" ? "" : LAMP[e.status]}" data-eq="${id}" title="${esc(e.name || id)} · ${e.status}${h ? " · 설정 " + h.temp_set + "℃" : ""}">
          <div class="mr-h"><i class="lamp ${lampCls}"></i><b>${id.slice(-1)}호기</b><em class="md ${mcls(e.models)}">${e.spare ? "예비" : mshort(e.models)}</em><span class="lot ${w ? "" : "idle"}">${w ? w.lot_id.replace(/^([LR])-\d\d/, "$1-") + (h ? ` · ${h.seq}순차` : "") : standby(e) ? (spareOf(id) || {}).state || "예비 대기" : e.status === "가동" ? "비어 있음" : e.status}</span></div>
          <div class="bar">${w ? `<i style="width:${pct}%"></i>` : ""}</div>${w ? `<div class="left">${leftTxt}</div>` : ""}</div>`;
      }).join("")}</div>`;
      parts.push(`<div class="st ${L.wide ? "wide" : ""} ${cls}" data-p="${L.p}">
        <div class="st-h"><div><div class="n">${L.p}</div><div class="e">${run.length + hold.length ? `작업 중 ${run.length + hold.length} LOT · ${fmt(inside)}셀` : "작업 중 없음"}</div></div><span class="e" style="color:${st === "가동" ? "var(--ok)" : st === "주의" ? "var(--warn)" : "var(--bad)"}">${nOk === live.length ? `${live.length}대 정상` : `${live.length - nOk}대 ${st}`}${nSpare ? ` · 예비 ${nSpare}` : ""}</span></div>
        ${body}
        <div class="st-foot">${S.fail.done ? '<span class="loss">오늘 처리 · 불러오기 실패</span>' : ""}<span${S.fail.done ? " hidden" : ""}>오늘 처리 <b>${d.length}</b> LOT · <b>${fmt(sum(d, (x) => x.out_qty))}</b>셀</span>${sum(d, (x) => x.loss_qty) ? `<span class="loss">Loss ${fmt(sum(d, (x) => x.loss_qty))}</span>` : ""}</div>
      </div>`);
    });
    $("line").innerHTML = parts.join("");
    $("line").querySelectorAll(".st").forEach((el) => (el.onclick = () => openProcess(el.dataset.p)));
    $("line").querySelectorAll(".mr").forEach((el) => (el.onclick = (ev) => { ev.stopPropagation(); openEquip(el.dataset.eq); }));
    update3d();
  }

  // ---------------------------------------------------------------- ② 3D 라인
  // 대기 LOT 이 줄 서는 설비: 정해진 열처리 호기 → 모델 전용 설비 → 공용 (여러 대면 비어 있는 쪽)
  function queueAt(q) {
    const own = S.eq.filter((e) => e.process === q.process && !standby(e) && (!e.models || e.models.split(", ").includes(q.model_id)));
    const h = S.lotHeat.find((x) => x.lot_id === q.lot_id);
    if (q.process === "열처리" && h) return h.equipment_id;
    const idle = own.find((e) => !S.queue.some((x) => x.equipment_id === e.equipment_id && x.work_status !== "대기"));
    return (idle || own[0] || {}).equipment_id;
  }
  function update3d() {
    if (!window.Factory3D || !S || !S.eq.length) return;
    const list = [], waits = {};
    S.queue.filter((q) => q.work_status === "대기").forEach((q) => { const id = queueAt(q); if (id) waits[id] = (waits[id] || 0) + 1; });
    LINE.forEach((L) => {
      L.eq.forEach((id) => {
        const e = S.eq.find((x) => x.equipment_id === id) || { status: "가동", name: id };
        const w = S.queue.find((x) => x.equipment_id === id && x.work_status !== "대기");
        const h = L.p === "열처리" && w ? S.heats.find((x) => x.lot_id === w.lot_id) : null;
        const el = w ? Math.max(0, mins(w.started_at)) : 0, left = Math.max(0, L.min - el);
        list.push({ id, proc: L.p, models: e.models || null, spare: !!e.spare, off: standby(e), tag: `${id.slice(-1)}호기 ${e.spare ? "예비" : mshort(e.models)}`, name: `${e.name} · ${e.spare ? "예비" : e.models ? mshort(e.models) + " 전용" : "공용"}`, wait: waits[id] || 0, run: !!w && w.work_status === "진행",
          status: w && w.work_status === "HOLD" ? "HOLD" : standby(e) ? (spareOf(id) || {}).state || "예비 대기" : e.status,
          lampCls: e.status !== "가동" ? LAMP[e.status] : w ? (w.work_status === "HOLD" ? "warn" : "ok") : "idle",
          lot: w ? w.lot_id : null, seq: h ? h.seq : null, pct: w ? Math.min(100, (el / L.min) * 100) : 0,
          left: w ? (w.work_status === "HOLD" ? "HOLD 중" : left >= 60 ? `${Math.floor(left / 60)}시간 ${left % 60}분 남음` : `${left}분 남음`) : "" });
      });
    });
    window.Factory3D.update(list);
  }
  function setView(v) {
    document.body.classList.toggle("view-3d", v === "3d"); document.body.classList.toggle("view-2d", v === "2d");
    document.querySelectorAll("#viewSeg button").forEach((b) => b.classList.toggle("on", b.dataset.v === v));
    try { localStorage.setItem("dmes-view", v); } catch (e) { /* 저장 못 해도 괜찮음 */ }
    if (v === "3d" && window.Factory3D) { window.Factory3D.mount($("line3d"), (id) => openEquip(id)); update3d(); }
  }
  let view = "3d"; try { view = localStorage.getItem("dmes-view") || "3d"; } catch (e) { /* 기본 3D */ }
  document.querySelectorAll("#viewSeg button").forEach((b) => (b.onclick = () => setView(b.dataset.v)));
  window.addEventListener("factory3d-ready", () => setView(document.body.classList.contains("view-2d") ? "2d" : "3d"));
  setView(view);

  function renderLoops() {
    const c = Object.fromEntries(JIG.map(([s]) => [s, S.jigs.filter((j) => j.status === s).length]));
    const ST = { "라인 위": "사용 중", "투입 가능": "사용 가능" };
    const nd = (label, n, color, warn) => `<span class="nd clk ${warn ? "warn" : ""}" data-s="${ST[label] || label}" title="눌러서 ${label} 지그 목록"><i style="background:${color}"></i>${label} <b>${fmt(n)}</b></span>`;
    const ar = '<span class="ar">→</span>';
    const cl = S.eq.find((e) => e.equipment_id === "CL-01") || { status: "가동" };
    const bw = sum(S.bwait, (x) => x.cells), ready = S.bwait.filter((x) => x.ready || x.overdue);
    const open = S.rlots.filter((r) => r.status !== "완료");
    const rShip = sum(S.doneToday.filter((d) => d.lot_id.startsWith("R-") && d.process === "포장·출하"), (d) => d.out_qty);
    const fB = failed("bwait", "rlots"), fJ = failed("jigs");
    $("loops").innerHTML = `
      <div class="loop" id="loopB"><span class="tag">B급 재작업</span>${fB.length ? failBox(fB) : `<span class="pth">
        <span class="nd">포장검사 B급</span>${ar}<span class="nd ${ready.length ? "warn" : ""}">B급 대기 <b>${fmt(bw)}</b>셀${S.bwait.length ? ` <span class="muted">(${S.bwait.map((x) => `${x.model_id.slice(-4)} ${x.cells}/100`).join(" · ")})</span>` : ""}</span>${ar}
        <span class="nd"><i class="lamp ${LAMP[cl.status]}"></i>REWORK LOT <b>${open.length}</b>개${open.length ? ` <span class="muted">(${open.map((r) => r.status).join(" · ")})</span>` : ""}</span>${ar}
        <span class="nd">재작업 출하 · 오늘 <b>${S.fail.done ? "-" : fmt(rShip)}</b>셀</span></span>`}</div>
      <div class="loop" id="loopJ"><span class="tag">지그 순환</span>${fJ.length ? failBox(fJ) : `<span class="pth">
        ${nd("라인 위", c["사용 중"], JIG_COLOR["사용 중"])}${ar}${nd("세척 대기", c["세척 대기"], JIG_COLOR["세척 대기"])}${ar}${nd("세척 중", c["세척 중"], JIG_COLOR["세척 중"])}${ar}
        ${nd("검사 대기", c["검사 대기"], JIG_COLOR["검사 대기"], c["검사 대기"] > 60)}${ar}${nd("투입 가능", c["사용 가능"], JIG_COLOR["사용 가능"], c["사용 가능"] < 50)}
        <span class="ar">·</span>${nd("사용 금지", c["사용 금지"], JIG_COLOR["사용 금지"], c["사용 금지"] > 0)}${ar}${nd("수리 중", c["수리 중"], JIG_COLOR["수리 중"])}
        <span class="ar">·</span>${nd("폐기", c["폐기"], JIG_COLOR["폐기"])}</span>
        <span class="btn">지그 ${fmt(S.jigs.length)}개 보기 →</span>`}</div>`;
    $("loopJ").onclick = () => { if (!fJ.length) openJigFleet(); };
    $("loopJ").querySelectorAll(".nd.clk").forEach((el) => (el.onclick = (ev) => { ev.stopPropagation(); openJigList(el.dataset.s); }));
    $("loopB").onclick = () => { if (!fB.length) openRework(); };
  }

  // ---------------------------------------------------------------- ③ 추세
  function cumulative(rows) {
    const pts = rows.filter((d) => d.process === "포장·출하").map((d) => [kstHour(d.ended_at), +d.out_qty || 0]).sort((a, b) => a[0] - b[0]);
    let acc = 0; const out = [[0, 0]];
    pts.forEach(([h, v]) => { out.push([h, acc]); acc += v; out.push([h, acc]); });
    return { pts: out, total: acc };
  }
  function renderTrend() {
    const W = 860, Hh = 250, P = { l: 52, r: 18, t: 14, b: 30 };
    const today = cumulative(S.doneToday), yday = cumulative(S.doneYday);
    const now = nowHour();
    today.pts.push([now, today.total]); yday.pts.push([24, yday.total]);
    const plan = [[0, 0]]; let acc = 0;
    SHIP_WINDOWS.forEach((w) => { plan.push([w, acc]); acc += 3 * SHIP_PER_LOT; plan.push([w, acc]); }); plan.push([24, acc]);
    const maxY = Math.max(DAY_PLAN, yday.total, today.total) * 1.08;
    const x = (h) => P.l + (h / 24) * (W - P.l - P.r), y = (v) => Hh - P.b - (v / maxY) * (Hh - P.t - P.b);
    const path = (pts) => pts.map((p, i) => `${i ? "L" : "M"}${x(p[0]).toFixed(1)},${y(p[1]).toFixed(1)}`).join("");
    const step = Math.max(500, Math.ceil(maxY / 4 / 500) * 500);
    const grid = [0, 1, 2, 3, 4].map((k) => k * step).filter((v) => v <= maxY).map((v) => { return `<line class="ax" x1="${P.l}" x2="${W - P.r}" y1="${y(v)}" y2="${y(v)}"/><text class="tx" x="${P.l - 8}" y="${y(v) + 4}" text-anchor="end">${fmt(v)}</text>`; }).join("");
    const xt = [0, 3, 6, 9, 12, 15, 18, 21, 24].map((h) => `<text class="tx" x="${x(h)}" y="${Hh - 10}" text-anchor="middle">${h}시</text>`).join("");
    const area = path(today.pts) + `L${x(now)},${y(0)}L${x(0)},${y(0)}Z`;
    $("trend").innerHTML = `<svg viewBox="0 0 ${W} ${Hh}" role="img" aria-label="누적 출하">${grid}${xt}
      <path class="plan" d="${path(plan)}"/><path class="yday" d="${path(yday.pts)}"/>
      <path class="today-a" d="${area}"/><path class="today" d="${path(today.pts)}"/>
      <line class="nowl" x1="${x(now)}" x2="${x(now)}" y1="${P.t}" y2="${Hh - P.b}"/>
      <circle cx="${x(now)}" cy="${y(today.total)}" r="5" fill="var(--acc)"/>
      <text class="tx" x="${Math.min(x(now) + 8, W - 90)}" y="${y(today.total) - 10}" style="fill:var(--ink);font-weight:700;font-size:13px">${fmt(today.total)}셀</text></svg>
      <div class="tlegend"><span><i style="background:var(--acc)"></i>오늘</span><span><i style="background:#6C819A"></i>어제 (${fmt(yday.total)}셀)</span><span><i style="background:#3E5670"></i>계획 (순차별 출하 시각)</span></div>`;
    const gap = today.total - planByNow();
    $("trendNote").innerHTML = planByNow() ? (gap >= 0 ? `계획보다 <b style="color:var(--ok)">+${fmt(gap)}셀</b>` : `계획보다 <b style="color:var(--warn)">${fmt(gap)}셀</b>`) : "";
  }

  // ---------------------------------------------------------------- ③ 예외
  function exceptionsList() {
    const ex = [];
    const lost = failed("alarms", "eq", "queue", "faults", "bwait", "jigs", "holds", "furnace", "clean");
    if (lost.length) ex.push({ g: "중", tag: "불러오기 실패", t: lost.map((k) => SRC_NAME[k]).join(" · "), d: "이 항목은 지금 목록에 빠져 있습니다 · 다음 갱신 때 다시 시도", go: () => {}, rank: -1 });
    S.alarms.forEach((a) => ex.push({ g: a.grade, tag: a.grade + " 알람", t: a.message,
      d: `${a.equipment_id || a.carrier_id || a.source_module} · ${t(a.occurred_at)} · ${a.acked_at ? "확인됨 · 조치 중" : a.call_level ? a.call_level + "차 호출 · 응답 대기 " + mins(a.occurred_at) + "분" : mins(a.occurred_at) + "분째"}`,
      go: () => openAlarm(a.alarm_id), rank: a.grade === "상" ? 0 : a.grade === "중" ? 2 : 5 }));
    S.spare.forEach((r) => {
      const go = () => openEquip(r.equipment_id);
      if (r.state !== "예비 대기") ex.push({ g: "중", tag: "예비기", t: `${r.name} · ${r.state}`, d: r.state === "투입 중" ? `${r.main_name} 대신 가동 · ${r.main_status === "정지" ? "주 설비 정지 중" : "주 설비 복구됨 · [생산관리] 예비 대기 전환"}` : `다음은 [${r.next_dept}] · 사유 ${r.reason}`, go, rank: 1 });
      else if (r.main_status === "정지") ex.push({ g: "중", tag: "예비기", t: `${r.name} 투입 검토 [생산관리]`, d: `${r.main_name} 정지 ${r.main_stop_at ? mins(r.main_stop_at) + "분째" : ""} · 준비에 약 ${r.prep_min}분, 그보다 오래 걸릴 고장이면 승인`, go, rank: 1 });
    });
    S.eq.filter((e) => e.status === "정지").forEach((e) => ex.push({ g: "상", tag: "설비 정지", t: `${e.name} 정지`, d: "정지 손실 발생 중", go: () => openEquip(e.equipment_id), rank: 1 }));
    S.queue.filter((q) => q.work_status === "HOLD" && !q.qhold).forEach((q) => ex.push({ g: "중", tag: "HOLD", t: `${q.lot_id} · ${q.process} HOLD`, d: `${q.equipment_id || ""} · 경과 ${q.elapsed_min}분`, go: () => openLot(q.lot_id), rank: 2 }));
    [...new Set(S.holds.map((h) => h.claim_id))].forEach((id) => {
      const hs = S.holds.filter((h) => h.claim_id === id), lots = new Set(hs.filter((h) => h.kind === "LOT").map((h) => h.lot_id)).size;
      ex.push({ g: "중", tag: "품질 HOLD", t: `클레임 #${id} · 사내 의심 ${fmt(sum(hs, (h) => h.cells))}셀 HOLD`, d: `${lots ? `LOT ${lots}개 작업 · 출하 막힘` : "B급 대기 셀 재작업 막힘"} · ${t(hs[hs.length - 1].held_at)}부터 · [품질] 해제 대기`, go: () => openHolds(), rank: 1 });
    });
    S.clean.filter((c) => c.state !== "정상").forEach((c) => ex.push({ g: c.state === "투입 막힘" ? "상" : "중", tag: "청소", t: `${c.name} · ${c.state === "투입 막힘" ? "청소가 밀려 투입 막힘" : c.state}`,
      d: `청소 후 ${Math.floor(c.age_days)}일째 · 주기 ${c.cycle_days}일${c.delay_by ? ` · 승인 ${c.delay_by}: ${c.delay_reason}` : c.state === "투입 막힘" ? " · 청소 또는 [품질] 미루기 승인" : ""}`, go: () => openEquip(c.equipment_id), rank: c.state === "투입 막힘" ? 1 : 3 }));
    const openAl = new Set(S.alarms.map((a) => a.alarm_id));
    S.faults.filter((f) => (f.safety && !openAl.has(f.alarm_id)) || (!f.safety && +f.urgency >= 0.7)).slice(0, 4).forEach((f) => ex.push({ g: f.safety ? "상" : "중", tag: f.safety ? "위험 접수" : "긴급 고장 접수", t: f.comment,
      d: `${f.equipment_id || "-"} · ${f.status} · ${f.category} → ${f.team} · ${t(f.reported_at)}${f.safety ? " · " + f.safety_words.join(", ") : ` · 긴급도 ${Math.round(f.urgency * 100)}%`}`, go: () => openFaults(), rank: f.safety ? 1 : 2 }));
    S.bwait.filter((x) => x.ready).forEach((x) => ex.push({ g: "하", tag: "B급", t: `${x.model_id} B급 대기 ${x.cells}셀 · REWORK LOT 구성 가능`, d: `가장 오래 기다린 셀 ${ago(x.oldest)} · 현장 화면 [B급 · REWORK LOT]에서 구성`, go: () => openRework(), rank: 4 }));
    S.bwait.filter((x) => x.overdue).forEach((x) => ex.push({ g: "중", tag: "B급 3일 경과", t: `${x.model_id} · ${x.cells}/100셀 · 가장 오래된 셀 ${x.age_days}일째`, d: `100셀까지 ${x.to_full}셀 남음 · 먼저 돌리려면 [생산관리] 승인 + 사유`, go: () => openRework(), rank: 3 }));
    const free = S.jigs.filter((j) => j.status === "사용 가능").length, insp = S.jigs.filter((j) => j.status === "검사 대기").length;
    if (S.fail.jigs) { /* 지그 수를 모르면 판단하지 않는다 */ }
    else if (free < 50) ex.push({ g: "상", tag: "지그 부족", t: `투입 가능 지그 ${free}개`, d: "세척 · 검사를 먼저 돌려야 가공 가능", go: () => openJigFleet("검사 대기"), rank: 1 });
    else if (insp > 60) ex.push({ g: "하", tag: "지그 병목", t: `검사 대기 지그 ${insp}개`, d: `틀어짐 검사가 밀림 · 투입 가능 ${free}개 (LOT ${Math.floor(free / 5)}개분)`, go: () => openJigFleet("검사 대기"), rank: 4 });
    const worn = S.jigs.filter((j) => j.status === "사용 중" && j.use_count >= 150);
    if (worn.length) ex.push({ g: "하", tag: "노후 지그", t: `사용 150회↑ 지그 ${worn.length}개 투입 중`, d: "파손 위험 8배 · " + worn.slice(0, 4).map((j) => j.carrier_id).join(", "), go: () => openJig(worn[0].carrier_id), rank: 4 });
    const hot = S.furnace.slice().sort((a, b) => b.defect_pct - a.defect_pct)[0];
    const rest = avg(S.furnace.filter((f) => f !== hot).map((f) => +f.defect_pct));
    if (hot && +hot.defect_pct > rest * 2) ex.push({ g: "중", tag: "품질", t: `${hot.furnace} ${hot.seq}순차 외관 불량 ${(+hot.defect_pct).toFixed(2)}%`, d: `다른 회차 평균 ${rest.toFixed(2)}%의 ${(hot.defect_pct / rest).toFixed(1)}배 · 클레임 조사 중 ${S.claims.length}건`, go: () => openFurnace(hot.furnace, hot.seq), rank: 3 });
    return ex.sort((a, b) => a.rank - b.rank);
  }
  function renderExceptions() {
    const ex = exceptionsList();
    $("exCount").textContent = ex.length;
    $("exCount").className = "badge" + (ex.some((x) => x.g === "상") ? "" : " zero");
    $("exceptions").innerHTML = ex.length ? ex.map((x, i) => `<div class="ex g${x.g}" data-i="${i}"><span class="tg">${x.tag}</span><div style="min-width:0"><div class="t">${esc(x.t)}</div><div class="d">${esc(x.d)}</div></div></div>`).join("")
      : '<div class="empty">지금 봐야 할 것이 없습니다 ✓</div>';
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
    const ackD = avg(S.resp.filter((x) => x.shift === "주간").map((x) => +x.ack_minutes));
    const ackN = avg(S.resp.filter((x) => x.shift === "야간").map((x) => +x.ack_minutes));
    const lost = Math.round(sum(S.stops, (x) => x.lost_cells));
    const mx = Math.max(ackD, ackN, 1);
    $("mttr").innerHTML = `<div class="big"><div><small>MTTR 전체</small><b>${Math.round(all)}분</b></div><div><small>주간</small><b>${Math.round(day)}분</b></div><div class="n"><small>야간</small><b>${Math.round(night)}분</b></div></div>
      <div class="mini"><div class="row"><span>응답 · 주간</span><div class="bar"><i style="width:${(ackD / mx) * 100}%;background:var(--blue)"></i></div><span class="num">${Math.round(ackD)}분</span></div>
      <div class="row"><span>응답 · 야간</span><div class="bar"><i style="width:${(ackN / mx) * 100}%;background:var(--warn)"></i></div><span class="num">${Math.round(ackN)}분</span></div></div>
      <p>정지 ${fmt(S.stops.length)}회 · 정지 손실 <em>${fmt(lost)}셀</em> · 야간 응답이 <em>${Math.round(ackN - ackD)}분</em> 늦음 → 1차 무응답이면 2차 자동 호출</p>`;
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
    drawer("Today", "오늘 공정별 실적", `${kv([["출하", fmt(shipped(S.doneToday)) + "셀"], ["계획 (지금까지)", fmt(planByNow()) + "셀"], ["Loss", fmt(sum(rows, (x) => x.loss_qty)) + "셀"]])}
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
      <div><h3>최근 회차</h3><table class="t"><tr><th>일자</th><th>회차</th><th>LOT</th><th>투입</th><th>종료</th></tr>${runs.map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td>${r.run_date}</td><td>${r.heat_run_id}</td><td>${r.lot_id}</td><td>${r.started_at ? hm(r.started_at) : "-"}</td><td>${r.ended_at ? hm(r.ended_at) : "진행 중"}</td></tr>`).join("")}</table></div>
      <div class="note">반품이 들어오면 현장 화면 [클레임 · 백쉽]에서 "열처리 회차" 기준으로 같은 회차 셀을 묶어 봅니다.</div>`);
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
    loading("품질 HOLD", "클레임으로 멈춘 LOT · 셀");
    const [rows, past] = await Promise.all([
      rest("v_quality_hold?select=*&released_at=is.null&order=claim_id.desc,lot_id"),
      rest("v_quality_hold?select=*&released_at=not.is.null&order=released_at.desc&limit=15")]);
    drawer("품질 HOLD", "클레임으로 멈춘 LOT · 셀", `${kv([["HOLD 중", rows.length + "건"], ["셀", fmt(sum(rows, (r) => r.cells)) + "셀"], ["클레임", new Set(rows.map((r) => r.claim_id)).size + "건"]])}
      <div class="note">클레임을 접수하면 의심 셀 중 사내 재공이 자동으로 HOLD 됩니다. LOT HOLD는 작업 시작 · 스캔 · 출하가 막히고, 셀 HOLD(B급 대기)는 REWORK LOT 구성에서 빠집니다. 해제는 [품질] 승인 + 사유.</div>
      <div><h3>지금 HOLD</h3>${rows.length ? `<table class="t"><tr><th>클레임</th><th>LOT</th><th>구분</th><th>공정</th><th>셀</th><th>HOLD 시작</th></tr>${rows.map((r) => `<tr class="clk" data-lot="${r.lot_id}"><td>#${r.claim_id}</td><td><b>${r.lot_id}</b></td><td>${r.kind === "LOT" ? (r.lot_type === "REWORK" ? "REWORK LOT" : "LOT") : "B급 대기 셀"}</td><td>${r.lot_status}</td><td>${fmt(r.cells)}</td><td>${t(r.held_at)}</td></tr>`).join("")}</table>` : '<div class="note">HOLD 중인 것이 없습니다</div>'}</div>
      <div><h3>해제 이력</h3>${past.length ? `<table class="t"><tr><th>클레임</th><th>LOT</th><th>셀</th><th>해제</th><th>승인자</th><th>사유</th></tr>${past.map((r) => `<tr><td>#${r.claim_id}</td><td>${r.lot_id}</td><td>${fmt(r.cells)}</td><td>${t(r.released_at)}</td><td>${esc(r.released_by || "-")}</td><td>${esc(r.release_reason)}</td></tr>`).join("")}</table>` : '<div class="note">해제 이력 없음</div>'}</div>`);
    bindLots();
  }
  function openFaults() {
    const f = S.faults, n = (st) => f.filter((x) => x.status === st).length;
    drawer("고장 접수", "아직 안 끝난 고장 접수", `${kv([["접수", n("접수") + "건"], ["조치 중", n("조치 중") + "건"], ["위험 신호", f.filter((x) => x.safety).length + "건"]])}
      <div class="note">타는 냄새 · 연기 · 불꽃 · 누출이 있으면 분류 · 긴급도와 상관없이 상 알람 + 당직 호출입니다. 완료된 접수는 여기서 빠집니다.</div>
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
    drawer("Equipment", `${e.name} (${id})`, `${kv([["상태", standby(e) ? `<span style="color:var(--mut)">${(spareOf(id) || {}).state || "예비 대기"}</span>` : `<span style="color:var(--${LAMP[e.status] || "ok"})">${e.status}</span>`], ["공정", `${e.process} · ${e.spare ? "예비" : e.models ? mshort(e.models) + " 전용" : "공용"}`], ["오늘 처리", `${d.length} LOT · ${fmt(sum(d, (x) => x.out_qty))}셀`]])}
      ${e.spare ? spareSteps(id) : ""}
      ${cur.length ? `<div><h3>작업 중</h3><table class="t"><tr><th>LOT</th><th>상태</th><th>작업자</th><th>경과</th></tr>${cur.map((c) => `<tr class="clk" data-lot="${c.lot_id}"><td>${c.lot_id}</td><td>${c.work_status}</td><td>${c.worker_name || "-"}</td><td>${c.elapsed_min}분</td></tr>`).join("")}</table></div>` : '<div class="note">지금 작업 중인 LOT 없음</div>'}
      <div><h3>알람</h3>${al.length ? `<table class="t"><tr><th>#</th><th>등급</th><th>내용</th><th>상태</th><th>발생</th></tr>${al.map((a) => `<tr class="clk" data-al="${a.alarm_id}"><td>${a.alarm_id}</td><td>${a.grade}</td><td>${esc(a.message)}</td><td>${a.status}</td><td>${t(a.occurred_at)}</td></tr>`).join("")}</table>` : '<div class="note">알람 없음</div>'}</div>
      <div><h3>현장 고장 접수</h3>${fr.length ? `<table class="t"><tr><th>접수</th><th>상태</th><th>내용</th><th>분류 → 담당</th><th>긴급도</th></tr>${fr.map((f) => `<tr><td>${t(f.reported_at)}</td><td>${f.status}</td><td>${esc(f.comment)}</td><td>${f.category} → ${f.team}</td><td>${Math.round((+f.urgency || 0) * 100)}%</td></tr>`).join("")}</table>` : '<div class="note">접수 없음</div>'}</div>
      <div><h3>상태 변경 이력</h3>${ev.length ? `<table class="t"><tr><th>시각</th><th>변경</th><th>사유</th></tr>${ev.map((x) => `<tr><td>${t(x.occurred_at)}</td><td>${x.from_status || "-"} → ${x.to_status}</td><td>${esc(x.reason || "")}</td></tr>`).join("")}</table>` : '<div class="note">이력 없음</div>'}</div>`);
    bindLots();
    $("dBody").querySelectorAll("tr[data-al]").forEach((tr) => (tr.onclick = () => openAlarm(+tr.dataset.al)));
  }

  async function openLot(id) {
    loading("LOT", id);
    const [[l], hist, cells] = await Promise.all([
      rest(`lot?select=lot_id,model_id,order_no,status,hold,created_at&lot_id=eq.${enc(id)}`),
      rest(`v_work_done?select=process,equipment_id,worker_name,started_at,ended_at,work_min,in_qty,loss_qty,out_qty&lot_id=eq.${enc(id)}&order=started_at`),
      rest(`cell?select=status&lot_id=eq.${enc(id)}`),
    ]);
    const q = S.queue.find((x) => x.lot_id === id);
    const cnt = {}; cells.forEach((c) => (cnt[c.status] = (cnt[c.status] || 0) + 1));
    drawer("LOT", id, `${kv([["모델 · 수주", `${l.model_id} · ${l.order_no || "-"}`], ["현재 공정", `${l.status}${q ? " · " + (q.qhold ? "품질 HOLD (클레임 " + q.qhold_claims + ")" : q.work_status) : ""}`], ["입고", t(l.created_at)]])}
      ${kv([["정상·출하", fmt((cnt["정상"] || 0) + (cnt["출하"] || 0))], ["불량 (판정 전)", fmt(cnt["불량"] || 0)], ["파손·폐기", fmt((cnt["파손"] || 0) + (cnt["폐기"] || 0))]])}
      <div><h3>공정 이력</h3>${hist.length ? `<table class="t"><tr><th>공정</th><th>설비</th><th>작업자</th><th>시작</th><th>분</th><th>In</th><th>Loss</th><th>Out</th></tr>${hist.map((h) => `<tr><td>${h.process}</td><td>${h.equipment_id || "-"}</td><td>${esc(h.worker_name || "-")}</td><td>${t(h.started_at)}</td><td>${h.work_min ?? "-"}</td><td>${fmt(h.in_qty)}</td><td>${fmt(h.loss_qty)}</td><td>${fmt(h.out_qty)}</td></tr>`).join("")}</table>` : '<div class="note">끝난 공정이 아직 없습니다</div>'}</div>`);
  }

  function openProcess(p) {
    const q = S.queue.filter((x) => !p || x.process === p).sort((a, b) => PROCESSES.indexOf(a.process) - PROCESSES.indexOf(b.process) || (a.work_status === "대기") - (b.work_status === "대기")
      || (a.due_date || "9").localeCompare(b.due_date || "9") || (a.queue_no || 0) - (b.queue_no || 0));
    const eqs = p ? S.eq.filter((e) => e.process === p) : [];
    const d = S.doneToday.filter((x) => !p || x.process === p);
    drawer("Process", p || "라인 안 LOT 전체", `${kv([["진행", q.filter((x) => x.work_status === "진행").length], ["대기", q.filter((x) => x.work_status === "대기").length], ["오늘 처리", `${d.length} LOT`]])}
      ${eqs.length ? `<div class="note">설비 ${eqs.filter((e) => !standby(e)).length}대 · ${eqs.map((e) => `${e.equipment_id.slice(-1)}호기 ${e.spare ? `예비 (${(spareOf(e.equipment_id) || {}).state || "예비 대기"})` : mshort(e.models) + (e.models ? " 전용" : "")}`).join(" / ")} · 표준 ${eqs[0].std_min || "-"}분 · 줄이 서면 납기 급한 LOT부터</div>` : ""}
      ${q.length ? `<table class="t"><tr><th>LOT</th><th>모델</th><th>공정</th><th>상태</th><th>설비</th><th>납기</th><th>셀</th><th>경과</th></tr>${q.map((x) => `<tr class="clk" data-lot="${x.lot_id}"><td>${x.lot_id}</td><td>${x.model_id}</td><td>${x.process}</td><td style="color:${x.qhold || x.work_status === "HOLD" ? "var(--warn)" : x.work_status === "진행" ? "var(--ok)" : "var(--mut)"}">${x.qhold ? "품질 HOLD " + x.qhold_claims : x.work_status}</td><td>${x.equipment_id || (x.queue_no ? `${x.queue_no}번째` : "-")}</td><td class="nw">${dueTxt(x.due_date)}</td><td>${fmt(x.good_cells)}</td><td>${x.elapsed_min != null ? x.elapsed_min + "분" : "-"}</td></tr>`).join("")}</table>` : '<div class="note">지금 이 공정에 LOT 이 없습니다</div>'}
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
  let busy = false;
  async function tick() {
    if (busy || (document.hidden && S)) return;             // 앞 조회가 안 끝났거나 탭이 가려져 있으면 건너뛴다 (DB에 조회가 쌓이지 않게)
    busy = true;
    try { await load(); render(); badge(true); }
    catch (e) { console.warn("[Display MES]", e); badge(false, String(e.message || e)); }
    finally { busy = false; }
  }
  document.addEventListener("visibilitychange", () => { if (!document.hidden) tick(); });
  setInterval(() => ($("clock").textContent = new Date().toLocaleTimeString("ko-KR", { hour12: false, timeZone: "Asia/Seoul" })), 1000);
  if (!cfg.supabaseUrl || !cfg.supabaseKey) { $("src").textContent = "config.js 에 Supabase 주소·공개 키가 없습니다"; $("src").className = "chip err"; return; }
  tick(); setInterval(tick, REFRESH);
})();
