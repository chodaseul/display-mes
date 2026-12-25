/*
 * Display MES · 관제 화면 실데이터 계층
 * - config.js 에 Supabase 주소·공개 키가 있으면 5초마다 실제 DB를 읽어 가짜 데이터 위에 덮어쓴다.
 * - 없으면 data.mock.js 그대로 동작한다 (시연 모드 포함).
 * - app.js 가 쓰는 함수(getSnapshot / subscribe / simulate)는 그대로 유지한다.
 *
 * 실데이터로 바뀌는 것: 오늘 투입 LOT 수, 공정별 재공, 열처리 호기별 현재 LOT·모델·순차·허용 모델,
 *                     지그 목록·상태, 지그 좌석도(v_carrier_seats), 파손으로 빈 좌석
 * 아직 가짜인 것:      온도, 알람, 할 일, 설비 타임라인 (설비 보전 모듈에서 연결 예정)
 */
(function () {
  const cfg = window.DISPLAY_MES_CONFIG || {};
  const mock = window.DashboardMock;
  if (!mock || !cfg.supabaseUrl || !cfg.supabaseKey) {
    window.DashboardSource = "mock";
    return;
  }

  const base = cfg.supabaseUrl.replace(/\/$/, "") + "/rest/v1/";
  const headers = { apikey: cfg.supabaseKey, Authorization: "Bearer " + cfg.supabaseKey };
  const PROCESSES = ["원장 입고", "가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"];
  let live = null;          // 마지막으로 읽은 실데이터
  let lastError = null;
  const listeners = [];

  async function rest(path) {
    const res = await fetch(base + path, { headers });
    if (!res.ok) throw new Error(res.status + " " + path.split("?")[0]);
    return res.json();
  }

  async function count(path) {
    const res = await fetch(base + path, { headers: { ...headers, Prefer: "count=exact", Range: "0-0" } });
    if (!res.ok) throw new Error(res.status + " count " + path.split("?")[0]);
    const range = res.headers.get("content-range") || "*/0";
    return Number(range.split("/")[1]) || 0;
  }

  // 한국 날짜 (DB는 UTC로 저장하므로 화면에서 맞춘다)
  function kstDate(t) {
    return new Date(new Date(t).getTime() + 9 * 3600e3).toISOString().slice(0, 10);
  }

  function fmtTime(iso) {
    if (!iso) return "-";
    const d = new Date(iso);
    const p = (n) => String(n).padStart(2, "0");
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  }

  async function load() {
    const today = kstDate(Date.now());
    const [carriers, lots, runs, allowed] = await Promise.all([
      rest("carrier?select=carrier_id,status,use_count,last_cleaned_at&order=carrier_id"),
      rest("lot?select=lot_id,model_id,status,hold,created_at&order=created_at.desc&limit=50"),
      rest("heat_run?select=heat_run_id,equipment_id,seq,lot_id,started_at&order=started_at.desc&limit=30"),
      rest("model_equipment?select=model_id,equipment_id"),
    ]);

    // 지그: 사용 중인 지그 중 첫 번째를 좌석도에 보여준다
    const inUse = carriers.filter((c) => c.status === "사용 중");
    const selected = (inUse[0] || carriers[0] || {}).carrier_id;
    const seats = selected
      ? await rest(`v_carrier_seats?select=carrier_id,row_no,col_no,cell_id,lot_id,status&carrier_id=eq.${encodeURIComponent(selected)}`)
      : [];
    const breaks = selected ? await count(`break_log?select=break_id&carrier_id=eq.${encodeURIComponent(selected)}`) : 0;

    // 파손 당김으로 비게 된 좌석 = 지그 맨 뒤쪽 빈칸 (breaks 개수만큼)
    const occupied = new Set(seats.map((s) => `${s.row_no}-${s.col_no}`));
    const empties = [];
    for (let r = 10; r >= 1 && empties.length < breaks; r -= 1)
      for (let c = 10; c >= 1 && empties.length < breaks; c -= 1)
        if (!occupied.has(`${r}-${c}`)) empties.push({ carrier_id: selected, row_no: r, col_no: c, kind: "파손", equipment_id: null });

    // 공정별 재공 (정상 셀 수). 원장 입고는 아직 가공 전 LOT의 셀 수로 본다
    const wip = await Promise.all(PROCESSES.map((p) =>
      p === "원장 입고" ? Promise.resolve(lots.filter((l) => l.status === "원장 입고").length * 500)
                        : count(`cell?select=cell_id&status=eq.${encodeURIComponent("정상")}&current_process=eq.${encodeURIComponent(p)}`)));

    const lotModel = Object.fromEntries(lots.map((l) => [l.lot_id, l.model_id]));
    const allowedBy = {};
    allowed.forEach((a) => (allowedBy[a.equipment_id] = (allowedBy[a.equipment_id] || []).concat(a.model_id)));
    const latestRun = {};
    runs.forEach((r) => { if (!latestRun[r.equipment_id]) latestRun[r.equipment_id] = r; });

    live = {
      inputLots: lots.filter((l) => l.created_at && kstDate(l.created_at) === today).length,
      carriers: carriers.map((c) => ({ ...c, last_cleaned_at: fmtTime(c.last_cleaned_at) })),
      selected, seats, empties, wip, latestRun, lotModel, allowedBy,
    };
    lastError = null;
  }

  function merge(snapshot) {
    snapshot.source = live ? "live" : "mock";
    snapshot.source_error = lastError;
    if (!live) return snapshot;
    snapshot.kpi.input_lots = live.inputLots;
    snapshot.processes.forEach((p, i) => { if (typeof live.wip[i] === "number") p.wip = live.wip[i]; });
    snapshot.furnaces.forEach((f) => {
      const run = live.latestRun[f.equipment_id];
      f.current_lot = run ? run.lot_id : "-";
      f.model_id = run ? live.lotModel[run.lot_id] || "-" : "-";
      f.seq = run ? run.seq : 0;
      if (live.allowedBy[f.equipment_id]) f.allowed_models = live.allowedBy[f.equipment_id];
    });
    if (live.selected) {
      snapshot.jigs.carriers = live.carriers;
      snapshot.jigs.selected_jig = live.selected;
      snapshot.jigs.v_carrier_seats = live.seats;
      snapshot.jigs.seat_events = live.empties;
    }
    return snapshot;
  }

  function badge() {
    let el = document.getElementById("source-badge");
    if (!el) {
      el = document.createElement("div");
      el.id = "source-badge";
      el.style.cssText = "position:fixed;right:16px;bottom:12px;z-index:50;font:600 12px/1 system-ui,sans-serif;padding:6px 10px;border-radius:999px;border:1px solid currentColor;background:rgba(7,17,31,.85)";
      document.body.appendChild(el);
    }
    el.style.color = live ? "#5FD39A" : "#F0B44A";
    el.textContent = live ? "● LIVE · Supabase" : lastError ? "● 데모 데이터 · DB 연결 실패" : "● 데모 데이터";
    el.title = lastError || "";
  }

  async function refresh() {
    try { await load(); } catch (e) { lastError = String(e.message || e); console.warn("[Display MES] live load failed:", lastError); }
    const snap = merge(mock.getSnapshot());
    listeners.forEach((fn) => fn(snap));
    if (document.body) badge();
  }

  const mockSubscribe = mock.subscribe;
  window.DashboardMock = {
    getSnapshot: () => merge(mock.getSnapshot()),
    subscribe(onChange) {
      listeners.push(onChange);
      const off = mockSubscribe((snap) => onChange(merge(snap)));   // 온도·알람 등 가짜 흐름은 계속
      return () => { off(); listeners.splice(listeners.indexOf(onChange), 1); };
    },
    simulate: mock.simulate,
  };
  window.DashboardSource = "live";

  refresh();
  setInterval(refresh, cfg.refreshMs || 5000);
})();
