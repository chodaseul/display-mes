"""가상 고장 코멘트 데이터 만들기 (긴급도 학습용)

현장 작업자가 메신저에 남기는 고장 문장을 흉내 낸 가상 데이터.
label 1 = 긴급 (라인이 서거나, 반복되거나, 위험하거나, 재촉하는 문장)
label 0 = 보통 (확인 요청, 가끔 생기는 일, 여유 있는 문장)
실제 공장 데이터가 아니라 규칙으로 만든 가상 데이터라는 점을 README에 밝힌다.
"""
import csv
import random
import sys

random.seed(7)

FAULTS = [
    "로봇이 무언정지했어요", "로봇 멈춤", "로봇이 안 움직여요", "팝업창 떴어요", "오류창이 떠요",
    "데이터가 안 올라가요", "설비 HMI에 안 올라가요", "바코드 스캔이 안 돼요", "히터 온도가 이상해요",
    "진공 흡착이 안 돼요", "벨트가 걸렸어요", "센서가 안 읽혀요", "실적이 안 잡혀요", "서버 연결이 끊겼어요",
    "화면이 안 넘어가요", "이상한 소리가 나요", "지그가 안 빠져요", "셀이 계속 깨져요", "모터 소리가 커요",
    "로그인이 안 돼요", "통신 에러 떠요", "수량이 안 맞아요", "열처리기 알람 울려요", "포장기 필름이 씹혀요",
]

URGENT_PRE = ["또 ", "계속 ", "지금 ", "방금 또 ", "아까부터 계속 ", "벌써 세 번째 ", "오늘만 몇 번째 ", ""]
URGENT_POST = [
    " 빨리 와주세요", " 급해요", " 라인 전체 멈췄어요", " 생산 아예 못 하고 있어요", " 아무것도 못 해요",
    " 큰일났어요", " 타는 냄새 나요", " 연기 나요", " 사람 다칠 뻔했어요", " 지금 당장 봐주세요",
    " 출하 못 맞춰요", " 납기 걸려 있어요", " 반장님 빨리요", " 대기만 30분째예요", " 전화 좀 받아주세요",
]
URGENT_PUNCT = ["!!", "!!!", " ㅠㅠ", "!", " ㅜㅜ 빨리요", ""]

CALM_PRE = ["", "혹시 ", "가끔 ", "아까 한 번 ", "어제부터 살짝 ", "참고로 ", "시간 되실 때 "]
CALM_POST = [
    " 확인 부탁드려요", " 시간 날 때 봐주세요", " 지금은 괜찮아요", " 재시작하니 됐어요", " 한 번만 그랬어요",
    " 일단 계속 돌리고 있어요", " 내일 봐주셔도 돼요", " 급하진 않아요", " 기록만 남겨요", " 참고하세요",
    " 다음 점검 때 봐주세요", " 생산엔 지장 없어요", "",
]
CALM_PUNCT = [".", "", " 감사합니다", " 부탁드립니다", "~"]

# 시험 전용 표현 (학습 때는 한 번도 안 나옴 → 처음 보는 말투에도 맞히는지 확인)
TEST_URGENT_POST = [" 당장 와주셔야 해요", " 라인이 완전히 섰어요", " 손 놓고 기다리는 중이에요", " 이러다 사고 나요",
                    " 오늘 출하 다 밀려요", " 제발 빨리요"]
TEST_CALM_POST = [" 여유 있을 때 봐주세요", " 지금은 정상이에요", " 이번 주 안에만 봐주세요", " 한 번 깜빡했어요",
                  " 다시 켜니까 돼요"]
TEST_FAULTS = ["컨베이어가 느려요", "스캐너가 안 켜져요", "세정기 물이 안 나와요", "라벨이 비뚤게 붙어요"]

# 헷갈리게 만드는 문장 (정중한데 급함 / 단어는 센데 괜찮음)
TRICKY = [
    ("죄송한데 {f} 급해요", 1), ("바쁘신데 죄송해요 {f} 라인 멈췄어요", 1), ("{f} 정중히 말씀드리는데 지금 생산이 안 돼요", 1),
    ("{f} 근데 급하진 않아요", 0), ("{f} 아까 멈췄는데 지금은 괜찮아요", 0), ("또 {f} 그래도 생산엔 지장 없어요", 0),
    ("{f} 계속 그러면 말씀드릴게요", 0), ("{f} 큰일은 아니고 확인만 부탁드려요", 0),
]


def urgent(f):
    return f"{random.choice(URGENT_PRE)}{f}{random.choice(URGENT_POST)}{random.choice(URGENT_PUNCT)}".strip()


def calm(f):
    return f"{random.choice(CALM_PRE)}{f}{random.choice(CALM_POST)}{random.choice(CALM_PUNCT)}".strip()


def make_test(n):
    rows = []
    for _ in range(n):
        f = random.choice(FAULTS + TEST_FAULTS)
        if random.random() < 0.5:
            rows.append((f"{random.choice(URGENT_PRE)}{f}{random.choice(TEST_URGENT_POST)}{random.choice(URGENT_PUNCT)}".strip(), 1))
        else:
            rows.append((f"{random.choice(CALM_PRE)}{f}{random.choice(TEST_CALM_POST)}{random.choice(CALM_PUNCT)}".strip(), 0))
    return rows


def make(n):
    rows = []
    for _ in range(n):
        f = random.choice(FAULTS)
        r = random.random()
        if r < 0.12:
            t, y = random.choice(TRICKY)
            rows.append((t.format(f=f), y))
        elif r < 0.56:
            rows.append((urgent(f), 1))
        else:
            rows.append((calm(f), 0))
    return rows


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "urgency_data.csv"
    for path, rows in [(out, make(4000)), (out.replace(".csv", "_unseen.csv"), make_test(400))]:
        with open(path, "w", newline="", encoding="utf-8") as fp:
            w = csv.writer(fp)
            w.writerow(["text", "label"])
            w.writerows(rows)
        print(f"{len(rows)} rows → {path} · 긴급 비율 {sum(y for _, y in rows) / len(rows):.0%}")
