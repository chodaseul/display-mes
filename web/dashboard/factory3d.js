/*
 * Display MES · 3D 라인 뷰 (three.js)
 *   보유 설비를 전부 그린다 · 안 쓰는 설비는 회색으로 두고 '미사용' 표시 (전용 설비끼리만 컨베이어로 이어진다)
 *   · 설비 머리 위: 호기 · 돌고 있는 모델 · 진행률 · 남은 시간 / 공정 사이: 대기 LOT 수 (누르면 목록)
 *   · 상태 램프: 가동(초록) · 주의(노랑 깜빡) · 정지(빨강 깜빡) · 비어 있음(회색)
 *   · 움직이는 것에는 모두 뜻이 있다 (카메라는 가만히 있다)
 *       설비 몸통이 차오름 = 진행률 / 컨베이어가 켜짐 = 곧 LOT이 나감(90% 이상)
 *       상자가 이동 = LOT이 실제로 다음 공정으로 넘어감 / 바닥 파장 = 정지(빨강) · 주의(노랑) · 생산 지연(주황)
 *   · '최근 24시간 재생': 지난 24시간 동안 실제로 끝난 작업을 순서대로 다시 보여 준다
 *   · 마우스: 끌어서 회전 · 휠 확대 · 두 번 누르면 처음 위치 · 설비 클릭 = 상세 창
 * dash.js 가 window.Factory3D.update(machines) 로 데이터를 넘긴다.
 */
import * as THREE from "three";
import { OrbitControls } from "three/addons/controls/OrbitControls.js";

const PROC = ["가공", "열처리", "외관검사", "필름포장", "포장검사", "포장·출하"];
const DX = 7.2;
let DZ = 4.3, tall = false;          // tall = 폰: 라인을 세로로 세워서 본다 (위 가공 → 아래 출하)
const COL = { ok: 0x5fd39a, warn: 0xf0b44a, bad: 0xf06a5a, idle: 0x3a4e64 };
const BODY = { "가공": 0x34465c, "열처리": 0x4a3a34, "외관검사": 0x2f4a5c, "필름포장": 0x3a3f5c, "포장검사": 0x2f5050, "포장·출하": 0x44475a };

let lay;
let renderer, scene, camera, controls, raycaster, mouse, el, tip, clock;
const machines = {};     // id → { group, lamp, body, glow, tray, fill, level, rings, data }
const belts = [];        // { from, to, len, trays: [] }
const labs = {}, waitLabs = {};   // 머리 위 글자 (HTML 로 띄워서 또렷하고 누를 수 있다)
let waitCb = null;
let pickCb = null, hoverId = null;
const movers = [];                // 이동 중인 LOT 상자
let last = null, replaying = null, home = null;
const CALM = window.matchMedia && matchMedia("(prefers-reduced-motion: reduce)").matches;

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

function machineMesh(m0, z) {
  const { id, proc, models } = m0, line = +id.slice(-1);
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
  const fc = heat ? 0xff8a2a : 0x4aa8ff;            // 진행률만큼 차오르는 빛 + 수위선
  const fill = new THREE.Mesh(new THREE.BoxGeometry(w + 0.05, h, d + 0.05), new THREE.MeshBasicMaterial({ color: fc, transparent: true, opacity: 0.34, depthWrite: false }));
  fill.visible = false; g.add(fill);
  const level = new THREE.Mesh(new THREE.BoxGeometry(w + 0.1, 0.05, d + 0.1), new THREE.MeshBasicMaterial({ color: heat ? 0xffb36b : 0x9fd4ff }));
  level.visible = false; g.add(level);
  const rings = [0, 0.5].map((off) => {             // 바닥 파장
    const o = new THREE.Mesh(new THREE.RingGeometry(1.5, 1.68, 48), new THREE.MeshBasicMaterial({ color: COL.bad, transparent: true, opacity: 0, depthWrite: false, side: THREE.DoubleSide }));
    o.rotation.x = -Math.PI / 2; o.position.y = 0.03; o.visible = false; g.add(o); return { o, off };
  });
  const x = PROC.indexOf(proc) * DX - (PROC.length - 1) * DX / 2, w2 = w / 2;
  g.position.set(x, 0, z);
  g.traverse((o) => { o.userData.eq = id; });
  scene.add(g);
  const queue = [];                                   // 설비 앞에 쌓이는 대기 LOT
  for (let k = 0; k < 5; k++) {
    const q = new THREE.Mesh(new THREE.BoxGeometry(0.6, 0.13, 0.55), new THREE.MeshStandardMaterial({ color: 0xc3ced9, roughness: 0.6 }));
    q.position.set(x - w2 - 0.42, 0.78 + k * 0.17, z); q.visible = false; scene.add(q); queue.push(q);
  }
  machines[id] = { group: g, lamp, lampLight, body, top, glow, tray, fill, level, rings, cur: 0, goal: 0, flash: 0, h, w,  spare: !!m0.spare, dead: !!m0.dead, data: null, proc, line, models, x, z, w2, queue };
}

function belt(a, b) {
  const x0 = a.x + a.w2 + 0.05, x1 = b.x - b.w2 - 0.05, len = Math.hypot(x1 - x0, b.z - a.z);
  const g = new THREE.Group(); g.position.set(x0, 0, a.z); g.rotation.y = -Math.atan2(b.z - a.z, x1 - x0); scene.add(g);
  const frame = new THREE.Mesh(new THREE.BoxGeometry(len, 0.18, 0.9), new THREE.MeshStandardMaterial({ color: 0x34495f, metalness: 0.15, roughness: 0.5 }));
  frame.position.set(len / 2, 0.55, 0); g.add(frame);
  g.visible = false;
  const surf = new THREE.Mesh(new THREE.BoxGeometry(len, 0.02, 0.76), new THREE.MeshStandardMaterial({ color: 0x0e161f, roughness: 0.9 }));
  surf.position.set(len / 2, 0.65, 0); g.add(surf);
  [0.25, len - 0.25].forEach((lx) => {
    const leg = new THREE.Mesh(new THREE.BoxGeometry(0.1, 0.5, 0.8), new THREE.MeshStandardMaterial({ color: 0x1a2735 }));
    leg.position.set(lx, 0.25, 0); g.add(leg);
  });
  const trays = [];
  for (let k = 0; k < 3; k++) {
    const t = new THREE.Mesh(new THREE.BoxGeometry(0.55, 0.1, 0.5), new THREE.MeshStandardMaterial({ color: 0xf0954a, emissive: 0x8a4510, roughness: 0.5 }));
    t.scale.set(0.5, 0.25, 1.1); t.position.set(0, 0.68, 0); t.visible = false; g.add(t); trays.push({ m: t, off: k / 3 });
  }
  belts.push({ g, from: a, to: b, len, trays, run: false });
}

// 설비 배치: 호기 번호 순서대로 세 줄 (A100 전용이 뒤쪽, B200 전용이 앞쪽)
function layout(list) {
  PROC.forEach((p) => {
    const own = list.filter((d) => d.proc === p), n = own.length;
    own.forEach((d, k) => machineMesh(d, (k - (n - 1) / 2) * DZ * (tall ? -1 : 1)));
  });
  list.forEach((d) => { const el = document.createElement("button"); el.className = "l3"; el.onclick = () => pickCb && pickCb(d.id); lay.appendChild(el); labs[d.id] = el; });
  PROC.forEach((p) => { const el = document.createElement("button"); el.className = "w3"; el.onclick = () => waitCb && waitCb(p); lay.appendChild(el); waitLabs[p] = el; });
  const share = (a, b) => !a.models || !b.models || a.models.split(", ").some((m) => b.models.split(", ").includes(m));
  PROC.slice(1).forEach((p, i) => {
    const A = Object.values(machines).filter((m) => m.proc === PROC[i] && !m.dead), B = Object.values(machines).filter((m) => m.proc === p && !m.dead);
    const main = (l) => l.filter((m) => !m.spare);
    const same = main(A).length === A.length && main(B).length === B.length && A.length === B.length && A.every((a, k) => a.models === B[k].models);
    A.forEach((a, k) => B.forEach((b, l) => { if (same ? k === l : share(a, b)) belt(a, b); }));
  });
}

function build() {
  tall = el.clientWidth < 620; if (tall) DZ = 6.6;
  scene = new THREE.Scene();
  scene.background = new THREE.Color(0x0a131d);
  scene.fog = new THREE.Fog(0x0a131d, 60, 130);
  camera = new THREE.PerspectiveCamera(38, el.clientWidth / el.clientHeight, 0.1, 200);
  if (tall) camera.position.set(15, 60, 0); else { const d = Math.max(27, Math.min(50, 68 / camera.aspect)); camera.position.set(0, 0.72 * d, 0.7 * d); };       // 정면에서 내려다본다
  renderer = new THREE.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.setSize(el.clientWidth, el.clientHeight);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  el.appendChild(renderer.domElement);
  controls = new OrbitControls(camera, renderer.domElement);
  controls.target.set(tall ? 0.6 : 0, 0.8, tall ? 0 : -0.7); controls.enableDamping = true; controls.dampingFactor = 0.08;
  controls.minDistance = 12; controls.maxDistance = 80; controls.maxPolarAngle = Math.PI * 0.46;
  home = { p: camera.position.clone(), t: controls.target.clone() };
  if (tall) { controls.enabled = false; renderer.domElement.style.touchAction = "pan-y"; el.querySelector(".hint3d").textContent = "설비나 대기 숫자를 누르면 상세"; }      // 폰에서는 화면 스크롤이 먼저
  renderer.domElement.addEventListener("dblclick", () => { camera.position.copy(home.p); controls.target.copy(home.t); });

  scene.add(new THREE.HemisphereLight(0xcfe0ff, 0x2a3646, 2.6));
  const sun = new THREE.DirectionalLight(0xffffff, 3.0); sun.position.set(-10, 20, 12); scene.add(sun);
  const rim = new THREE.DirectionalLight(0xf0954a, 1.2); rim.position.set(14, 6, -14); scene.add(rim);

  const floor = new THREE.Mesh(new THREE.PlaneGeometry(70, 30), new THREE.MeshStandardMaterial({ color: 0x0d1722, roughness: 0.95 }));
  floor.rotation.x = -Math.PI / 2; scene.add(floor);
  const grid = new THREE.GridHelper(70, 70, 0x1d2d3f, 0x142131); grid.position.y = 0.005; scene.add(grid);
  // 통로 표시선
  [-1, 1].forEach((s) => {
    const lane = new THREE.Mesh(new THREE.PlaneGeometry(46, 0.08), new THREE.MeshBasicMaterial({ color: 0xc9a227 }));
    lane.rotation.x = -Math.PI / 2; lane.position.set(0, 0.01, s * (DZ * 1.5 + 0.6)); scene.add(lane);
  });

  PROC.forEach((p, i) => {
    const lb = label(p, tall ? 1.35 : 0.75, "#F2F5F8", "rgba(19,32,47,.85)");
    if (tall) lb.position.set(i * DX - (PROC.length - 1) * DX / 2 - 4.6, 0.4, -DZ), lb.material.depthTest = false, lb.renderOrder = 5; else lb.position.set(i * DX - (PROC.length - 1) * DX / 2, 4.4, -DZ * 1.5 - 2.6); scene.add(lb);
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
  const dt = Math.min(0.1, t - (animate.t || t)); animate.t = t;
  Object.values(machines).forEach((m) => {
    const d = m.data; if (!d) return;
    const bad = d.lampCls === "bad", warn = d.lampCls === "warn", ring = bad ? COL.bad : warn ? COL.warn : d.late ? 0xf0954a : 0;
    m.lamp.material.emissiveIntensity = (d.lampCls === "idle" ? 0.35 : 1.4) * (bad && !CALM ? (Math.sin(t * 6) > 0 ? 1 : 0.25) : 1);
    m.lampLight.intensity = d.lampCls === "idle" ? 0 : 6;
    if (m.glow) m.glow.material.color.setHex(d.lot ? 0xff7a1f : 0x331a10);
    m.cur += (m.goal - m.cur) * Math.min(1, dt * 2.5);                                // 숫자가 바뀌면 부드럽게 차오른다
    const on = !!d.lot && m.cur > 0.004 && !replaying;          // 재생 중에는 지금 상태를 감춘다
    m.tray.visible = !!d.lot && !replaying; m.fill.visible = m.level.visible = on;
    if (on) { m.fill.scale.y = m.cur; m.fill.position.y = (m.h * m.cur) / 2; m.level.position.y = m.h * m.cur; }
    m.flash = Math.max(0, m.flash - dt * 0.9); m.fill.material.opacity = 0.34 + 0.5 * m.flash;       // LOT이 막 도착하면 반짝
    if (replaying && m.flash > 0) { m.fill.visible = true; m.fill.scale.y = 1; m.fill.position.y = m.h / 2; m.fill.material.opacity = 0.75 * m.flash; }
    m.rings.forEach((g) => {
      g.o.visible = !!ring && !replaying; if (!g.o.visible) return;
      const u = CALM ? 0.35 : (t / (bad ? 1.6 : 3) + g.off) % 1;
      g.o.material.color.setHex(ring); g.o.scale.setScalar(0.9 + u * 0.75); g.o.material.opacity = (bad ? 0.85 : 0.5) * (1 - u);
    });
  });
  belts.forEach((b) => b.trays.forEach((tr) => {
    tr.m.visible = b.run && !replaying;
    if (b.run) tr.m.position.x = 0.35 + ((t * 0.7 / b.len + tr.off) % 1) * (b.len - 0.7);
  }));
  stepMovers(t); stepReplay(t);
  controls.update();
  renderer.render(scene, camera);
  if (!Object.keys(waitLabs).length) return;            // 아직 설비를 배치하기 전
  const W = el.clientWidth, H = el.clientHeight, v = new THREE.Vector3();
  const put = (node, x, y, z, on) => {
    v.set(x, y, z).project(camera);
    const px = (v.x * 0.5 + 0.5) * W, py = (-v.y * 0.5 + 0.5) * H, ok = on && v.z < 1 && px > -40 && px < W + 40 && py > 0 && py < H + 20;
    node.style.visibility = ok ? "visible" : "hidden";
    if (ok) { node.style.transform = `translate(-50%,-100%) translate(${px.toFixed(1)}px,${py.toFixed(1)}px)`; node.style.zIndex = 1000 - Math.round(v.z * 1000) + 1; }
  };
  Object.entries(machines).forEach(([id, m]) => put(labs[id], m.x, m.h + (m.dead ? 0.35 : 1.1), m.z, true));
  PROC.forEach((p, i) => put(waitLabs[p], i * DX - (PROC.length - 1) * DX / 2 - DX / 2, tall ? 0.8 : 0.1, tall ? 0 : DZ * 1.62, !waitLabs[p].hidden));
}
// ---------------------------------------------------------------- LOT 이동
const colX = (p) => PROC.indexOf(p) * DX - (PROC.length - 1) * DX / 2;
function spot(loc) {                                     // {eq} 설비 위 · {proc} 그 공정 앞 대기 자리 · {out} 출하
  if (loc.eq && machines[loc.eq]) { const m = machines[loc.eq]; return new THREE.Vector3(m.x, m.h + 0.35, m.z); }
  if (loc.out) return new THREE.Vector3(colX("포장·출하") + DX * 0.75, 0.8, loc.z || 0);
  if (loc.in) return new THREE.Vector3(colX("가공") - DX * 0.75, 0.8, loc.z || 0);
  return new THREE.Vector3(colX(loc.proc) - DX * 0.42, 0.85, loc.z || 0);
}
function move(lot, from, to, dur = 3.2) {
  const a = spot(from), b = spot({ z: a.z, ...to }), g = new THREE.Group();
  const box = new THREE.Mesh(new THREE.BoxGeometry(0.95, 0.3, 0.8), new THREE.MeshStandardMaterial({ color: 0xffb36b, emissive: 0xf0954a, emissiveIntensity: 0.9, roughness: 0.4 }));
  const tag = label(lot.replace(/^L-\d{4}/, ""), 0.62, "#10161E", "#F0954A"); tag.position.y = 0.75; tag.material.depthTest = false; tag.renderOrder = 6;
  g.add(box, tag); g.position.copy(a); scene.add(g);
  g.visible = false; movers.push({ lot, g, a, b, t0: null, dur, to: to.eq });
}
function stepMovers(t) {
  const busy = new Set(), end = [];
  for (const m of movers) {
    if (busy.has(m.lot)) continue; busy.add(m.lot);              // 같은 LOT은 앞 이동이 끝나야 다음 이동을 시작한다
    if (m.t0 === null) { m.t0 = t; m.g.visible = true; }
    const u = Math.min(1, (t - m.t0) / m.dur), e = u < 0.5 ? 2 * u * u : 1 - Math.pow(-2 * u + 2, 2) / 2;
    m.g.position.lerpVectors(m.a, m.b, e); m.g.position.y += Math.sin(Math.PI * e) * 0.5;
    if (u >= 1) { if (m.to && machines[m.to]) machines[m.to].flash = 1; end.push(m); }
  }
  end.forEach((m) => { drop(m); movers.splice(movers.indexOf(m), 1); });
}
function drop(m) { scene.remove(m.g); m.g.traverse((o) => { if (o.material) { if (o.material.map) o.material.map.dispose(); o.material.dispose(); } if (o.geometry && !o.isSprite) o.geometry.dispose(); }); }
function detect(locs) {                                  // 지난 갱신과 비교해 자리가 바뀐 LOT만 움직인다
  if (last && !replaying) {
    let n = 0;
    Object.entries(locs).forEach(([lot, l]) => { const o = last[lot]; if ((!o || o.eq !== l.eq || o.proc !== l.proc) && n++ < 8) move(lot, o || { in: true }, l); });
    Object.entries(last).forEach(([lot, o]) => { if (!locs[lot] && o.proc === "포장·출하" && n++ < 8) move(lot, o, { out: true }); });
  }
  last = locs;
}
// 오늘 흐름 재생: events = [{at(0~1), lot, from, to, clock}]
function stepReplay(t) {
  const R = replaying; if (!R) return; if (R.t0 === null) R.t0 = t;
  const u = (t - R.t0) / R.dur;
  while (R.i < R.ev.length && R.ev[R.i].at <= u) { const e = R.ev[R.i++]; move(e.lot, e.from, e.to, 1.5); if (e.to.out) R.ship++; }
  R.tick(Math.min(1, u), R.ship);
  if (u >= 1 && !movers.length) { replaying = null; el.classList.remove("rp"); R.done(); }
}

window.Factory3D = {
  mount(container, onPick, onWait) {
    if (renderer) return;
    el = container; pickCb = onPick; waitCb = onWait;
    lay = document.createElement("div"); lay.className = "lay3"; el.appendChild(lay);
    tip = document.createElement("div"); tip.className = "tip3d"; el.appendChild(tip);
    try { build(); } catch (e) { el.innerHTML = '<div class="empty">이 브라우저에서는 3D(WebGL)를 쓸 수 없습니다 · 2D 보기를 쓰세요</div>'; console.warn(e); }
  },
  // list: [{id, proc, models, name, status, lampCls, lot, seq, pct, left, wait, run, off, dead, head}] · waits: {공정: {n, html}} · 첫 호출 때 설비를 배치한다
  update(list, waits = {}, locs = null) {
    if (!renderer) return;
    if (!Object.keys(machines).length) layout(list);
    list.forEach((d) => {
      const m = machines[d.id]; if (!m) return;
      m.data = d;
      const L = labs[d.id]; if (L.dataset.h !== d.head) { L.dataset.h = d.head; L.innerHTML = d.head; } L.className = `l3 ${d.dead ? "dead" : d.off ? "off" : d.lampCls}`;
      const c = COL[d.lampCls] ?? COL.ok;
      m.lamp.material.color.setHex(c); m.lamp.material.emissive.setHex(c); m.lampLight.color.setHex(c);
      m.body.material.emissive.setHex(d.status === "정지" ? 0x3a0f0c : d.status === "주의" ? 0x2a1f08 : 0x000000);
      [m.body, m.top].forEach((o) => { o.material.transparent = !!d.off; o.material.opacity = d.dead ? 0.22 : d.off ? 0.4 : 1; });      // 미사용 · 쉬는 예비기는 흐리게
      if (d.dead) { m.body.material.color.setHex(0x55606b); m.top.material.color.setHex(0x55606b); m.lamp.visible = false; }
      m.queue.forEach((q, k) => (q.visible = k < d.wait));
      m.tray.visible = !!d.lot;
      const p = d.lot ? Math.max(0, Math.min(1, (d.pct || 0) / 100)) : 0;
      if (p < m.goal) m.cur = 0;                         // 새 LOT이면 바닥부터 다시 차오른다
      m.goal = p;
    });
    PROC.forEach((p) => { const w = waits[p] || {}, L = waitLabs[p]; L.hidden = !w.n; if (w.n && L.dataset.h !== w.html) { L.dataset.h = w.html; L.innerHTML = w.html; } });
    belts.forEach((b) => { b.g.visible = !((b.from.data || {}).off || (b.to.data || {}).off); b.run = !!(b.from.data || {}).run && (b.from.data || {}).pct >= 90 && (b.from.data || {}).status !== "정지" && (b.to.data || {}).status !== "정지"; });
    if (locs) detect(locs);
  },
  replay(ev, tick, done) { if (!renderer || replaying || !ev.length) return false; replaying = { ev, i: 0, ship: 0, t0: null, dur: 24, tick, done }; el.classList.add("rp"); return true; },
  stop() { if (!replaying) return; const R = replaying; replaying = null; el.classList.remove("rp"); while (movers.length) drop(movers.pop()); R.done(); },
};
window.dispatchEvent(new Event("factory3d-ready"));
