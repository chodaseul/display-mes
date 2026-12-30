/*
 * Display MES · 3D 라인 뷰 (three.js)
 *   보유 설비를 전부 그린다 · 안 쓰는 설비는 회색으로 두고 '미사용' 표시 · 공정 사이는 AMR이 LOT을 나른다
 *   · 설비 머리 위: 호기 · 돌고 있는 모델 · 진행률 · 남은 시간 / 공정 사이: 대기 LOT 수 (누르면 목록)
 *   · 상태 램프: 가동(초록) · 주의(노랑 깜빡) · 정지(빨강 깜빡) · 비어 있음(회색)
 *   · 움직이는 것에는 모두 뜻이 있다 (카메라는 가만히 있다)
 *       설비 몸통이 차오름 = 진행률 / 설비 옆 바닥 패드가 켜짐 = 곧 LOT이 나감(90% 이상)
 *       AMR이 싣고 이동 = LOT이 실제로 다음 공정으로 넘어감 (머리 위에 LOT 번호 · 싣고 있는 것) / 신호 색 = AMR과 설비가 주고받는 말(노랑 요청 → 초록 허가 → 파랑 옮기는 중 → 초록 완료) / 횡단보도에서 멈춤 = 사람 먼저 (멈춘 기록이 있는 운반) / 바닥 파장 = 정지(빨강) · 주의(노랑) · 생산 지연(주황)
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
const labs = {}, waitLabs = {};   // 머리 위 글자 (HTML 로 띄워서 또렷하고 누를 수 있다)
let waitCb = null;
let pickCb = null, hoverId = null;
const amrs = [], jobs = [];       // AMR · 옮길 일 목록
const AMR_N = 3, AMR_CAP = 5;     // 3대 · 나온 지그부터 최대 5개: tools/amr_load.py 로 비교해 정했다
// AMR ↔ 설비 신호: 허가를 받아야만 싣거나 내린다 (일반적인 순서를 단순하게)  dir 1 = AMR → 설비, -1 = 설비 → AMR
const SIG = { ask: 0xffd24a, ok: 0x4ee39a, busy: 0x4aa8ff };
const TALK = {
  pick: [["ask", 1, "꺼내도 돼?"], ["ok", -1, "OK!"], ["busy", -1, "지그째 싣는 중 · 설비 멈춤"], ["ok", 1, "다 실었어!"]],
  drop: [["ask", 1, "넣어도 돼?"], ["ok", -1, "OK!"], ["busy", 1, "지그째 내리는 중 · 설비 멈춤"], ["ok", 1, "다 내렸어!"]],
};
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
  const tray = new THREE.Group(), tm = new THREE.MeshStandardMaterial({ color: 0x6fa8dc, metalness: 0.2, roughness: 0.5, emissive: 0x0a2a44 });
  for (let k = 0; k < (heat ? 5 : 1); k++) { const q = new THREE.Mesh(heat ? new THREE.BoxGeometry(0.3, 0.14, 0.95) : new THREE.BoxGeometry(1.2, 0.12, 0.9), tm); q.position.x = heat ? (k - 2) * 0.38 : 0; tray.add(q); }      // 열처리기에는 지그 5개가 자리마다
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
  const pad = new THREE.Mesh(new THREE.PlaneGeometry(1.1, 1.1), new THREE.MeshBasicMaterial({ color: 0xf0954a, transparent: true, opacity: 0, depthWrite: false }));
  pad.rotation.x = -Math.PI / 2; pad.position.set(w / 2 + 0.95, 0.025, 0); g.add(pad);
  const x = PROC.indexOf(proc) * DX - (PROC.length - 1) * DX / 2, w2 = w / 2;
  g.position.set(x, 0, z);
  g.traverse((o) => { o.userData.eq = id; });
  scene.add(g);
  const queue = [];                                   // 설비 앞에 쌓이는 대기 LOT
  for (let k = 0; k < 5; k++) {
    const q = new THREE.Mesh(new THREE.BoxGeometry(0.6, 0.13, 0.55), new THREE.MeshStandardMaterial({ color: 0xc3ced9, roughness: 0.6 }));
    q.position.set(x - w2 - 0.42, 0.78 + k * 0.17, z); q.visible = false; scene.add(q); queue.push(q);
  }
  machines[id] = { group: g, lamp, lampLight, body, top, glow, tray, fill, level, rings, pad, cur: 0, goal: 0, flash: 0, h, w,  spare: !!m0.spare, dead: !!m0.dead, data: null, proc, line, models, x, z, w2, queue };
}

// 설비 배치: 호기 번호 순서대로 세 줄 (A100 전용이 뒤쪽, B200 전용이 앞쪽)
function layout(list) {
  PROC.forEach((p) => {
    const own = list.filter((d) => d.proc === p), n = own.length;
    own.forEach((d, k) => machineMesh(d, (k - (n - 1) / 2) * DZ * (tall ? -1 : 1)));
  });
  list.forEach((d) => { const el = document.createElement("button"); el.className = "l3"; el.onclick = () => pickCb && pickCb(d.id); lay.appendChild(el); labs[d.id] = el; });
  PROC.forEach((p) => { const el = document.createElement("button"); el.className = "w3"; el.onclick = () => waitCb && waitCb(p); lay.appendChild(el); waitLabs[p] = el; });
  for (let i = 0; i < AMR_N; i++) makeAmr(i);
  makePosts();
}

function build() {
  tall = el.clientWidth < 640; if (tall) DZ = 6.6;
  scene = new THREE.Scene();
  scene.background = new THREE.Color(0x0a131d);
  scene.fog = new THREE.Fog(0x0a131d, 60, 130);
  camera = new THREE.PerspectiveCamera(38, el.clientWidth / el.clientHeight, 0.1, 200);
  if (tall) camera.position.set(14, 62.5, 0); else { const d = Math.max(27, Math.min(80, 76 / camera.aspect)); camera.position.set(0, 0.72 * d, 0.7 * d); };       // 정면에서 내려다본다
  renderer = new THREE.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2));
  renderer.setSize(el.clientWidth, el.clientHeight);
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  el.appendChild(renderer.domElement);
  controls = new OrbitControls(camera, renderer.domElement);
  controls.target.set(tall ? -0.5 : 0, 0.8, tall ? 0 : 0.35); controls.enableDamping = true; controls.dampingFactor = 0.08;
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
  // 길은 둘로 나눈다: 설비 사이 = AMR 길(주황) · 설비 앞 = 사람 길(흰색) · 만나는 곳만 횡단보도
  const strip = (w, h, x, z, color, opacity, y) => { const o = new THREE.Mesh(new THREE.PlaneGeometry(w, h), new THREE.MeshBasicMaterial({ color, transparent: true, opacity, depthWrite: false })); o.rotation.x = -Math.PI / 2; o.position.set(x, y, z); scene.add(o); };
  const AW = 1.3, x0 = aisle(0), x1 = aisle(PROC.length), top = -DZ - 1.2;
  for (let k = 0; k <= PROC.length; k++) strip(AW, corr() - AW / 2 - top, aisle(k), (corr() - AW / 2 + top) / 2, 0xf0954a, 0.2, 0.012);
  strip(x1 - x0 + AW, AW, 0, corr(), 0xf0954a, 0.2, 0.012);
  walks().forEach(([z, w]) => {
    for (let k = 0; k < PROC.length; k++) strip(DX - AW, w, aisle(k) + DX / 2, z, 0xdfe8f0, 0.2, 0.013);
    for (let k = 0; k <= PROC.length; k++) for (let i = 0; i < 4; i++) strip(0.17, w, aisle(k) + (i - 1.5) * 0.32, z, 0xffffff, 0.6, 0.014);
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
  el.classList.toggle("nar", w < 1200);                    // 좁으면 이름표를 한 줄로 줄인다 (자세한 것은 눌러서)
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
    const lc = m.sig || (COL[d.lampCls] ?? COL.ok); m.lamp.material.color.setHex(lc); m.lamp.material.emissive.setHex(lc); m.lampLight.color.setHex(lc);
    m.lampLight.intensity = m.sig ? 14 : d.lampCls === "idle" ? 0 : 6;
    if (m.glow) m.glow.material.color.setHex(d.lot ? 0xff7a1f : 0x331a10);
    m.cur += (m.goal - m.cur) * Math.min(1, dt * 2.5);                                // 숫자가 바뀌면 부드럽게 차오른다
    const on = !!d.lot && m.cur > 0.004 && !replaying;          // 재생 중에는 지금 상태를 감춘다
    m.tray.visible = !!d.lot && !replaying; m.fill.visible = m.level.visible = on;
    if (on) { m.fill.scale.y = m.cur; m.fill.position.y = (m.h * m.cur) / 2; m.level.position.y = m.h * m.cur; }
    m.flash = Math.max(0, m.flash - dt * 0.9); m.fill.material.opacity = 0.34 + 0.5 * m.flash;       // LOT이 막 도착하면 반짝
    if (replaying && m.flash > 0) { m.fill.visible = true; m.fill.scale.y = 1; m.fill.position.y = m.h / 2; m.fill.material.opacity = 0.75 * m.flash; }
    m.pad.material.opacity = d.run && d.pct >= 90 && !bad && !replaying ? 0.35 + (CALM ? 0.3 : 0.3 * Math.sin(t * 3)) : 0;
    m.rings.forEach((g) => {
      g.o.visible = !!ring && !replaying; if (!g.o.visible) return;
      const u = CALM ? 0.35 : (t / (bad ? 1.6 : 3) + g.off) % 1;
      g.o.material.color.setHex(ring); g.o.scale.setScalar(0.9 + u * 0.75); g.o.material.opacity = (bad ? 0.85 : 0.5) * (1 - u);
    });
  });
  stepAmrs(t, dt); stepReplay(t);
  controls.update();
  renderer.render(scene, camera);
  if (!Object.keys(waitLabs).length) return;            // 아직 설비를 배치하기 전
  const W = el.clientWidth, H = el.clientHeight, v = new THREE.Vector3();
  const put = (node, x, y, z, on, keep = 0) => {
    v.set(x, y, z).project(camera);
    let px = (v.x * 0.5 + 0.5) * W; const py = (-v.y * 0.5 + 0.5) * H; if (keep) px = Math.max(keep, Math.min(W - keep, px)); const ok = on && v.z < 1 && px > -40 && px < W + 40 && py > 0 && py < H + 20;
    node.style.visibility = ok ? "visible" : "hidden";
    if (ok) { node.style.transform = `translate(-50%,-100%) translate(${px.toFixed(1)}px,${py.toFixed(1)}px)`; node.style.zIndex = 1000 - Math.round(v.z * 1000) + 1; }
  };
  Object.entries(machines).forEach(([id, m]) => put(labs[id], m.x, m.h + (m.dead ? 0.35 : 1.1), m.z, true));
  amrs.forEach((a) => { const low = !tall && W < 1200 && a.state === "idle"; put(a.tag, a.g.position.x, low ? 0 : a.state === "carry" ? 2.5 : 1.7, a.g.position.z + (low ? 3 : 0), true, a.state === "carry" || tall ? a.tag.offsetWidth / 2 + 4 : 0); });          // 좁으면 쉬는 AMR 이름표는 아래로
  amrs.forEach((a) => { const k = a.talk; if (a.halt) put(a.bub, a.halt.x + (tall ? 3.4 : 0), 0.2, a.halt.z + (tall ? 0 : 2.3), true, a.bub.offsetWidth / 2 + 4); else put(a.bub, k ? a.g.position.x : 0, 0.2, k ? a.g.position.z + 1.9 : 0, !!k && k.full, k ? 70 : 0); });
  PROC.forEach((p, i) => put(waitLabs[p], i * DX - (PROC.length - 1) * DX / 2 - DX / 2, tall ? 0.8 : 0.1, tall ? 0 : DZ * 1.62, !waitLabs[p].hidden, waitLabs[p].offsetWidth / 2 + 4));
}
// ---------------------------------------------------------------- 사람 먼저: 횡단보도에서 AMR이 멈춘다 (실제로 멈춘 기록이 있는 운반만)
const walks = () => [[-DZ / 2, 0.7], [DZ / 2, 0.7], tall ? [DZ + 1.2, 0.34] : [DZ + 1.45, 0.6]];      // 사람 길: [앞뒤 자리, 너비]
function makeMan() {
  const g = new THREE.Group(), M = (geo, c, x, y, z) => { const o = new THREE.Mesh(geo, new THREE.MeshStandardMaterial({ color: c, roughness: 0.6 })); o.position.set(x, y, z); g.add(o); return o; };
  const legs = [-0.13, 0.13].map((z) => { const o = M(new THREE.CylinderGeometry(0.1, 0.1, 0.62, 10).translate(0, -0.31, 0), 0x3d5a80, 0, 0.62, z); return o; });
  M(new THREE.CapsuleGeometry(0.25, 0.42, 6, 14), 0xd7f04a, 0, 0.98, 0); M(new THREE.CylinderGeometry(0.262, 0.262, 0.08, 16), 0xf4f7fa, 0, 0.95, 0);      // 안전 조끼와 반사띠
  M(new THREE.SphereGeometry(0.2, 16, 12), 0xf2c9a5, 0, 1.55, 0); M(new THREE.SphereGeometry(0.235, 16, 10, 0, Math.PI * 2, 0, Math.PI / 2), 0xffffff, 0, 1.6, 0);      // 얼굴과 안전모
  g.scale.setScalar(1.15); g.visible = false; scene.add(g); return { g, legs };
}
function addHalt(a) {                                                   // 가는 길에서 처음 만나는 횡단보도 앞에 멈출 자리를 끼워 넣는다
  const w = a.job && a.job.walk, P = a.path, lane = w && w.kind !== "횡단보도"; if (!w) return;
  for (let n = 1; n < P.length; n++) {
    const A = P[n - 1], B = P[n], dir = Math.sign(B.z - A.z); if (Math.abs(A.x - B.x) > 0.01 || Math.abs(A.z - B.z) < 0.5) continue;
    for (const z of walks().map((v) => v[0]).sort((x, y) => dir * (x - y))) {
      const pz = lane ? z - dir * 0.95 : z, sz = pz - dir * 1.7; if (dir * (sz - A.z) < -0.05 || dir * (B.z - pz) < 0) continue;
      const v = new THREE.Vector3(A.x, 0, sz); v.halt = { x: A.x, z: pz, lane, sec: w.sec }; P.splice(n, 0, v); return;
    }
  }
  const k = P.findIndex((v, n) => n && v.x !== P[0].x || n === P.length - 1); P[k].halt = { x: P[k].x, z: walks().map((v) => v[0]).sort((x, y) => Math.abs(x - P[k].z) - Math.abs(y - P[k].z))[0], lane, sec: w.sec };
}
function stepHalt(a, t) {
  const h = a.halt; if (h.t0 == null) h.t0 = t;
  const u = (t - h.t0) / 4.5, m = a.man; if (u >= 1) { endHalt(a); return; }
  const c = h.lane ? 0xff6a5a : SIG.ask; a.lit.color.setHex(c); a.glow.material.color.setHex(c); a.glow.material.opacity = 0.45;
  m.g.visible = true; m.g.position.set(h.x + (h.lane ? u * 2.2 : -2.2 + u * 4.4), 0, h.z); m.legs.forEach((l, k) => (l.rotation.z = CALM ? 0 : Math.sin(t * 9 + k * Math.PI) * 0.55));
  const s = `<i>AMR ${a.i + 1} 멈춤</i>${h.lane ? "길에 사람! 아차사고 접수" : `먼저 지나가세요 · ${h.sec}초`}`;
  if (a.bub.dataset.h !== s) { a.bub.dataset.h = s; a.bub.innerHTML = s; a.bub.className = "sig " + (h.lane ? "stop" : "ask"); }
}
function endHalt(a) { if (!a.halt) return; a.halt = null; a.man.g.visible = false; a.lit.color.setHex(0x7ff0ff); a.glow.material.opacity = 0; }
// ---------------------------------------------------------------- AMR: LOT을 싣고 통로로 다닌다
const colX = (p) => PROC.indexOf(p) * DX - (PROC.length - 1) * DX / 2;
const aisle = (k) => (k - PROC.length / 2) * DX;                       // k번째 공정 왼쪽 통로
const corr = () => DZ + (tall ? 2.0 : 2.5);                            // 앞쪽 가로 통로
const dock = (i) => new THREE.Vector3((i - (AMR_N - 1) / 2) * (tall ? 6 : 4.2), 0, tall ? corr() : corr() + 2.3);
function spot(loc, side) {                                             // side: 1 = 꺼내는 쪽(오른쪽) · -1 = 넣는 쪽(왼쪽)
  if (loc.eq && machines[loc.eq]) { const m = machines[loc.eq]; return { x: m.x + side * (m.w2 + 0.95), z: m.z, k: PROC.indexOf(m.proc) + (side > 0 ? 1 : 0), eq: loc.eq }; }
  if (loc.out) return { x: aisle(PROC.length), z: loc.z || 0, k: PROC.length };
  if (loc.in) return { x: aisle(0), z: loc.z || 0, k: 0 };
  const k = PROC.indexOf(loc.proc); return { x: colX(loc.proc) - 2.6, z: loc.z || 0, k };
}
function route(p, q) {                                                 // 설비를 뚫지 않고 통로로만 간다
  const V = (x, z) => new THREE.Vector3(x, 0, z), out = [V(p.x, p.z)];
  if (p.k === q.k) out.push(V(aisle(q.k), p.z), V(aisle(q.k), q.z));
  else { if (p.k != null) out.push(V(aisle(p.k), p.z), V(aisle(p.k), corr())); else out.push(V(p.x, corr())); if (q.k != null) out.push(V(aisle(q.k), corr()), V(aisle(q.k), q.z)); else out.push(V(q.x, corr())); }
  out.push(V(q.x, q.z));
  return out.filter((v, i) => !i || v.distanceTo(out[i - 1]) > 0.01);
}
// 지그 윗면: 셀 10 × 10 이 앉아 있는 모습 (셀은 설비가 이미 태웠고, AMR은 지그째 옮긴다)
let jigTex = null;
function jigTop() {
  if (jigTex) return jigTex;
  const c = document.createElement("canvas"); c.width = c.height = 256; const g = c.getContext("2d");
  g.fillStyle = "#2b3d52"; g.fillRect(0, 0, 256, 256); g.fillStyle = "#a9dcff";
  for (let y = 0; y < 10; y++) for (let x = 0; x < 10; x++) g.fillRect(12 + x * 23.6, 12 + y * 23.6, 17, 17);
  jigTex = new THREE.CanvasTexture(c); jigTex.colorSpace = THREE.SRGBColorSpace; jigTex.anisotropy = 8; return jigTex;
}
function makeAmr(i) {
  const g = new THREE.Group(), std = (c, o = {}) => new THREE.MeshStandardMaterial({ color: c, roughness: 0.45, ...o });
  const base = new THREE.Mesh(new THREE.BoxGeometry(1.5, 0.36, 1.1), std(0x9fb0c0)); base.position.y = 0.34; g.add(base);
  const skirt = new THREE.Mesh(new THREE.BoxGeometry(1.56, 0.12, 1.16), std(0xf0954a)); skirt.position.y = 0.2; g.add(skirt);
  [[-0.5, 0.5], [0.5, 0.5], [-0.5, -0.5], [0.5, -0.5]].forEach(([x, z]) => { const w = new THREE.Mesh(new THREE.CylinderGeometry(0.15, 0.15, 0.12, 14), std(0x1a2430)); w.rotation.x = Math.PI / 2; w.position.set(x, 0.15, z); g.add(w); });
  // 얼굴: 위에서 내려다봐도 보이게 앞쪽을 비스듬히 세운 화면 + 깜빡이는 눈 + 웃는 입
  const head = new THREE.Group(); head.position.set(0.62, 0.62, 0); head.rotation.z = 0.7; g.add(head);
  const face = new THREE.Mesh(new THREE.BoxGeometry(0.1, 0.62, 1.04), std(0x0c1722)); head.add(face);
  const lit = new THREE.MeshBasicMaterial({ color: 0x7ff0ff });
  const eyes = [-0.25, 0.25].map((z) => { const e = new THREE.Mesh(new THREE.SphereGeometry(0.1, 14, 10), lit); e.position.set(0.06, 0.1, z); head.add(e); return e; });
  const smile = new THREE.Mesh(new THREE.TorusGeometry(0.14, 0.028, 6, 16, Math.PI), lit); smile.rotation.set(0, Math.PI / 2, Math.PI); smile.position.set(0.06, -0.06, 0); head.add(smile);
  const load = new THREE.Group(); load.visible = false; g.add(load);
  const side = std(0x5f7d9b), topm = new THREE.MeshBasicMaterial({ map: jigTop() }), sheet = std(0xbfe3f7);        // 원장은 자르기 전이라 셀 무늬가 없다
  const jigs = Array.from({ length: 5 }, (_, k) => { const j = new THREE.Mesh(new THREE.BoxGeometry(1.12, 0.1, 0.98), [side, side, topm, side, side, side]); j.position.y = 0.62 + k * 0.17; load.add(j); return j; });
  const carton = new THREE.Mesh(new THREE.BoxGeometry(1.05, 0.62, 0.8), std(0xd9a566)); carton.position.y = 0.86; load.add(carton);
   g.scale.setScalar(1.2);
  g.position.copy(dock(i)); g.rotation.y = tall ? 0 : -Math.PI / 2; scene.add(g);
  const tag = document.createElement("div"); tag.className = "amr"; lay.appendChild(tag);
  const bub = document.createElement("div"); bub.className = "sig"; lay.appendChild(bub);
  const dots = Array.from({ length: 5 }, () => { const o = new THREE.Mesh(new THREE.SphereGeometry(0.18, 12, 10), new THREE.MeshBasicMaterial({ color: SIG.ask })); o.visible = false; scene.add(o); return o; });
  const glow = new THREE.Mesh(new THREE.CircleGeometry(1.25, 32), new THREE.MeshBasicMaterial({ color: SIG.ask, transparent: true, opacity: 0, depthWrite: false })); glow.rotation.x = -Math.PI / 2; glow.position.y = 0.03; g.add(glow);
  amrs.push({ i, g, topm, sheet, lit, bub, dots, glow, man: makeMan(), halt: null, talk: null, load, jigs, carton, eyes, tag, state: "idle", path: null, at: { x: dock(i).x, z: dock(i).z, k: null }, job: null }); say(amrs[i]);
}
// 무엇을 싣고 있나: 원장 → 지그(좌석에 앉은 셀) → 필름포장 뒤에는 셀(QR)
function cargo(from, qty, old) {
  const n = old ? 5 : 1;                                                // LOT = 지그 1개 (예전 LOT 은 지그 5개)
  if (from.in) return { kind: "raw", n, qty: n * 10 };
  if (["포장검사", "포장·출하"].includes(from.proc) || (from.proc === "필름포장" && from.eq)) return { kind: "pack", n: 0, qty: Number(qty || n * 100) };
  return { kind: "jig", n, qty: Number(qty || n * 100) };
}
// 같이 실은 것 전부의 이름: 같은 박스면 "L-261227-02 지그 1·2·3"
function loadName(js) {
  const n = js.reduce((a, j) => a + j.c.n, 0), qty = js.reduce((a, j) => a + j.c.qty, 0).toLocaleString("ko-KR"), k = js[0].c.kind;
  const box = (l) => (/^L-\d{6}-\d+-\d$/.test(l) ? l.slice(0, -2) : l), b = [...new Set(js.map((j) => box(j.lot)))];
  const name = js.length === 1 ? js[0].lot : b.length === 1 ? `${b[0]} 지그 ${js.map((j) => j.lot.slice(-1)).sort().join("·")}` : `${js[0].lot} 외 ${js.length - 1}`;
  return { name, n, raw: k === "raw", txt: k === "raw" ? `원장 ${qty}장` : k === "pack" ? `포장된 셀 ${qty}개` : `지그 ${n}/${AMR_CAP}개 · 셀 ${qty}개` };
}
function move(lot, from, to, qty, old) {
  const c = cargo(from, qty, old), nm = (l) => (l.in ? "입고" : l.out ? "출하 완료" : l.proc + (l.eq ? "" : " 대기"));
  const a = spot(from, 1), b = spot({ z: a.z, ...to }, -1);
  jobs.push({ lot, a, b, c, way: `${nm(from)} → ${nm(to)}`, to: to.eq, key: `${from.eq || from.proc || "in"}>${to.proc || "out"}>${c.kind}`, z: a.z, next: to.proc, from: from.eq || `${from.proc || "in"}`, walk: (window.AMR_STOPS || {})[`${lot}>${to.proc}`] });
}
// 쉬는 AMR의 배터리 (dash.js 가 AMR_STATE 로 넘긴다) · 충전기 2대는 쉬는 자리 사이에 있다
const posts = [];
function rest(i) { const b = (window.AMR_STATE || [])[i]; return !b ? " · 대기" : b.state === "충전" ? ` · ⚡ ${b.battery}%` : b.state === "고장" ? " · 멈춤" : ` · ${b.battery}%`; }
function makePosts() {
  for (let k = 0; k < 2; k++) {
    const a = dock(k), b = dock(k + 1), m = new THREE.MeshStandardMaterial({ color: 0x2b3d52, roughness: 0.5 }), lamp = new THREE.MeshBasicMaterial({ color: 0x5f7d9b });
    const body = new THREE.Mesh(new THREE.BoxGeometry(0.5, 1.3, 0.7), m), l = new THREE.Mesh(new THREE.BoxGeometry(0.54, 0.16, 0.74), lamp);
    body.position.set((a.x + b.x) / 2, 0.65, a.z); l.position.set(body.position.x, 1.1, a.z); scene.add(body, l); posts.push(lamp);
  }
}
function showBattery() { const st = window.AMR_STATE || []; posts.forEach((m, k) => m.color.set(st.some((b) => b.charger === `충전기 ${k + 1}`) ? 0xf0c24a : 0x5f7d9b)); amrs.forEach(say); }
function say(a) {
  const j = a.job, h = a.state === "carry" ? `<b>${j.c.name}</b><small>${j.c.txt}</small><small>${j.way}</small>` : `<small>AMR ${a.i + 1}${a.state === "fetch" ? ` · ${j.c.name} 가지러` : a.state === "home" ? " · 복귀" : rest(a.i)}</small>`;
  if (a.tag.dataset.h !== h) { a.tag.dataset.h = h; a.tag.innerHTML = h; a.tag.className = "amr" + (a.state === "carry" ? " on" : ""); }
}
function stepAmrs(t, dt) {
  const fast = replaying ? 40 : 5.5, held = new Set(amrs.filter((a) => a.job).flatMap((a) => a.job.lots));
  for (;;) {                                                            // 배차: 빈 AMR과 가장 가까운 지그를 짝짓는다 (같은 LOT은 앞 이동이 끝난 뒤)
    const seen = new Set(held), taken = new Set(amrs.filter((a) => a.state === "fetch").map((a) => a.job.from)); let best = null;
    jobs.forEach((j) => { if (seen.has(j.lot)) return; seen.add(j.lot); if (taken.has(j.from)) return;      // 한 설비 앞에는 한 대만 간다 (그동안 나온 지그는 다음 차에)
      amrs.forEach((a) => { if (a.job) return; const d = Math.abs(a.g.position.x - j.a.x) + Math.abs(a.g.position.z - j.a.z); if (!best || d < best.d - 0.01) best = { d, a, j }; }); });
    if (!best) break;
    const seen2 = new Set(held), pick = [];                             // 그 자리에 나와 있는 같은 방향의 지그를 5개까지 같이 싣는다
    jobs.forEach((j) => { const first = !seen2.has(j.lot); seen2.add(j.lot); if (first && j.key === best.j.key && (j === best.j || pick.reduce((s, x) => s + (x.c.n || 1), 0) + (j.c.n || 1) <= AMR_CAP)) pick.push(j); });
    if (!pick.includes(best.j)) pick.unshift(best.j);
    pick.forEach((j) => { jobs.splice(jobs.indexOf(j), 1); held.add(j.lot); });
    const same = pick.every((j) => j.to === best.j.to), stop = same ? best.j : { b: spot({ proc: best.j.next, z: best.j.z }, -1), to: null };
    best.a.job = { from: best.j.from, lots: pick.map((j) => j.lot), a: best.j.a, b: stop.b, to: stop.to, way: same ? best.j.way : best.j.way.replace(/→ .*/, `→ ${best.j.next}`), c: loadName(pick), show: pick.some((j) => j.show), walk: (pick.find((j) => j.walk) || {}).walk, done: () => pick.forEach((j) => j.done && j.done()) };
    go3(best.a, "fetch", best.j.a);
  }
  amrs.forEach((a) => {
    a.eyes.forEach((e) => (e.scale.y = !CALM && (t * 0.9 + a.i * 1.3) % 4 < 0.12 ? 0.15 : 1));       // 눈 깜빡
    if (a.talk) { stepTalk(a, t); return; }
    if (a.halt) { stepHalt(a, t); return; }
    if (!a.path) return;
    const speed = a.job && a.job.show ? 9 : fast; let left = speed * (a.state === "home" ? 0.7 : 1) * dt;
    while (left > 0 && a.path.length) {
      const q = a.path[0], d = q.distanceTo(a.g.position);
      if (d > 0.02) { const want = Math.atan2(-(q.z - a.g.position.z), q.x - a.g.position.x); let df = want - a.g.rotation.y; df = Math.atan2(Math.sin(df), Math.cos(df)); a.g.rotation.y += df * Math.min(1, dt * (replaying ? 30 : 9)); }
      if (d <= left) { a.g.position.copy(q); left -= d; a.path.shift(); if (q.halt) { a.halt = { ...q.halt }; return; } } else { a.g.position.lerp(q, left / d); left = 0; }
    }
    if (a.path.length) return;
    a.at = a.goal; a.path = null;
    if (a.state === "fetch") startTalk(a, "pick", a.job.a.eq, () => go3(a, "carry", a.job.b));
    else if (a.state === "carry") startTalk(a, "drop", a.job.to, () => {
      if (a.job.to && machines[a.job.to]) machines[a.job.to].flash = 1; if (a.job.done) a.job.done(); a.job = null;
      go3(a, "home", { x: dock(a.i).x, z: dock(a.i).z, k: null });
    });
    else { a.state = "idle"; a.g.rotation.y = tall ? 0 : -Math.PI / 2; say(a); }
  });
}
// 싣고 내리기: 설비가 있으면 신호를 주고받고, 대기 자리면 바로
const LX = -0.2;
function showLoad(a, u, m) {                                            // 지그 묶음이 통째로 설비 ↔ AMR 사이를 미끄러진다 (u: 0 = 설비 안, 1 = AMR 위)
  const c = a.job.c; a.load.visible = u > 0; a.carton.visible = !c.n; a.jigs.forEach((j, k) => { j.visible = k < c.n; j.material[2] = c.raw ? a.sheet : a.topm; });
  a.load.position.set(LX, 0, 0); if (!m || u >= 1) return;
  const v = new THREE.Vector3(m.x - a.g.position.x, 0, m.z - a.g.position.z).multiplyScalar((1 - u) / 1.2).applyAxisAngle(new THREE.Vector3(0, 1, 0), -a.g.rotation.y);
  a.load.position.add(v);
}
function startTalk(a, kind, eq, next) {
  const m = eq && machines[eq];
  if (!m) { showLoad(a, kind === "pick" ? 1 : 0); next(); return; }
  const full = !replaying || a.job.show;                                // 재생에서는 첫 LOT만 대화를 다 보여 준다
  a.talk = { kind, m, next, full, i: 0, t0: null, dur: full ? [1.1, 0.9, 1.6, 0.8] : [0.12, 0.12, 0.25, 0.08] };
}
function stepTalk(a, t) {
  const k = a.talk; if (k.t0 === null) k.t0 = t;
  let u = (t - k.t0) / k.dur[k.i];
  if (u >= 1) { k.i++; k.t0 = t; u = 0; if (k.i > 3) { const next = k.next; endTalk(a); next(); return; } }
  const [c, dir, txt] = TALK[k.kind][k.i], hex = SIG[c], m = k.m;
  a.lit.color.setHex(hex); m.sig = hex; a.glow.material.color.setHex(hex); a.glow.material.opacity = 0.4;
  const A = new THREE.Vector3(a.g.position.x, 1.0, a.g.position.z), B = new THREE.Vector3(m.x, m.h + 0.5, m.z);
  a.dots.forEach((o, n) => { const v = (u * 1.6 - n * 0.13), w = dir > 0 ? v : 1 - v; o.visible = v > 0 && v < 1; if (!o.visible) return; o.material.color.setHex(hex); o.position.lerpVectors(A, B, w); o.position.y += Math.sin(Math.PI * w) * 0.9; });
  if (k.i === 2) { const e = u < 0.5 ? 2 * u * u : 1 - Math.pow(-2 * u + 2, 2) / 2; showLoad(a, Math.max(0.001, k.kind === "pick" ? e : 1 - e), m); } else if (k.i === 3) showLoad(a, k.kind === "pick" ? 1 : 0);
  const say_ = k.kind === "pick" && k.i === 1 && a.job.c.n && !a.job.c.raw ? `지그 읽음 · ${a.job.c.name}` : k.kind === "drop" && k.i === 1 ? `맞게 왔어 · ${a.job.c.name}` : a.job.c.n ? txt : txt.replace("지그째 ", "");      // 설비가 지그 바코드를 읽고 어느 LOT인지 AMR에 알려 준다
  const h = `<i>${dir > 0 && c !== "busy" ? `AMR ${a.i + 1}` : c === "busy" ? "🔒" : "설비"}</i>${say_}`;
  if (a.bub.dataset.h !== h) { a.bub.dataset.h = h; a.bub.innerHTML = h; a.bub.className = "sig " + c; }
}
function endTalk(a) { if (!a.talk) return; a.talk.m.sig = 0; a.talk = null; a.dots.forEach((o) => (o.visible = false)); a.lit.color.setHex(0x7ff0ff); a.glow.material.opacity = 0; }
function go3(a, state, goal) { a.state = state; a.path = route(a.path ? { x: a.g.position.x, z: a.g.position.z, k: near(a.g.position) } : a.at, goal); a.path[0].copy(a.g.position); if (!tall) a.path.forEach((v, n) => { if (n && Math.abs(v.z - corr()) < 0.01) v.z += a.i * 0.8; }); a.goal = goal;      // 앞 통로는 AMR마다 차선을 나눈다
  if (state === "carry" && (!replaying || a.job.show)) addHalt(a);
  say(a); }
const near = (p) => (Math.abs(p.z - corr()) < 0.05 || p.z > corr() ? null : Math.max(0, Math.min(PROC.length, Math.round(p.x / DX + PROC.length / 2))));
function clearAmrs() { jobs.length = 0; amrs.forEach((a) => { endTalk(a); endHalt(a); a.job = null; a.load.visible = false; a.path = null; a.state = "idle"; a.g.position.copy(dock(a.i)); a.g.rotation.y = tall ? 0 : -Math.PI / 2; a.at = { x: dock(a.i).x, z: dock(a.i).z, k: null }; say(a); }); }
function detect(locs) {                                  // 지난 갱신과 비교해 자리가 바뀐 LOT만 움직인다
  if (last && !replaying) {
    let n = 0;
    Object.entries(locs).forEach(([lot, l]) => { const o = last[lot]; if ((!o || o.eq !== l.eq || o.proc !== l.proc) && n++ < 40) move(lot, o || { in: true }, l, l.qty, l.old); });
    Object.entries(last).forEach(([lot, o]) => { if (!locs[lot] && o.proc === "포장·출하" && n++ < 40) move(lot, o, { out: true }, o.qty, o.old); });
  }
  last = locs;
}
// 오늘 흐름 재생: events = [{at(0~1), lot, from, to, clock}]
function stepReplay(t) {
  const R = replaying; if (!R) return; const dt = Math.min(0.1, t - (R.t ?? t)); R.t = t;
  if (R.wait && !jobs.some((j) => j.show) && !amrs.some((a) => a.job && a.job.show)) R.wait = false;
  if (jobs.length < 12 && !R.wait) R.u = Math.min(1, R.u + dt / R.dur);            // AMR이 밀리면 시계를 잠깐 멈추고 기다린다
  while (R.i < R.ev.length && R.ev[R.i].at <= R.u) { const e = R.ev[R.i++]; move(e.lot, e.from, e.to, e.qty, e.old); if (e.to.out) jobs[jobs.length - 1].done = () => R.ship++; if (!R.shown && e.from.eq && e.to.eq) { R.shown = true; jobs[jobs.length - 1].show = R.wait = true; } }
  R.tick(R.u, R.ship);
  if (R.u >= 1 && !jobs.length && amrs.every((a) => !a.job)) endReplay();
}
function endReplay() { const R = replaying; replaying = null; el.classList.remove("rp"); clearAmrs(); R.done(); }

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
    showBattery();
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
      m.tray.visible = !!d.lot; m.tray.children.forEach((q, k) => (q.visible = m.tray.children.length === 1 || k < (d.jigs || 0)));
      const p = d.lot ? Math.max(0, Math.min(1, (d.pct || 0) / 100)) : 0;
      if (p < m.goal) m.cur = 0;                         // 새 LOT이면 바닥부터 다시 차오른다
      m.goal = p;
    });
    PROC.forEach((p) => { const w = waits[p] || {}, L = waitLabs[p]; L.hidden = !w.n; if (w.n && L.dataset.h !== w.html) { L.dataset.h = w.html; L.innerHTML = w.html; } });
    if (locs) detect(locs);
  },
  replay(ev, tick, done) { if (!renderer || replaying || !ev.length) return false; clearAmrs(); replaying = { ev, i: 0, ship: 0, u: 0, dur: 40, tick, done }; el.classList.add("rp"); return true; },
  stop() { if (replaying) endReplay(); },
};
window.dispatchEvent(new Event("factory3d-ready"));
