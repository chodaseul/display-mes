"""고장 코멘트 긴급도 모델 학습 (글자 단위 LSTM)

문장 → 글자 하나씩 숫자로 바꿈 → 임베딩 → LSTM이 순서대로 읽음 → 마지막 기억 → 긴급 확률(0~1)
학습은 PyTorch로 하고, 배포 화면에서는 PyTorch 없이 numpy로 돌릴 수 있게 가중치만 내보낸다.

실행: python make_data.py urgency_data.csv && python train_urgency.py urgency_data.csv ../streamlit/model
"""
import csv
import json
import random
import sys
from pathlib import Path

import numpy as np
import torch
from torch import nn

torch.manual_seed(7)
random.seed(7)

MAX_LEN = 48
EMB, HID = 16, 32


def load(path):
    with open(path, encoding="utf-8") as fp:
        return [(r["text"], int(r["label"])) for r in csv.DictReader(fp)]


def build_vocab(texts):
    chars = sorted({c for t in texts for c in t})
    return {"<pad>": 0, "<unk>": 1, **{c: i + 2 for i, c in enumerate(chars)}}


def encode(t, vocab):
    ids = [vocab.get(c, 1) for c in t[:MAX_LEN]]
    return ids + [0] * (MAX_LEN - len(ids)), max(len(ids), 1)


class UrgencyLSTM(nn.Module):
    def __init__(self, vocab_size):
        super().__init__()
        self.emb = nn.Embedding(vocab_size, EMB, padding_idx=0)
        self.lstm = nn.LSTM(EMB, HID, batch_first=True)
        self.fc = nn.Linear(HID, 1)

    def forward(self, x, lengths):
        e = self.emb(x)
        packed = nn.utils.rnn.pack_padded_sequence(e, lengths.cpu(), batch_first=True, enforce_sorted=False)
        _, (h, _) = self.lstm(packed)
        return self.fc(h[-1]).squeeze(-1)


def main(data_path, out_dir):
    rows = load(data_path)
    random.shuffle(rows)
    n_test = len(rows) // 5
    test, train = rows[:n_test], rows[n_test:]
    vocab = build_vocab([t for t, _ in train])

    def tensors(rs):
        enc = [encode(t, vocab) for t, _ in rs]
        return (torch.tensor([e[0] for e in enc]), torch.tensor([e[1] for e in enc]),
                torch.tensor([y for _, y in rs], dtype=torch.float32))

    Xtr, Ltr, Ytr = tensors(train)
    Xte, Lte, Yte = tensors(test)
    model = UrgencyLSTM(len(vocab))
    opt = torch.optim.Adam(model.parameters(), lr=0.01, weight_decay=1e-4)
    loss_fn = nn.BCEWithLogitsLoss()

    for epoch in range(1, 9):
        model.train()
        perm = torch.randperm(len(Xtr))
        total = 0.0
        for i in range(0, len(perm), 64):
            idx = perm[i:i + 64]
            opt.zero_grad()
            loss = loss_fn(model(Xtr[idx], Ltr[idx]), Ytr[idx])
            loss.backward()
            opt.step()
            total += loss.item() * len(idx)
        model.eval()
        with torch.no_grad():
            acc = ((torch.sigmoid(model(Xte, Lte)) > 0.5).float() == Yte).float().mean().item()
        print(f"epoch {epoch:2d} · loss {total / len(Xtr):.4f} · test acc {acc:.3f}")

    # 처음 보는 표현으로 만든 시험 (진짜 실력)
    unseen = load(data_path.replace(".csv", "_unseen.csv"))
    Xu, Lu, Yu = tensors(unseen)
    with torch.no_grad():
        acc_unseen = ((torch.sigmoid(model(Xu, Lu)) > 0.5).float() == Yu).float().mean().item()
    print(f"처음 보는 표현 시험 acc {acc_unseen:.3f} ({len(unseen)}문장)")

    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    sd = {k: v.detach().numpy() for k, v in model.state_dict().items()}
    np.savez_compressed(out / "urgency_lstm.npz",
                        emb=sd["emb.weight"], w_ih=sd["lstm.weight_ih_l0"], w_hh=sd["lstm.weight_hh_l0"],
                        b_ih=sd["lstm.bias_ih_l0"], b_hh=sd["lstm.bias_hh_l0"],
                        fc_w=sd["fc.weight"], fc_b=sd["fc.bias"])
    meta = {"vocab": vocab, "max_len": MAX_LEN, "emb": EMB, "hidden": HID,
            "train_rows": len(train), "test_rows": len(test), "test_acc": round(acc, 4),
            "unseen_rows": len(unseen), "unseen_acc": round(acc_unseen, 4),
            "note": "가상 데이터(make_data.py)로 학습. 실제 공장 문장이 쌓이면 다시 학습해야 함."}
    (out / "urgency_meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")

    # numpy 추론과 같은 값이 나오는지 확인할 문장
    samples = ["로봇이 무언정지했어요", "또 로봇 멈췄어요!! 빨리 와주세요", "팝업창 떴어요 시간 날 때 봐주세요",
               "죄송한데 데이터가 안 올라가요 급해요", "로봇 멈춤 근데 급하진 않아요", "이상한 소리가 나요"]
    with torch.no_grad():
        enc = [encode(t, vocab) for t in samples]
        p = torch.sigmoid(model(torch.tensor([e[0] for e in enc]), torch.tensor([e[1] for e in enc]))).numpy()
    for t, v in zip(samples, p):
        print(f"{v:.3f}  {t}")
    (out / "urgency_check.json").write_text(json.dumps(dict(zip(samples, [round(float(v), 4) for v in p])),
                                                       ensure_ascii=False, indent=1), encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
