--- Playback position and next target: the voice core owns them (`zulip-voice/core/src/nav.rs`), the same code the web app runs as WASM.
--- This module tells the core what the audio does (a chunk started, heard to its end, paused, the reading ended or stopped) and asks it what to play;
--- it keeps no position of its own. Its only state is the core handle, and the core's dump across a live reload (`reload.lua`).
local ffi = require("ffi")
local core = require("zulip.core")
local M = {}

local handle
local function lib() return core.lib() end
local function h()
    handle = handle or lib().nav_new()
    return handle
end

local function run(head, key, body)
    local text = head .. "\n" .. (key or "") .. (body and ("\n" .. body) or "")
    local n = lib().nav_step(h(), text, #text, core.now())
    return n > 0 and ffi.string(lib().nav_out(), n) or ""
end

--- The core's answer: `{ play = { seek, queue = { { id, idx }, ... } }, target = { id, idx, ms }, end_, no_earlier, nothing, hand = ids, heard = ids, persist }`.
local function parse(text)
    local o, lines = {}, vim.split(text, "\n", { plain = true, trimempty = true })
    local i = 1
    while i <= #lines do
        local f = vim.split(lines[i], " ", { plain = true })
        if f[1] == "Play" then
            o.play = { seek = tonumber(f[2]) or 0, queue = {} }
            while lines[i + 1] and lines[i + 1]:match("^%d+ %d+$") do
                i = i + 1
                local id, idx = lines[i]:match("^(%d+) (%d+)$")
                table.insert(o.play.queue, { id = tonumber(id), idx = tonumber(idx) })
            end
        elseif f[1] == "Target" then o.target = { id = tonumber(f[2]), idx = tonumber(f[3]), ms = tonumber(f[4]) }
        elseif f[1] == "End" then o.end_ = true
        elseif f[1] == "NoEarlier" then o.no_earlier = true
        elseif f[1] == "Nothing" then o.nothing = true
        elseif f[1] == "Hand" or f[1] == "Heard" then o[f[1]:lower()] = vim.tbl_map(tonumber, vim.list_slice(f, 2))
        elseif f[1] == "Seek" then o.seek = tonumber(f[2])
        elseif f[1] == "Persist" then o.persist = table.concat(vim.list_slice(lines, i + 1), "\n"); break
        end
        i = i + 1
    end
    return o
end

--- Chunks of a message as the player makes them, by message id and content (counting needs the speech text, so it is kept).
local counts = {}
local function chunks(message)
    local c = counts[message.id]
    if c and c.content == message.content then return c.n end
    local voice = require("zulip.voice")
    local n = #(voice.play_chunks(voice.blocks(message.content or "")))
    counts[message.id] = { content = message.content, n = n }
    return n
end

--- Tells the core the messages of conversation `key` as `shown` holds them (who wrote each, read or not, how many chunks).
function M.messages(key, shown)
    local mine = require("zulip.api").account.user_id
    local lines = {}
    for _, m in ipairs(shown and shown.messages or {}) do
        lines[#lines + 1] = ("%d %d %d %d"):format(m.id, m.sender_id == mine and 1 or 0, shown.unread[m.id] and 0 or 1, chunks(m))
    end
    run("M", key, table.concat(lines, "\n"))
end

--- An event of the reading of `key`: `"S id idx"` started, `"P ms"` heard of it so far, `"Z"` paused, `"X"` moved, `"E id idx"` heard to its end, `"Q"` ran to its end, `"H"` stopped, `"D id"` deleted.
function M.event(key, head) return parse(run(head, key)) end

--- A request about `key` (its messages told first with `M.messages`): `"F id idx"`, `"N whole dir count restart anchor defer"`, `"L"`, `"G"`, `"U"`, `"A"`, `"C"`.
function M.ask(key, head) return parse(run(head, key)) end

--- Ms into chunk `idx` of message `id` that its audio starts at (where the human paused it, else 0).
function M.seek(key, id, idx) return parse(run(("K %d %d"):format(id, idx), key)).seek or 0 end

--- Every conversation's position, to carry across a live reload; `restore` puts it back.
function M.dump() return parse(run("W", "")).persist or "" end
--- The positions of a plugin from before the core kept them (`player.last`: key -> `{ id, idx, done }`) as the core's saved lines: once, at the reload onto this version.
function M.from_last(last)
    local lines = {}
    for key, p in pairs(type(last) == "table" and last or {}) do
        if type(p) == "table" and p.id then
            local esc = key:gsub("[%% \t\r\n]", function(c) return ("%%%02X"):format(c:byte()) end)
            local at = ("%d %d"):format(p.id, p.idx or 0)
            lines[#lines + 1] = ("%s %s 0 - - %s - -"):format(esc == "" and "%" or esc, p.done and "- -" or at, at)
        end
    end
    return table.concat(lines, "\n")
end
function M.restore(blob) if blob and blob ~= "" then run("R", "", blob) end end

return M
