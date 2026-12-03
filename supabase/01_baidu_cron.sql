-- 百度热搜 · Supabase 常开采样 + 词条档案原地折叠
--
-- 目标：**不存快照**。每 10 分钟抓一次主榜（50 条排名 + 1 条置顶），
--      直接更新 baidu_hot_words —— 一个词永远只有一行。
--
-- 在 Supabase Dashboard → SQL Editor 整段执行一次。执行前确认：
--   1) Database → Extensions 里 pg_cron、pg_net 可用（没有就在界面里启用）；
--   2) 下面的表都会自动建。
--
-- 执行后先手动测一次：
--   select public.baidu_fetch();
--   -- 等 10 秒
--   select id, status_code, left(content, 200) as head
--   from net._http_response order by id desc limit 1;
--   select public.baidu_ingest();
--   select count(*) as words, sum(is_top) as tops from public.baidu_hot_words;
--
-- 如果 status_code=200 且 head 是 {"success":true,...}，说明 Supabase
-- 出网能访问百度；如果是 HTML/403/空，改用 GitHub workflow_dispatch
-- 或国内 VPS，别继续用 pg_net。

create extension if not exists pg_cron;
create extension if not exists pg_net;

-- ---------------------------------------------------------------- 档案表
-- 一词一行：没有快照表，采样只改这一行
create table if not exists public.baidu_hot_words (
  word         text primary key,
  description  text,
  url          text,
  first_seen   timestamptz,
  last_seen    timestamptz,
  first_rank   integer,
  last_rank    integer,
  best_rank    integer,
  worst_rank   integer,
  peak_heat    bigint,
  appearances  integer not null default 0,
  run_count    integer not null default 0,
  active       integer not null default 0,
  is_top       integer not null default 0,
  updated_at   timestamptz not null default now()
);
create index if not exists baidu_hot_words_updated_at
  on public.baidu_hot_words (updated_at);

-- 采样台账：10 分钟桶是主键，pg_cron 与 GitHub 双跑只折一次
create table if not exists public.baidu_sample_log (
  sample_key timestamptz primary key,
  sampled_at timestamptz not null,
  status     integer not null,
  n_items    integer not null default 0,
  note       text
);

-- pg_net 请求台账：异步抓取和入库分两个 cron 跑
create table if not exists public.baidu_fetch_log (
  id           bigint generated always as identity primary key,
  request_id   bigint not null,
  requested_at timestamptz not null default now(),
  processed    boolean not null default false
);
create index if not exists baidu_fetch_log_pending
  on public.baidu_fetch_log (processed, requested_at);

-- ---------------------------------------------------------------- 工具
create or replace function public.baidu_sample_key(p timestamptz)
returns timestamptz
language sql
immutable
as $$
  -- 固定按 UTC 切桶，不跟随数据库会话时区
  select (date_trunc('hour', p at time zone 'UTC')
          + (floor(extract(minute from p at time zone 'UTC') / 10)::int)
            * interval '10 minutes') at time zone 'UTC'
$$;

-- ---------------------------------------------------------------- 折叠
-- 输入：百度接口的原始 JSON；采样时刻（用于 10 分钟桶与档案时间）
-- 输出：本包写入/更新的词数；0 表示本桶已处理或整包被拒
create or replace function public.baidu_fold(
  p_content     jsonb,
  p_sample_time timestamptz
)
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_key   timestamptz := public.baidu_sample_key(p_sample_time);
  v_card  jsonb;
  v_n     integer := 0;
begin
  -- 10 分钟桶占位：抢到才折，双跑直接返回。
  -- 上轮是 422/500（残包或异常）时允许重试覆盖；已成功（200）的桶不再动。
  insert into public.baidu_sample_log as l (sample_key, sampled_at, status, n_items)
  values (v_key, p_sample_time, 200, 0)
  on conflict (sample_key) do update
    set sampled_at = excluded.sampled_at,
        status     = 200,
        n_items    = 0,
        note       = null
    where l.status in (422, 500);
  if not found then
    return 0;
  end if;

  if p_content->>'success' is distinct from 'true' then
    update public.baidu_sample_log
       set status = 422, note = 'success != true'
     where sample_key = v_key;
    return 0;
  end if;

  select c into v_card
  from jsonb_array_elements(coalesce(p_content->'data'->'cards', '[]'::jsonb)) c
  where c->>'component' = 'rankList'
  limit 1;

  if v_card is null then
    update public.baidu_sample_log
       set status = 422, note = 'no rankList card'
     where sample_key = v_key;
    return 0;
  end if;

  -- 临时表：把排名条目和置顶条目合成一张榜，同词只留一行
  create temp table if not exists _baidu_board (
    word        text primary key,
    description text,
    url         text,
    heat_raw    bigint,
    is_top      integer,
    rank        integer
  ) on commit drop;
  truncate _baidu_board;

  insert into _baidu_board(word, description, url, heat_raw, is_top, rank)
  select
    x.word,
    (array_agg(x.description order by (x.rank = 0), x.rank))[1],
    (array_agg(x.url         order by (x.rank = 0), x.rank))[1],
    max(x.heat_raw),
    max(x.is_top),
    min(x.rank) filter (where x.rank > 0)
  from (
    select
      btrim(coalesce(it->>'word', ''))                    as word,
      left(coalesce(it->>'desc', ''), 300)                as description,
      coalesce(it->>'url', it->>'rawUrl', '')             as url,
      coalesce(nullif(it->>'hotScore', '')::bigint, 0)    as heat_raw,
      0                                                   as is_top,
      coalesce(nullif(it->>'index', '')::int, 0) + 1      as rank
    from jsonb_array_elements(coalesce(v_card->'content', '[]'::jsonb)) it
    union all
    select
      btrim(coalesce(it->>'word', '')),
      left(coalesce(it->>'desc', ''), 300),
      coalesce(it->>'url', it->>'rawUrl', ''),
      coalesce(nullif(it->>'hotScore', '')::bigint, 0),
      1,
      0
    from jsonb_array_elements(coalesce(v_card->'topContent', '[]'::jsonb)) it
  ) x
  where x.word <> ''
  group by x.word;

  select count(*) into v_n from _baidu_board;

  -- 残包保护：正常是 51 条；少于 40 条整包不折，避免“集体掉榜”误判
  if v_n < 40 then
    update public.baidu_sample_log
       set status = 422, n_items = v_n,
           note = '榜单不足 40 条，整包不折'
     where sample_key = v_key;
    return 0;
  end if;

  -- 原地累加：一词一行，回榜只把 run_count +1
  insert into public.baidu_hot_words as w (
    word, description, url, first_seen, last_seen,
    first_rank, last_rank, best_rank, worst_rank,
    peak_heat, appearances, run_count, active, is_top, updated_at
  )
  select
    b.word, b.description, b.url,
    p_sample_time, p_sample_time,
    coalesce(b.rank, 0), coalesce(b.rank, 0),
    coalesce(b.rank, 0), coalesce(b.rank, 0),
    coalesce(b.heat_raw, 0), 1, 1, 1, b.is_top, p_sample_time
  from _baidu_board b
  on conflict (word) do update set
    description = excluded.description,
    url         = excluded.url,
    last_seen   = greatest(w.last_seen, excluded.last_seen),
    last_rank   = excluded.last_rank,
    best_rank   = case
      when excluded.last_rank > 0 then
        case when w.best_rank is null or w.best_rank = 0 then excluded.last_rank
             else least(w.best_rank, excluded.last_rank) end
      else w.best_rank end,
    worst_rank  = case
      when excluded.last_rank > 0 then
        case when w.worst_rank is null or w.worst_rank = 0 then excluded.last_rank
             else greatest(w.worst_rank, excluded.last_rank) end
      else w.worst_rank end,
    peak_heat   = greatest(coalesce(w.peak_heat, 0), excluded.peak_heat),
    appearances = w.appearances + 1,
    run_count   = w.run_count + case when w.active = 0 then 1 else 0 end,
    active      = 1,
    is_top      = excluded.is_top,
    updated_at  = greatest(w.updated_at, excluded.updated_at);

  -- 本包没出现的活跃词：收尾。新插入和本包出现的词不在这个集合里
  update public.baidu_hot_words w
     set active = 0,
         updated_at = greatest(w.updated_at, p_sample_time)
   where w.active = 1
     and not exists (select 1 from _baidu_board b where b.word = w.word);

  update public.baidu_sample_log
     set n_items = v_n
   where sample_key = v_key;

  return v_n;
end $$;

-- ---------------------------------------------------------------- 抓取
create or replace function public.baidu_fetch()
returns bigint
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  rid bigint;
begin
  select net.http_get(
    url := 'https://top.baidu.com/api/board?platform=pc&tab=realtime',
    headers := jsonb_build_object(
      'User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36',
      'Referer', 'https://top.baidu.com/board?tab=realtime',
      'Accept', 'application/json, text/plain, */*',
      'Accept-Language', 'zh-CN,zh;q=0.9'
    ),
    timeout_milliseconds := 20000
  ) into rid;

  insert into public.baidu_fetch_log(request_id) values (rid);
  return rid;
end $$;

-- ---------------------------------------------------------------- 入库
-- 把 45 秒前发出、已经回来的响应交给 baidu_fold；失败样本记 500
create or replace function public.baidu_ingest()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  rec record;
  n   integer := 0;
begin
  for rec in
    select l.id, l.requested_at, r.content
    from public.baidu_fetch_log l
    join net._http_response r on r.id = l.request_id
    where not l.processed
      and l.requested_at < now() - interval '45 seconds'
      and r.status_code = 200
      and r.content is not null
      and length(r.content) > 100
      and left(ltrim(r.content), 1) = '{'
    order by l.id
    limit 5
  loop
    begin
      perform public.baidu_fold(rec.content::jsonb, rec.requested_at);
      n := n + 1;
    exception when others then
      insert into public.baidu_sample_log as l (sample_key, sampled_at, status, n_items, note)
      values (public.baidu_sample_key(rec.requested_at), rec.requested_at,
              500, 0, left(sqlerrm, 500))
      on conflict (sample_key) do update
        set status = 500, note = left(excluded.note, 500)
        where l.status <> 200;  -- 别覆盖别的写入端已成功的桶
    end;
    update public.baidu_fetch_log set processed = true where id = rec.id;
  end loop;

  -- 失败/超时的请求别无限堆积
  update public.baidu_fetch_log
     set processed = true
   where not processed and requested_at < now() - interval '10 minutes';

  return n;
end $$;

-- ---------------------------------------------------------------- 清理
create or replace function public.baidu_cleanup()
returns void
language sql
security definer
set search_path = public, pg_temp
as $$
  delete from public.baidu_sample_log where sampled_at < now() - interval '30 days';
  delete from public.baidu_fetch_log  where requested_at < now() - interval '3 days';
$$;

-- ---------------------------------------------------------------- 定时
do $$
begin
  perform cron.unschedule(jobname)
  from cron.job
  where jobname in ('baidu-fetch', 'baidu-ingest', 'baidu-cleanup');
exception when others then
  null;
end $$;

select cron.schedule('baidu-fetch',   '*/10 * * * *',   $$select public.baidu_fetch();$$);
select cron.schedule('baidu-ingest',  '1-59/10 * * * *', $$select public.baidu_ingest();$$);
select cron.schedule('baidu-cleanup', '15 0 * * *',     $$select public.baidu_cleanup();$$);

-- ---------------------------------------------------------------- 权限
-- 函数默认对 PUBLIC 可执行；关掉，只留 service_role
revoke execute on function public.baidu_fold(jsonb, timestamptz) from public, anon, authenticated;
revoke execute on function public.baidu_fetch()                  from public, anon, authenticated;
revoke execute on function public.baidu_ingest()                 from public, anon, authenticated;
revoke execute on function public.baidu_cleanup()                from public, anon, authenticated;
revoke execute on function public.baidu_sample_key(timestamptz)  from public, anon, authenticated;

grant execute on function public.baidu_fold(jsonb, timestamptz) to service_role;
grant execute on function public.baidu_fetch()                  to service_role;
grant execute on function public.baidu_ingest()                 to service_role;
grant execute on function public.baidu_cleanup()                to service_role;
grant execute on function public.baidu_sample_key(timestamptz)  to service_role;

-- 本机用 anon 键只读档案
alter table public.baidu_hot_words enable row level security;
drop policy if exists "anon read baidu_hot_words" on public.baidu_hot_words;
create policy "anon read baidu_hot_words"
  on public.baidu_hot_words for select to anon using (true);
grant select on public.baidu_hot_words to anon;
grant select, insert, update, delete on public.baidu_hot_words to service_role;

alter table public.baidu_sample_log enable row level security;
alter table public.baidu_fetch_log  enable row level security;
grant select, insert, update, delete on public.baidu_sample_log to service_role;
grant select, insert, update, delete on public.baidu_fetch_log  to service_role;

-- 查看任务与最近采样
-- select jobid, jobname, schedule, active from cron.job order by jobid;
-- select * from public.baidu_sample_log order by sample_key desc limit 5;
-- select word, last_rank, best_rank, worst_rank, peak_heat, appearances, run_count, active, is_top
--   from public.baidu_hot_words order by last_rank nulls last limit 10;
