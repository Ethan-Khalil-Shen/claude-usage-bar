#!/usr/bin/env python3
"""对账：ClaudeUsageBar 的 `--dump-replies` 和引擎的 `tecli _billing`（读的是同一份会话记录）。

用法：python3 -I compare_billing.py <cub.tsv> <engine.tsv> <会话根目录> [--days-json tecli_daily.json] [--sessions-json tecli_sessions.json]

按 ClaudeUsageBar 的规则处理引擎的记录：
  - 挑文件：最近 8 天改过的 .jsonl，加上这些会话目录下的文件（子代理）；跳过隐藏文件和 tool-results 目录；
  - 合并：键 = message.id|requestId；各项取最大，时间取最早，快速 / 美国境内 / 子代理取“或”，会话合并；
  - 只计有 message.id、有 usage、有时间的行；模型名去掉 [1m] 和日期后缀；
  - 只留 31 天内的回复；账本只留写入上界在 31 天内的。
只输出计数和对不上的键（message.id|requestId 或 文件#位置），没有对话内容。
"""
import json
import os
import re
import sys
from collections import defaultdict
from datetime import datetime

DAY_MS = 86_400_000


def base_model(raw):
    i = raw.find("[")
    if i >= 0:
        raw = raw[:i]
    return re.sub(r"-\d{8}$", "", raw)


def parse_models(s, normalize):
    out = {}
    for part in filter(None, s.split(";")):
        mid, nums = part.rsplit(":", 1)
        a = nums.split(",")
        k = base_model(mid) if normalize else mid
        prev = out.get(k, (0, 0, 0, 0, 0.0))
        out[k] = (prev[0] + int(a[0]), prev[1] + int(a[1]), prev[2] + int(a[2]), prev[3] + int(a[3]), prev[4] + float(a[4]))
    return {k: (v[0], v[1], v[2], v[3], round(v[4], 8)) for k, v in out.items()}


def load_cub(path):
    now, R, L = None, {}, {}
    for line in open(path, encoding="utf-8"):
        p = line.rstrip("\n").split("\t")
        if p[0] == "N":
            now = int(p[1])
        elif p[0] == "R":
            R[p[1]] = dict(model=p[2], time=int(p[3]), input=int(p[4]), output=int(p[5]), cacheRead=int(p[6]),
                           cacheWrite=int(p[7]), cacheWrite1h=int(p[8]), web=int(p[9]), fast=p[10] == "1", us=p[11] == "1",
                           side=p[12] == "1", agent=None if p[13] == "-" else p[13],
                           sessions=frozenset(s for s in p[14].split(",") if s))
        elif p[0] == "L":
            L[p[1]] = dict(session=p[2], start=float(p[3]), total=round(float(p[4]), 8),
                           written=None if p[5] == "-" else int(p[5]), models=parse_models(p[6] if len(p) > 6 else "", False))
    return now, R, L


def selected_files(root, now):
    files = {}
    for d, dirs, names in os.walk(root):
        dirs[:] = [x for x in dirs if not x.startswith(".") and x != "tool-results"]
        for n in names:
            if n.endswith(".jsonl") and not n.startswith("."):
                p = os.path.join(d, n)
                files[p] = int(os.stat(p).st_mtime * 1000)
    since = now - 8 * DAY_MS
    active = [p[: -len(".jsonl")] + "/" for p, m in files.items() if m >= since]
    return {p for p, m in files.items() if m >= since or any(p.startswith(a) for a in active)}


def load_engine(path, now, chosen):
    R, L = {}, {}
    for line in open(path, encoding="utf-8"):
        p = line.rstrip("\n").split("\t")
        if p[0] == "B":
            (_, fpath, mid, rid, model, ts, inp, out, cr, cw, c1h, web, speed, geo, has_usage, family, owned, side, agent,
             session) = p
            if fpath not in chosen or mid == "-" or has_usage != "1" or ts == "-":
                continue
            key = mid + "|" + ("" if rid == "-" else rid)
            r = dict(model=base_model(model), time=int(ts), input=int(inp), output=int(out), cacheRead=int(cr),
                     cacheWrite=int(cw), cacheWrite1h=min(int(c1h), int(cw)), web=int(web), fast=speed == "fast",
                     us=geo == "us", side=side == "1", agent=(agent if side == "1" and agent != "-" else None),
                     sessions=frozenset([session]))
            if key not in R:
                R[key] = r
            else:
                m = R[key]
                m["time"] = min(m["time"], r["time"])
                for f in ("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h", "web"):
                    m[f] = max(m[f], r[f])
                for f in ("fast", "us", "side"):
                    m[f] = m[f] or r[f]
                m["agent"] = m["agent"] or r["agent"]
                m["sessions"] = m["sessions"] | r["sessions"]
        elif p[0] == "L":
            if p[1].rsplit("#", 1)[0] not in chosen:
                continue
            L[p[1]] = dict(session=p[2], start=float(p[3]), total=round(float(p[4]), 8),
                           written=None if p[5] == "-" else int(p[5]), models=parse_models(p[6] if len(p) > 6 else "", True))
    cutoff = now - 31 * DAY_MS
    R = {k: v for k, v in R.items() if v["time"] >= cutoff}
    L = {k: v for k, v in L.items() if (v["written"] if v["written"] is not None else now) >= cutoff}
    return R, L


def diff(name, a, b, fields):
    only_a, only_b = sorted(set(a) - set(b)), sorted(set(b) - set(a))
    print(f"{name}：ClaudeUsageBar {len(a)} 条，引擎 {len(b)} 条；只在 ClaudeUsageBar {len(only_a)}，只在引擎 {len(only_b)}")
    for k in only_a[:5]:
        print("    只在 ClaudeUsageBar：", k)
    for k in only_b[:5]:
        print("    只在引擎：", k)
    bad = defaultdict(list)
    for k in set(a) & set(b):
        for f in fields:
            if a[k][f] != b[k][f]:
                bad[f].append(k)
    for f, ks in sorted(bad.items()):
        print(f"    字段 {f} 不同：{len(ks)} 条，例如 {sorted(ks)[:3]}")
    if not only_a and not only_b and not bad:
        print("    逐条逐字段全部相同")
    return not only_a and not only_b and not bad


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    opts = dict(zip(sys.argv[1:], sys.argv[2:]))
    cub_path, eng_path, root = args[:3]
    now, cub_r, cub_l = load_cub(cub_path)
    chosen = selected_files(root, now)
    eng_r, eng_l = load_engine(eng_path, now, chosen)
    ok = diff("回复", cub_r, eng_r, ["model", "time", "input", "output", "cacheRead", "cacheWrite", "cacheWrite1h", "web",
                                    "fast", "us", "side", "agent", "sessions"])
    ok = diff("账本", cub_l, eng_l, ["session", "start", "total", "written", "models"]) and ok

    # 和 tecli daily / sessions 的口径对比（只看回复的 token，不含后台调用）
    if "--days-json" in opts:
        days = json.load(open(opts["--days-json"], encoding="utf-8"))
        eng_day = defaultdict(lambda: [0, 0, 0, 0])
        for d in days:
            day = datetime.fromisoformat(str(d["day"]).replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d")
            for model, u in (d.get("usageByModel") or {}).items():
                v = eng_day[(day, base_model(model))]
                v[0] += u.get("input", 0); v[1] += u.get("output", 0); v[2] += u.get("cacheRead", 0)
                v[3] += u.get("cacheWrite5m", 0) + u.get("cacheWrite1h", 0)
        cub_day = defaultdict(lambda: [0, 0, 0, 0])
        for r in cub_r.values():
            if not r["model"].startswith("claude"):
                continue
            day = datetime.fromtimestamp(r["time"] / 1000).strftime("%Y-%m-%d")
            v = cub_day[(day, r["model"])]
            v[0] += r["input"]; v[1] += r["output"]; v[2] += r["cacheRead"]; v[3] += r["cacheWrite"]
        days_seen = sorted({k[0] for k in eng_day})
        print("按天（tecli daily vs ClaudeUsageBar 的回复，输入 / 输出 / 缓存读 / 缓存写）：")
        for day in days_seen:
            for model in sorted({k[1] for k in list(eng_day) + list(cub_day) if k[0] == day}):
                e, c = eng_day.get((day, model), [0] * 4), cub_day.get((day, model), [0] * 4)
                print(f"    {day} {model}: {'相同' if e == c else '不同'}"
                      + ("" if e == c else f"（差 {[c[i] - e[i] for i in range(4)]}）"))
    if "--sessions-json" in opts:
        sessions = json.load(open(opts["--sessions-json"], encoding="utf-8"))
        cub_s = defaultdict(lambda: [0, 0, 0, 0])
        for r in cub_r.values():
            if not r["model"].startswith("claude"):
                continue
            for s in r["sessions"]:
                v = cub_s[s]
                v[0] += r["input"]; v[1] += r["output"]; v[2] += r["cacheRead"]; v[3] += r["cacheWrite"]
        same = differ = 0
        for s in sessions:
            sid = s["sessionId"]
            if sid not in cub_s:
                continue
            e = [0, 0, 0, 0]
            for byModel in (s.get("mainUsageByModel") or {}, (s.get("subagents") or {}).get("usageByModel") or {}):
                for model, u in byModel.items():
                    if not model.startswith("claude"):
                        continue
                    e[0] += u.get("input", 0); e[1] += u.get("output", 0); e[2] += u.get("cacheRead", 0)
                    e[3] += u.get("cacheWrite5m", 0) + u.get("cacheWrite1h", 0)
            if e == cub_s[sid]:
                same += 1
            else:
                differ += 1
                print(f"    会话 {sid[:8]}：ClaudeUsageBar − 引擎 = {[cub_s[sid][i] - e[i] for i in range(4)]}")
        print(f"按会话（最近 31 天里 ClaudeUsageBar 读到的会话）：相同 {same} 个，不同 {differ} 个")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
