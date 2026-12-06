--- Desktop notifications for urgent messages (manager request: "The nvim zulip plugin should create desktop notifications
--- using oscscript or something for urgent messages"). Urgent = a new message from someone else in a channel of `notify.channels`.
local config = require("zulip.config")
local M = {}

--- The desktop notification command for `title` and `body`, or nil when no notifier is available.
local function command(title, body)
    if vim.fn.has("mac") == 1 then
        local function q(s)
            return '"' .. s:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
        end
        return { "osascript", "-e", ("display notification %s with title %s"):format(q(body), q(title)) }
    elseif vim.fn.executable("notify-send") == 1 then
        return { "notify-send", "-u", "critical", title, body }
    end
end

--- The desktop notification and the message now; the notice's sound (beeps and the spoken topic) is the voice core's: it releases it only in standby while the
--- human is neither speaking nor dictating, between the reading's chunks (🧑 2026-12-02 "the urgent notice plays over my own speech").
function M.show(title, body, topic)
    -- 🧑 2026-12-06 "it's beeping a lot even when the lid is closed ... only display notifications when the lid is open": a closed lid means nobody is at the laptop
    M.lid_closed(function(closed)
        if closed then
            return require("zulip.voice").log("urgent notice skipped: the lid is closed (%s)", topic or title)
        end
        M.show_now(title, body, topic)
    end)
end

--- `on_done(closed)`: whether the laptop's lid is closed (macOS `AppleClamshellState`); false elsewhere or when it cannot be told.
function M.lid_closed(on_done)
    if vim.fn.has("mac") == 0 then
        return on_done(false)
    end
    vim.system({ "ioreg", "-r", "-k", "AppleClamshellState", "-d", "1" }, { text = true }, vim.schedule_wrap(function(r)
        on_done(r.code == 0 and (r.stdout or ""):match('"AppleClamshellState" = Yes') ~= nil)
    end))
end

function M.show_now(title, body, topic)
    M.alert(title, body)
    local hf = require("zulip.handsfree")
    if hf.urgent then
        local ok, err = pcall(hf.urgent, topic or title)   -- the desktop notice above never depends on it
        if not ok then require("zulip.voice").log("urgent notice sound failed: %s", tostring(err)) end
    else   -- the old hands-free (no voice core): wait for the reading, then beep
        require("zulip.player").after_reading(function() require("zulip.voice").earcon("notice") end)
    end
end

function M.alert(title, body)
    local cmd = command(title, body:gsub("%s+", " "):sub(1, 200))
    if cmd then
        vim.system(cmd)
    end
    vim.schedule(function()
        vim.notify(title .. ": " .. body, vim.log.levels.WARN)
    end)
end

--- Whether `message` should notify: a channel message in `notify.channels` sent by someone other than this account.
function M.wanted(message, my_id)
    if message.type ~= "stream" or message.sender_id == my_id then
        return false
    end
    return vim.tbl_contains(config.notify.channels, message.display_recipient)
end

--- Listen for urgent messages on their own event queue, independent of the sidebar.
local seen = {}
function M.start()
    if not config.notify.enabled or vim.fn.filereadable(vim.fn.expand(config.zuliprc)) == 0 then
        return
    end
    local api = require("zulip.api")
    require("zulip.events").start(function(events)
        for _, event in ipairs(events or {}) do
            local message = event.message
            if event.type == "message" and message and M.wanted(message, api.account and api.account.user_id) and not (message.id and seen[message.id]) then
                if message.id then seen[message.id] = true end
                M.show(("Zulip %s > %s"):format(message.display_recipient, message.subject), message.sender_full_name .. ": " .. message.content, message.subject)
            end
        end
    end, { name = "notify", event_types = { "message" } })
end

return M
