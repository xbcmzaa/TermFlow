#!/usr/bin/env python3
"""TF-RDP-REPAINT-DIAG-02 时间线分析器（仅标准库）。

输入：TermFlow RDP 统一事件时间线 JSONL（每行一个事件）
输出：自包含 HTML 报告（统计 + 时间轴图 + 根因提示 + 缺失事件）

用法：
  python3 Scripts/rdp_timeline_report.py timeline.jsonl --out report.html
  python3 Scripts/rdp_timeline_report.py --self-test
  python3 Scripts/rdp_timeline_report.py sample.jsonl --out sample.html --simulated

原则：
- 只使用日志中真实存在的事件；缺失事件单独列出，不插值、不推断数值。
- 所有延迟单位 ms；P50/P95/P99 使用 nearest-rank（无插值）。
"""

from __future__ import annotations

import argparse
import html
import json
import os
import random
import statistics
import sys
import tempfile
from collections import Counter, defaultdict

# ---------------------------------------------------------------- 基础


def percentile(sorted_vals, p):
    if not sorted_vals:
        return None
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    k = max(0, min(len(sorted_vals) - 1, int(round((p / 100.0) * (len(sorted_vals) - 1)))))
    return sorted_vals[k]


def stat_block(values):
    vals = sorted(v for v in values if v is not None)
    if not vals:
        return {"count": 0, "p50": None, "p95": None, "p99": None, "max": None, "min": None}
    return {
        "count": len(vals),
        "p50": percentile(vals, 50),
        "p95": percentile(vals, 95),
        "p99": percentile(vals, 99),
        "max": vals[-1],
        "min": vals[0],
    }


def fmt_ms(v):
    if v is None:
        return "N/A"
    return f"{v:.2f}"


def load_jsonl(path):
    events = []
    bad = 0
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for lineno, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError:
                bad += 1
                continue
            if not isinstance(obj, dict) or "event" not in obj:
                bad += 1
                continue
            obj["_line"] = lineno
            events.append(obj)
    return events, bad


def d(event, key, default=None):
    detail = event.get("d") or {}
    return detail.get(key, default)


def num(event, key):
    value = d(event, key)
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return float(value)
    return None


# ---------------------------------------------------------------- 分析


def analyze_connection(conn, events):
    events = sorted(events, key=lambda e: (e.get("t_ns") or 0, e.get("seq") or 0))
    paints = [e for e in events if e.get("event") == "paint_end"]
    begins = [e for e in events if e.get("event") == "paint_begin"]
    takes = [e for e in events if e.get("event") == "swift_take"]
    empty_takes = [e for e in events if e.get("event") == "swift_take_empty"]
    submits = [e for e in events if e.get("event") == "metal_submit"]
    gpus = [e for e in events if e.get("event") == "metal_gpu_done"]
    presents = [e for e in events if e.get("event") == "metal_present"]
    skips = [e for e in events if e.get("event") == "swift_draw_skip"]
    merges = [e for e in events if e.get("event") == "swift_batch_merge"]
    drops = [e for e in events if e.get("event") == "diag_dropped"]
    staging_fails = [e for e in events if e.get("event") == "staging_fail"]
    gfx_events = [e for e in events if str(e.get("event", "")).startswith("gfx_")]

    paint_intervals = [num(e, "sincePrevMs") for e in paints]
    paint_intervals = [v for v in paint_intervals if v is not None and v >= 0]
    staging = [num(e, "stagingMs") for e in paints]
    waits = [num(e, "wait_ms") for e in takes]
    take_to_submit = [num(e, "take_to_submit_ms") for e in submits]
    gpu = [num(e, "gpu_ms") for e in gpus]
    present_delay = [num(e, "present_delay_ms") for e in presents]

    frames = defaultdict(lambda: {"take": None, "submit": None, "gpu": None, "present": None})
    for e in takes:
        f = d(e, "frame")
        if isinstance(f, int):
            frames[f]["take"] = e
    for e in submits:
        f = d(e, "frame")
        if isinstance(f, int):
            frames[f]["submit"] = e
    for e in gpus:
        f = d(e, "frame")
        if isinstance(f, int):
            frames[f]["gpu"] = e
    for e in presents:
        f = d(e, "frame")
        if isinstance(f, int):
            frames[f]["present"] = e

    missing = []
    for f, parts in sorted(frames.items()):
        if parts["take"] and not parts["submit"]:
            missing.append((f, "take 后无 submit"))
        elif parts["submit"] and not parts["gpu"]:
            missing.append((f, "submit 后无 GPU completion"))
        elif parts["gpu"] and not parts["present"]:
            missing.append((f, "GPU completion 后无 present（presentedTime=0 或未记录）"))

    # 每秒 Paint / Present 对照
    t0 = min((e.get("t_ns") or 0) for e in events)
    buckets = defaultdict(lambda: {"paint": 0, "present": 0, "take": 0})
    for e in paints:
        buckets[int(((e.get("t_ns") or t0) - t0) / 1e9)]["paint"] += 1
    for e in presents:
        buckets[int(((e.get("t_ns") or t0) - t0) / 1e9)]["present"] += 1
    for e in takes:
        buckets[int(((e.get("t_ns") or t0) - t0) / 1e9)]["take"] += 1

    skip_reasons = Counter(d(e, "reason", "unknown") for e in skips)

    # 异常时段：Paint 间隔明显偏离（> max(500ms, 4×P95)）
    p95 = percentile(sorted(paint_intervals), 95) if paint_intervals else None
    gap_threshold = max(500.0, (p95 or 0) * 4.0)
    gaps = []
    for e, interval in zip(paints, paint_intervals):
        if interval > gap_threshold:
            gaps.append((e.get("t_ns", 0), interval, d(e, "rects", 0), d(e, "area", 0)))

    def hint_list():
        hints = []
        total_paint = len(paints)
        total_present = len(presents)
        if total_paint > 0 and total_present > 0:
            ratio = total_paint / max(1, total_present)
            if ratio >= 1.8 and len(merges) >= total_present:
                hints.append(
                    f"Paint 次数是 Present 的 {ratio:.1f} 倍，且批次合并 {len(merges)} 次："
                    "多条局部更新被合并为一次呈现（不是丢帧）；若仍逐块，检查合并窗口是否覆盖服务端发块节奏。"
                )
            elif ratio >= 1.8:
                hints.append(
                    f"Paint 次数是 Present 的 {ratio:.1f} 倍：存在多条 EndPaint 落在同一呈现周期，"
                    "需结合 paint_end.rects/bbox 与 present 时间轴确认是否仍有逐块窗口。"
                )
        st = stat_block(staging)
        if st["p95"] is not None and st["p95"] > 5.0:
            hints.append(f"staging P95={st['p95']:.2f}ms（>5ms）：C 层脏区拷贝/锁竞争可能是瓶颈。")
        ts = stat_block(take_to_submit)
        if ts["p95"] is not None and ts["p95"] > 50.0:
            hints.append(
                f"take→submit P95={ts['p95']:.2f}ms（>50ms）：主线程调度或 GPU 背压；"
                f"检查 in_flight 跳过 {skip_reasons.get('in_flight', 0)} 次。"
            )
        gp = stat_block(gpu)
        if gp["p95"] is not None and gp["p95"] > 20.0:
            hints.append(f"GPU P95={gp['p95']:.2f}ms（>20ms）：GPU 负载/合成压力。")
        pd = stat_block(present_delay)
        if pd["p95"] is not None and pd["p95"] > 50.0:
            hints.append(
                f"present 延迟 P95={pd['p95']:.2f}ms（>50ms）：显示链路/窗口遮挡/合成器；"
                "结合 occluded 跳过次数判断。"
            )
        if skip_reasons.get("occluded", 0) > 0:
            hints.append(f"遮挡跳过 {skip_reasons['occluded']} 次：窗口隐藏/最小化时按设计降载。")
        if drops:
            dropped = sum(int(num(e, "count") or 0) for e in drops)
            hints.append(f"诊断环形缓冲溢出 {dropped} 条（diag_dropped）：时间线有缺口，延迟统计可能偏低。")
        if missing:
            hints.append(f"{len(missing)} 个 frame 事件链不完整（见缺失事件表）：不插值，按缺失处理。")
        if staging_fails:
            hints.append(f"staging 失败 {len(staging_fails)} 次：需检查暂存分配/尺寸变化。")
        if gfx_events:
            hints.append("检测到 gfx_* 事件：该连接启用了 GFX 探针，报告仅描述探针事实。")
        return hints

    return {
        "conn": conn,
        "events": len(events),
        "counts": {
            "paint_begin": len(begins),
            "paint_end": len(paints),
            "take": len(takes),
            "take_empty": len(empty_takes),
            "submit": len(submits),
            "gpu_done": len(gpus),
            "present": len(presents),
            "batch_merge": len(merges),
            "draw_skip": len(skips),
            "staging_fail": len(staging_fails),
            "gfx": len(gfx_events),
        },
        "stats": {
            "paint_interval_ms": stat_block(paint_intervals),
            "staging_ms": stat_block(staging),
            "take_wait_ms": stat_block(waits),
            "take_to_submit_ms": stat_block(take_to_submit),
            "gpu_ms": stat_block(gpu),
            "present_delay_ms": stat_block(present_delay),
        },
        "skip_reasons": dict(skip_reasons),
        "buckets": dict(sorted(buckets.items())),
        "gaps": gaps[:30],
        "missing": missing[:100],
        "hints": hint_list(),
        "t0": t0,
        "timeline": events[:8000],
        "names": {
            "paints": [e.get("t_ns", 0) for e in paints],
            "presents": [e.get("t_ns", 0) for e in presents],
            "skips": [(e.get("t_ns", 0), d(e, "reason", "?")) for e in skips],
            "frames": [
                {
                    "frame": f,
                    "take": p["take"].get("t_ns") if p["take"] else None,
                    "submit": p["submit"].get("t_ns") if p["submit"] else None,
                    "gpu": p["gpu"].get("t_ns") if p["gpu"] else None,
                    "present": p["present"].get("t_ns") if p["present"] else None,
                }
                for f, p in sorted(frames.items())
            ],
        },
    }


# ---------------------------------------------------------------- 图表


def svg_timeline(result, width=1600):
    events = result["timeline"]
    names = result["names"]
    if not events:
        return "<p>无事件</p>"
    t0 = result["t0"]
    t_last = max((e.get("t_ns") or t0) for e in events) - t0
    span = max(1, t_last) / 1e9  # seconds
    left, right = 70, 20
    plot_w = width - left - right
    height = 260
    rows = {"paint": 40, "present": 80, "frame": 130, "skip": 205}

    def x(ns):
        return left + (ns - t0) / 1e9 / span * plot_w

    def ticks_for(ts, y, color, h=8):
        out = []
        for ns in ts[:4000]:
            out.append(f'<line x1="{x(ns):.1f}" y1="{y}" x2="{x(ns):.1f}" y2="{y+h}" stroke="{color}" stroke-width="1.2"/>')
        return "".join(out)

    parts = [
        f'<svg viewBox="0 0 {width} {height}" width="100%" role="img" aria-label="RDP 时间轴">',
        f'<rect x="0" y="0" width="{width}" height="{height}" fill="#0f141b"/>',
        f'<text x="{left}" y="18" fill="#9fb0c3" font-size="12">相对时间 0 → {span:.2f}s（{result["conn"]}）</text>',
    ]
    for label, y in (("Paint EndPaint 次数", rows["paint"]), ("Present", rows["present"]),
                     ("Frame 链路", rows["frame"]), ("Draw Skip", rows["skip"])):
        parts.append(f'<text x="10" y="{y+7}" fill="#9fb0c3" font-size="11">{label}</text>')
    # 秒刻度
    step = max(1, int(span / 8) or 1)
    for sec in range(0, int(span) + 1, step):
        px = left + sec / span * plot_w
        parts.append(f'<line x1="{px:.1f}" y1="28" x2="{px:.1f}" y2="{height-12}" stroke="#233042" stroke-width="1"/>')
        parts.append(f'<text x="{px:.1f}" y="{height-2}" fill="#6f8095" font-size="10">{sec}s</text>')
    parts.append(ticks_for(names["paints"], rows["paint"], "#f0a24a", 10))
    parts.append(ticks_for(names["presents"], rows["present"], "#4ad0a1", 10))
    # frame 链路：take→submit→gpu→present
    for fr in names["frames"][:300]:
        y = rows["frame"] + (fr["frame"] % 7) * 5
        for a, b, color in (("take", "submit", "#4a9df0"), ("submit", "gpu", "#9b7bf0"),
                            ("gpu", "present", "#4ad0a1")):
            if fr[a] and fr[b] and fr[b] >= fr[a]:
                parts.append(f'<line x1="{x(fr[a]):.1f}" y1="{y}" x2="{x(fr[b]):.1f}" y2="{y}" '
                             f'stroke="{color}" stroke-width="2"/>')
        if fr["take"]:
            parts.append(f'<circle cx="{x(fr["take"]):.1f}" cy="{y}" r="2" fill="#4a9df0"/>')
    for ns, reason in names["skips"][:2000]:
        color = "#e05c5c" if reason in ("in_flight", "drawable_nil") else "#8a94a6"
        parts.append(f'<rect x="{x(ns)-1.5:.1f}" y="{rows["skip"]}" width="3" height="9" fill="{color}"/>')
    parts.append("</svg>")
    return "".join(parts)


# ---------------------------------------------------------------- HTML


def render_table(stats):
    rows = [
        ("Paint 间隔", stats["paint_interval_ms"]),
        ("Staging 耗时", stats["staging_ms"]),
        ("通知→取帧等待", stats["take_wait_ms"]),
        ("取帧→submit", stats["take_to_submit_ms"]),
        ("GPU 耗时", stats["gpu_ms"]),
        ("present 延迟", stats["present_delay_ms"]),
    ]
    out = ["<table><thead><tr><th>阶段</th><th>样本</th><th>P50</th><th>P95</th><th>P99</th><th>Max</th></tr></thead><tbody>"]
    for name, st in rows:
        out.append(f"<tr><td>{html.escape(name)}</td><td>{st['count']}</td>"
                   f"<td>{fmt_ms(st['p50'])}</td><td>{fmt_ms(st['p95'])}</td>"
                   f"<td>{fmt_ms(st['p99'])}</td><td>{fmt_ms(st['max'])}</td></tr>")
    out.append("</tbody></table>")
    return "".join(out)


def render_report(results, input_path, simulated=False, bad_lines=0):
    banner = ""
    if simulated:
        banner = ('<div class="banner">⚠ 模拟数据（SIMULATED）：本报告由脚本生成的示例事件流，'
                  '仅用于演示统计与时间轴格式，<b>不可作为真机结论</b>。</div>')
    sections = []
    for r in results:
        c = r["counts"]
        buckets_rows = "".join(
            f"<tr><td>{sec}s</td><td>{v['paint']}</td><td>{v['present']}</td><td>{v['take']}</td></tr>"
            for sec, v in list(r["buckets"].items())[:60]
        )
        hints = "".join(f"<li>{html.escape(h)}</li>" for h in r["hints"]) or "<li>无自动根因提示（证据不足）</li>"
        missing = "".join(f"<li>frame {f}: {html.escape(reason)}</li>" for f, reason in r["missing"]) \
            or "<li>无（事件链完整或没有 frame 关联）</li>"
        gaps = "".join(
            f"<li>t={ns / 1e9:.3f}s 间隔 {ms:.1f}ms rects={rects} area={area}</li>"
            for ns, ms, rects, area in r["gaps"]
        ) or "<li>无超过阈值的空档</li>"
        skip = "、".join(f"{k}: {v}" for k, v in r["skip_reasons"].items()) or "无"
        sections.append(f"""
        <section>
          <h2>连接 {html.escape(r['conn'])}</h2>
          <p class="muted">事件 {r['events']} 条 · Paint {c['paint_end']} · Present {c['present']} ·
             Take {c['take']} · Submit {c['submit']} · Merge {c['batch_merge']} ·
             Skip {c['draw_skip']} · StagingFail {c['staging_fail']} · GFX 事件 {c['gfx']}</p>
          {svg_timeline(r)}
          <h3>阶段延迟</h3>
          {render_table(r['stats'])}
          <h3>Paint / Present 对照（每秒）</h3>
          <table><thead><tr><th>秒</th><th>Paint</th><th>Present</th><th>Take</th></tr></thead>
          <tbody>{buckets_rows}</tbody></table>
          <h3>跳过原因</h3><p>{html.escape(skip)}</p>
          <h3>可能根因与证据</h3><ul>{hints}</ul>
          <h3>异常空档（Paint 间隔）</h3><ul>{gaps}</ul>
          <h3>缺失事件（未插值）</h3><ul>{missing}</ul>
        </section>""")
    return f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>RDP 帧时间线报告</title>
<style>
 body{{margin:0;background:#0b0f14;color:#dce5ef;font:14px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif}}
 main{{max-width:1120px;margin:0 auto;padding:28px 20px 60px}}
 h1{{font-size:22px;margin:0 0 6px}} h2{{font-size:17px;margin:28px 0 8px;color:#f2c47f}}
 h3{{font-size:13px;margin:18px 0 6px;color:#9fb0c3;text-transform:uppercase;letter-spacing:.04em}}
 .muted{{color:#8a94a6}} .banner{{background:#4a1f1f;border:1px solid #b34545;color:#ffd7d7;
 padding:12px 14px;border-radius:8px;margin:14px 0;font-size:14px}}
 table{{width:100%;border-collapse:collapse;margin:6px 0 10px;font-variant-numeric:tabular-nums}}
 th,td{{text-align:left;padding:5px 8px;border-bottom:1px solid #1d2836;font-size:13px}}
 th{{color:#8a94a6;font-weight:500}} ul{{margin:4px 0 10px 20px;padding:0}} li{{margin:3px 0}}
 code{{color:#9ed0ff}}
</style></head><body><main>
<h1>RDP 帧生命周期时间线</h1>
<p class="muted">输入：<code>{html.escape(os.path.basename(input_path))}</code> · 解析失败行 {bad_lines} ·
 统计口径：单调时钟、nearest-rank、不插值；缺失事件单列。</p>
{banner}
{''.join(sections)}
<p class="muted">说明：Paint 次数 ≠ 显示帧数；submit ≠ present；merge ≠ drop。N/A 表示日志中测不到。</p>
</main></body></html>"""


# ---------------------------------------------------------------- 示例数据


def make_simulated(path, seed=7):
    random.seed(seed)
    now = 1_000_000_000_000
    events = []
    seq = 0

    def emit(t_ns, src, event, detail):
        nonlocal seq
        seq += 1
        events.append({"conn": "sim-0001", "seq": seq, "t_ns": t_ns,
                       "src": src, "event": event, "d": detail})

    emit(now, "c", "conn_open", {"source": "termflow"})
    emit(now + 1_000_000, "c", "conn_start", {"w": 2560, "h": 1440, "scale": 200, "gfx_probe": 0})
    t = now + 50_000_000
    frame = 0
    # 模拟 3 次窗口重绘突发 + 一段持续动画
    bursts = [(12, 12), (9, 18), (14, 10), (30, 30)]
    for burst_i, (count, cadence_ms) in enumerate(bursts):
        for i in range(count):
            frame += 1
            dt = random.uniform(0.7, 1.3) * cadence_ms * 1_000_000
            t += int(dt)
            area = random.randint(40_000, 1_800_000)
            rects = random.randint(1, 9)
            emit(t, "c", "paint_begin", {"cycle": burst_i + 1, "begin": frame,
                                         "sinceCycleMs": random.uniform(0.2, 2.0)})
            emit(t + 200_000, "c", "paint_end", {
                "rects": rects, "area": area, "desktop": "2560x1440",
                "bbox": [0, 0, 1800, 900], "sincePrevMs": cadence_ms + random.uniform(-3, 3),
                "stagingMs": random.uniform(0.4, 3.2), "notified": 1, "coalesced": 0,
            })
            emit(t + 400_000, "swift", "swift_notify", {"stage": 4})
            emit(t + 500_000, "swift", "swift_take_begin", {"frame": frame})
            emit(t + 1_100_000, "swift", "swift_take", {
                "frame": frame, "rects": rects, "area": area,
                "wait_ms": random.uniform(0.3, 2.4), "desktop": "2560x1440",
            })
            emit(t + 1_300_000, "swift", "swift_draw_request",
                 {"frame": frame, "target_delay_ms": random.uniform(0, 8), "pending": 1})
            emit(t + 1_900_000, "swift", "metal_drawable", {"frame": frame, "w": 2880, "h": 1800})
            emit(t + 2_000_000, "swift", "metal_submit", {
                "frame": frame, "rects": rects, "area": area,
                "take_to_submit_ms": random.uniform(0.8, 6.0), "in_flight": 1,
            })
            emit(t + 4_000_000, "swift", "metal_gpu_done", {
                "frame": frame, "observed_ns": t + 4_000_000,
                "gpu_ms": random.uniform(1.0, 7.5), "status": "completed",
            })
            # 每个突发最后一帧故意缺失 present（演示缺失事件，不插值）
            if i == count - 1 and burst_i == 1:
                continue
            emit(t + 9_000_000, "swift", "metal_present", {
                "frame": frame,
                "present_delay_ms": random.uniform(2.0, 18.0),
                "presented_ns": t + 9_000_000,
            })
        # 突发间静默
        t += 220_000_000
    # 一次 GPU 在途跳过与一次遮挡
    emit(t + 1_000_000, "swift", "swift_draw_skip", {"reason": "in_flight", "in_flight": 2})
    emit(t + 2_000_000, "swift", "swift_draw_skip", {"reason": "occluded"})
    # 一条高 present 延迟（异常）
    emit(t + 3_000_000, "swift", "metal_present", {
        "frame": frame, "present_delay_ms": 132.5, "presented_ns": t + 3_000_000,
    })
    # 一次合并
    emit(t + 4_000_000, "swift", "swift_batch_merge", {"frame": frame, "pending": 1})
    emit(t + 5_000_000, "c", "conn_close", {})
    with open(path, "w", encoding="utf-8") as f:
        for e in events:
            f.write(json.dumps(e, ensure_ascii=False, separators=(",", ":")) + "\n")
    return len(events)


# ---------------------------------------------------------------- 入口


def main():
    ap = argparse.ArgumentParser(description="RDP 帧时间线分析器")
    ap.add_argument("input", nargs="?", help="JSONL 输入")
    ap.add_argument("--out", default=None, help="HTML 输出（默认 <input>.html）")
    ap.add_argument("--simulated", action="store_true", help="标记为模拟数据（示例报告必须开启）")
    ap.add_argument("--self-test", action="store_true", help="生成模拟输入并自检")
    args = ap.parse_args()

    if args.self_test:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "sim.jsonl")
            n = make_simulated(path)
            events, bad = load_jsonl(path)
            groups = defaultdict(list)
            for e in events:
                groups[e.get("conn", "?")].append(e)
            results = [analyze_connection(c, evs) for c, evs in groups.items()]
            assert n == len(events) and bad == 0
            assert results[0]["counts"]["paint_end"] > 10
            assert results[0]["stats"]["take_to_submit_ms"]["p95"] is not None
            assert results[0]["missing"], "示例应包含缺失 present"
            print(f"SELFTEST_OK events={len(events)} missing={len(results[0]['missing'])}")
        return 0

    if not args.input:
        ap.error("需要输入 JSONL 或 --self-test")

    events, bad = load_jsonl(args.input)
    if not events:
        print("没有可解析事件", file=sys.stderr)
        return 2
    groups = defaultdict(list)
    for e in events:
        groups[e.get("conn", "unknown")].append(e)
    results = [analyze_connection(c, evs) for c, evs in groups.items()]
    report = render_report(results, args.input, simulated=args.simulated, bad_lines=bad)
    out = args.out or (args.input + ".html")
    with open(out, "w", encoding="utf-8") as f:
        f.write(report)
    print(f"report={out} conns={len(results)} events={len(events)} bad={bad}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
