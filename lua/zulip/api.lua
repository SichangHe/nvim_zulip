--- Calls to the Zulip server. Every call is asynchronous;
--- `on_done(err, result, offline, code)` runs on the main loop with `err` a string or `nil`;
--- `offline`: no answer from the server; `code`: Zulip's error code (e.g. `BAD_EVENT_QUEUE_ID`, `RATE_LIMIT_HIT`).
local M = {
    --- `{ email, key, site, user_id }` once `connect` succeeded.
    account = nil,
}

--- Parse the lines of a `zuliprc` file; returns the account, or `nil` and what is missing.
function M.parse_zuliprc(lines)
    local account = {}
    for _, line in ipairs(lines) do
        local name, value = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
        if name then
            account[name] = value
        end
    end
    for _, name in ipairs({ "email", "key", "site" }) do
        if not account[name] then
            return nil, "no `" .. name .. "`"
        end
    end
    account.site = account.site:gsub("/+$", "")
    return account
end

--- Send an HTTP request to the Zulip API as `account`; the result is the decoded JSON reply.
--- Values of `params` that are not strings are sent as JSON, except `{ file = path }`, which uploads that file.
--- The key goes to `curl` on standard input, so other users cannot see it in the process list.
local function request(account, method, path, params, on_done, timeout_seconds)
    local cmd = { "curl", "-sS", "--max-time", tostring(timeout_seconds or 30), "-K", "-", "-X", method, account.site .. "/api/v1" .. path }
    if method == "GET" then
        cmd[#cmd + 1] = "-G"
    end
    for name, value in pairs(params) do
        if type(value) == "table" and value.file then
            vim.list_extend(cmd, { "-F", name .. "=@" .. value.file })
        else
            vim.list_extend(cmd, { "--data-urlencode", name .. "=" .. (type(value) == "string" and value or vim.json.encode(value)) })
        end
    end
    local stdin = ('user = "%s:%s"\n'):format(account.email, account.key)
    return vim.system(cmd, { text = true, stdin = stdin }, vim.schedule_wrap(function(result)
        if result.code ~= 0 then
            return on_done(vim.trim(result.stderr), nil, true)   -- third value: the network failed (no answer from the server)
        end
        local ok, reply = pcall(vim.json.decode, result.stdout, { luanil = { object = true, array = true } })
        if not ok then
            return on_done(reply)
        end
        if reply.result ~= "success" then
            return on_done(reply.msg, nil, false, reply.code)
        end
        on_done(nil, reply)
    end))
end

--- Read `zuliprc` and ask the server who the account is; later calls reuse the answer.
function M.connect(zuliprc, on_done)
    if M.account then
        return on_done()
    end
    local readable, lines = pcall(vim.fn.readfile, vim.fn.expand(zuliprc))
    if not readable then
        return on_done("cannot read " .. zuliprc)
    end
    local account, missing = M.parse_zuliprc(lines)
    if not account then
        return on_done(zuliprc .. ": " .. missing)
    end
    request(account, "GET", "/users/me", {}, function(err, me)
        if err then
            return on_done(err)
        end
        account.user_id = me.user_id
        account.role = me.role   -- 600: a guest (gets no agent keywords)
        M.account = account
        on_done()
    end)
end

--- Send a request as the connected account.
-- 🧑 "make it so that there's never a chance that the web app hits the rate limit ever": the key's 200 calls a minute are shared;
-- Neovim's share is 60 (web page 100, voice relay 20), held by the voice core's Verus-checked cap.
-- Of these, `CALLS_FOR_SENDS` are kept for the human's own messages (playtest 2026-12-23: in a busy minute polls and loads used all 60, and a spoken reply waited 40 s).
local CALLS_PER_MIN = 60
local CALLS_FOR_SENDS = 12
local rate, send_rate
--- Send a request as the connected account, once the call cap has a slot (it waits otherwise).
--- Returns a job whose `kill(signal)` stops it, waiting or running; a stopped job answers `cancelled`.
-- 🧑 2026-12-02 "an unread thread shows its new messages only after 20 s": calls waited their turn behind the sidebar's refreshes.
-- `urgent` (what the human is waiting to see) takes the next slot ahead of every waiting normal call.
local urgent_waiting = 0
local waiting_n = 0
local function log(...)
    local args = { n = select("#", ...), ... }
    pcall(function() require("zulip.voice").log(unpack(args, 1, args.n)) end)
end

--- Calls started in the current minute by path (ids folded to `:id`), logged once a minute; `M.counts` is the live tally.
-- 2026-12-05 two logs showed sends queued 43 s, polls 59 s, all returning together with no 429: the calls waited on this cap, unlogged.
M.counts = { by_path = {}, total = 0, waited = 0 }
local count_timer
local function count(method, path, priority)
    local c = M.counts
    local key = method .. " " .. path:gsub("%d+", ":id") .. (priority == "background" and " (bg)" or "")
    c.by_path[key] = (c.by_path[key] or 0) + 1
    c.total = c.total + 1
    if not count_timer and not M.no_count_log then
        count_timer = vim.uv.new_timer()
        count_timer:start(60000, 60000, vim.schedule_wrap(function()
            local parts = {}
            for k, n in pairs(M.counts.by_path) do parts[#parts + 1] = ("%s=%d"):format(k, n) end
            table.sort(parts)
            log("api: %d calls in the last minute (cap %d), %d waited: %s", M.counts.total, CALLS_PER_MIN, M.counts.waited, table.concat(parts, " "))
            M.counts = { by_path = {}, total = 0, waited = 0 }
        end))
    end
end

--- `priority`: `true` (urgent: what the human is waiting to see; takes the next slot ahead of every waiting call), `"send"` (urgent, and may use the calls kept for sends), `"background"`
--- (prefetch, sidebar refresh: may use only the lower half of the cap, so half of it is always free for the rest), or nil (normal).
function M.request(method, path, params, on_done, timeout_seconds, priority)
    local urgent = priority == true or priority == "send"
    local low = priority == "background" and 1 or 0
    local core = require("zulip.core")
    local loaded, lib = pcall(core.lib)
    if not loaded then -- errors are returned, never thrown
        vim.schedule(function() on_done(lib, nil, true) end)
        return { kill = function() end }
    end
    rate = rate or lib.rate_new(CALLS_PER_MIN - CALLS_FOR_SENDS, CALLS_PER_MIN / 2, 60000)
    send_rate = send_rate or lib.rate_new(CALLS_FOR_SENDS, CALLS_FOR_SENDS, 60000)
    local job = { queued_at = vim.uv.now() }
    local function leave_queue()
        if job.queued then
            job.queued = nil
            waiting_n = waiting_n - 1
        end
        if job.counted then
            job.counted = nil
            urgent_waiting = urgent_waiting - 1
        end
    end
    local function go()
        if job.killed then
            return on_done("cancelled")
        end
        local retry_at
        if not urgent and urgent_waiting > 0 then
            retry_at = core.now() + 20
        else
            retry_at = lib.rate_take(rate, core.now(), low)
            if retry_at == retry_at and priority == "send" then
                local kept = lib.rate_take(send_rate, core.now(), 0)
                retry_at = kept ~= kept and kept or math.min(retry_at, kept)
            end
            if retry_at ~= retry_at then retry_at = nil end -- NaN: granted
        end
        if retry_at then
            if not job.queued then
                job.queued = true
                waiting_n = waiting_n + 1
            end
            if urgent and not job.counted then
                job.counted = true
                urgent_waiting = urgent_waiting + 1
            end
            return vim.defer_fn(go, math.max(10, retry_at - core.now()))
        end
        local waited = vim.uv.now() - job.queued_at
        local depth = waiting_n - (job.queued and 1 or 0)
        leave_queue()
        count(method, path, priority)
        job.waited_ms = waited
        if waited > 50 then
            M.counts.waited = M.counts.waited + 1
            log("api: %s %s waited %d ms for the call cap (%s, %d others waiting)", method, path, waited,
                urgent and "urgent" or low == 1 and "background" or "normal", depth)
        end
        job.started_at = vim.uv.now()
        job.proc = request(M.account, method, path, params, function(err, reply, offline, code)
            if code == "RATE_LIMIT_HIT" then -- another user of the key used it up: nobody here starts a call for a while
                lib.rate_pause(rate, core.now() + 10000)
                lib.rate_pause(send_rate, core.now() + 10000)
            end
            on_done(err, reply, offline, code)
        end, timeout_seconds)
    end
    function job.kill(_, signal)
        job.killed = true
        leave_queue()
        if job.proc then
            job.proc:kill(signal)
        end
    end
    go()
    return job
end

--- Download the upload at `path` (`/user_uploads/...`) to the file `dest`.
--- Asks the API for a temporary URL first, so the key never goes into a download URL.
function M.download(path, dest, on_done)
    local rest = path:match("^/user_uploads/(.+)$")
    if not rest then
        return on_done("not an upload: " .. path)
    end
    M.request("GET", "/user_uploads/" .. rest, {}, function(err, reply)
        if err then
            return on_done(err)
        end
        vim.fn.mkdir(vim.fs.dirname(dest), "p")
        local cmd = { "curl", "-sSf", "--max-time", "60", "-o", dest .. ".part", M.account.site .. reply.url }
        vim.system(cmd, {}, vim.schedule_wrap(function(result)
            if result.code ~= 0 then
                return on_done(vim.trim(result.stderr))
            end
            vim.uv.fs_rename(dest .. ".part", dest)
            on_done()
        end))
    end)
end

return M
