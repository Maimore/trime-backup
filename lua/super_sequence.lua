-- 万象手动自由排序（会话内临时调序版）
--
-- ctrl+j 前移
-- ctrl+k 后移
-- ctrl/l 重置
-- ctrl+p 置顶
-- /txql 清除调序记录
--
-- 说明：
--   * 调序记录按输入码保存到 rime/sequence_adjustment.txt（与 blacklist.txt 同目录），
--     一行一条：code <TAB> key <TAB> to_position <TAB> updated_at；
--   * 每次置顶/前移/后移/重置都会重写该文件，重启输入法后仍然生效；
--   * /txql 清空记录时会同时删掉这个文件；
--   * 不打开 LevelDB、不读写 rime 自带的 sequence 文件。

-- 处理器返回值（原 wanxiang.lua 公共库内联）
local RIME_PROCESS_RESULTS = {
    kRejected = 0, -- 明确拒绝按键，停止处理链但不返回 true
    kAccepted = 1, -- 成功处理按键，停止处理链并返回 true
    kNoop = 2,     -- 未处理，继续传递给下一个处理器
}

-- 判断是否处于数字/Unicode/计算器/日期等命令模式（原 wanxiang.lua 内联）
local function is_function_mode_active(context)
    if not context or not context.composition or context.composition:empty() then
        return false
    end

    local seg = context.composition:back()
    if not seg then return false end

    return seg:has_tag("number") or    -- number_translator.lua 数字金额转换 R+数字
        seg:has_tag("unicode") or    -- unicode.lua 输出 Unicode 字符 U+小写字母或数字
        seg:has_tag("calculator") or -- super_calculator.lua V键计算器
        seg:has_tag("shijian") or    -- shijian.lua /rq /sr 等与时间日期相关功能
        seg:has_tag("Ndate")         -- shijian.lua N日期功能
end

-- 主词库候选黑名单：命中 blacklist.txt 的候选隐藏；表变更后下一段输入生效。
local BLACKLIST_NAME = "blacklist.txt"
local BLACKLIST_PROBE_DIRS = {
    "/storage/emulated/0/rime",
    "/sdcard/rime",
    "/storage/emulated/0/Android/data/com.osfans.trime/files/rime",
    "/storage/emulated/0/Android/data/com.osfans.trime.tree/files/rime",
    "/storage/emulated/0/Android/data/org.fcitx.fcitx5.android/files/data/rime",
    "/storage/emulated/0/Android/data/org.fcitx.fcitx5.android/files/rime",
}
local BLACKLIST_SKIP_TYPES = {
    punct = true, reverse = true, reverse_lookup = true,
    user_phrase = true, history = true, date = true,
    number = true, clear_db = true,
}
local bl_block = {}
local bl_cached_sig = nil
local bl_cached_dir = nil

local function bl_file_exists(dir)
    local f = io.open(dir .. "/" .. BLACKLIST_NAME, "r")
    if f then f:close() return true end
    return false
end

local function bl_dir()
    if bl_cached_dir then return bl_cached_dir end
    local ok, d = pcall(function()
        return rime_api and rime_api.get_user_data_dir and rime_api.get_user_data_dir()
    end)
    if ok and d and d ~= "" and bl_file_exists(d) then
        bl_cached_dir = d
        return d
    end
    for _, p in ipairs(BLACKLIST_PROBE_DIRS) do
        if bl_file_exists(p) then
            bl_cached_dir = p
            return p
        end
    end
    bl_cached_dir = BLACKLIST_PROBE_DIRS[1]
    return bl_cached_dir
end

local function bl_parse_line(line)
    line = line:match("^%s*(.-)%s*$")
    if line == "" or line:sub(1, 1) == "#" then return nil end
    local word = line:match("\t([^\t]+)$") or line:match("%s(%S+)$") or line
    return word:match("^%s*(.-)%s*$")
end

local function refresh_blacklist()
    local dir = bl_dir()
    local f = io.open(dir .. "/" .. BLACKLIST_NAME, "r")
    if not f then
        bl_block = {}
        bl_cached_sig = nil
        log.info("[blacklist] 未找到黑名单文件: " .. dir)
        return
    end
    local content = f:read("*a") or ""
    f:close()
    local _, lines = content:gsub("\n", "\n")
    local sig = #content .. ":" .. lines
    if sig == bl_cached_sig then return end
    bl_cached_sig = sig
    local set = {}
    local count = 0
    for line in content:gmatch("[^\n]+") do
        local w = bl_parse_line(line)
        if w and w ~= "" and not set[w] then
            set[w] = true
            count = count + 1
        end
    end
    bl_block = set
    log.info(string.format("[blacklist] 加载 %d 条: %s", count, dir))
end

local function cand_type(cand)
    local ok, t = pcall(function() return cand.type end)
    if ok and type(t) == "string" then return t end
    return ""
end

local function is_blocked(cand)
    if BLACKLIST_SKIP_TYPES[cand_type(cand)] then return false end
    return bl_block[cand.text] == true
end

---@type string | nil 当前选中的键，命令模式为 0 开始的位置索引，正常模式为候选词
local cur_adjustment_phrase = nil

---@type integer | nil 当前高亮索引
local cur_highlight_idx = nil

---- `0`: 无调整，默认值
---- `-1`: 前移一位
---- `1`: 后移一位
---- `nil`: 重置/置顶
---@type -1 | 1 | 0 | nil
local cur_adjust_offset = 0

---@type boolean 是否处于 pin 模式
local in_pin_mode = false

-- 会话内调序记录：session_adjustment[code][key] = { to_position, updated_at }
-- 内存副本；增删时同步写入 rime/sequence_adjustment.txt，重启输入法后从文件恢复。
---@type table<string, table<string, { to_position: integer, updated_at: integer }>>
local session_adjustment = {}

-- 调序记录文件：与黑名单同目录，TSV 一行一条
local ADJUST_NAME = "sequence_adjustment.txt"
local adjust_loaded = false

local function adjust_path()
    return bl_dir() .. "/" .. ADJUST_NAME
end

local function adjust_escape(s)
    return (tostring(s):gsub("[\\\t\r\n]", function(c)
        if c == "\t" then return "\\t" end
        if c == "\r" then return "\\r" end
        if c == "\n" then return "\\n" end
        return "\\\\"
    end))
end

local function adjust_unescape(s)
    return (s:gsub("\\(.)", function(c)
        if c == "t" then return "\t" end
        if c == "r" then return "\r" end
        if c == "n" then return "\n" end
        return c
    end))
end

local function adjust_write()
    local path = adjust_path()
    local f = io.open(path, "w")
    if not f then
        log.warning("[sequence] 调序记录写入失败: " .. path)
        return
    end
    f:write("# code\tkey\tto_position\tupdated_at\n")
    for code, bucket in pairs(session_adjustment) do
        for key, info in pairs(bucket) do
            f:write(adjust_escape(code), "\t", adjust_escape(key), "\t",
                tostring(info.to_position or 1), "\t", tostring(info.updated_at or 0), "\n")
        end
    end
    f:close()
end

local function adjust_load()
    if adjust_loaded then return end
    adjust_loaded = true
    local path = adjust_path()
    local f = io.open(path, "r")
    if not f then return end
    local count = 0
    for line in f:lines() do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
            local code, key, pos, ts = trimmed:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
            if not code then
                code, key, pos = trimmed:match("^([^\t]*)\t([^\t]*)\t([^\t]*)$")
            end
            local position = tonumber(pos)
            if code and key and code ~= "" and key ~= "" and position and position >= 1 then
                local real_code = adjust_unescape(code)
                local bucket = session_adjustment[real_code]
                if not bucket then
                    bucket = {}
                    session_adjustment[real_code] = bucket
                end
                bucket[adjust_unescape(key)] = {
                    to_position = position,
                    updated_at = tonumber(ts) or 0,
                }
                count = count + 1
            end
        end
    end
    f:close()
    log.info(string.format("[sequence] 载入调序记录 %d 条: %s", count, path))
end

---@param code string 当前输入码
---@return table<string, { to_position: integer, updated_at: integer, from_position?: integer, candidate?: Candidate}> | nil
local function get_adjustment(code)
    if code == "" or code == nil then return nil end
    adjust_load()
    return session_adjustment[code]
end

---@param code string 匹配的输入码
---@param adjust_key string | number 匹配键，为候选索引（命令模式），或候选词（普通模式）
---@param to_position integer | nil 目标位置，`nil` 为从记录中移除该条
---@param timestamp? number 操作时间戳，默认当前时间
local function save_adjustment_memory(code, adjust_key, to_position, timestamp)
    if code == "" or code == nil then return end

    local key = tostring(adjust_key)
    local bucket = session_adjustment[code]

    if to_position == nil or to_position <= 0 then
        if type(adjust_key) == "number" then
            -- 命令模式：按目标位置定位并移除对应记录
            if bucket == nil then return end
            for k, info in pairs(bucket) do
                if adjust_key + 1 == info.to_position then
                    bucket[k] = nil
                    return
                end
            end
            return
        end

        if bucket then
            bucket[key] = nil
        end
        return
    end

    if not bucket then
        bucket = {}
        session_adjustment[code] = bucket
    end

    bucket[key] = {
        to_position = to_position,
        updated_at = timestamp or os.time(),
    }
end

---@param code string 匹配的输入码
---@param adjust_key string | number 匹配键
---@param to_position integer | nil 目标位置，`nil` 为移除该条记录
---@param timestamp? number 操作时间戳
local function save_adjustment(code, adjust_key, to_position, timestamp)
    adjust_load()
    save_adjustment_memory(code, adjust_key, to_position, timestamp)
    adjust_write()
end

---从 context 中获取当前排序匹配码
---@param context Context
---@return string
local function extract_adjustment_code(context)
    if is_function_mode_active(context) then
        return context:get_property("sequence_adjustment_code") or ""
    end

    return context.input:sub(1, context.caret_pos)
end

--- 清空本次会话的调序记录
local function clear_database()
    session_adjustment = {}
    adjust_loaded = true
    os.remove(adjust_path())
    log.info("[super_sequence] 已清空调序记录并删除 " .. adjust_path())
end

---执行排序调整
---@param context Context
local function process_adjustment(context)
    local selected_cand = context:get_selected_candidate()

    if cur_adjust_offset == nil then -- 如果是重置/置顶，直接设置位置
        -- 非索引匹配的情况下，我们可以直接重置，提高效率
        local code = extract_adjustment_code(context)
        local adjustment_key = is_function_mode_active(context)
            and context.composition:back().selected_index
            or selected_cand.text
        save_adjustment(code, adjustment_key, in_pin_mode and 1 or nil)
    else -- 否则进入 filter 调整位移
        cur_adjustment_phrase = selected_cand.text
    end

    context:refresh_non_confirmed_composition()

    if context.highlight and cur_highlight_idx and cur_highlight_idx > 0 then
        context:highlight(cur_highlight_idx)
    end
end

local P = {}
function P.init() end

-- P 阶段按键处理
---@param key_event KeyEvent
---@param env Env
---@return ProcessResult
function P.func(key_event, env)
    local context = env.engine.context
    local segment = context.composition:back()

    -- 左右方向键：候选栏内左右移动高亮选候选；吞键，不让 navigator 移动光标
    -- （光标前移会触发前缀重译，再被短码过滤成空候选）。Ctrl/Alt/Super 组合不拦截。
    local keycode = key_event.keycode
    if keycode == 0xFF51 or keycode == 0xFF53 then
        if key_event:release() or key_event:ctrl() or key_event:alt() or key_event:super() then
            return RIME_PROCESS_RESULTS.kNoop
        end
        if not context:has_menu() then
            return RIME_PROCESS_RESULTS.kNoop
        end
        local seg = segment
        if seg and seg.menu then
            local idx = seg.selected_index
            if keycode == 0xFF51 then idx = idx - 1 else idx = idx + 1 end
            if idx < 0 then idx = 0 end
            context:highlight(idx)
            return RIME_PROCESS_RESULTS.kAccepted
        end
        return RIME_PROCESS_RESULTS.kNoop
    end

    local selected_cand = context:get_selected_candidate()

    if not context:has_menu()
        or selected_cand == nil
        or selected_cand.text == nil
        or not key_event:ctrl()
        or key_event:release()
    then
        return RIME_PROCESS_RESULTS.kNoop
    end

    if is_function_mode_active(context)
        and not context:get_property("sequence_adjustment_code")
    then
        log.warning(string.format("[sequence] 暂不支持当前指令的手动排序"))
        return RIME_PROCESS_RESULTS.kNoop
    end

    -- 判断按下的键，更新偏移量
    in_pin_mode = keycode == 0x70
    if keycode == 0x6A then     -- 前移
        cur_adjust_offset = -1
    elseif keycode == 0x6B then -- 后移
        cur_adjust_offset = 1
    elseif keycode == 0x6C then -- 重置
        cur_adjust_offset = nil
    elseif in_pin_mode then     -- 置顶
        cur_adjust_offset = nil
    else
        return RIME_PROCESS_RESULTS.kNoop
    end

    if cur_adjust_offset == 0 then -- 未有移动操作，不用操作
        return RIME_PROCESS_RESULTS.kNoop
    end

    process_adjustment(context)

    return RIME_PROCESS_RESULTS.kAccepted
end

local F = {}
function F.init() end
function F.fini() end

---@param input Translation
---@param env Env
function F.func(input, env)
    local context = env.engine.context
    -- 处理清空数据库指令（生成空候选）
    if env.engine.context.input == "/txql" then
        clear_database()
        yield(Candidate("clear_db", 0, #context.input, "※ 手动调序记录已清空", ""))
        return
    end

    local adjust_code = extract_adjustment_code(context)
    local user_adjustment = get_adjustment(adjust_code)

    -- 黑名单过滤：先收集全部候选，剔掉屏蔽项；全被屏蔽则回退全部。
    refresh_blacklist()
    local all, visible = {}, {}
    for cand in input:iter() do
        all[#all + 1] = cand
        if not is_blocked(cand) then
            visible[#visible + 1] = cand
        end
    end
    if #visible == 0 then
        visible = all
    end

    local has_unsaved_adjustment = cur_adjustment_phrase ~= nil
        and cur_adjust_offset ~= 0
        and cur_adjust_offset ~= nil
        and adjust_code ~= ""

    if not has_unsaved_adjustment  -- 如果当前没有排序调整
        and user_adjustment == nil -- 并且本次会话也没有调整记录
    then                           -- 直接 yield 并返回
        for _, cand in ipairs(visible) do yield(cand) end
        return
    end

    ---@type table<Candidate>
    local candidates = {}     -- 去重排序后的候选列表

    local phrase_count = {}   -- 用于去重
    local dedupe_position = 1 -- 记录去重会的当前索引位置
    local cur_candidate = nil
    local cur_raw_index = nil

    local in_function_mode = is_function_mode_active(context)
    for _, cand in ipairs(visible) do
        local text = cand.text

        phrase_count[text] = (phrase_count[text] or 0) + 1

        if phrase_count[text] == 1 then -- 都需要去重
            -- 依次插入得到去重后的列表
            table.insert(candidates, cand)

            if cur_adjustment_phrase == text then
                cur_candidate = cand
                cur_raw_index = dedupe_position - 1
            end

            local user_adjustment_key = in_function_mode and tostring(dedupe_position - 1) or text
            if user_adjustment and user_adjustment[user_adjustment_key] ~= nil then
                user_adjustment[user_adjustment_key].candidate = cand
                user_adjustment[user_adjustment_key].from_position = dedupe_position
            end

            dedupe_position = dedupe_position + 1
        end
    end

    -- 获取当前输入码的本次会话调整项数组，并按操作时间从前到后排序
    local user_adjustment_list = {}
    if user_adjustment ~= nil then
        for _, info in pairs(user_adjustment) do
            if info.candidate then
                table.insert(user_adjustment_list, info)
            end
        end
        table.sort(user_adjustment_list, function(a, b) return a.updated_at < b.updated_at end)

        -- 恢复本次会话内的调整状态
        for _, record in ipairs(user_adjustment_list) do
            if record.from_position ~= record.to_position then
                local from_position, to_position = record.from_position, record.to_position
                local n = #candidates
                -- 旧记录里的位置是按当时更长的候选列表记的；当前列表被前面的
                -- 过滤器缩短后，位置可能越界。from_position 失效就跳过这条记录，
                -- 不再移除/插入，避免 table.insert 越界导致整个翻译中断、候选栏清空。
                local from_ok = type(from_position) == "number"
                    and from_position >= 1 and from_position <= n
                if from_ok then
                    local clamped_to = math.max(1, math.min(to_position, n))
                    table.remove(candidates, from_position)
                    table.insert(candidates, clamped_to, record.candidate)
                    -- 修正由于移位导致的 from_position 变动
                    for idx, r in ipairs(user_adjustment_list) do
                        local is_move_top = clamped_to < from_position
                        local min_position = is_move_top and clamped_to or from_position
                        local max_position = is_move_top and from_position or clamped_to
                        if min_position <= r.from_position and r.from_position <= max_position then
                            user_adjustment_list[idx].from_position = r.from_position + (is_move_top and 1 or -1)
                        end
                    end
                end
            end
        end
    end

    -- 应用当前调整
    if has_unsaved_adjustment then
        ---@type integer | nil
        local from_position = nil
        for position, cand in ipairs(candidates) do
            if cand.text == cur_adjustment_phrase then
                from_position = position
                break
            end
        end

        if from_position ~= nil then
            local to_position = from_position + cur_adjust_offset

            if from_position ~= to_position then
                if to_position < 1 then
                    to_position = 1
                elseif to_position > #candidates then
                    to_position = #candidates
                end

                table.remove(candidates, from_position)
                table.insert(candidates, to_position, cur_candidate)

                local adjust_key = is_function_mode_active(context)
                    and cur_raw_index
                    or cur_adjustment_phrase
                if adjust_key then
                    save_adjustment(adjust_code, adjust_key, to_position)
                    cur_highlight_idx = to_position - 1
                end
            end
        end
    end

    -- 输出最终结果
    for _, cand in ipairs(candidates) do
        yield(cand)
    end

    -- 在filter处理完成后重置状态
    if has_unsaved_adjustment then
        cur_adjustment_phrase = nil
        cur_highlight_idx = nil
        cur_adjust_offset = 0
        in_pin_mode = false
    end
end

return { P = P, F = F }
