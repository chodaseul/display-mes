(function () {
  const app = document.getElementById("app");
  const overlayRoot = document.getElementById("overlay-root");
  const demoMode = new URLSearchParams(window.location.search).get("demo") === "1";
  let lastSnapshot = window.DashboardMock.getSnapshot();

  const escapeHtml = (value) => String(value ?? "").replace(/[&<>"']/g, (char) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[char]);
  const pad = (value) => String(value).padStart(2, "0");
  const number = (value) => Number(value).toLocaleString("ko-KR");
  const timeOf = (value) => new Intl.DateTimeFormat("ko-KR", { hour: "2-digit", minute: "2-digit", hour12: false }).format(new Date(value));

  function formatElapsed(value) {
    const minutes = Math.max(0, Math.floor((Date.now() - new Date(value).getTime()) / 60000));
    if (minutes < 1) return "1분 미만";
    return `${minutes}분 경과`;
  }

  function renderHeader(snapshot) {
    const now = new Date();
    const dateText = new Intl.DateTimeFormat("ko-KR", { year: "numeric", month: "2-digit", day: "2-digit", weekday: "short" }).format(now);
    const clockText = new Intl.DateTimeFormat("ko-KR", { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false }).format(now);
    return `
      <header class="topbar">
        <div class="brand">
          <div class="brand-mark">DM</div>
          <div><div class="brand-name">Display MES</div><div class="brand-subtitle">FACTORY CONTROL CENTER</div></div>
        </div>
        <div class="topbar-center">
          <span class="live-pill"><i class="live-dot"></i>실시간 모니터링</span>
          <span class="shift-pill">교대 <strong>${escapeHtml(snapshot.shift)}</strong></span>
          <span class="time-pill">${escapeHtml(dateText)} · <strong id="clock">${escapeHtml(clockText)}</strong></span>
        </div>
        <div class="duty-strip"><span class="duty-label">당직</span>${snapshot.duty.map((person) => `<span class="duty-chip"><b class="duty-level">${person.call_level}차</b>${escapeHtml(person.role)} · ${escapeHtml(person.name)}</span>`).join("")}</div>
      </header>`;
  }

  function renderKpis(kpi) {
    const cards = [
      { label: "오늘 투입 LOT", value: pad(kpi.input_lots), unit: "LOT", foot: "원장 박스 기준 · 가상 실적", tone: "accent" },
      { label: "오늘 수율", value: `${kpi.yield_rate.toFixed(1)}`, unit: "%", foot: "완료 셀 ÷ 투입 셀", tone: "" },
      { label: "가동 설비", value: pad(kpi.active_equipment), unit: `/ ${pad(kpi.equipment_total)}`, foot: "현재 가동 상태", tone: "accent" },
      { label: "미확인 알람", value: pad(kpi.unacked_alarms), unit: "건", foot: "상 1 · 중 1 · 하 1", tone: "warn" },
      { label: "정지 손실 생산량", value: number(kpi.lost_cells), unit: "셀", foot: "정지 시간 × 시간당 기준 생산량", tone: "stop" }
    ];
    return `<section class="kpis" aria-label="오늘 주요 지표">${cards.map((card, index) => `
      <article class="panel kpi ${card.tone}"><div class="kpi-top"><span>${card.label}</span><span class="kpi-index">KPI 0${index + 1}</span></div><div class="kpi-value">${card.value}<small>${card.unit}</small></div><div class="kpi-foot">${card.foot}</div></article>`).join("")}</section>`;
  }

  function renderProcesses(processes) {
    return `<section class="panel process-panel" aria-label="공정 흐름"><div class="section-head"><div class="section-title">라인 흐름 <span class="section-meta">· 공정별 재공</span></div><div class="section-meta">원장 박스 LOT · 필름포장 전 LOT 혼적 없음</div></div><div class="process-track">${processes.map((item, index) => `
      <div class="process-node ${item.tone}"><span class="process-index">0${index + 1}</span><span class="process-name">${escapeHtml(item.name)}</span><span class="process-qty">${number(item.wip)}<small>셀</small></span><span class="process-state"><i class="state-mark"></i>${escapeHtml(item.state)}</span></div>`).join("")}</div><div class="rework-line"><span class="rework-label">리워크</span><span class="rework-route">포장검사 불량</span><span>↶</span><span class="rework-route">세정</span><span>→</span><span class="rework-route">필름포장 재작업 · 새 QR</span></div></section>`;
  }

  function renderFurnaces(furnaces) {
    return `<section class="furnace-column" aria-label="열처리 설비"><div class="furnace-heading"><span class="section-title">열처리 설비</span><span class="section-meta">호기별 오늘 순차</span></div>${furnaces.map((furnace) => `
      <article class="furnace-card ${furnace.status === "정지" || furnace.status === "주의" ? "alert" : ""}">
        <div class="furnace-top"><span class="furnace-id">${escapeHtml(furnace.name)}</span><span class="furnace-status">● ${escapeHtml(furnace.status)}</span></div>
        <div class="furnace-temp">${furnace.temp_now.toFixed(1)}<small>°C</small></div>
        <div class="furnace-lot">현재 LOT <strong>${escapeHtml(furnace.current_lot)}</strong></div>
        <div class="furnace-meta"><span class="model-tag">${escapeHtml(furnace.model_id)}</span><span>오늘 순차 <b>${pad(furnace.seq)}</b></span><span>설정 ${furnace.temp_set.toFixed(1)}°C</span><span class="furnace-allow">허용 ${furnace.allowed_models.map(escapeHtml).join(" / ")}</span></div>
      </article>`).join("")}</section>`;
  }

  function renderJig(jigs) {
    const seats = jigs.v_carrier_seats;
    const occupied = new Map(seats.map((seat) => [`${seat.row_no}-${seat.col_no}`, seat]));
    const events = new Map(jigs.seat_events.map((event) => [`${event.row_no}-${event.col_no}`, event]));
    const jig = jigs.carriers.find((carrier) => carrier.carrier_id === jigs.selected_jig);
    const seatCells = [];
    for (let row = 1; row <= 10; row += 1) {
      for (let col = 1; col <= 10; col += 1) {
        const key = `${row}-${col}`;
        const seat = occupied.get(key);
        const event = events.get(key);
        if (seat) {
          const label = `${seat.carrier_id} · ${seat.row_no}행 ${seat.col_no}열 · 셀 ID ${seat.cell_id} · LOT ${seat.lot_id} · ${seat.status}`;
          seatCells.push(`<button class="seat" type="button" title="${escapeHtml(label)}" aria-label="${escapeHtml(label)}">${pad(col)}</button>`);
        } else if (event?.kind === "파손") {
          const label = `${jigs.selected_jig} · ${row}행 ${col}열 · 파손 빈칸 · 설비 보고`;
          seatCells.push(`<button class="seat damage" type="button" title="${escapeHtml(label)}" aria-label="${escapeHtml(label)}">×</button>`);
        } else if (event?.kind === "불량") {
          const label = `${jigs.selected_jig} · ${row}행 ${col}열 · 불량 빈칸`;
          seatCells.push(`<button class="seat defect" type="button" title="${escapeHtml(label)}" aria-label="${escapeHtml(label)}">!</button>`);
        } else {
          const label = `${jigs.selected_jig} · ${row}행 ${col}열 · 빈 좌석`;
          seatCells.push(`<button class="seat damage" type="button" title="${escapeHtml(label)}" aria-label="${escapeHtml(label)}">·</button>`);
        }
      }
    }
    const counts = ["사용 중", "세척 대기", "검사 대기", "사용 가능", "사용 금지"].map((status) => ({ status, count: jigs.carriers.filter((carrier) => carrier.status === status).length }));
    return `<section class="panel jig-panel" aria-label="지그 좌석 현황">
      <div class="section-head"><span class="section-title">지그 좌석도 <span class="section-meta">· v_carrier_seats</span></span><div class="jig-head-right"><span class="select-chip">${escapeHtml(jigs.selected_jig)} ▾</span><span class="jig-status">● ${escapeHtml(jig.status)}</span></div></div>
      <div class="jig-overview"><span>사용 횟수 <strong>${jig.use_count}</strong></span><span>최근 세척 <strong>${escapeHtml(jig.last_cleaned_at)}</strong></span><span>셀 ID는 신분 · 지그 행·열은 주소</span></div>
      <div class="jig-content"><div class="grid-wrap"><div class="row-labels">${Array.from({ length: 10 }, (_, index) => `<span>${pad(index + 1)}</span>`).join("")}</div><div class="seat-grid">${seatCells.join("")}</div><div class="col-labels">${Array.from({ length: 10 }, (_, index) => `<span>${pad(index + 1)}</span>`).join("")}</div></div>
        <div class="jig-side"><span class="jig-side-title">좌석 상태 · 행=원장 / 열=원장 안 위치</span><div class="legend"><span class="legend-item"><i class="legend-swatch"></i>셀 있음 · 마우스를 올려 셀 ID 확인</span><span class="legend-item"><i class="legend-swatch caution"></i>파손·불량 빈칸</span></div><div class="jig-counts">${counts.map((item) => `<div class="count-box"><span>${escapeHtml(item.status)}</span><strong>${pad(item.count)}</strong></div>`).join("")}</div><div class="jig-side-title">같은 LOT · 다른 지그</div><div class="carrier-list">${jigs.carriers.map((carrier) => `<span class="carrier-chip ${carrier.carrier_id === jigs.selected_jig ? "selected" : ""}">${carrier.carrier_id}</span>`).join("")}</div></div>
      </div></section>`;
  }

  function renderAlarms(alarms) {
    const sorted = [...alarms].sort((a, b) => ({ 상: 0, 중: 1, 하: 2 }[a.grade] - { 상: 0, 중: 1, 하: 2 }[b.grade]));
    return `<section class="panel alert-panel"><div class="alert-head"><span class="section-title">알람 센터</span><span class="alert-total">미확인 ${pad(alarms.filter((alarm) => !alarm.acked_at && alarm.status === "발생").length)}건</span></div><div class="alarm-list">${sorted.slice(0, 4).map((alarm) => `
      <article class="alarm-item ${alarm.grade === "상" ? "" : alarm.grade === "중" ? "medium" : "low"}"><span class="alarm-grade">${escapeHtml(alarm.grade)}</span><div><div class="alarm-title">${escapeHtml(alarm.message)}</div><div class="alarm-sub">${escapeHtml(alarm.source_module)} · ${escapeHtml(alarm.equipment_id || alarm.carrier_id || "공통")} · ${escapeHtml(alarm.status)}</div></div><span class="alarm-time">${formatElapsed(alarm.occurred_at)}</span></article>`).join("")}</div></section>`;
  }

  function renderTodos(todos) {
    return `<section class="panel todo-panel"><div class="todo-head"><span class="section-title">지금 할 일</span><span class="section-meta">당직·설비 기준</span></div><div class="todo-list">${todos.slice(0, 4).map((todo) => `<div class="todo-item"><i class="todo-dot"></i><span><strong>${escapeHtml(todo.priority)}</strong> · ${escapeHtml(todo.text)}</span><span class="todo-time">${escapeHtml(todo.due)}</span></div>`).join("")}</div>${demoMode ? `<div class="demo-tools"><span class="demo-label">시연 모드</span><button class="demo-button" data-demo="temperature">온도 이탈</button><button class="demo-button" data-demo="escalate">10분 경과</button><button class="demo-button" data-demo="ack">ACK</button><button class="demo-button" data-demo="break">지그 파손</button></div>` : ""}</section>`;
  }

  function renderTimeline(timeline) {
    return `<section class="panel timeline-panel"><div class="timeline-head"><span class="section-title">설비 타임라인 <span class="section-meta">· 최근 8시간</span></span><div class="timeline-legend"><span><i></i>가동</span><span><i class="caution"></i>주의</span><span><i class="stop"></i>정지</span></div></div><div class="timeline-body">${timeline.map((row) => `<div class="timeline-row"><span class="timeline-name">${escapeHtml(row.equipment_id)}</span><div class="timeline-track">${row.segments.map((segment) => `<i class="timeline-segment ${segment.state === "stop" ? "stop" : segment.state === "caution" ? "caution" : ""}" style="left:${segment.start}%;width:${segment.width}%" title="${segment.state === "working" ? "가동" : segment.state === "stop" ? "정지" : "주의"}"></i>`).join("")}</div></div>`).join("")}</div><div class="timeline-axis"><span>13:00</span><span>15:00</span><span>17:00</span><span>19:00</span><span>21:00</span></div></section>`;
  }

  function renderModal(alarms) {
    const alarm = alarms.find((item) => item.grade === "상" && item.status === "발생" && !item.acked_at);
    if (!alarm) {
      overlayRoot.innerHTML = "";
      return;
    }
    const levelRole = alarm.call_level === 1 ? "정비" : alarm.call_level === 2 ? "반장" : "관리자";
    overlayRoot.innerHTML = `<div class="modal-backdrop"><section class="alarm-modal" role="alertdialog" aria-modal="true" aria-labelledby="alarm-title"><div class="modal-kicker blink"><i class="state-mark"></i>상 · 즉시 확인</div><h2 class="modal-title" id="alarm-title">${escapeHtml(alarm.message)}</h2><p class="modal-message">조건 이탈로 해당 회차 LOT을 HOLD 상태로 전환했습니다. 호출 단계에 맞춰 담당자를 확인하세요.</p><div class="modal-details"><div class="modal-detail"><span>설비 / LOT</span><strong>${escapeHtml(alarm.equipment_id)} · ${escapeHtml(alarm.lot_id)}</strong></div><div class="modal-detail"><span>호출 단계</span><strong>${alarm.call_level}차 ${levelRole} · ${escapeHtml(alarm.assigned_to || "대기")}</strong></div><div class="modal-detail"><span>경과 시간</span><strong>${formatElapsed(alarm.occurred_at)}</strong></div></div><div class="modal-actions"><span class="modal-foot">ACK 시 조치 중으로 전환되고 응답 시각이 기록됩니다.</span><button class="ack-button" data-demo="ack">확인 · ACK</button></div></section></div>`;
  }

  function render(snapshot) {
    lastSnapshot = snapshot;
    app.innerHTML = `${renderHeader(snapshot)}${renderKpis(snapshot.kpi)}${renderProcesses(snapshot.processes)}<section class="content-grid"><div class="operations">${renderFurnaces(snapshot.furnaces)}${renderJig(snapshot.jigs)}</div><aside class="right-column">${renderAlarms(snapshot.alarms)}${renderTodos(snapshot.todos)}</aside></section>${renderTimeline(snapshot.timeline)}`;
    renderModal(snapshot.alarms);
  }

  document.addEventListener("click", (event) => {
    const button = event.target.closest("[data-demo]");
    if (!button) return;
    const action = button.getAttribute("data-demo");
    window.DashboardMock.simulate(action);
  });

  window.DashboardMock.subscribe(render);
  window.setInterval(() => {
    const clock = document.getElementById("clock");
    if (clock) clock.textContent = new Intl.DateTimeFormat("ko-KR", { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false }).format(new Date());
    if (lastSnapshot) renderModal(lastSnapshot.alarms);
  }, 1000);
})();
