--- Agent-control keywords (🧑 2026-12-18 "all the triggers should be in the help pages of either the web app or the plugin ... they need to have Chinese versions,
--- and in the Chinese versions, agent should be correctly translated into 智能体").
--- The list is `amh keywords --json` run here (rows `id`, `does`, `does_zh`, `spellings`, `message` none/optional/required); nothing is hard-coded.
--- Neovim may run where amh is not installed: then the help says so. For the human only: a guest account (Zulip role 600) gets none.
--- `:ZulipKeywords [en|zh]` shows them; `<CR>` on one starts a reply with it in the open conversation's compose buffer (the normal send path).
local config = require("zulip.config")

local M = {}

local function has_han(s) return vim.fn.match(s, [=[\v[\u3400-\u9fff]]=]) >= 0 end

--- The shown spelling: the first English one, or in Chinese the first containing Han characters (English when there is none).
function M.spelling(row, lang)
    local en
    for _, s in ipairs(row.spellings or {}) do
        if not has_han(s) then en = s break end
    end
    en = en or (row.spellings or {})[1] or ""
    if lang == "zh" then
        for _, s in ipairs(row.spellings or {}) do
            if has_han(s) then return s end
        end
    end
    return en
end

function M.does(row, lang)
    return (lang == "zh" and row.does_zh and row.does_zh ~= "") and row.does_zh or (row.does or "")
end

--- The message's first line(s): the spelling; for replace, ` with TOOL MODEL EFFORT` (Chinese ` 用 ...`) when `pick` (a string) is not blank; `text` on the next line.
function M.compose(row, lang, pick, text)
    local first = M.spelling(row, lang)
    pick = vim.trim(pick or "")
    if row.id == "replace" and pick ~= "" then
        first = first .. (lang == "zh" and " 用 " or " with ") .. pick:gsub("%s+", " ")
    end
    text = row.message ~= "none" and vim.trim(text or "") or ""
    return text ~= "" and (first .. "\n" .. text) or first
end

--- The interface language: `config.lang` ("en" or "zh"), else Chinese when `$LANG` starts with zh.
function M.lang()
    if config.lang == "en" or config.lang == "zh" then return config.lang end
    return (vim.env.LANG or ""):lower():match("^zh") and "zh" or "en"
end

--- Whether the connected account is a guest (Zulip role 600): guests get no keywords.
function M.guest()
    local account = require("zulip.api").account
    return account ~= nil and account.role == 600
end

--- `on_done(list, err)`: the rows of `amh keywords --json` (cached after the first success); `{}` for a guest; `nil, why` when amh is missing or fails.
function M.load(on_done)
    if M.guest() then return on_done({}) end
    if M.cache then return on_done(M.cache) end
    local cmd = config.amh_cmd or "amh"
    if vim.fn.executable(cmd) ~= 1 then return on_done(nil, cmd .. " is not on PATH on this machine") end
    vim.system({ cmd, "keywords", "--json" }, { text = true, timeout = 10000 }, vim.schedule_wrap(function(r)
        if r.code ~= 0 then return on_done(nil, ("amh keywords failed (exit %s): %s"):format(r.code, vim.trim(r.stderr or ""))) end
        local ok, list = pcall(vim.json.decode, r.stdout)
        if not ok or type(list) ~= "table" then return on_done(nil, "amh keywords: not a list") end
        local rows = {}
        for _, row in ipairs(list) do
            if type(row) == "table" and type(row.id) == "string" and type(row.spellings) == "table" and #row.spellings > 0 then table.insert(rows, row) end
        end
        M.cache = rows
        on_done(rows)
    end))
end

local TEXT = {
    en = {
        title = "Agent keywords", intro = "Start a message in a task's conversation with one of these; anything else goes on the next lines.",
        use = "<CR> on a keyword: start a reply with it in the open conversation (replace asks for TOOL MODEL EFFORT, optional). q closes.",
        message = { none = "no message", optional = "message optional", required = "message required" }, also = "also: ",
        missing = "The keyword list is not available: ", pick = "Replace with TOOL MODEL EFFORT (optional): ", none = "No conversation is open",
    },
    zh = {
        title = "智能体指令", intro = "在任务对话中以下列指令之一开头；其余内容写在下一行。",
        use = "在指令上按 <CR>：在当前对话的回复中以它开头（替换会询问工具、模型、力度，可选）。q 关闭。",
        message = { none = "不带消息", optional = "可附消息", required = "必须附消息" }, also = "也可以说：",
        missing = "指令列表不可用：", pick = "用 工具 模型 力度 替换（可选）：", none = "没有打开的对话",
    },
}
M.TEXT = TEXT

--- The help text: lines, and for each keyword line its row (`rows[line] = row`).
function M.help_lines(list, lang, err)
    local T = TEXT[lang] or TEXT.en
    local lines, rows = { "# " .. T.title, "" }, {}
    if not list then
        table.insert(lines, T.missing .. tostring(err))
        return lines, rows
    end
    table.insert(lines, T.intro)
    table.insert(lines, T.use)
    table.insert(lines, "")
    for _, row in ipairs(list) do
        local shown = M.spelling(row, lang)
        table.insert(lines, ("- **%s**: %s (%s)"):format(shown, M.does(row, lang), T.message[row.message] or row.message or ""))
        rows[#lines] = row
        local others = {}
        for _, s in ipairs(row.spellings) do if s ~= shown then table.insert(others, s) end end
        if #others > 0 then
            table.insert(lines, "  " .. T.also .. table.concat(others, ", "))
            rows[#lines] = row
        end
    end
    return lines, rows
end

--- Start a reply in the open conversation with `row`'s spelling at the top of its compose buffer.
function M.use(row, lang)
    local conv = require("zulip.conversation")
    local T = TEXT[lang] or TEXT.en
    if not conv.current then return vim.notify(T.none, vim.log.levels.WARN) end
    local function go(pick)
        local target = conv.current
        conv.compose(target)
        local buf = conv.composes[target.key]
        vim.api.nvim_buf_set_lines(buf, 0, 0, false, vim.split(M.compose(row, lang, pick), "\n"))
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
    end
    if row.id == "replace" then
        vim.ui.input({ prompt = T.pick }, function(pick) if pick ~= nil then go(pick) end end)
    else
        go("")
    end
end

--- `:ZulipKeywords [en|zh]`: the keyword help in a scratch window. A guest gets nothing.
function M.show(arg)
    local lang = (arg == "en" or arg == "zh") and arg or M.lang()
    M.load(function(list, err)
        if list and #list == 0 then return end   -- a guest: nothing at all
        local lines, rows = M.help_lines(list, lang, err)
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].modifiable = false
        vim.bo[buf].bufhidden = "wipe"
        vim.cmd("botright split")
        vim.api.nvim_win_set_buf(0, buf)
        vim.api.nvim_win_set_height(0, math.min(#lines + 1, 20))
        M.buf, M.rows = buf, rows
        vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, desc = "Close" })
        vim.keymap.set("n", "<CR>", function()
            local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
            if not row then return end
            vim.cmd("close")
            M.use(row, lang)
        end, { buffer = buf, desc = "Start a reply with this keyword" })
    end)
end

return M
