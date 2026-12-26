"""지그를 LOT 단위로 옮길까, 나오는 대로 옮길까 (가상 공장의 최근 9일 LOT 기록으로 비교)
실행: DATABASE_URL=... python tools/amr_load.py
- 지그가 나온 시각은 LOT(지그 1개)별 작업 종료 기록 그대로다 (열처리와 원장 입고는 5개가 한꺼번에).
- 배차는 비어 있는 AMR과 가장 가까운 요청을 짝짓는다.
- 이동 · 싣기 시간은 가상의 값이다 (STEP, JIG, SIG). 실제 공장이라면 측정값으로 바꿔 다시 돌린다.
"""
import os, statistics as st
import psycopg
c = psycopg.connect(os.environ["DATABASE_URL"])
P=['입고','가공','열처리','외관검사','필름포장','포장검사','포장·출하','출하']; ix={p:i for i,p in enumerate(P)}
SINCE="(select max(ended_at) from process_history) - interval '9 days'"
R=c.execute(f"""select l.box_id, p.process, array_agg(extract(epoch from p.ended_at)::float/60 order by p.ended_at) from process_history p join lot l using(lot_id)
 where l.jig_no is not null and p.ended_at > {SINCE} and p.process<>'세정' and p.out_qty > 0 group by 1, 2""").fetchall()
I=c.execute(f"select box_id, extract(epoch from min(created_at))::float/60, count(*) from lot where jig_no is not null and created_at > {SINCE} group by 1").fetchall()
LOTS=[(ix[p],o) for _,p,o in R]+[(0,[t]*n) for _,t,n in I]      # (위치, 지그가 나온 시각들)
T0=min(j[1][0] for j in LOTS); T1=max(j[1][-1] for j in LOTS); D=(T1-T0)/1440
STEP, JIG, SIG = 1.5, 1.0, 2.0      # 공정 한 칸 이동 · 지그 1개 싣고 내리기 · 신호 (분)
trav=lambda a,b: 1.5+STEP*abs(a-b)
def sim(mode,N):
    """wait5: 첫 지그가 나오면 AMR이 가서 다 나올 때까지 서 있음 / call5: 다 나온 뒤 부름 / n: 나온 지그를 최대 n개까지 바로"""
    req=[]
    for i,(pos,o) in enumerate(LOTS):
        if mode=='wait5': req.append((o[0],pos,i,len(o),o))
        elif mode=='call5': req.append((o[-1],pos,i,len(o),o))
        else: req+= [(t,pos,i,1,[t]) for t in o]
    req.sort(key=lambda r:r[0]); amr=[(T0,0)]*N; pend=[]; k=0; clock=T0; lead=[]; stand=busy=trips=0
    while k<len(req) or pend:
        a=min(range(N),key=lambda i:amr[i][0]); now=max(clock,amr[a][0])
        if not pend: now=max(now,req[k][0])
        clock=now
        while k<len(req) and req[k][0]<=now: pend.append(req[k]); k+=1
        free=[i for i in range(N) if amr[i][0]<=now]
        # 카카오T식: 비어 있는 AMR과 가장 가까운 요청을 짝짓는다 (같으면 오래된 요청)
        i,r=min(((i,r) for i in free for r in pend),key=lambda x:(trav(amr[x[0]][1],x[1][1]),x[1][0]))
        take=[r]
        if isinstance(mode,int): take=[q for q in pend if q[2]==r[2]][:mode]
        for q in take: pend.remove(q)
        n=sum(q[3] for q in take); arr=now+trav(amr[i][1],r[1]); last=max(q[4][-1] for q in take); w=max(0,last-arr)
        end=arr+w+SIG+JIG*n+trav(r[1],r[1]+1); stand+=w; busy+=end-now; trips+=1
        for q in take: lead+= [end-t for t in q[4]]
        amr[i]=(end,r[1]+1)
    lead.sort(); return trips/D, busy/(N*(T1-T0))*100, stand/D/60, st.mean(lead), lead[int(.95*len(lead))]
NAME={'wait5':'박스째 · AMR이 서서 기다림','call5':'박스째 · 다 나온 뒤 호출',1:'지그별 · 1개씩',2:'지그별 · 최대 2개',5:'지그별 · 최대 5개'}
def show():
    for N in (2,3,4):
        for m in ('wait5','call5',1,2,5):
            a=sim(m,N); print(f"{N}대 {NAME[m]} 하루 {a[0]:4.0f}번 가동 {a[1]:4.0f}% 서서대기 {a[2]:5.1f}h/일 지그 평균 {a[3]:6.0f}분 95% {a[4]:6.0f}분")
if __name__=="__main__":
    print(len(LOTS),D); show()
    print('--- 민감도'); 
    for s,j,g in ((3,1,2),(1,.5,1),(1.5,3,2)):
        STEP,JIG,SIG=s,j,g; print((s,j,g)); [print('  ',N,{m:tuple(round(x) for x in sim(m,N)[1:]) for m in ('wait5','call5',1,2,5)}) for N in (2,3)]
