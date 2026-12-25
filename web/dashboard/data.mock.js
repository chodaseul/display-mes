(function () {
  const now = new Date();
  const lotIds = ["L-261026-01", "L-261026-02", "L-261026-03", "L-261026-04"];
  const seatEvents = [
    { carrier_id: "J-07", row_no: 4, col_no: 6, kind: "파손", equipment_id: "HT-01" },
    { carrier_id: "J-07", row_no: 9, col_no: 2, kind: "불량", equipment_id: null }
  ];
  const vCarrierSeats = [];
  for (let row = 1; row <= 10; row += 1) {
    for (let col = 1; col <= 10; col += 1) {
      if ((row === 4 && col === 6) || (row === 9 && col === 2)) continue;
      vCarrierSeats.push({
        carrier_id: "J-07",
        row_no: row,
        col_no: col,
        cell_id: `${lotIds[0]}-${String(row).padStart(2, "0")}-${String(col).padStart(2, "0")}`,
        lot_id: lotIds[0],
        status: "정상"
      });
    }
  }

  const state = {
    shift: "야간",
    duty: [
      { call_level: 1, role: "정비", worker_id: "W-021", name: "김도윤" },
      { call_level: 2, role: "반장", worker_id: "W-014", name: "이서진" },
      { call_level: 3, role: "관리자", worker_id: "W-003", name: "박민재" }
    ],
    kpi: { input_lots: 4, yield_rate: 98.6, active_equipment: 5, equipment_total: 6, unacked_alarms: 3, lost_cells: 126 },
    processes: [
      { name: "원장 입고", wip: 1000, state: "정상", tone: "working" },
      { name: "가공", wip: 1500, state: "정상", tone: "working" },
      { name: "열처리", wip: 1000, state: "주의", tone: "caution" },
      { name: "외관검사", wip: 500, state: "정상", tone: "working" },
      { name: "필름포장", wip: 1000, state: "정상", tone: "working" },
      { name: "포장검사", wip: 500, state: "정상", tone: "working" },
      { name: "포장·출하", wip: 2000, state: "정상", tone: "working" }
    ],
    furnaces: [
      { equipment_id: "HT-01", name: "열처리 1호기", status: "가동", current_lot: lotIds[0], model_id: "DP-A100", seq: 3, temp_now: 249.1, temp_set: 250.0, allowed_models: ["DP-A100"] },
      { equipment_id: "HT-02", name: "열처리 2호기", status: "주의", current_lot: lotIds[1], model_id: "DP-A100", seq: 5, temp_now: 261.8, temp_set: 250.0, allowed_models: ["DP-A100"] },
      { equipment_id: "HT-03", name: "열처리 3호기", status: "가동", current_lot: lotIds[2], model_id: "DP-B200", seq: 2, temp_now: 248.7, temp_set: 250.0, allowed_models: ["DP-B200"] }
    ],
    jigs: {
      carriers: [
        { carrier_id: "J-05", status: "사용 중", use_count: 118, last_cleaned_at: "2026-10-25 22:10" },
        { carrier_id: "J-06", status: "세척 대기", use_count: 121, last_cleaned_at: "2026-10-25 18:40" },
        { carrier_id: "J-07", status: "사용 중", use_count: 96, last_cleaned_at: "2026-10-26 14:05" },
        { carrier_id: "J-08", status: "검사 대기", use_count: 102, last_cleaned_at: "2026-10-26 12:30" },
        { carrier_id: "J-09", status: "사용 금지", use_count: 143, last_cleaned_at: "2026-10-24 19:20" }
      ],
      selected_jig: "J-07",
      seat_shape: ["carrier_id", "row_no", "col_no", "cell_id", "lot_id", "status"],
      v_carrier_seats: vCarrierSeats,
      seat_events: seatEvents
    },
    alarms: [
      { alarm_id: "A-2601", grade: "상", source_module: "설비 보전", equipment_id: "HT-02", carrier_id: null, lot_id: lotIds[1], message: "열처리 2호기 온도 이탈 · LOT HOLD", status: "발생", call_level: 1, occurred_at: new Date(now.getTime() - 4 * 60000).toISOString(), acked_at: null, acked_by: null, assigned_to: "김도윤", re_alarm_count: 0 },
      { alarm_id: "A-2598", grade: "중", source_module: "지그 관리", equipment_id: null, carrier_id: "J-09", lot_id: null, message: "틀어짐 기준 초과 · 사용 금지", status: "발생", call_level: 0, occurred_at: new Date(now.getTime() - 18 * 60000).toISOString(), acked_at: null, acked_by: null, assigned_to: null, re_alarm_count: 0 },
      { alarm_id: "A-2591", grade: "하", source_module: "지그 관리", equipment_id: null, carrier_id: "J-06", lot_id: null, message: "세척 주기 도래", status: "발생", call_level: 0, occurred_at: new Date(now.getTime() - 42 * 60000).toISOString(), acked_at: null, acked_by: null, assigned_to: null, re_alarm_count: 0 }
    ],
    todos: [
      { text: "지그 J-08 틀어짐 검사 대기", priority: "예정", due: "다음 투입 전" },
      { text: "LOT L-261026-04 열처리 투입 대기", priority: "확인", due: "순차 06" },
      { text: "지그 J-06 세척 진행", priority: "작업", due: "세척 대기" },
      { text: "열처리 2호기 조건 확인", priority: "긴급", due: "호출 1차" }
    ],
    timeline: [
      { equipment_id: "HT-01", segments: [{ start: 0, width: 26, state: "working" }, { start: 27, width: 13, state: "stop" }, { start: 42, width: 29, state: "working" }, { start: 73, width: 27, state: "working" }] },
      { equipment_id: "HT-02", segments: [{ start: 0, width: 19, state: "working" }, { start: 20, width: 18, state: "working" }, { start: 40, width: 18, state: "caution" }, { start: 60, width: 40, state: "stop" }] },
      { equipment_id: "HT-03", segments: [{ start: 0, width: 15, state: "stop" }, { start: 17, width: 30, state: "working" }, { start: 49, width: 12, state: "caution" }, { start: 63, width: 37, state: "working" }] }
    ],
    updated_at: now.toISOString()
  };

  let listeners = [];
  let intervalId = null;
  let nextLowAlarmAt = Date.now() + 85000;
  let tick = 0;

  function clone(value) {
    return JSON.parse(JSON.stringify(value));
  }

  function publish() {
    state.updated_at = new Date().toISOString();
    const snapshot = clone(state);
    listeners.forEach((listener) => listener(snapshot));
  }

  function start() {
    if (intervalId) return;
    intervalId = window.setInterval(() => {
      tick += 1;
      state.furnaces.forEach((furnace, index) => {
        const drift = Math.sin((Date.now() / 18000) + index) * 0.35;
        furnace.temp_now = Number((furnace.temp_now + drift).toFixed(1));
      });
      const activeStop = state.alarms.find((alarm) => alarm.grade === "상" && alarm.status === "발생");
      if (activeStop && tick % 5 === 0) state.kpi.lost_cells += 1;
      if (Date.now() >= nextLowAlarmAt) {
        const seq = 2602 + state.alarms.length;
        state.alarms.push({ alarm_id: `A-${seq}`, grade: "하", source_module: "지그 관리", equipment_id: null, carrier_id: "J-06", lot_id: null, message: "세척 주기 확인 알림", status: "발생", call_level: 0, occurred_at: new Date().toISOString(), acked_at: null, acked_by: null, assigned_to: null, re_alarm_count: 0 });
        state.kpi.unacked_alarms += 1;
        nextLowAlarmAt = Date.now() + 65000 + Math.random() * 55000;
      }
      publish();
    }, 4000);
  }

  function getSnapshot() {
    start();
    return clone(state);
  }

  function subscribe(onChange) {
    listeners.push(onChange);
    start();
    onChange(clone(state));
    return function unsubscribe() {
      listeners = listeners.filter((listener) => listener !== onChange);
      if (listeners.length === 0 && intervalId) {
        window.clearInterval(intervalId);
        intervalId = null;
      }
    };
  }

  function simulate(action) {
    const active = state.alarms.find((alarm) => alarm.grade === "상" && alarm.status === "발생");
    if (action === "temperature") {
      const alarm = active || { alarm_id: "A-DEMO", grade: "상", source_module: "설비 보전", equipment_id: "HT-02", carrier_id: null, lot_id: lotIds[1], message: "열처리 2호기 온도 이탈 · LOT HOLD", status: "발생", call_level: 1, occurred_at: new Date().toISOString(), acked_at: null, acked_by: null, assigned_to: "김도윤", re_alarm_count: 0 };
      alarm.status = "발생";
      alarm.call_level = 1;
      alarm.occurred_at = new Date().toISOString();
      alarm.acked_at = null;
      alarm.acked_by = null;
      alarm.assigned_to = "김도윤";
      if (!state.alarms.includes(alarm)) state.alarms.unshift(alarm);
      const furnace = state.furnaces.find((item) => item.equipment_id === "HT-02");
      furnace.status = "정지";
      furnace.temp_now = 263.4;
      state.processes.find((item) => item.name === "열처리").tone = "stop";
      state.kpi.unacked_alarms = Math.max(state.kpi.unacked_alarms, 3);
    } else if (action === "escalate") {
      const alarm = active || state.alarms.find((item) => item.grade === "상");
      if (alarm) {
        alarm.call_level = 2;
        alarm.assigned_to = "이서진";
        alarm.occurred_at = new Date(Date.now() - 11 * 60000).toISOString();
      }
    } else if (action === "ack") {
      const alarm = active || state.alarms.find((item) => item.grade === "상" && item.status === "조치 중");
      if (alarm) {
        alarm.status = "조치 중";
        alarm.acked_at = new Date().toISOString();
        alarm.acked_by = "김도윤";
        alarm.assigned_to = "김도윤";
      }
    } else if (action === "break") {
      const occupied = state.jigs.v_carrier_seats.find((seat) => seat.row_no === 2 && seat.col_no === 3) || state.jigs.v_carrier_seats.find((seat) => seat.status === "정상");
      if (occupied) {
        state.jigs.v_carrier_seats = state.jigs.v_carrier_seats.filter((seat) => seat !== occupied);
        state.jigs.seat_events.push({ carrier_id: occupied.carrier_id, row_no: occupied.row_no, col_no: occupied.col_no, kind: "파손", equipment_id: "HT-01" });
      }
    }
    publish();
  }

  window.DashboardMock = { getSnapshot, subscribe, simulate };
})();
