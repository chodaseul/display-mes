/*
 * Display MES · 3D 라인 뷰 (three.js)
 *   공정 6개 × 라인 3개 = 설비 18대 + 공정 사이 컨베이어
 *   · 상태 램프: 가동(초록) · 주의(노랑 깜빡) · 정지(빨강 깜빡) · 비어 있음(회색)
 *   · 작업 중이면 설비 위에 트레이 + 진행 막대, 열처리로는 창이 주황색으로 빛남
 *   · 컨베이어 위 트레이가 흐르고, 다음 공정 대기 LOT 수만큼 트레이가 쌓임
 *   · 마우스: 끌어서 회전 · 휠 확대 · 설비 클릭 = 상세 창
 * dash.js 가 window.Factory3D.update(machines, waits) 로 데이터를 넘긴다.
 */
import * as THREE from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";

const PROC = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"];
const PRE = { "가공": "CUT", "열처리": "HT", "외관검사": "VI", "필름포장": "FP", "포장검사": "PI", "포장·출하": "PK" };
const DX = 7.2, DZ = 3.4;
const COL = { ok: 0x5fd39a, warn: 0xf0b44a, bad: 0xf06a5a, idle: 0x3a4e64 };
const BODY = { "가공": 0x34465c, "열처리": 0x4a3a34, "외관검사": 0x2f4a5c, "필름포장": 0x3a3f5c, "포장검사": 0x2f5050, "포장·출하": 0x44475a };

let renderer, scene, camera, controls, raycaster, mouse, el, tip, clock;
const machines = {};     // id → { group, lamp, body, glow, tray, bar, barBg, data }
const belts = [];        // { line, from, to, trays: [], queue: [] }
let pickCb = null, hoverId = null, lastInteract = 0;

function label(text, size = 0.9, color = "#cfd9e3", bg = null) {
  const c = document.createElement("canvas"), g = c.getContext("2d");
  const fs = 48; g.font = `700 ${fs}px Pretendard, 'Malgun Gothic', sans-serif`;
  const w = Math.ceil(g.measureText(text).width) + 40; c.width = w; c.height = fs + 28;
  g.font = `700 ${fs}px Pretendard, 'Malgun Gothic', sans-serif`;
  if (bg) { g.fillStyle = bg; g.beginPath(); g.roundRect(0, 0, w, c.height, 18); g.fill(); }
  g.fillStyle = color; g.textBaseline = "middle"; g.fillText(text, 20, c.height / 2 + 2);
  const tex = new THREE.CanvasTexture(c); tex.colorSpace = THREE.SRGBColorSpace; tex.anisotropy = 4;
  const sp = new THREE.Sprite(new THREE.SpriteMaterial({ map: tex, transparent: true, depthWrite: false }));
  sp.scale.set((w / c.height) * size, size, 1);
  return sp;
}

function machineMesh(proc, line) {
  const id = `${PRE[proc]}-0${line}`;
  const g = new THREE.Group();
  const heat = proc === "열처리";
  const h = heat ? 2.2 : 1.3, w = heat ? 2.6 : 2.2, d = 2.0;
  const mat = new THREE.MeshStandardMaterial({ color: BODY[proc], metalness: 0.12, roughness: 0.55 });
  const body = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), mat);
  body.position.y = h / 2; g.add(body);
  // 상판 라인
  const top = new THREE.Mesh(new THREE.BoxGeometry(w + 0.06, 0.08, d + 0.06), new THREE.MeshStandardMaterial({ color: 0x33475c, metalness: 0.1, roughness: 0.6 }));
  top.position.y = h + 0.04; g.add(top);
  // 전면 패널 (HMI)
  const hmi = new THREE.Mesh(new THREE.PlaneGeometry(0.7, 0.45), new THREE.MeshBasicMaterial({ color: 0x0f2a3e }));
  hmi.position.set(-w / 2 + 0.55, h * 0.62, d / 2 + 0.011); g.add(hmi);
  let glow = null;
  if (heat) {   // 열처리로 창
    glow = new THREE.Mesh(new THREE.PlaneGeometry(1.2, 0.8), new THREE.MeshBasicMaterial({ color: 0x331a10 }));
    glow.position.set(0.45, h * 0.55, d / 2 + 0.012); g.add(glow);
    const chim = new THREE.Mesh(new THREE.CylinderGeometry(0.16, 0.2, 0.9, 16), new THREE.MeshStandardMaterial({ color: 0x7d8a97, metalness: 0.2, roughness: 0.4 }));
    chim.position.set(-0.7, h + 0.45, -0.4); g.add(chim);
  }
  // 경광등
  const pole = new THREE.Mesh(new THREE.CylinderGeometry(0.04, 0.04, 0.5, 8), new THREE.MeshStandardMaterial({ color: 0x8899aa }));
  pole.position.set(w / 2 - 0.25, h + 0.3, d / 2 - 0.25); g.add(pole);
  const lamp = new THREE.Mesh(new THREE.CylinderGeometry(0.16, 0.16, 0.26, 20), new THREE.MeshStandardMaterial({ color: COL.idle, emissive: COL.idle, emissiveIntensity: 0.6 }));
  lamp.position.set(w / 2 - 0.25, h + 0.66, d / 2 - 0.25); g.add(lamp);
  const lampLight = new THREE.PointLight(COL.ok, 0, 3.2); lampLight.position.copy(lamp.position); g.add(lampLight);
  // 작업 중 트레이 + 진행 막대
  const tray = new THREE.Mesh(new THREE.BoxGeometry(1.2, 0.12, 0.9), new THREE.MeshStandardMaterial({ color: 0x6fa8dc, metalness: 0.2, roughness: 0.5, emissive: 0x0a2a44 }));
  tray.position.set(0, h + 0.16, 0); tray.visible = false; g.add(tray);
  const barBg = new THREE.Mesh(new THREE.PlaneGeometry(1.8, 0.12), new THREE.MeshBasicMaterial({ color: 0x15212e, side: THREE.DoubleSide }));
  barBg.position.set(0, h + 1.15, 0); g.add(barBg);
  const bar = new THREE.Mesh(new THREE.PlaneGeometry(1.8, 0.12), new THREE.MeshBasicMaterial({ color: 0xf0954a, side: THREE.DoubleSide }));
  bar.position.set(0, h + 1.15, 0.001); bar.scale.x = 0.0001; g.add(bar);
  const tag = label(`${line}호기`, 0.42, "#9fb0c2");
  tag.position.set(0, 0.25, d / 2 + 0.35); g.add(tag);
  const x = PROC.indexOf(proc) * DX - (PROC.length - 1) * DX / 2, z = (line - 2) * DZ;
  g.position.set(x, 0, z);
  g.traverse((o) => { o.userData.eq = id; });
  scene.add(g);
  machines[id] = { group: g, lamp, lampLight, body, glow, tray, bar, barBg, h, data: null, proc, line };
}

function belt(line, i) {
  const x0 = i * DX - (PROC.length - 1) * DX / 2 + 1.35, x1 = (i + 1) * DX - (PROC.length - 1) * DX / 2 - 1.35;
  const z = (line - 2) * DZ, len = x1 - x0;
  const frame = new THREE.Mesh(new THREE.BoxGeometry(len, 0.18, 0.9), new THREE.MeshStandardMaterial({ color: 0x34495f, metalness: 0.15, roughness: 0.5 }));
  frame.position.set((x0 + x1) / 2, 0.55, z); scene.add(frame);
  const surf = new THREE.Mesh(new THREE.BoxGeometry(len, 0.02, 0.76), new THREE.MeshStandardMaterial({ color: 0x0e161f, roughness: 0.9 }));
  surf.position.set((x0 + x1) / 2, 0.65, z); scene.add(surf);
  [x0 + 0.2, x1 - 0.2].forEach((lx) => {
    const leg = new THREE.Mesh(new THREE.BoxGeometry(0.1, 0.5, 0.8), new THREE.MeshStandardMaterial({ color: 0x1a2735 }));
    leg.position.set(lx, 0.25, z); scene.add(leg);
  });
  const trays = [];
  for (let k = 0; k < 3; k++) {
    const t = new THREE.Mesh(new THREE.BoxGeometry(0.55, 0.1, 0.5), new THREE.MeshStandardMaterial({ color: 0xf0954a, emissive: 0x3a1a05, roughness: 0.5 }));
    t.position.set(x0, 0.72, z); t.visible = false; scene.add(t); trays.push({ m: t, off: k / 3 });
  }
  const queue = [];
  for (let k = 0; k < 4; k++) {
    const q = new THREE.Mesh(new THREE.BoxGeometry(0.6, 0.11, 0.55), new THREE.MeshStandardMaterial({ color: 0x9aa7b4, roughness: 0.6 }));
    q.position.set(x1 - 0.45, 0.72 + k * 0.13, z); q.visible = false; scene.add(q); queue.push(q);
  }
  belts.push({ line, i, x0, x1, z, trays, queue, run: false, wait: 0 });
}

function build() {
  scene = new THREE.Scene();
  scene.background = new THREE.Color(0x0a131d);
  scene.fog = new THREE.Fog(0x0a131d, 38, 80);
  camera = new THREE.PerspectiveCamera(38, el.clientWidth / el.clientHeight, 0.1, 200);
  camera.position.set(-6, 13, 24);
  renderer = new THREE.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.setSize(el.clientWidth, el.clientHeight);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  el.appendChild(renderer.domElement);
  controls = new OrbitControls(camera, renderer.domElement);
  controls.target.set(0, 0.8, 0); controls.enableDamping = true; controls.dampingFactor = 0.08;
  controls.minDistance = 12; controls.maxDistance = 55; controls.maxPolarAngle = Math.PI * 0.46;
  controls.autoRotate = true; controls.autoRotateSpeed = 0.35;
  controls.addEventListener("start", () => { controls.autoRotate = false; lastInteract = performance.now(); });

  scene.add(new THREE.HemisphereLight(0xcfe0ff, 0x2a3646, 2.6));
  const sun = new THREE.DirectionalLight(0xffffff, 3.0); sun.position.set(-10, 20, 12); scene.add(sun);
  const rim = new THREE.DirectionalLight(0xf0954a, 1.2); rim.position.set(14, 6, -14); scene.add(rim);

  const floor = new THREE.Mesh(new THREE.PlaneGeometry(70, 30), new THREE.MeshStandardMaterial({ color: 0x0d1722, roughness: 0.95 }));
  floor.rotation.x = -Math.PI / 2; scene.add(floor);
  const grid = new THREE.GridHelper(70, 70, 0x1d2d3f, 0x142131); grid.position.y = 0.005; scene.add(grid);
  // 통로 표시선
  [-1, 1].forEach((s) => {
    const lane = new THREE.Mesh(new THREE.PlaneGeometry(46, 0.08), new THREE.MeshBasicMaterial({ color: 0xc9a227 }));
    lane.rotation.x = -Math.PI / 2; lane.position.set(0, 0.01, s * (DZ * 1.5 + 1.2)); scene.add(lane);
  });

  PROC.forEach((p, i) => {
    [1, 2, 3].forEach((l) => machineMesh(p, l));
    const lb = label(p, 0.75, "#F2F5F8", "rgba(19,32,47,.85)");
    lb.position.set(i * DX - (PROC.length - 1) * DX / 2, 4.3, -DZ * 1.5 - 0.2); scene.add(lb);
    if (i < PROC.length - 1) [1, 2, 3].forEach((l) => belt(l, i));
  });
  [1, 2, 3].forEach((l) => {
    const lb = label(`${l}라인`, 0.55, "#8C9EB0");
    lb.position.set(-(PROC.length - 1) * DX / 2 - 3.2, 0.6, (l - 2) * DZ); scene.add(lb);
  });

  raycaster = new THREE.Raycaster(); mouse = new THREE.Vector2(); clock = new THREE.Clock();
  renderer.domElement.addEventListener("pointermove", onMove);
  renderer.domElement.addEventListener("click", onClick);
  renderer.domElement.addEventListener("pointerleave", () => { tip.style.display = "none"; hoverId = null; });
  new ResizeObserver(resize).observe(el);
  animate();
}

function pick(ev) {
  const r = renderer.domElement.getBoundingClientRect();
  mouse.x = ((ev.clientX - r.left) / r.width) * 2 - 1; mouse.y = -((ev.clientY - r.top) / r.height) * 2 + 1;
  raycaster.setFromCamera(mouse, camera);
  const hit = raycaster.intersectObjects(Object.values(machines).map((m) => m.group), true)[0];
  return hit ? hit.object.userData.eq : null;
}
function onMove(ev) {
  const id = pick(ev); hoverId = id;
  renderer.domElement.style.cursor = id ? "pointer" : "grab";
  if (!id) { tip.style.display = "none"; return; }
  const m = machines[id], d = m.data || {};
  const r = el.getBoundingClientRect();
  tip.innerHTML = `<b>${d.name || id}</b> <span class="tg ${d.lampCls || ""}">${d.status || "가동"}</span><br>${d.lot ? `${d.lot}${d.seq ? ` · ${d.seq}순차` : ""}<br>${d.left || ""}` : '<span style="color:#8C9EB0">비어 있음</span>'}`;
  tip.style.display = "block"; tip.style.left = ev.clientX - r.left + 14 + "px"; tip.style.top = ev.clientY - r.top + 14 + "px";
}
function onClick(ev) { const id = pick(ev); if (id && pickCb) pickCb(id); }
function resize() {
  if (!renderer) return;
  const w = el.clientWidth, h = el.clientHeight; if (!w || !h) return;
  camera.aspect = w / h; camera.updateProjectionMatrix(); renderer.setSize(w, h);
}

function animate() {
  requestAnimationFrame(animate);
  if (!el.offsetParent) return;                       // 2D 보기일 때는 쉰다
  const t = clock.getElapsedTime();
  // 앞쪽에서만 좌우로 천천히 왔다 갔다 (한 바퀴 돌면 라인이 겹쳐 안 보임)
  const az = controls.getAzimuthalAngle();
  if (az > 0.42) controls.autoRotateSpeed = Math.abs(controls.autoRotateSpeed); else if (az < -0.42) controls.autoRotateSpeed = -Math.abs(controls.autoRotateSpeed);
  if (!controls.autoRotate && performance.now() - lastInteract > 12000) controls.autoRotate = true;
  Object.values(machines).forEach((m) => {
    const d = m.data; if (!d) return;
    const blink = d.lampCls === "warn" ? 0.5 + 0.5 * Math.sin(t * 6) : d.lampCls === "bad" ? (Math.sin(t * 9) > 0 ? 1 : 0.15) : 1;
    m.lamp.material.emissiveIntensity = (d.lampCls === "idle" ? 0.35 : 1.4) * blink;
    m.lampLight.intensity = d.lampCls === "idle" ? 0 : 6 * blink;
    if (m.glow) m.glow.material.color.setHex(d.lot ? lerpHex(0x7a2e08, 0xff8a2a, 0.55 + 0.45 * Math.sin(t * 2 + m.line)) : 0x331a10);
    if (m.tray.visible) m.tray.position.y = m.h + 0.16 + Math.sin(t * 3 + m.line) * 0.02;
    m.bar.quaternion.copy(camera.quaternion); m.barBg.quaternion.copy(camera.quaternion);
  });
  belts.forEach((b) => {
    const len = b.x1 - b.x0;
    b.trays.forEach((tr) => {
      tr.m.visible = b.run;
      if (b.run) { const u = (t * 0.12 + tr.off) % 1; tr.m.position.x = b.x0 + 0.3 + u * (len - 1.2); }
    });
    b.queue.forEach((q, k) => (q.visible = k < Math.min(4, b.wait)));
  });
  controls.update();
  renderer.render(scene, camera);
}
function lerpHex(a, b, u) {
  const ca = new THREE.Color(a), cb = new THREE.Color(b); return ca.lerp(cb, Math.max(0, Math.min(1, u))).getHex();
}

window.Factory3D = {
  mount(container, onPick) {
    if (renderer) return;
    el = container; pickCb = onPick;
    tip = document.createElement("div"); tip.className = "tip3d"; el.appendChild(tip);
    try { build(); } catch (e) { el.innerHTML = '<div class="empty">이 브라우저에서는 3D(WebGL)를 쓸 수 없습니다 · 2D 보기를 쓰세요</div>'; console.warn(e); }
  },
  // machines: [{id, name, status, lampCls, lot, seq, pct, left}], waits: {공정: [line1대기, line2대기, line3대기]}, running: {공정: [bool×3]}
  update(list, waits, running) {
    if (!renderer) return;
    list.forEach((d) => {
      const m = machines[d.id]; if (!m) return;
      m.data = d;
      const c = COL[d.lampCls] ?? COL.ok;
      m.lamp.material.color.setHex(c); m.lamp.material.emissive.setHex(c); m.lampLight.color.setHex(c);
      m.body.material.emissive.setHex(d.status === "정지" ? 0x3a0f0c : d.status === "주의" ? 0x2a1f08 : 0x000000);
      m.tray.visible = !!d.lot;
      m.bar.visible = m.barBg.visible = !!d.lot;
      const p = Math.max(0.0001, Math.min(1, (d.pct || 0) / 100));
      m.bar.scale.x = p; m.bar.position.x = -0.9 + 0.9 * p;
    });
    belts.forEach((b) => {
      const next = PROC[b.i + 1];
      b.wait = (waits[next] || [])[b.line - 1] || 0;
      b.run = !!((running[PROC[b.i]] || [])[b.line - 1] || (running[next] || [])[b.line - 1] || b.wait);
    });
  },
};
window.dispatchEvent(new Event("factory3d-ready"));
