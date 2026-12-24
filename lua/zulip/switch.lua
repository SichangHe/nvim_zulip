--- Switching conversations by name: a picker, `:ZulipSwitch`, and fuzzy matching for voice commands.
-- 🧑 "we need to invoke the agents themselves. and there should be some external way. by searching through the agent. thread list"
local M = {}

--- `text` in lower case without anything but letters and digits, so "terminal viz" equals `terminal_viz`.
function M.squash(text)
    return (text:lower():gsub("[^%w]", ""))
end

local function distance(a, b)
    local d = {}
    for i = 0, #a do
        d[i] = { [0] = i }
    end
    for j = 1, #b do
        d[0][j] = j
    end
    for i = 1, #a do
        for j = 1, #b do
            d[i][j] = math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a:sub(i, i) == b:sub(j, j) and 0 or 1))
        end
    end
    return d[#a][#b]
end

--- Score of `query` against a conversation name: lower is better, `nil` when nothing alike.
local function score(query, name)
    local q, n = M.squash(query), M.squash(name)
    if q == "" then
        return nil
    elseif n == q then
        return 0
    elseif n:sub(1, #q) == q then
        return 1
    elseif n:find(q, 1, true) then
        return 2
    end
    local d = math.min(distance(q, n), #n > #q and distance(q, n:sub(1, #q)) or math.huge)
    return d <= math.floor(#q / 4) + 1 and 3 + d or nil
end

--- Whether `query` selects the conversation name `name` (an empty query selects all).
function M.fits(query, name)
    return M.squash(query) == "" or score(query, name) ~= nil
end

--- The conversations of `rows` matching `query`, in the sidebar's order (`sidebar.precedes`; ties keep the order of `rows`).
--- The query only filters, except that an exact name match goes first.
function M.matches(query, rows)
    local found = {}
    for i, row in ipairs(rows) do
        local s = score(query, row.topic or row.name)
        if not s and row.name and row.topic then   -- "urgent paper writeup": the channel is part of what was said
            s = score(query, (row.name:gsub("%s*>%s*", " ")))
        end
        if s then
            found[#found + 1] = { row = row, exact = s == 0, order = i }
        end
    end
    local precedes = require("zulip.sidebar").precedes
    table.sort(found, function(a, b)
        if a.exact ~= b.exact then
            return a.exact
        end
        if precedes(a.row, b.row) ~= precedes(b.row, a.row) then
            return precedes(a.row, b.row)
        end
        return a.order < b.order
    end)
    -- 🧑 "If I say switch to paper writeup, it shouldn't give me the option of urgent paper writeup, because otherwise I would just say urgent paper":
    -- a row of the urgent channel is a candidate only when "urgent" was said, or when nothing else matches
    local is_urgent = function(row) return (row.name or ""):lower():match("^urgent") ~= nil end
    if not query:lower():find("urgent", 1, true) and not query:find("紧急", 1, true) then
        local others = vim.tbl_filter(function(item) return not is_urgent(item.row) end, found)
        if #others > 0 then found = others end
    end
    return vim.tbl_map(function(item)
        return item.row
    end, found)
end

local function label(row)
    return ("%s%s"):format(row.n_unread > 0 and ("(%d) "):format(row.n_unread) or "", row.name)
end

local function pick(row)
    if row then
        require("zulip.conversation").open(row)
    end
end

--- Choose among `rows`, keeping their order while the user types (the query only filters):
--- telescope or fzf-lua directly when installed, whose own sorters would reorder by score; else `vim.ui.select`.
local function choose(rows)
    local prompt = "Switch to conversation"
    local ok, telescope = pcall(function()
        return {
            pickers = require("telescope.pickers"),
            finders = require("telescope.finders"),
            sorters = require("telescope.sorters"),
            actions = require("telescope.actions"),
            state = require("telescope.actions.state"),
        }
    end)
    if ok then
        telescope.pickers.new({}, {
            prompt_title = prompt,
            finder = telescope.finders.new_table({
                results = rows,
                entry_maker = function(row)
                    return { value = row, display = label(row), ordinal = row.name }
                end,
            }),
            sorter = telescope.sorters.Sorter:new({
                scoring_function = function(_, prompt_text, _, entry)
                    return M.fits(prompt_text, entry.value.topic or entry.value.name) and entry.index or -1
                end,
            }),
            attach_mappings = function(prompt_buf)
                telescope.actions.select_default:replace(function()
                    local entry = telescope.state.get_selected_entry()
                    telescope.actions.close(prompt_buf)
                    pick(entry and entry.value)
                end)
                return true
            end,
        }):find()
        return
    end
    local fzf
    ok, fzf = pcall(require, "fzf-lua")
    if ok then
        local by_label, items = {}, {}
        for _, row in ipairs(rows) do
            by_label[label(row)] = row
            items[#items + 1] = label(row)
        end
        fzf.fzf_exec(items, {
            prompt = prompt .. "> ",
            fzf_opts = { ["--no-sort"] = true, ["--tiebreak"] = "index" },
            actions = {
                default = function(selected)
                    pick(selected and by_label[selected[1]])
                end,
            },
        })
        return
    end
    vim.ui.select(rows, { prompt = prompt, format_item = label }, pick)
end

--- `:ZulipSwitch [name]`: with a name open the best match, asking when several match about equally; without, pick from all.
function M.run(query)
    local rows = require("zulip.sidebar").rows
    if #rows == 0 then
        return vim.notify("zulip: no conversations yet; open the sidebar first", vim.log.levels.WARN)
    end
    if not query or query == "" then
        return choose(rows)
    end
    local found
    require("zulip.sidebar").find_or_fetch(function()
        found = M.matches(query, require("zulip.sidebar").rows)
        if #found > 0 then
            M.open_or_choose(query, found)
        end
        return #found > 0
    end, function()
        vim.notify("zulip: no conversation like " .. query, vim.log.levels.WARN)
    end)
end

--- Open the only or exact match among `found`, else ask.
function M.open_or_choose(query, found)
    if #found == 1 or M.squash(found[1].topic or found[1].name) == M.squash(query) then
        return require("zulip.conversation").open(found[1])
    end
    choose(vim.list_slice(found, 1, 8))
end

return M
