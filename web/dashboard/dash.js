/*
 * Display MES · 관제 모니터링
 * Supabase REST(공개 키, 읽기 전용)로 5초마다 읽는다. 무엇이든 누르면 오른쪽 상세 창이 열린다.
 *   요약 KPI → 공정 흐름 · 설비 상태 → 지그 600개 현황 → 예외(지금 봐야 할 것) → MTTR · 알람 호출
 */
(() => {
  const cfg = window.DISPLAY_MES_CONFIG || {};
  const BASE = (cfg.supabaseUrl || "").replace(/\/$/, "") + "/rest/v1/";
  const H = { apikey: cfg.supabaseKey, Authorization: "Bearer " + cfg.supabaseKey };
  const REFRESH = cfg.refreshMs || 5000;
  const PROCESSES = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"];
  const JIG = [
    ["사용 중", "var(--s-use)"], ["세척 대기", "var(--s-wash)"], ["세척 중", "var(--s-washing)"],
    ["검사 대기", "var(--s-insp)"], ["사용 가능", "var(--s-ok)"], ["사용 금지", "var(--s-ban)"],
  ];
  const JIG_COLOR = Object.fromEntries(JIG);
  const EQ_COLOR = { "가동": "var(--ok)", "주의": "var(--warn)", "정지": "var(--bad)" };
  const $ = (id) => document.getElementById(id);
  const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
  const enc = encodeURIComponent;
  const fmt = (n) => (n == null ? "-" : Number(n).toLocaleString("ko-KR"));
  const t = (iso) => {
    if (!iso) return "-";
    const d = new Date(iso);
    return d.toLocaleString("ko-KR", { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "Asia/Seoul" });
  };
  const mins = (a, b) => Math.round(((b ? new Date(b) : new Date()) - new Date(a)) / 6e4);
  const todayKST = () => {
    const k = new Date(Date.now() + 9 * 3600e3).toISOString().slice(0, 10);
    return new Date(k + "T00:00:00+09:00").toISOString();
  };

  async function rest(path) {
    const r = await fetch(BASE + path, { headers: H });
    if (!r.ok) throw new Error(r.status + " " + path.split("?")[0]);
    return r.json();
  }

  let S = null;          // 마지막 스냅샷
  let jigFilter = null;  // 범례로 지그 상태 하나만 보기
  let workers = {};

  async function load() {
    const today = todayKST();
    const [eq, jigs, queue, alarms, stops, resp, loc, life, lotsToday, doneToday, calls] = await Promise.all([
      rest("equipment?select=equipment_id,name,process,status&order=equipment_id"),
      rest("carrier?select=carrier_id,status,use_count&order=carrier_id"),
      rest("v_work_queue?select=lot_id,model_id,process,work_status,equipment_id,worker_name,started_at,elapsed_min,good_cells,hold_min"),
      rest("alarm?select=alarm_id,grade,source_module,equipment_id,carrier_id,message,status,call_level,occurred_at,acked_at&status=neq." + enc("해제") + "&order=occurred_at.desc"),
      rest("v_stop_loss?select=shift,stop_minutes,lost_cells,run_at&run_at=not.is.null"),
      rest("v_alarm_response?select=shift,ack_minutes&grade=eq." + enc("상") + "&acked_at=not.is.null"),
      rest("v_jig_location?select=process,jigs,lots"),
      rest("v_jig_life_break?select=use_band,jigs,breaks_per_1k"),
      rest("lot?select=lot_id&created_at=gte." + enc(today)),
      rest("v_work_done?select=process,in_qty,loss_qty,out_qty&ended_at=gte." + enc(today)),
      rest("alarm?select=alarm_id,grade,equipment_id,message,status,call_level,occurred_at,acked_at&grade=eq." + enc("상") + "&order=occurred_at.desc&limit=4"),
    ]);
    if (!Object.keys(workers).length) {
      const w = await rest("worker?select=worker_id,name,role");
      workers = Object.fromEntries(w.map((x) => [x.worker_id, x]));
    }
    const ids = calls.map((a) => a.alarm_id);
    const callRows = ids.length ? await rest("alarm_call?select=alarm_id,call_level,worker_id,sent_at,responded_at&alarm_id=in.(" + ids.join(",") + ")") : [];
    S = { eq, jigs, queue, alarms, stops, resp, loc, life, lotsToday, doneToday, calls, callRows, at: new Date() };
  }

  // ---------------------------------------------------------------- 렌더
  function render() {
    if (!S) return;
    renderKpis(); renderFlow(); renderEquip(); renderJigs(); renderExceptions(); renderMttr(); renderCalls();
  }

  function avg(a) { return a.length ? a.reduce((x, y) => x + y, 0) / a.length : 0; }

  function renderKpis() {
    const run = S.eq.filter((e) => e.status === "가동").length;
    const stopped = S.eq.filter((e) => e.status === "정지").length;
    const active = S.queue.filter((q) => q.work_status !== "대기").length;
    const hold = S.queue.filter((q) => q.work_status === "HOLD").length;
    const openHi = S.alarms.filter((a) => a.grade === "상").length;
    const free = S.jigs.filter((j) => j.status === "사용 가능").length;
    const m = (s) => avg(S.stops.filter((x) => !s || x.shift === s).map((x) => +x.stop_minutes));
    const out = S.doneToday.filter((d) => d.process === "포장·출하").reduce((a, d) => a + (d.out_qty || 0), 0);
    const k = [
      { l: "오늘 입고 LOT", v: S.lotsToday.length, s: `출하 ${fmt(out)}셀`, go: () => openProcess(null) },
      { l: "작업 중 LOT", v: active, s: hold ? `HOLD ${hold}` : "HOLD 없음", cls: hold ? "warn" : "", go: () => openProcess(null) },
      { l: "가동 설비", v: `${run}/${S.eq.length}`, s: stopped ? `정지 ${stopped}대` : "모두 가동", cls: stopped ? "bad" : "ok", go: () => stopped && openEquip(S.eq.find((e) => e.status === "정지").equipment_id) },
      { l: "열린 알람", v: S.alarms.length, s: `상 ${openHi} · 중·하 ${S.alarms.length - openHi}`, cls: openHi ? "bad" : S.alarms.length ? "warn" : "ok", go: () => S.alarms[0] && openAlarm(S.alarms[0].alarm_id) },
      { l: "MTTR (평균 복구)", v: `${m().toFixed(1)}분`, s: `야간 ${m("야간").toFixed(1)} · 주간 ${m("주간").toFixed(1)}`, go: () => $("mttr").scrollIntoView({ behavior: "smooth", block: "center" }) },
      { l: "투입 가능 지그", v: fmt(free), s: `LOT ${Math.floor(free / 5)}개분`, cls: free < 100 ? "warn" : "ok", go: () => { jigFilter = "사용 가능"; renderJigs(); $("jigGrid").scrollIntoView({ behavior: "smooth", block: "center" }); } },
    ];
    $("kpis").innerHTML = k.map((x, i) => `<div class="kpi ${x.cls || ""}" data-i="${i}"><div class="l">${x.l}</div><div class="v">${x.v}</div><div class="s">${x.s}</div></div>`).join("");
    $("kpis").querySelectorAll(".kpi").forEach((el) => (el.onclick = () => k[+el.dataset.i].go()));
  }

  function renderFlow() {
    const html = PROCESSES.map((p) => {
      const q = S.queue.filter((x) => x.process === p);
      const w = q.filter((x) => x.work_status === "대기").length, r = q.filter((x) => x.work_status === "진행").length, h = q.filter((x) => x.work_status === "HOLD").length;
      const cells = q.reduce((a, x) => a + (x.good_cells || 0), 0);
      return `<div class="st ${h ? "hot" : ""}" data-p="${p}"><div class="n">${p}</div><div class="big">${q.length}<span class="muted"> LOT</span></div>
        <div class="c">대기 <b>${w}</b> · 진행 <b>${r}</b>${h ? ` · <b class="h">HOLD ${h}</b>` : ""}</div><div class="c">${fmt(cells)} 셀</div></div>`;
    }).join('<div class="ar">▶</div>');
    $("flow").innerHTML = html;
    $("flow").querySelectorAll(".st").forEach((el) => (el.onclick = () => openProcess(el.dataset.p)));
  }

  function renderEquip() {
    $("equip").innerHTML = S.eq.map((e) => {
      const lot = S.queue.find((q) => q.equipment_id === e.equipment_id && q.work_status !== "대기");
      return `<div class="eq ${e.status === "정지" ? "stop" : ""}" data-id="${e.equipment_id}"><div style="min-width:0"><div class="nm">${esc(e.name)}</div>
        <div class="sub">${lot ? `${lot.lot_id} · ${lot.work_status}` : e.process}</div></div><span class="dot" style="background:${EQ_COLOR[e.status]}" title="${e.status}"></span></div>`;
    }).join("");
    $("equip").querySelectorAll(".eq").forEach((el) => (el.onclick = () => openEquip(el.dataset.id)));
  }

  function renderJigs() {
    const n = S.jigs.length;
    const cnt = Object.fromEntries(JIG.map(([s]) => [s, S.jigs.filter((j) => j.status === s).length]));
    $("jigTotal").textContent = `· ${fmt(n)}개`;
    $("jigBar").innerHTML = JIG.map(([s, c]) => cnt[s] ? `<span title="${s} ${cnt[s]}" data-s="${s}" style="width:${(cnt[s] / n) * 100}%;background:${c}"></span>` : "").join("");
    $("jigLegend").innerHTML = JIG.map(([s, c]) => `<span data-s="${s}" class="${jigFilter && jigFilter !== s ? "off" : ""}"><i style="background:${c}"></i>${s} <b>${cnt[s]}</b></span>`).join("")
      + `<span data-s="" class="${jigFilter ? "" : "off"}" title="전체 보기">⟲ 전체</span><span style="cursor:default"><i style="background:transparent;box-shadow:inset 0 0 0 1.5px #fff"></i>사용 150회↑</span>`;
    const pick = (s) => { jigFilter = s && jigFilter !== s ? s : null; renderJigs(); };
    $("jigLegend").querySelectorAll("span[data-s]").forEach((el) => (el.onclick = () => pick(el.dataset.s)));
    $("jigBar").querySelectorAll("span").forEach((el) => (el.onclick = () => pick(el.dataset.s)));
    $("jigGrid").innerHTML = S.jigs.map((j) => `<i data-id="${j.carrier_id}" title="${j.carrier_id} · ${j.status} · 사용 ${j.use_count}회" class="${j.use_count >= 150 ? "worn" : ""} ${jigFilter && j.status !== jigFilter ? "dim" : ""}" style="background:${JIG_COLOR[j.status] || "#555"}"></i>`).join("");
    $("jigGrid").onclick = (ev) => { const id = ev.target.dataset && ev.target.dataset.id; if (id) openJig(id); };

    const maxLoc = Math.max(1, ...S.loc.map((l) => l.jigs));
    $("jigLoc").innerHTML = S.loc.length ? S.loc.sort((a, b) => PROCESSES.indexOf(a.process) - PROCESSES.indexOf(b.process)).map((l) =>
      `<div class="row"><span>${l.process}</span><div class="bar"><i style="width:${(l.jigs / maxLoc) * 100}%;background:var(--s-use)"></i></div><span class="num">${l.jigs}</span></div>`).join("") : '<div class="note">사용 중 지그 없음</div>';
    const maxB = Math.max(0.01, ...S.life.map((l) => +l.breaks_per_1k || 0));
    $("jigLife").innerHTML = S.life.map((l) => `<div class="row"><span>${l.use_band}회</span><div class="bar"><i style="width:${((+l.breaks_per_1k || 0) / maxB) * 100}%;background:${l.use_band === "150+" ? "var(--bad)" : "var(--mut)"}"></i></div><span class="num">${(+l.breaks_per_1k || 0).toFixed(2)}</span></div>`).join("");

    const free = cnt["사용 가능"], wait = cnt["세척 대기"] + cnt["세척 중"] + cnt["검사 대기"];
    const waitLots = S.queue.filter((q) => q.process === "가공" && q.work_status === "대기").length;
    $("jigForecast").innerHTML = `<b>${Math.floor(free / 5)} LOT</b>지금 바로 가공에 넣을 수 있는 양 (지그 ${free}개 ÷ 5)<br>
      세척·검사 대기 <b style="display:inline;font-size:14px">${wait}</b>개가 풀리면 +${Math.floor(wait / 5)} LOT
      ${cnt["검사 대기"] > 60 ? `<br><span class="w">⚠ 검사 대기 ${cnt["검사 대기"]}개 · 틀어짐 검사가 병목</span>` : ""}
      ${waitLots ? `<br>가공 대기 LOT ${waitLots}개` : ""}`;
  }

  function exceptionsList() {
    const ex = [];
    S.alarms.forEach((a) => ex.push({ g: a.grade, tag: a.grade + " 알람", t: a.message,
      d: `${a.equipment_id || a.carrier_id || a.source_module} · ${t(a.occurred_at)} · ${a.acked_at ? "확인됨 · 조치 중" : a.call_level ? a.call_level + "차 호출 · 응답 대기 " + mins(a.occurred_at) + "분" : "호출 전"}`,
      go: () => openAlarm(a.alarm_id), rank: a.grade === "상" ? 0 : a.grade === "중" ? 2 : 4 }));
    S.eq.filter((e) => e.status === "정지").forEach((e) => ex.push({ g: "상", tag: "설비 정지", t: `${e.name} 정지`, d: "정지 손실 발생 중", go: () => openEquip(e.equipment_id), rank: 1 }));
    S.queue.filter((q) => q.work_status === "HOLD").forEach((q) => ex.push({ g: "중", tag: "HOLD", t: `${q.lot_id} · ${q.process} HOLD`, d: `${q.equipment_id || ""} · ${q.worker_name || ""} · 경과 ${q.elapsed_min}분`, go: () => openLot(q.lot_id), rank: 2 }));
    S.queue.filter((q) => q.work_status === "진행" && q.elapsed_min > 120).forEach((q) => ex.push({ g: "하", tag: "지연", t: `${q.lot_id} · ${q.process} ${q.elapsed_min}분째`, d: `${q.equipment_id} · ${q.worker_name || ""}`, go: () => openLot(q.lot_id), rank: 4 }));
    const worn = S.jigs.filter((j) => j.status === "사용 중" && j.use_count >= 150);
    if (worn.length) ex.push({ g: "중", tag: "노후 지그", t: `사용 150회↑ 지그 ${worn.length}개가 투입 중`, d: worn.slice(0, 6).map((j) => j.carrier_id).join(", ") + (worn.length > 6 ? " …" : "") + " · 파손 위험 높음", go: () => openJig(worn[0].carrier_id), rank: 3 });
    const free = S.jigs.filter((j) => j.status === "사용 가능").length;
    if (free < 50) ex.push({ g: "상", tag: "지그 부족", t: `투입 가능 지그 ${free}개`, d: "세척·검사를 먼저 돌려야 가공 가능", go: () => { jigFilter = "검사 대기"; renderJigs(); }, rank: 1 });
    return ex.sort((a, b) => a.rank - b.rank);
  }

  function renderExceptions() {
    const ex = exceptionsList();
    $("exCount").textContent = ex.length;
    $("exCount").className = "badge" + (ex.length ? "" : " zero");
    $("exceptions").innerHTML = ex.length ? ex.map((x, i) => `<div class="ex g${x.g}" data-i="${i}"><span class="tg">${x.tag}</span><div style="min-width:0"><div class="t">${esc(x.t)}</div><div class="d">${esc(x.d)}</div></div></div>`).join("")
      : '<div class="empty">지금 봐야 할 것이 없습니다 ✓</div>';
    $("exceptions").querySelectorAll(".ex").forEach((el) => (el.onclick = () => ex[+el.dataset.i].go()));
  }

  function renderMttr() {
    const by = (s) => S.stops.filter((x) => x.shift === s);
    const m = (arr) => avg(arr.map((x) => +x.stop_minutes));
    const day = m(by("주간")), night = m(by("야간")), all = m(S.stops);
    const ackD = avg(S.resp.filter((x) => x.shift === "주간").map((x) => +x.ack_minutes));
    const ackN = avg(S.resp.filter((x) => x.shift === "야간").map((x) => +x.ack_minutes));
    const lost = S.stops.reduce((a, x) => a + (x.lost_cells || 0), 0);
    $("mttr").innerHTML = `<div class="big"><div><small>MTTR 전체</small><b>${all.toFixed(1)}분</b></div><div><small>주간</small><b>${day.toFixed(1)}분</b></div><div class="n"><small>야간</small><b>${night.toFixed(1)}분</b></div></div>
      <div class="mini"><div class="row"><span>응답 · 주간</span><div class="bar"><i style="width:${Math.min(100, (ackD / Math.max(ackD, ackN, 1)) * 100)}%;background:var(--blue)"></i></div><span class="num">${ackD.toFixed(1)}분</span></div>
      <div class="row"><span>응답 · 야간</span><div class="bar"><i style="width:${Math.min(100, (ackN / Math.max(ackD, ackN, 1)) * 100)}%;background:var(--warn)"></i></div><span class="num">${ackN.toFixed(1)}분</span></div></div>
      <p>정지 ${S.stops.length}회 · 정지 손실 <em>${fmt(lost)}셀</em><br>야간은 응답이 <em>${(ackN - ackD).toFixed(1)}분</em> 늦다 → 1차 무응답 10분이면 2차 자동 호출 (텔레그램)</p>`;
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

  async function openJig(id) {
    loading("Jig", id);
    const [[j], seats, insp, brk] = await Promise.all([
      rest(`carrier?select=carrier_id,status,use_count,last_cleaned_at&carrier_id=eq.${enc(id)}`),
      rest(`v_carrier_seats?select=row_no,col_no,cell_id,lot_id&carrier_id=eq.${enc(id)}`),
      rest(`jig_inspection?select=inspected_at,skew_mm,result&carrier_id=eq.${enc(id)}&order=inspected_at.desc&limit=5`),
      rest(`break_log?select=occurred_at,row_no,col_no,cell_id,equipment_id&carrier_id=eq.${enc(id)}&order=occurred_at.desc&limit=5`),
    ]);
    const occ = Object.fromEntries(seats.map((s) => [`${s.row_no}-${s.col_no}`, s.cell_id]));
    let grid = '<div class="h"></div>' + [...Array(10)].map((_, c) => `<div class="h">${c + 1}</div>`).join("");
    for (let r = 1; r <= 10; r++) {
      grid += `<div class="h">${r}</div>`;
      for (let c = 1; c <= 10; c++) { const cid = occ[`${r}-${c}`]; grid += cid ? `<div class="c" title="${cid}">${cid.split("-").slice(-2).join("-")}</div>` : `<div class="c e" title="빈 좌석">·</div>`; }
    }
    const lot = seats[0] && seats[0].lot_id;
    drawer("Jig", id, `${kv([["상태", `<span style="color:${JIG_COLOR[j.status]}">${j.status}</span>`], ["사용 횟수", `${j.use_count}회${j.use_count >= 150 ? " ⚠" : ""}`], ["마지막 세척", t(j.last_cleaned_at)]])}
      ${seats.length ? `<div><h3>좌석판 · LOT <a href="#" id="jLot" style="color:var(--acc)">${lot}</a> · 셀 ${seats.length}/100</h3><div class="seat">${grid}</div><div class="note" style="margin-top:6px">행 = 원장 · 열 = 원장 안 위치 · 주황 점선 = 파손으로 비게 된 좌석</div></div>` : '<div class="note">지금은 셀이 앉아 있지 않은 지그입니다.</div>'}
      <div><h3>틀어짐 검사 (기준 1.00mm)</h3>${insp.length ? `<table class="t"><tr><th>시각</th><th>틀어짐</th><th>결과</th></tr>${insp.map((i) => `<tr><td>${t(i.inspected_at)}</td><td>${(+i.skew_mm).toFixed(2)}mm</td><td style="color:${i.result === "합격" ? "var(--ok)" : "var(--bad)"}">${i.result}</td></tr>`).join("")}</table>` : '<div class="note">기록 없음</div>'}</div>
      <div><h3>파손 이력</h3>${brk.length ? `<table class="t"><tr><th>시각</th><th>좌석</th><th>설비</th><th>셀</th></tr>${brk.map((b) => `<tr><td>${t(b.occurred_at)}</td><td>${b.row_no}-${b.col_no}</td><td>${b.equipment_id || "-"}</td><td>${b.cell_id || "-"}</td></tr>`).join("")}</table>` : '<div class="note">파손 없음</div>'}</div>`);
    const a = $("jLot"); if (a) a.onclick = (e) => { e.preventDefault(); openLot(lot); };
  }

  async function openEquip(id) {
    const e = S.eq.find((x) => x.equipment_id === id) || { name: id };
    loading("Equipment", e.name);
    const [ev, al] = await Promise.all([
      rest(`equipment_event?select=occurred_at,from_status,to_status,reason&equipment_id=eq.${enc(id)}&order=occurred_at.desc&limit=10`),
      rest(`alarm?select=alarm_id,grade,message,status,occurred_at,acked_at&equipment_id=eq.${enc(id)}&order=occurred_at.desc&limit=6`),
    ]);
    const cur = S.queue.filter((q) => q.equipment_id === id && q.work_status !== "대기");
    const st = S.stops.length; // 전체 정지 수 참고
    drawer("Equipment", `${e.name} (${id})`, `${kv([["상태", `<span style="color:${EQ_COLOR[e.status]}">${e.status}</span>`], ["공정", e.process], ["작업 중 LOT", cur.length ? cur.map((c) => c.lot_id).join(", ") : "-"]])}
      ${cur.length ? `<div><h3>작업 중</h3><table class="t"><tr><th>LOT</th><th>상태</th><th>작업자</th><th>경과</th></tr>${cur.map((c) => `<tr class="clk" data-lot="${c.lot_id}"><td>${c.lot_id}</td><td>${c.work_status}</td><td>${c.worker_name || "-"}</td><td>${c.elapsed_min}분</td></tr>`).join("")}</table></div>` : ""}
      <div><h3>알람</h3>${al.length ? `<table class="t"><tr><th>#</th><th>등급</th><th>내용</th><th>상태</th><th>발생</th></tr>${al.map((a) => `<tr class="clk" data-al="${a.alarm_id}"><td>${a.alarm_id}</td><td>${a.grade}</td><td>${esc(a.message)}</td><td>${a.status}</td><td>${t(a.occurred_at)}</td></tr>`).join("")}</table>` : '<div class="note">알람 없음</div>'}</div>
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
    drawer("LOT", id, `${kv([["모델", l.model_id], ["현재 공정", `${l.status}${q ? " · " + q.work_status : ""}`], ["입고", t(l.created_at)]])}
      ${kv([["정상·출하", fmt((cnt["정상"] || 0) + (cnt["출하"] || 0))], ["불량", fmt(cnt["불량"] || 0)], ["파손·폐기", fmt((cnt["파손"] || 0) + (cnt["폐기"] || 0))]])}
      <div><h3>공정 이력</h3>${hist.length ? `<table class="t"><tr><th>공정</th><th>설비</th><th>작업자</th><th>시작</th><th>분</th><th>In</th><th>Loss</th><th>Out</th></tr>${hist.map((h) => `<tr><td>${h.process}</td><td>${h.equipment_id || "-"}</td><td>${h.worker_name || "-"}</td><td>${t(h.started_at)}</td><td>${h.work_min ?? "-"}</td><td>${fmt(h.in_qty)}</td><td>${fmt(h.loss_qty)}</td><td>${fmt(h.out_qty)}</td></tr>`).join("")}</table>` : '<div class="note">공정 작업 기록 없음 (시뮬레이션으로 만든 과거 LOT)</div>'}</div>`);
  }

  async function openProcess(p) {
    const q = S.queue.filter((x) => !p || x.process === p).sort((a, b) => PROCESSES.indexOf(a.process) - PROCESSES.indexOf(b.process));
    drawer("Process", p || "진행 중 LOT 전체", `${kv([["대기", q.filter((x) => x.work_status === "대기").length], ["진행", q.filter((x) => x.work_status === "진행").length], ["HOLD", q.filter((x) => x.work_status === "HOLD").length]])}
      ${q.length ? `<table class="t"><tr><th>LOT</th><th>모델</th><th>공정</th><th>상태</th><th>설비</th><th>셀</th><th>경과</th></tr>${q.map((x) => `<tr class="clk" data-lot="${x.lot_id}"><td>${x.lot_id}</td><td>${x.model_id}</td><td>${x.process}</td><td style="color:${x.work_status === "HOLD" ? "var(--warn)" : x.work_status === "진행" ? "var(--ok)" : "var(--mut)"}">${x.work_status}</td><td>${x.equipment_id || "-"}</td><td>${fmt(x.good_cells)}</td><td>${x.elapsed_min != null ? x.elapsed_min + "분" : "-"}</td></tr>`).join("")}</table>` : '<div class="note">LOT 없음</div>'}`);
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
      <div><h3>호출 기록 (텔레그램)</h3>${calls.length ? `<table class="t"><tr><th>단계</th><th>당직자</th><th>호출</th><th>응답</th><th>대기</th></tr>${calls.map((c) => { const w = workers[c.worker_id] || {}; return `<tr><td>${c.call_level}차</td><td>${esc(w.name || c.worker_id)} (${w.role || ""})</td><td>${t(c.sent_at)}</td><td>${c.responded_at ? t(c.responded_at) : "-"}</td><td>${mins(c.sent_at, c.responded_at)}분</td></tr>`; }).join("")}</table>` : '<div class="note">호출 기록 없음 (상 알람만 텔레그램 호출)</div>'}</div>
      ${a.equipment_id ? `<div><a href="#" id="aEq" style="color:var(--acc)">설비 ${a.equipment_id} 상세 보기 →</a></div>` : ""}
      <div class="note">확인 · 해제는 텔레그램 ✅ 버튼이나 현장 화면(알람 · 호출)에서 합니다. 관제 화면은 읽기 전용입니다.</div>`);
    const e = $("aEq"); if (e) e.onclick = (ev) => { ev.preventDefault(); openEquip(a.equipment_id); };
  }

  // ---------------------------------------------------------------- 루프
  function badge(ok, msg) {
    const el = $("src");
    el.className = "chip " + (ok ? "live" : "err");
    el.textContent = ok ? `● LIVE · ${S.at.toLocaleTimeString("ko-KR", { hour12: false })}` : "● 연결 실패";
    el.title = msg || "";
  }
  async function tick() {
    try { await load(); render(); badge(true); }
    catch (e) { console.warn("[Display MES]", e); badge(false, String(e.message || e)); }
  }
  setInterval(() => ($("clock").textContent = new Date().toLocaleTimeString("ko-KR", { hour12: false, timeZone: "Asia/Seoul" })), 1000);
  if (!cfg.supabaseUrl || !cfg.supabaseKey) { $("src").textContent = "config.js 에 Supabase 주소·공개 키가 없습니다"; $("src").className = "chip err"; return; }
  tick(); setInterval(tick, REFRESH);
})();
