#!/usr/bin/env python3
"""
test_curve_mirror.py —— TGCurve.c 的逐行 Python 转写 + 同一批断言

用途：本机（Windows）没有 C 编译器时，用它验证曲线算法本身没写错。
它不是替代品：C 源码仍然是唯一实现，CI 会在 Linux 上真编译一份并跑
tests/test_curve.c。这个脚本保证「逻辑是对的」，CI 保证「编译是对的」。

运行：python tests/test_curve_mirror.py
"""
import sys

FLOOR = 15.0


def sanitize(p):
    if not p["floorW"] > 0:
        p["floorW"] = 15.0
    if not p["startW"] > 0:
        p["startW"] = 27.0
    if p["startW"] < p["floorW"]:
        p["startW"] = p["floorW"]
    if not p["startC"] > 0:
        p["startC"] = 30.0
    if not p["stopC"] > 0:
        p["stopC"] = 43.0
    if p["stopC"] <= p["startC"] + 0.5:
        p["stopC"] = p["startC"] + 0.5
    if not p["deadbandW"] > 0 or p["deadbandW"] > 3.0:
        p["deadbandW"] = 0.3
    if not p["slewDownWps"] > 0:
        p["slewDownWps"] = 4.0
    if not p["slewUpWps"] > 0:
        p["slewUpWps"] = 0.5
    if p["slewUpWps"] > p["slewDownWps"]:
        p["slewUpWps"] = p["slewDownWps"]
    if not p["emaAlpha"] > 0.02 or p["emaAlpha"] > 1.0:
        p["emaAlpha"] = 0.35
    return p


def watts_at(p, t):
    if t <= p["startC"]:
        return p["startW"]
    if t >= p["stopC"]:
        return p["floorW"]
    span = p["stopC"] - p["startC"]
    if span < 0.5:
        span = 0.5
    f = (t - p["startC"]) / span
    f = min(max(f, 0.0), 1.0)
    return p["startW"] - (p["startW"] - p["floorW"]) * f


class State:
    def __init__(self):
        self.emaC = 0.0
        self.lastW = 0.0
        self.primed = False


def step(s, p, raw, dt):
    q = sanitize(dict(p))
    if not s.primed:
        s.emaC = raw
    else:
        s.emaC = s.emaC + (raw - s.emaC) * q["emaAlpha"]

    target = watts_at(q, s.emaC)
    target = min(max(target, q["floorW"]), q["startW"])

    if not s.primed:
        s.lastW = target
        s.primed = True
        return s.lastW

    if abs(target - s.lastW) <= q["deadbandW"]:
        return s.lastW

    if dt > 0.0:
        max_down = q["slewDownWps"] * dt
        max_up = q["slewUpWps"] * dt
        if target < s.lastW:
            lo = s.lastW - max_down
            if target < lo:
                target = lo
        else:
            hi = s.lastW + max_up
            if target > hi:
                target = hi

    target = min(max(target, q["floorW"]), q["startW"])
    s.lastW = target
    return s.lastW


fails = []
checks = 0


def check(cond, msg):
    global checks
    checks += 1
    if not cond:
        fails.append(msg)


P = sanitize(dict(startC=30.0, startW=27.0, stopC=43.0, floorW=15.0,
                  deadbandW=0.3, slewDownWps=4.0, slewUpWps=0.5, emaAlpha=1.0))

check(abs(watts_at(P, 20.0) - 27.0) < 1e-9, "20C 应满速")
check(abs(watts_at(P, 30.0) - 27.0) < 1e-9, "30C 应满速")
check(abs(watts_at(P, 36.5) - 21.0) < 1e-9, f"36.5C 应 21W，实得 {watts_at(P, 36.5)}")
check(abs(watts_at(P, 43.0) - 15.0) < 1e-9, "43C 应地板")
check(abs(watts_at(P, 50.0) - 15.0) < 1e-9, "50C 应地板")

prev = watts_at(P, 10.0)
t = 10.0
mono_ok = True
while t <= 60.0:
    w = watts_at(P, t)
    if w > prev + 1e-9:
        mono_ok = False
        break
    prev = w
    t += 0.1
check(mono_ok, "曲线必须单调不增")

s = State()
a = step(s, P, 34.0, 0.0)
b = step(s, P, 34.05, 0.5)
check(abs(a - b) < 1e-9, f"死区内不应动作：{a} vs {b}")

s = State()
step(s, P, 31.0, 0.0)
before = s.lastW
after = step(s, P, 42.0, 0.5)
check(before - after <= 4.0 * 0.5 + 1e-6, f"降功率过快：{before}→{after}")
check(after >= P["floorW"] - 1e-9, f"击穿地板：{after}")

s = State()
step(s, P, 42.0, 0.0)
before = s.lastW
after = step(s, P, 25.0, 1.0)
check(after - before <= 0.5 * 1.0 + 1e-6, f"升功率过快：{before}→{after}")

bad = sanitize(dict(startC=40.0, startW=10.0, stopC=30.0, floorW=25.0,
                    deadbandW=0, slewDownWps=0, slewUpWps=0, emaAlpha=0))
check(bad["stopC"] > bad["startC"], "stopC 必须 > startC")
check(bad["startW"] >= bad["floorW"], "startW 必须 >= floorW")
check(bad["deadbandW"] > 0, "死区必须为正")
check(bad["emaAlpha"] > 0, "EMA 系数必须为正")

sp = dict(P)
sp["emaAlpha"] = 0.35
s = State()
step(s, sp, 30.0, 0.0)
before = s.lastW
step(s, sp, 43.0, 0.5)
after = s.lastW
check(before - after <= 4.0 * 0.5 + 1e-6, f"尖峰导致降功率过快：{before}→{after}")

# 输出一张曲线表，人工核对用
print("温度 → 目标功率（默认 30/43°C，27→15W）")
for tt in [25, 28, 30, 32, 34, 36, 38, 40, 42, 43, 45, 50]:
    w = watts_at(P, tt)
    print(f"  {tt:>3}°C  {w:5.1f}W  {'█' * int(w / 2)}")

print()
print(f"{checks} 项检查，{len(fails)} 项失败")
for f in fails:
    print("  FAIL:", f)
sys.exit(1 if fails else 0)
