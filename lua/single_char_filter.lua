-- 通用「单字 / 全部」候选过滤器。
--
-- 由 Rime 运行时选项 single_char_only 控制：
--   开态 single_char_only = true ：只保留单字候选（临时看一下）；
--   关态 false（默认，主要状态） ：全部候选，原样放行。
--
-- 不持久、不跨词组：每次上屏（commit）后自动把选项重置回 false，
-- 下一段输入又回到“全部”。
--
-- 口径：
--   * 一个码点 = 单字；两字及以上（词组、整句）都算词组，单字模式下隐藏。
--   * 单字模式下没有匹配候选时直接留空，不自动回退到全部候选。
--   * 可挂到任意 schema 的 filters 段，与其它过滤器并列。
--
-- 挂法（schema.yaml 的 engine.filters）：
--   - lua_filter@*single_char_filter

local MODULE = "single_char_filter"

local OPTION = "single_char_only"

-- 这些类型不是主翻译器产出的词条，不按字数过滤。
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

local function trace(msg)
  pcall(function()
    if log and log.info then
      log.info("[" .. MODULE .. "] " .. tostring(msg))
    end
  end)
end

local function char_count(text)
  if not text then
    return 0
  end
  local n = 0
  local i = 1
  local len = #text
  while i <= len do
    local b = text:byte(i)
    local step
    if b < 0x80 then
      step = 1
    elseif b < 0xE0 then
      step = 2
    elseif b < 0xF0 then
      step = 3
    else
      step = 4
    end
    n = n + 1
    i = i + step
  end
  return n
end

local function get_type(cand)
  local ok, t = pcall(function() return cand.type end)
  if ok and type(t) == "string" then
    return t
  end
  return ""
end

local function read_only_single(env)
  local context = env and env.engine and env.engine.context
  if not context then
    trace("no context, treat as all")
    return false
  end
  local ok, v = pcall(function() return context:get_option(OPTION) end)
  if not ok then
    trace("read option failed: " .. tostring(v))
    return false
  end
  trace("option " .. OPTION .. " = " .. tostring(v))
  return v == true
end

-- 上屏后把选项重置回“全部”，只动本选项，不影响其它会话开关。
local function reset_option(env)
  local context = env and env.engine and env.engine.context
  if not context then
    return
  end
  pcall(function() context:set_option(OPTION, false) end)
  trace("commit reset " .. OPTION .. " = false")
end

local M = {}

function M.init(env)
  local context = env.engine.context
  env._commit_conn = context.commit_notifier:connect(function()
    reset_option(env)
  end)
end

function M.fini(env)
  if env._commit_conn then
    pcall(function() env._commit_conn:disconnect() end)
    env._commit_conn = nil
  end
end

function M.func(input, env)
  local only_single = read_only_single(env)

  if not only_single then
    for cand in input:iter() do
      yield(cand)
    end
    return
  end

  local kept, dropped = 0, 0
  for cand in input:iter() do
    local t = get_type(cand)
    if SKIP_TYPES[t] or char_count(cand.text) == 1 then
      kept = kept + 1
      yield(cand)
    else
      dropped = dropped + 1
    end
  end
  trace(string.format("single_char_only=on kept=%d dropped=%d", kept, dropped))
end

trace("module loaded")

return M
