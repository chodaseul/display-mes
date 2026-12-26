"""AMR이 한 번에 지그를 몇 개씩 싣는 게 좋은가 (가상 공장의 최근 9일 LOT 이동 기록으로 비교)
실행: DATABASE_URL=... python tools/amr_load.py
이동 · 싣기 시간은 가상의 값이다 (아래 상수). 실제 공장이라면 측정값으로 바꿔 다시 돌린다.
"""
import heapq, math, os, statistics as st
import psycopg
c = psycopg.connect(os.environ["DATABASE_URL"])
R=c.execute("""select p.lot_id,p.process,extract(epoch from p.ended_at)/60,l.model_id from process_history p join lot l using(lot_id)
 where l.lot_type='정규' and p.ended_at > (select max(ended_at) from process_history) - interval '9 days' and p.process<>'세정' order by 3""").fetchall()
I=c.execute("""select lot_id,'입고',extract(epoch from created_at)/60,model_id from lot where lot_type='정규' and created_at > (select max(ended_at) from process_history) - interval '9 days'""").fetchall()
ev=sorted([(float(t),lot,p,m) for lot,p,t,m in R+I]); days=(ev[-1][0]-ev[0][0])/1440
print('이동 요청',len(ev),'하루',round(len(ev)/days,1))
# 가정(가상): 빈 차 이동 3분 + 실은 이동 3분 + 신호 1분x2 + 지그 1개 싣기/내리기 0.5분씩
EMPTY,LOADED,SIG,JIG=3,3,2,1.0
def sim(q,N):
    # 요청 → 지그 5개를 q개씩. q>5 면 같은 구간의 다른 LOT을 기다려 묶는다(최대 60분)
    jobs=[]
    if q>=10:
        wait={}
        for t,lot,p,m in ev:
            if p in wait and t-wait[p][0]<=60: a=wait.pop(p); jobs.append((t,[a[0],t],10))
            else:
                if p in wait: a=wait.pop(p); jobs.append((a[0]+60,[a[0]],5))
                wait[p]=(t,lot)
        for p,a in wait.items(): jobs.append((a[0]+60,[a[0]],5))
        jobs.sort()
    else:
        for t,lot,p,m in ev:
            k=math.ceil(5/q); left=5
            for i in range(k): n=min(q,left); left-=n; jobs.append((t,[t] if i==k-1 else [],n))
    free=[0.0]*N; heapq.heapify(free); lead=[]; busy=0; trips=0
    for ready,srcs,n in jobs:
        s=max(ready,heapq.heappop(free)); d=EMPTY+LOADED+SIG+JIG*n; heapq.heappush(free,s+d); busy+=d; trips+=1
        lead+=[s+d-x for x in srcs]
    lead.sort()
    return trips/days, busy/(N*(ev[-1][0]-ev[0][0]))*100, st.mean(lead), lead[int(.95*len(lead))], lead[-1]
for N in (1,2,3):
    for q in (1,2,3,5,10):
        a=sim(q,N); print(f"AMR {N}대 · 한 번에 지그 {q:2d}개: 하루 {a[0]:5.0f}번 운행 · 가동률 {a[1]:4.0f}% · LOT 도착까지 평균 {a[2]:4.0f}분 / 95% {a[3]:4.0f}분 / 최대 {a[4]:4.0f}분")
print('가정 바꿔도?')
for E_,L_,S_,J_ in ((6,6,2,1),(2,2,1,.5),(3,3,2,3)):
    EMPTY,LOADED,SIG,JIG=E_,L_,S_,J_
    print((E_,L_,S_,J_),{N:min((1,2,3,5,10),key=lambda q:sim(q,N)[2]) for N in (1,2,3)}, 'AMR별 5개일 때 평균/95%/가동률',[tuple(round(x) for x in (sim(5,N)[2],sim(5,N)[3],sim(5,N)[1])) for N in (1,2,3)])
