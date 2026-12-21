-- 五笔双键：短码残留过滤 + 撇号后分段候选补出。
--
-- 一、过滤：候选覆盖的输入区间如果不足它所属“撇号段 / 段内四码块”的码数，
--     说明这是更短编码的残留候选（例如只吃了前 1~2 码的单字），删掉。
--     - 撇号 `'` 是段边界；空格只是非编码字符，不切段。
--     - 段内每 4 码一块；段长不足 4 码时按该段实际码长比较。
--     - 三码全码字靠手动插 `'` 单独成段，因此按 3 码保留。
--
-- 二、补出后段候选：librime 的 script_translator 对整串输入只枚举
--     “从 0 开始的前缀候选 + 整句候选”，撇号后面那一段自己的候选（例如
--     ajj'ttgt 里 ttgt 对应的「千篇一律 / 生生不息 / 入睡 …」）不会出现。
--     这里在过滤器里用 Component.ScriptTranslator 生成一个与方案同配置的
--     翻译器实例，对撇号后的每个段单独查询一次，把命中当前段码长规则的
--     候选接在原有候选后面输出（同样过滤短码残留、按文本去重）。
--     没有撇号时不会触发，行为和原来完全一致。
--
-- 注意：
--   1. 只读取 Candidate 通用字段 _start/_end/type，不读 comment/entry。
--   2. 后段查询失败（接口不可用等）时只记日志，不影响原有候选。

local MODULE = "short_code_filter"

local MAX_CODE = 4

local APOSTROPHE = "'"
local SPACE = " "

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

-- 按撇号切段；记录每段在原始输入中的起止位置（Lua 1 基，闭区间）
-- 以及段内有效码数（忽略空格）。
local function split_segments(raw)
  local segments = {}
  local start = 1
  local len = 0

  local function flush(at)
    table.insert(segments, { start = start, stop = at - 1, len = len })
    start = at + 1
    len = 0
  end

  for i = 1, #raw do
    local ch = raw:sub(i, i)
    if ch == APOSTROPHE then
      flush(i)
    elseif ch ~= SPACE then
      len = len + 1
    end
  end
  table.insert(segments, { start = start, stop = #raw, len = len })

  return segments
end

-- 根据候选起始位置（0 基）找到它所在的撇号段。
local function locate_segment(segments, raw, s)
  local index = 1
  for i = 1, math.max(s, 0) do
    if raw:sub(i, i) == APOSTROPHE then
      index = index + 1
    end
  end
  return segments[math.min(math.max(index, 1), #segments)]
end

-- 候选起始位置在本段内之前包含多少个有效编码。
local function local_code_before(segment, raw, s)
  local count = 0
  local upper = math.max(s, 0)
  for i = segment.start, upper do
    local ch = raw:sub(i, i)
    if ch ~= SPACE and ch ~= APOSTROPHE then
      count = count + 1
    end
  end
  return math.min(count, segment.len)
end

-- 按“撇号段内每 4 码一块”计算候选所在块应有的码长。
local function block_length(segments, raw, s)
  local segment = locate_segment(segments, raw, s or 0)
  if segment.len <= MAX_CODE then
    return segment.len
  end

  local local_pos = local_code_before(segment, raw, s or 0)
  local block = math.floor(local_pos / MAX_CODE)
  local block_start = block * MAX_CODE
  local remaining = segment.len - block_start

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

-- 候选是否达到其所属块的应有码长。
local function candidate_allowed(segments, raw, cand)
  local t = get_type(cand)
  if SKIP_TYPES[t] then
    return true
  end
  local s, e = get_span(cand)
  if s == nil then
    -- 拿不到区间时保留，避免误删。
    return true
  end
  return (e - s) >= block_length(segments, raw, s)
end

-- 补出撇号后各段自己的候选：用同 schema 配置的 script_translator 对每段
-- 单独查询一次；只在输入里确实有撇号分段时才会执行。
local function emit_tail_candidates(env, raw, segments, seen, emit)
  local translator = env and env.tail_translator
  if not translator then
    return
  end
  for idx = #segments, 2, -1 do
    local seg = segments[idx]
    if seg.len > 0 and seg.stop >= seg.start then
      local sub = raw:sub(seg.start, seg.stop)
      local ok, translation = pcall(function()
        local s = Segment(seg.start - 1, seg.stop)
        s.tags = { abc = true, wubi_add_sym = true, wubi = true }
        return translator:query(sub, s)
      end)
      if ok and translation then
        local iter_ok, err = pcall(function()
          for cand in translation:iter() do
            local text = cand.text
            if text and not seen[text] and candidate_allowed(segments, raw, cand) then
              seen[text] = true
              emit(cand)
            end
          end
        end)
        if not iter_ok then
          trace("tail iter failed: " .. tostring(err))
        end
      elseif not ok then
        trace("tail query failed: " .. tostring(translation))
      end
    end
  end
end

local function init(env)
  if not (env and env.engine) then
    return
  end
  local ok, obj = pcall(function()
    if Component and Component.ScriptTranslator then
      -- name_space 用 "translator"，与 schema 的 translator: 块同配置。
      return Component.ScriptTranslator(env.engine, "translator", "script_translator")
    end
    return nil
  end)
  if ok and obj then
    env.tail_translator = obj
    trace("tail translator ready")
  else
    trace("tail translator unavailable: " .. tostring(ok and "nil" or obj))
  end
end

local function short_code_filter(input, env)
  local raw = ""
  local context = env and env.engine and env.engine.context
  if context and context.input then
    raw = context.input
  end

  local total_code = raw:gsub("[%s']", "")
  local input_len = #total_code
  local segments = split_segments(raw)

  -- 没有输入、或 z 开头的拼音反查：不过滤，也不补后段候选。
  if input_len == 0 or total_code:sub(1, 1) == "z" then
    trace(string.format("skip input=%s len=%d", raw, input_len))
    for cand in input:iter() do
      yield(cand)
    end
    return
  end

  local seen = {}
  local all, kept_list = {}, {}
  local dropped = 0

  for cand in input:iter() do
    all[#all + 1] = cand
    local t = get_type(cand)
    if SKIP_TYPES[t] or candidate_allowed(segments, raw, cand) then
      if cand.text then seen[cand.text] = true end
      kept_list[#kept_list + 1] = cand
    else
      dropped = dropped + 1
      local s, e = get_span(cand)
      local ref_len = block_length(segments, raw, s or 0)
      trace(string.format("drop input=%s text=%s type=%s span=[%s,%s) ref=%d",
                          raw, cand.text or "", t,
                          s == nil and "?" or s, e == nil and "?" or e, ref_len))
    end
  end

  -- 兜底：过滤后一个候选都不剩（例如光标前移导致前缀重译，返回的全是短码残留），
  -- 回退输出原始候选，避免候选栏空掉；正常输入 kept>0，残留仍按原规则滤除。
  local fallback = (#kept_list == 0 and #all > 0)
  local out = fallback and all or kept_list

  trace(string.format("input=%s len=%d kept=%d dropped=%d%s", raw, input_len, #kept_list, dropped,
                      fallback and " -> fallback all" or ""))

  for _, cand in ipairs(out) do
    yield(cand)
  end

  if not fallback then
    emit_tail_candidates(env, raw, segments, seen, function(cand)
      yield(cand)
    end)
  end
end

trace("module loaded")

return {
  init = init,
  func = short_code_filter,
}