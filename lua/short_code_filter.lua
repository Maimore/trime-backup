-- 五笔双键：过滤未达到当前输入码长度的短码残留候选。
--
-- 原理：
--   script_translator 会把“编码比当前输入更短”的词条也匹配出来，
--   这类候选只覆盖输入串的前面一部分：cand._end - cand._start < 当前输入码数。
--   例如输入 2 码时，1 码残留候选的区间是 [0,1)，差值为 1 < 2，删除；
--   全码候选区间是 [0,2)，差值 2 >= 2，保留。
--
-- 注意：
--   1. 只读取 Candidate 通用字段 _start/_end/type，不读取 comment/entry，
--      因为 comment 会被 86wubi_spelling 改写，entry 在部分候选类型上不可用。
--   2. 文件本身即可被 `lua_filter@*short_code_filter` 直接加载，不依赖 rime.lua。

local MODULE = "short_code_filter"

local function trace(msg)
  -- librime-lua 的 log 对象；任何异常都吞掉，避免影响输入。
  pcall(function()
    if log and log.info then
      log.info("[" .. MODULE .. "] " .. tostring(msg))
    end
  end)
end

local function get_span(cand)
  -- 不同 librime-lua 版本暴露的字段名略有差异，逐个尝试。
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

  -- 去掉空格/分隔符，只数实际按键码。
  local code = raw:gsub("[%s']", "")
  local input_len = #code

  -- 没有输入、超过最大码长、或 z 开头的拼音反查：不过滤。
  if input_len == 0 or input_len > 4 or code:sub(1, 1) == "z" then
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
      elseif (e - s) >= input_len then
        kept = kept + 1
        yield(cand)
      else
        dropped = dropped + 1
      end
    end
  end

  trace(string.format("input=%s len=%d kept=%d dropped=%d", raw, input_len, kept, dropped))
end

trace("module loaded")

return short_code_filter