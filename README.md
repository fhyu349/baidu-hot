# 百度热搜主榜 · 采集

目标：每 10 分钟抓一次百度热搜主榜，把「上过的词」记成**一词一行**的档案。
**不存快照**：每次采样直接更新档案行，数据量只随历史新词增长，不随采样次数膨胀。

## 架构

| 层 | 角色 |
| --- | --- |
| **Supabase pg_cron + pg_net**（主） | `supabase/01_baidu_cron.sql`，每 10 分钟抓一次，原地折叠进 `baidu_hot_words` |
| **GitHub Actions**（兜底） | 每 10 分钟一轮，调用同一个 `baidu_fold()`；10 分钟桶主键保证不重复累加 |
| **本机 61129 数据集中心** | 按 `updated_at` 增量拉取 `baidu_hot_words`，镜像到 `ds_baidu_hot_words` |

## 数据源

```
GET https://top.baidu.com/api/board?platform=pc&tab=realtime
```

- 免 key、免 cookie，普通浏览器 UA + Referer 即可
- 返回 **排名 50 条**（`data.cards[].content`，`index` 0–49）
  + **置顶 1 条**（`topContent`）
- 必须用 `platform=pc`；`platform=wise` 没有热度字段
- 网页 `top.baidu.com/board?tab=realtime` 只是把同一份 JSON 嵌在
  `<!--s-data:...-->` 里，仅作接口失效时的兜底

## 档案字段（15 个）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `word` | TEXT | 热搜词（主键） |
| `description` | TEXT | 简介（截 300 字） |
| `url` | TEXT | 搜索链接 |
| `first_seen` / `last_seen` | TIMESTAMPTZ | 首次 / 最近上榜 |
| `first_rank` / `last_rank` | INTEGER | 首次 / 最近名次（置顶记 0） |
| `best_rank` / `worst_rank` | INTEGER | 历史最高 / 最低名次（只统计 1–50） |
| `peak_heat` | BIGINT | 热度峰值（含置顶样本） |
| `appearances` | INTEGER | 被采样次数 |
| `run_count` | INTEGER | 上榜段数（回榜 +1） |
| `active` | INTEGER | 当前是否在榜 |
| `is_top` | INTEGER | 最新是否置顶 |
| `updated_at` | TIMESTAMPTZ | 更新时间（本机增量游标） |

时间统一存 **UTC**，与微博 / Steam / OpenRouter 三条线一致。

## 折叠口径

- 每包 50 条排名 + 1 条置顶；置顶行 `rank=0`、`is_top=1`
- 同词既置顶又在榜 → 合并一行，`is_top=1`，名次取榜内名次
- `best_rank` / `worst_rank` 只统计 `rank>0` 的样本
- `peak_heat` 取所有出现样本（含置顶）的 `hotScore` 最大值
- `appearances` 每被采到一次 +1
- `run_count` 只在「上次 `active=0`、本次出现」时 +1
- 本包没出现的 `active=1` 词 → `active=0`
- 少于 40 条视为残包，整包不折，避免把半个榜当成集体掉榜

## Supabase 部署

在 Dashboard → SQL Editor 整段执行：

```
supabase/01_baidu_cron.sql
```

它会建：

- `baidu_hot_words`（一词一行档案，唯一数据表）
- `baidu_sample_log`（10 分钟桶台账，30 天）
- `baidu_fetch_log`（pg_net 请求台账，3 天）
- `baidu_fold()` / `baidu_fetch()` / `baidu_ingest()` / `baidu_cleanup()`
- 三个 cron：抓取 `*/10`、入库 `1-59/10`、清理每天 00:15

手动验证：

```sql
select public.baidu_fetch();
-- 等 10 秒
select id, status_code, left(content, 200)
from net._http_response order by id desc limit 1;

select public.baidu_ingest();
select count(*) as words, sum(is_top) as tops from public.baidu_hot_words;
select * from public.baidu_sample_log order by sample_key desc limit 3;
```

`status_code=200` 且内容是 `{"success":true,...}` 才算通。如果是 HTML/403/空，
说明 Supabase 出网被百度挡了，改用 GitHub 兜底或国内 VPS。

> 同一 10 分钟桶只折一次。手动重复测同一格时 `baidu_fold` 会返回 0，
> 这是双跑去重，不是失败；等下一格，或删掉 `baidu_sample_log` 里对应
> `sample_key` 再试。

## GitHub Actions 兜底

`.github/workflows/hourly.yml` 每 10 分钟跑一次，仓库 Secrets 需要：

- `SUPABASE_URL`
- `SUPABASE_SERVICE_KEY`

脚本只做两件事：抓接口 → 调 `POST /rest/v1/rpc/baidu_fold`。
和 pg_cron 抢同一个 10 分钟桶，后到的返回 0，不会重复计数。

## 本地接续

数据集 slug `baidu-hot-words`，表 `ds_baidu_hot_words`，主键 `word`。

```bash
python "11月29日 采集程序/02_同步_GitHub接续.py" --slug baidu-hot-words --check
python "11月29日 采集程序/02_同步_GitHub接续.py" --slug baidu-hot-words
```

首次全量，之后按 `updated_at >= 游标` 增量拉取；本地不重算，只镜像云端档案。

## 数据量

| 项 | 量级 |
| --- | --- |
| 词条档案 | 约 500 B/词；10 万词约 50 MB，只随历史新词增长 |
| 采样台账 | 144 行/天 × 30 天 ≈ 4320 行，<1 MB |
| 原始响应 | **不落库** |

## 已知边界

- **没有原始快照**：不能回放/重算历史，只能看到累计档案；采样缺口只能靠
  `baidu_sample_log` 发现，不能补。
- 采样再密也只能看到采样时刻的榜；两格之间出现又消失的词，接口不会补。
- 历史不能回补；要做完整档案只能从现在起稳定采样。
