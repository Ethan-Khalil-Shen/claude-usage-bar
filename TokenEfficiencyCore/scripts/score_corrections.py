#!/usr/bin/env python3
"""给纠正标注清单打分：算出正式规则、弱信号、两层合并各自的精确度和召回。

用法：python3 -I score_corrections.py <纠正标注清单.md> [--main-only]

只输出计数、百分比和行号，不输出 prompt 原文。
标注列认“是 / 否”（也认 y、n、yes、no、1、0）；“?”或空着的不计。
"""
import re
import sys

YES = {"是", "是纠正", "y", "yes", "1", "✓", "对"}
NO = {"否", "否纠正", "不是", "n", "no", "0", "✗"}


def cells(line):
    return [c.strip() for c in re.split(r"(?<!\\)\|", line.strip())[1:-1]]


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    main_only = "--main-only" in sys.argv
    if not args:
        print(__doc__)
        sys.exit(1)
    rows, section = [], "正文"
    for line in open(args[0], encoding="utf-8"):
        if line.startswith("## "):
            section = "附录" if "附录" in line else "正文"
        c = cells(line) if line.startswith("|") else []
        if len(c) != 8 or not c[0].isdigit():
            continue
        label = c[7].replace(" ", "").lower()
        truth = True if label in YES else False if label in NO else None
        rows.append({"n": int(c[0]), "section": section, "formal": c[5].startswith("是"),
                     "weak": c[6].startswith("是"), "truth": truth})
    if main_only:
        rows = [r for r in rows if r["section"] == "正文"]
    labeled = [r for r in rows if r["truth"] is not None]
    print(f"清单 {len(rows)} 条，已标注 {len(labeled)} 条（是 {sum(r['truth'] for r in labeled)}，"
          f"否 {sum(not r['truth'] for r in labeled)}），没标或拿不准 {len(rows) - len(labeled)} 条")

    def score(name, pred):
        tp = [r["n"] for r in labeled if pred(r) and r["truth"]]
        fp = [r["n"] for r in labeled if pred(r) and not r["truth"]]
        fn = [r["n"] for r in labeled if not pred(r) and r["truth"]]
        prec = f"{len(tp) / (len(tp) + len(fp)) * 100:.0f}%" if tp or fp else "无法计算（没有判为纠正的）"
        rec = f"{len(tp) / (len(tp) + len(fn)) * 100:.0f}%" if tp or fn else "无法计算（没有标为纠正的）"
        print(f"{name}：判为纠正 {len(tp) + len(fp)} 条，其中对 {len(tp)} 条；精确度 {prec}，召回 {rec}")
        if fp:
            print(f"    误判（判了但你标“否”）：第 {', '.join(map(str, fp))} 条")
        if fn:
            print(f"    漏判（没判但你标“是”）：第 {', '.join(map(str, fn))} 条")

    score("现有规则", lambda r: r["formal"])
    score("弱信号", lambda r: r["weak"])
    score("两层合并（弱信号升级后）", lambda r: r["formal"] or r["weak"])


if __name__ == "__main__":
    main()
