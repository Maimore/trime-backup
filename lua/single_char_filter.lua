-- 通用「单字 / 全部」候选过滤器。
--
-- 由 Rime 运行时选项 single_char_only 控制：
--   开态 single_char_only = true ：只保留单字候选（临时看一下）；
--   关态 false（默认，主要状态） ：全部候选，原样放行。
--
-- 不持久、不跨段：只要一段输入结束——上屏、删除清空、ESC 取消、失焦，
-- 或新一段输入开始——选项就自动重置回 false，回到“全部”。
-- 单字态只在当前这段输入进行中临时保留。
--
-- 口径：
--   * 一个码点 = 单字；两字及以上（词组、整句）都算词组，单字模式下隐藏。
--   * 单字模式下若筛不到任何单字，回退显示全部候选，不把候选栏留空。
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

-- 模块内记录当前是否处于一段输入中，用于识别一段输入的开始 / 结束。
local composing = false

-- 把选项重置回“全部”，只动本选项，不影响其它会话开关。
-- 已是“全部”就不再写：重复 set_option 会触发 update_notifier 回环，
-- 导致 sync 被反复重入、最终 C 栈溢出。
local function reset_option(env)
  local context = env and env.engine and env.engine.context
  if not context then
    return
  end
  local ok, cur = pcall(function() return context:get_option(OPTION) end)
  if ok and cur == false then
    return
  end
  pcall(function() context:set_option(OPTION, false) end)
  trace("reset " .. OPTION .. " = false")
end

local function is_composing(ctx)
  local ok, v = pcall(function() return ctx:is_composing() end)
  if ok and type(v) == "boolean" then
    return v
  end
  local ok2, v2 = pcall(function() return ctx.is_composing end)
  return ok2 and v2 == true
end

-- 一段输入结束（上屏 / 删除清空 / ESC 取消 / 失焦）后复位到“全部”；
-- 输入进行中保留临时单字态。状态未变化时直接返回，不写选项，避免通知回环。
local function sync(env)
  local context = env and env.engine and env.engine.context
  if not context then
    return
  end
  local now = is_composing(context)
  if now == composing then
    return
  end
  composing = now
  if not now then
    reset_option(env)
  end
end

local M = {}

function M.init(env)
  local context = env.engine.context
  local function hook(notifier)
    if not notifier then
      return nil
    end
    local ok, conn = pcall(function()
      return notifier:connect(function() sync(env) end)
    end)
    return ok and conn or nil
  end
  env._conns = {
    hook(context.commit_notifier),
    hook(context.update_notifier),
    hook(context.delete_notifier),
    hook(context.select_notifier),
  }
end

function M.fini(env)
  for _, conn in ipairs(env._conns or {}) do
    if conn then
      pcall(function() conn:disconnect() end)
    end
  end
  env._conns = nil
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
  local all, kept_list = {}, {}
  for cand in input:iter() do
    all[#all + 1] = cand
    local t = get_type(cand)
    if SKIP_TYPES[t] or char_count(cand.text) == 1 then
      kept = kept + 1
      kept_list[#kept_list + 1] = cand
    else
      dropped = dropped + 1
    end
  end

  -- 单字模式下没有单字候选时，回退显示全部，避免候选栏空掉。
  if #kept_list == 0 then
    trace(string.format("single_char_only=on kept=0 dropped=%d -> fallback all", dropped))
    kept_list = all
  else
    trace(string.format("single_char_only=on kept=%d dropped=%d", kept, dropped))
  end

  for _, cand in ipairs(kept_list) do
    yield(cand)
  end
end

trace("module loaded v2 (fallback all when empty)")

return M
