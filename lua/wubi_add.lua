-- 双键方案：## 引导造词（上屏事件版，适配 wubi86_double_key）
--
-- 用法：
--   输入 ## + 五笔候选 → 上屏（空格/回车/点候选均可）时，
--   按词典 encoder 规则把刚上屏的词拼出整词编码，追加写入 user.dict.yaml。
--
-- 挂载：
--   segmentors: - affix_segmentor@wubi_add_sym
--   filters:    - lua_filter@*wubi_add*func
--   配置段:
--     wubi_add_sym:
--       tag: wubi_add_sym
--       prefix: "##"
--
-- 词典加载：
--   在 wubi86.dict.yaml 头部启用 import_tables: - user
--   user.dict.yaml 放在 Rime 根目录（与 wubi86.dict.yaml 同级）。

local M = {}

local PREFIX = "##"
local MAX_LEN = 10                 -- 与方案 max_phrase_length 对齐
local DEFAULT_WEIGHT = 100000000
local LOG_ENABLED = false          -- 调试期开启，日志写在用户目录/wubi_add.log
local LOG_NAME = "wubi_add.log"

local INDEX_REL = "lua/data/wubi86_pyrev.txt"
local DICT_REL = "user.dict.yaml"

local DICT_HEADER = [[# Rime dictionary: user
# encoding: utf-8
---
name: user
version: "1.0"
sort: by_weight
columns:
  - text
  - code
  - weight
...
]]

local index, index_loaded = nil, false
local dir_cache = nil

-- 常见安卓/桌面用户目录（按存在性探测，适配没有 rime_api.get_user_data_dir 的内核）
local PROBE_DIRS = {
  "/storage/emulated/0/Android/data/com.osfans.trime/files/rime",
  "/storage/emulated/0/rime",
  "/sdcard/rime",
  "/storage/emulated/0/Android/data/org.fcitx.fcitx5.android/files/data/rime",
  "/storage/emulated/0/Android/data/org.fcitx.fcitx5.android/files/rime",
}

local function exists(path)
  local f = io.open(path, "r")
  if f then f:close() return true end
  return false
end

-- 以本方案实际存在的文件判断 Rime 目录，避免沿用旧方案名。
local function is_rime_dir(dir)
  if not dir then return false end
  return exists(dir .. "/wubi86_double_key.schema.yaml")
      or exists(dir .. "/wubi86.dict.yaml")
end

local function user_dir()
  if dir_cache then return dir_cache end
  local ok, d = pcall(function()
    return rime_api and rime_api.get_user_data_dir and rime_api.get_user_data_dir()
  end)
  if ok and d and d ~= "" and is_rime_dir(d) then
    dir_cache = d
    return d
  end
  for _, p in ipairs(PROBE_DIRS) do
    if is_rime_dir(p) then
      dir_cache = p
      return p
    end
  end
  if ok and d and d ~= "" then dir_cache = d return d end
  dir_cache = "."
  return "."
end

local function log(msg)
  if not LOG_ENABLED then return end
  local f = io.open(user_dir() .. "/" .. LOG_NAME, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. tostring(msg) .. "\n")
    f:close()
  end
end

local function add_index_entry(ch, code)
  if ch and code and (utf8.len(ch) or 0) == 1 and code:match("^[a-z]+$") then
    local old = index[ch]
    if not old or #code > #old then index[ch] = code end
  end
end

-- 读取 lua/data/wubi86_pyrev.txt（每行：字<TAB>编码）。
local function load_index_file(path)
  local f = io.open(path, "r")
  if not f then return false end
  for line in f:lines() do
    if line:sub(1, 1) ~= "#" then
      local ch, code
      local _, c2, c3 = line:match("^([^\t]*)\t([^\t]+)\t([^\t]+)")
      if c2 and c3 then
        ch, code = c2, c3
      else
        ch, code = line:match("^([^\t]+)\t([^\t]+)")
      end
      add_index_entry(ch, code)
    end
  end
  f:close()
  return true
end

-- 索引文件缺省时，直接从主词典 wubi86.dict.yaml 建立单字索引。
local function load_index_from_main_dict(dir)
  local path = dir .. "/wubi86.dict.yaml"
  local f = io.open(path, "r")
  if not f then return false end
  local in_body = false
  for line in f:lines() do
    if not in_body then
      if line:match("^%.%.%.%s*$") then in_body = true end
    else
      local ch, code = line:match("^([^\t]+)\t([a-z]+)")
      if ch and code then add_index_entry(ch, code) end
    end
  end
  f:close()
  return true
end

local function load_index()
  if index_loaded then return end
  index_loaded = true
  index = {}
  local dir = user_dir()

  local ok = load_index_file(dir .. "/" .. INDEX_REL)
  local source = INDEX_REL
  if not ok then
    ok = load_index_from_main_dict(dir)
    source = "wubi86.dict.yaml"
  end
  if not ok then
    log("ERROR 索引文件与主词典都打不开（目录=" .. dir .. "）")
    return
  end

  local n = 0
  for _ in pairs(index) do n = n + 1 end
  log("索引载入 " .. n .. " 字，来源=" .. source .. "，目录=" .. dir)
end

local function take(code, n)
  return code:sub(1, n)
end

-- 与 wubi86.dict.yaml 的 encoder 规则一致：
--   2 字: AaAbBaBb  字1前2 + 字2前2
--   3 字: AaBaCaCb  字1前1 + 字2前1 + 字3前2
--   4+ 字: AaBaCaZa 字1前1 + 字2前1 + 字3前1 + 末字前1
local function phrase_code(chars, codes)
  local n = #chars
  if n == 1 then return codes[1] end
  if n == 2 then return take(codes[1], 2) .. take(codes[2], 2) end
  if n == 3 then return take(codes[1], 1) .. take(codes[2], 1) .. take(codes[3], 2) end
  return take(codes[1], 1) .. take(codes[2], 1) .. take(codes[3], 1) .. take(codes[n], 1)
end

local function utf8_chars(s)
  local out = {}
  for _, c in utf8.codes(s) do out[#out + 1] = utf8.char(c) end
  return out
end

local function entry_of(word)
  load_index()
  local chars = utf8_chars(word)
  if #chars == 0 then return nil, "空词" end
  if #chars > MAX_LEN then return nil, "太长（最多 " .. MAX_LEN .. " 字）" end
  local missing, codes = {}, {}
  for _, ch in ipairs(chars) do
    local code = index and index[ch]
    if code then codes[#codes + 1] = code else missing[#missing + 1] = ch end
  end
  if #missing > 0 then return nil, "缺编码：" .. table.concat(missing, "") end
  local code = phrase_code(chars, codes)
  return word .. "\t" .. code .. "\t" .. DEFAULT_WEIGHT, nil
end

local function already_in_file(path, line)
  local f = io.open(path, "r")
  if not f then return false end
  local hit = false
  for l in f:lines() do
    if l == line then hit = true break end
  end
  f:close()
  return hit
end

-- 文件不存在或为空时先写表头；Lua 标准库无法新建子目录，所以词典放在根目录。
local function ensure_file(path)
  local f = io.open(path, "r")
  if f then
    local all = f:read("*a") or ""
    f:close()
    if all ~= "" then return end
  end
  local w = io.open(path, "w")
  if w then
    w:write(DICT_HEADER)
    w:close()
  end
end

local function append_entry(path, line)
  ensure_file(path)
  if already_in_file(path, line) then return "exists" end
  local probe = io.open(path, "r")
  local tail_ok = true
  if probe then
    local all = probe:read("*a") or ""
    probe:close()
    tail_ok = all == "" or all:sub(-1) == "\n"
  end
  local f = io.open(path, "a")
  if not f then
    log("ERROR 打不开 " .. path .. "（只读或路径不存在）")
    return "write_fail"
  end
  if not tail_ok then f:write("\n") end
  f:write(line .. "\n")
  f:close()
  return "ok"
end

function M.commit_handler(ctx)
  if not ctx then return end
  local raw_input = ctx.input or ""
  if raw_input:sub(1, #PREFIX) ~= PREFIX then return end       -- 不是 ## 引导
  local ok, word = pcall(function() return ctx:get_commit_text() end)
  if not ok or not word or word == "" then
    log("SKIP 无上屏文本 input=" .. raw_input)
    return
  end
  word = word:gsub("^%s+", ""):gsub("%s+$", "")
  local line, err = entry_of(word)
  if not line then
    log("FAIL " .. word .. " | " .. tostring(err))
    return
  end
  local path = user_dir() .. "/" .. DICT_REL
  local st = append_entry(path, line)
  log((st == "exists" and "EXISTS " or "WRITE ") .. word .. " | " .. line)
end

function M.init(env)
  load_index()
  local ctx = env.engine.context
  env._commit_conn = ctx.commit_notifier:connect(function(c)
    local ok, err = pcall(M.commit_handler, c or ctx)
    if not ok then log("ERROR commit_handler: " .. tostring(err)) end
  end)
end

function M.fini(env)
  if env._commit_conn then
    pcall(function() env._commit_conn:disconnect() end)
    env._commit_conn = nil
  end
end

function M.func(input, env)
  for cand in input:iter() do
    yield(cand)
  end
end

return M
