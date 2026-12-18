-- 五笔双键：过滤未达到所属四码块长度的短码残留候选。
--
-- 原理：
--   script_translator 会把“编码比当前块更短”的词条也匹配出来，
--   这类候选只覆盖所属码块的前面一部分：cand._end - cand._start < 该块码数。
--   五笔每组最多 4 码，因此按去空格/撇号后的编码每 4 码分成一块，
--   候选落在第几块，就只和那一块的码长比较。
--
-- 注意：
--   1. 只读取 Candidate 通用字段 _start/_end/type，不读取 comment/entry，
--      因为 comment 会被 86wubi_spelling 改写，entry 在部分候选类型上不可用。
--   2. 文件本身即可被 `lua_filter@*short_code_filter` 直接加载，不依赖 rime.lua。

local MODULE = "short_code_filter"

local MAX_CODE = 4

local DELIM = {
  [" "] = true,
  ["'"] = true,
}

local function trace(msg)
  pcall(function()
    if log and log.info then
      log.info("[" .. MODULE .. "] " .. tostring(msg))
    end
  end)
end

local function get_span(cand)
  local ok, s, e = pcall(function()
    return cand._start, cand._end
  end)
  if ok and type(s) == "number" and type(e) == "number" then
    return s, e
  end

  ok, s, e = pcall(function()
    return cand.start, cand["end"]
  end)
  if ok and type(s) == "number" and type(e) == "number" then
    return s, e
  end

  ok, s, e = pcall(function()
    return cand.start, cand._end
  end)
  if ok and type(s) == "number" and type(e) == "number" then
    return s, e
  end

  return nil, nil
end

-- 候选起始位置之前包含多少个有效编码（不含空格/撇号）。
local function code_position_before(raw, s)
  local pos = math.max(s, 0)
  local count = 0
  for i = 1, pos do
    local ch = raw:sub(i, i)
    if not DELIM[ch] then
      count = count + 1
    end
  end
  return count
end

-- 按 4 码一块计算候选所在块应有的码长。
local function group_length(raw, total_len, s)
  if total_len <= MAX_CODE then
    return total_len
  end

  local code_pos = code_position_before(raw, s or 0)
  local block = math.floor(code_pos / MAX_CODE)
  local block_start = block * MAX_CODE
  local remaining = total_len - block_start

  if remaining <= 0 then
    return MAX_CODE
  end
  return math.min(MAX_CODE, remaining)
end

local function get_type(cand)
  local ok, t = pcall(function()
    return cand.type
  end)
  if ok and type(t) == "string" then
    return t
  end
  return ""
end

-- 这些候选不是五笔主翻译器产生的，不按码长过滤。
local SKIP_TYPES = {
  punct = true,
  reverse = true,
  reverse_lookup = true,
  user_phrase = true,
  history = true,
  date = true,
  number = true,
  clear_db = true,
}

local function short_code_filter(input, env)
  local raw = ""
  local context = env and env.engine and env.engine.context
  if context and context.input then
    raw = context.input
  end

  local total_code = raw:gsub("[%s']", "")
  local input_len = #total_code

  -- 没有输入、或 z 开头的拼音反查：不过滤。
  if input_len == 0 or total_code:sub(1, 1) == "z" then
    trace(string.format("skip input=%s len=%d", raw, input_len))
    for cand in input:iter() do
      yield(cand)
    end
    return
  end

  local kept, dropped = 0, 0

  for cand in input:iter() do
    local t = get_type(cand)
    if SKIP_TYPES[t] then
      kept = kept + 1
      yield(cand)
    else
      local s, e = get_span(cand)
      if s == nil then
        -- 拿不到区间时保留，避免误删。
        kept = kept + 1
        yield(cand)
      else
        local ref_len = group_length(raw, input_len, s)
        if (e - s) >= ref_len then
          kept = kept + 1
          yield(cand)
        else
          dropped = dropped + 1
          trace(string.format("drop input=%s text=%s type=%s span=[%d,%d) ref=%d",
                              raw, cand.text or "", t, s, e, ref_len))
        end
      end
    end
  end

  trace(string.format("input=%s len=%d kept=%d dropped=%d", raw, input_len, kept, dropped))
end

trace("module loaded")

return short_code_filter
