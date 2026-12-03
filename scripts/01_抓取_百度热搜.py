#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""抓取百度热搜主榜，调用 Supabase RPC 原地折叠成词条档案。

数据源：https://top.baidu.com/api/board?platform=pc&tab=realtime
一次响应 = 排名 50 条 + 置顶 1 条。**不存快照**：把原始响应直接交给
baidu_fold()，云端按词原地累加（一词一行），同一 10 分钟桶只折一次。

环境变量：
    SUPABASE_URL / SUPABASE_SERVICE_KEY

用法：
    python scripts/01_抓取_百度热搜.py
    python scripts/01_抓取_百度热搜.py --dry-run
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.request
from datetime import datetime, timezone

for _s in (sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8")
    except Exception:  # noqa: BLE001
        pass

API = "https://top.baidu.com/api/board?platform=pc&tab=realtime"
HEADERS = {
    "User-Agent": ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
                   "AppleWebKit/537.36 (KHTML, like Gecko) "
                   "Chrome/126.0.0.0 Safari/537.36"),
    "Referer": "https://top.baidu.com/board?tab=realtime",
    "Accept": "application/json, text/plain, */*",
    "Accept-Language": "zh-CN,zh;q=0.9",
}
MIN_RANKED = 40          # 少于 40 条视为残包，整包不写

SB_URL = os.environ.get("SUPABASE_URL", "").rstrip("/")
SB_KEY = os.environ.get("SUPABASE_SERVICE_KEY", "")


def fetch(retries: int = 4, timeout: int = 25) -> dict:
    last = None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(API, headers=HEADERS)
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            parse(payload)  # 先校验，避免把异常响应当成有效包
            return payload
        except Exception as exc:  # noqa: BLE001
            last = exc
            wait = 3 * (attempt + 1)
            print(f"  ! 第 {attempt + 1} 次失败：{exc}，{wait}s 后重试", file=sys.stderr)
            time.sleep(wait)
    raise SystemExit(f"抓取失败：{last}")


def parse(payload: dict) -> list[dict]:
    """把响应折成便于预览的条目；真正入库由云端 baidu_fold() 做。"""
    if payload.get("success") is not True:
        raise RuntimeError(f"接口返回 success != true：{str(payload)[:120]}")
    cards = (payload.get("data") or {}).get("cards") or []
    card = next((c for c in cards
                 if isinstance(c, dict) and c.get("component") == "rankList"), None)
    if not card:
        raise RuntimeError("接口没有 rankList 卡片")

    ranked = card.get("content") or []
    top = card.get("topContent") or []
    if len(ranked) < MIN_RANKED:
        raise RuntimeError(f"主榜只有 {len(ranked)} 条，低于 {MIN_RANKED} 条，拒绝写入")

    rows: list[dict] = []
    for it in ranked:
        if not isinstance(it, dict):
            continue
        word = (it.get("word") or "").strip()
        if not word:
            continue
        rows.append({"word": word, "rank": int(it.get("index") or 0) + 1,
                     "is_top": 0, "heat": int(it.get("hotScore") or 0)})
    for it in top:
        if not isinstance(it, dict):
            continue
        word = (it.get("word") or "").strip()
        if not word:
            continue
        rows.append({"word": word, "rank": 0, "is_top": 1,
                     "heat": int(it.get("hotScore") or 0)})
    return merge_rows(rows)


def merge_rows(rows: list[dict]) -> list[dict]:
    """同词合并：名次取榜内名次，is_top 取或，热度取大。"""
    merged: dict[str, dict] = {}
    for r in rows:
        m = merged.get(r["word"])
        if m is None:
            merged[r["word"]] = dict(r)
        else:
            if r["rank"] > 0:
                m["rank"] = r["rank"]
            m["is_top"] = max(m["is_top"], r["is_top"])
            m["heat"] = max(m["heat"], r["heat"])
    return sorted(merged.values(), key=lambda x: (x["rank"] == 0, x["rank"]))


def rpc_fold(payload: dict, sample_time: str) -> int:
    url = f"{SB_URL}/rest/v1/rpc/baidu_fold"
    body = json.dumps({"p_content": payload, "p_sample_time": sample_time},
                      ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=body, method="POST", headers={
        "apikey": SB_KEY,
        "Authorization": f"Bearer {SB_KEY}",
        "Content-Type": "application/json",
        "Accept": "application/json",
    })
    with urllib.request.urlopen(req, timeout=60) as resp:
        text = resp.read().decode("utf-8").strip()
    data = json.loads(text) if text else 0
    if isinstance(data, dict):
        data = data.get("baidu_fold", 0)
    return int(data or 0)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    payload = fetch()
    rows = parse(payload)
    sample_time = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    ranked = [r for r in rows if r["rank"] > 0]
    tops = [r for r in rows if r["is_top"]]
    print(f"抓取 @ {sample_time}：排名 {len(ranked)} 条 + 置顶 {len(tops)} 条"
          f"（去重后 {len(rows)} 个词）")
    print("Top5：" + "，".join(f"{r['rank']}.{r['word']}" for r in ranked[:5]))
    if tops:
        print(f"置顶：{tops[0]['word']}")

    if args.dry_run:
        print("dry-run，不写库")
        return 0
    if not SB_URL or not SB_KEY:
        raise SystemExit("缺少 SUPABASE_URL / SUPABASE_SERVICE_KEY")

    folded = rpc_fold(payload, sample_time)
    if folded:
        print(f"baidu_fold：本包折叠 {folded} 个词条")
    else:
        print("baidu_fold：本 10 分钟桶已处理（双跑去重），未重复累加")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
