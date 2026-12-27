"""포장검사 자동 배출을 그림으로 다시 보여 준다 (기록을 순서대로 재생 · 실제 로봇이 아니라 가상)."""
import json

PAGE = """<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><style>
body{margin:0;background:#0D1824;color:#E8EEF4;font:14px/1.45 Pretendard,"Malgun Gothic","Apple SD Gothic Neo",sans-serif;border-radius:12px;overflow:hidden}
svg{display:block;width:100%;height:auto;max-height:330px}text{fill:#BCC8D4;font-size:13px}.b{fill:#F2F5F8;font-weight:700}.c{fill:#F2F5F8;font-weight:700;font-size:26px}
.sig{display:flex;flex-wrap:wrap;gap:6px;padding:0 16px 8px}.sig span{border:1px solid #2B3F55;border-radius:8px;padding:4px 9px;color:#7F92A6;font-size:12.5px}
.sig .on{color:#0D1824;background:#5FD39A;border-color:#5FD39A;font-weight:700}.sig .on.m{background:#6FA8FF;border-color:#6FA8FF}.sig .on.x{background:#F06A5A;border-color:#F06A5A;color:#fff}
.foot{display:flex;align-items:center;gap:12px;padding:6px 16px 14px;min-height:38px}#msg{flex:1;font-weight:600}
button{font:inherit;color:#E8EEF4;background:#1D3044;border:1px solid #35506B;border-radius:8px;padding:7px 14px;cursor:pointer;white-space:nowrap}button:focus-visible{outline:2px solid #F0954A}
@media(max-width:480px){text{font-size:23px}.c{font-size:36px}.s{display:none}#lot{font-size:25px}}
</style></head><body>
<svg viewBox="0 0 760 330" role="img" aria-label="로봇이 불량 셀을 배출함으로 옮기는 그림">
 <text x="24" y="28" class="b" id="lot"></text><text class="s" x="24" y="318">초록 양품 · 주황 B급 · 빨강 폐기 · 빈칸은 앞 공정에서 빠진 셀</text>
 <rect x="20" y="40" width="262" height="262" rx="10" fill="#13212F" stroke="#2B3F55"/><g id="tray"></g>
 <g id="bins"><g transform="translate(560,48)"><rect width="176" height="104" rx="10" fill="#1F2A22" stroke="#F0B44A"/><text x="14" y="26" class="b">B급함</text><text class="s" x="14" y="46">재작업 LOT으로</text><text x="14" y="86" class="c" id="n1">0</text><circle id="l1" cx="152" cy="24" r="7" fill="#33465A"/><text x="142" y="24" text-anchor="end">QR</text></g>
 <g transform="translate(560,184)"><rect width="176" height="104" rx="10" fill="#2A1E20" stroke="#F06A5A"/><text x="14" y="26" class="b">폐기함</text><text class="s" x="14" y="46">버림</text><text x="14" y="86" class="c" id="n2">0</text><circle id="l2" cx="152" cy="24" r="7" fill="#33465A"/><text x="142" y="24" text-anchor="end">QR</text></g></g>
 <g id="arm"><line id="a1" stroke="#F0954A" stroke-width="16" stroke-linecap="round"/><line id="a2" stroke="#D87A30" stroke-width="11" stroke-linecap="round"/><circle cx="420" cy="300" r="26" fill="#2B3F55"/><circle cx="420" cy="300" r="10" fill="#F0954A"/><circle id="j" r="9" fill="#F7C89C"/><rect id="h" width="22" height="22" rx="5" fill="#33465A" stroke="#F7C89C" stroke-width="2"/><rect id="held" width="16" height="16" rx="3" opacity="0"/></g>
</svg>
<div class="sig" id="sig"></div><div class="foot"><span id="msg"></span><button id="re">다시 보기</button></div>
<script>{
const D=__DATA__,$=i=>document.getElementById(i),NS='http://www.w3.org/2000/svg',B=[420,300],L1=172,L2=172,SL=matchMedia('(prefers-reduced-motion:reduce)').matches;
const SIG=[['M100','배출 요청','m'],['M200','요청 받음',''],['M201','흡착 확인',''],['M202','배출함 QR 확인',''],['M203','배출 완료',''],['M210','배출 실패','x']];
$('sig').innerHTML=SIG.map(s=>`<span id="s${s[0]}">${s[0]} ${s[1]}</span>`).join('');$('lot').textContent=D.lot+' · '+D.total+'셀 중 불량 '+D.items.length+'셀';
const P=(r,c)=>[38+(c-1)*25.2,58+(r-1)*25.2],HOME=[420,120],T={'B급함':[668,118],'폐기함':[668,254]},COL=x=>x.bin==='B급함'?'#F0B44A':'#F06A5A';
let pos=[...HOME],run=0;
const sig=(k,on)=>{const e=$('s'+k),x=SIG.find(s=>s[0]===k)[2];e.className=on?'on '+x:''},clr=()=>SIG.forEach(s=>sig(s[0],0));
function draw(){const dx=pos[0]-B[0],dy=pos[1]-B[1],d=Math.min(L1+L2-1,Math.hypot(dx,dy)),a=Math.atan2(dy,dx),k=Math.acos((L1*L1+d*d-L2*L2)/(2*L1*d)),m=Math.max(0,Math.min(1,(dx+90)/180)),e=s=>[B[0]+L1*Math.cos(a+s*k),B[1]+L1*Math.sin(a+s*k)],p1=e(1),p2=e(-1),j=[p1[0]+(p2[0]-p1[0])*m,p1[1]+(p2[1]-p1[1])*m];
 for(const [e,p,q] of [['a1',B,j],['a2',j,pos]]){$(e).setAttribute('x1',p[0]);$(e).setAttribute('y1',p[1]);$(e).setAttribute('x2',q[0]);$(e).setAttribute('y2',q[1])}
 $('j').setAttribute('cx',j[0]);$('j').setAttribute('cy',j[1]);$('h').setAttribute('x',pos[0]-11);$('h').setAttribute('y',pos[1]-11);$('held').setAttribute('x',pos[0]-8);$('held').setAttribute('y',pos[1]-8)}
const wait=ms=>new Promise(r=>setTimeout(r,SL?60:ms));
const move=(to,ms)=>new Promise(res=>{if(SL){pos=[...to];draw();return res()}const f=[...pos],t0=performance.now(),me=run;(function st(t){if(me!==run)return res();const u=Math.min(1,(t-t0)/ms),e=u<.5?2*u*u:1-2*(1-u)*(1-u);pos=[f[0]+(to[0]-f[0])*e,f[1]+(to[1]-f[1])*e];draw();u<1?requestAnimationFrame(st):res()})(t0)});
function reset(){const bad={};D.items.forEach((x,i)=>bad[x.r+'-'+x.c]=i);let h='';for(let r=1;r<=10;r++)for(let c=1;c<=10;c++){const p=P(r,c),k=bad[r+'-'+c];h+=`<rect id="t${r}-${c}" x="${p[0]-9}" y="${p[1]-9}" width="18" height="18" rx="3" ${k===undefined?(D.seat.includes(r+"-"+c)?'fill="#3E8F6B"':'fill="none" stroke="#2B3F55"'):'fill="'+COL(D.items[k])+'"'}/>`}$('tray').innerHTML=h;$('n1').textContent=$('n2').textContent='0';$('held').setAttribute('opacity',0);clr();pos=[...HOME];draw()}
async function play(){const me=++run,n=[0,0],go=()=>me===run;reset();await wait(500);
 for(const x of D.items){if(!go())return;clr();$('msg').textContent=x.qr+' · '+x.name+' → '+x.bin;sig('M100',1);await wait(350);sig('M200',1);const p=P(x.r,x.c);await move(p,650);if(!go())return;
  const miss=x.status==='배출 확인'?x.tries-1:x.status==='사람 처리'||x.status==='실패'?3:0;
  for(let i=1;i<=miss;i++){$('msg').textContent=x.qr+' · 못 집음, 다시 시도 ('+i+'번째)';await move([p[0],p[1]-14],160);await move(p,200);if(!go())return}
  if(miss===3){sig('M210',1);$('msg').textContent=x.qr+' · 로봇이 3번 못 집음 → '+(x.who?x.who+'이(가) 꺼냄':'사람을 부르는 중');await wait(1500);if(!go())return;if(x.who){$('t'+x.r+'-'+x.c).setAttribute('opacity',.12);const b=x.bin==='B급함'?0:1;$(b?'n2':'n1').textContent=++n[b]}await move(HOME,450);continue}
  sig('M201',1);$('msg').textContent=x.qr+' · '+x.name+' → '+x.bin;$('t'+x.r+'-'+x.c).setAttribute('opacity',.12);$('held').setAttribute('fill',COL(x));$('held').setAttribute('opacity',1);await wait(200);await move(HOME,380);await move(T[x.bin],520);if(!go())return;
  const b=x.bin==='B급함'?0:1,l=$(b?'l2':'l1');l.setAttribute('fill','#5FD39A');sig('M202',1);await wait(420);if(!go())return;sig('M203',1);$('held').setAttribute('opacity',0);$(b?'n2':'n1').textContent=++n[b];await wait(280);l.setAttribute('fill','#33465A');await move(HOME,380)}
 if(!go())return;clr();$('msg').textContent='끝 · 뺀 셀 '+(n[0]+n[1])+'개 = 불량 '+D.items.length+'개'+(n[0]+n[1]===D.items.length?' ✓':' · 아직 못 뺀 셀이 있어 LOT을 끝낼 수 없음')}
$('re').onclick=play;play()}
</script></body></html>"""


def replay(lot: str, total: int, rows: list[dict], cells=()) -> str:
    """rows: qr, cell_id, name, bin, status, tries, who. 트레이 자리는 셀 ID의 행·열을 쓰고, 겹치면(REWORK LOT) 빈자리에 놓는다. cells: 검사에 들어온 셀 ID"""
    used, items = set(), []
    for i, x in enumerate(rows[:12]):
        try:
            r, c = (int(v) for v in x["cell_id"].split("-")[-2:])
        except ValueError:
            r, c = 0, 0
        if not (1 <= r <= 10 and 1 <= c <= 10) or (r, c) in used:
            r, c = next((a, b) for a in range(1, 11) for b in range(1, 11) if (a, b) not in used)
        used.add((r, c))
        items.append({"qr": x["qr"], "name": x["name"], "bin": x["bin"], "status": x["status"], "tries": int(x["tries"]), "who": x.get("who") or "", "r": r, "c": c})
    seat = {"-".join(str(int(v)) for v in str(c).split("-")[-2:]) for c in cells}
    if len(seat) < total:                                  # REWORK LOT은 여러 LOT의 셀이 섞여 자리가 겹친다 → 앞에서부터 채운다
        seat = {f"{a}-{b}" for a in range(1, 11) for b in range(1, 11) if (a - 1) * 10 + b <= total}
    data = json.dumps({"lot": lot, "total": total, "items": items, "seat": sorted(seat)}, ensure_ascii=False).replace("</", "<\\/")
    return PAGE.replace("__DATA__", data)
