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
        M.account = account
        on_done()
    end)
end

--- Send a request as the connected account.
-- 🧑 "make it so that there's never a chance that the web app hits the rate limit ever": the key's 200 calls a minute are shared;
-- Neovim's share is 60 (web page 100, voice relay 20), held by the voice core's Verus-checked cap.
local CALLS_PER_MIN = 60
local rate
--- Send a request as the connected account, once the call cap has a slot (it waits otherwise).
--- Returns a job whose `kill(signal)` stops it, waiting or running; a stopped job answers `cancelled`.
-- 🧑 2026-12-02 "an unread thread shows its new messages only after 20 s": calls waited their turn behind the sidebar's refreshes.
-- `urgent` (what the human is waiting to see) takes the next slot ahead of every waiting normal call.
local urgent_waiting = 0
function M.request(method, path, params, on_done, timeout_seconds, urgent)
    local core = require("zulip.core")
    local loaded, lib = pcall(core.lib)
    if not loaded then -- errors are returned, never thrown
        vim.schedule(function() on_done(lib, nil, true) end)
        return { kill = function() end }
    end
    rate = rate or lib.rate_new(CALLS_PER_MIN, CALLS_PER_MIN / 2, 60000)
    local job = {}
    local function go()
        if job.killed then
            return on_done("cancelled")
        end
        if not urgent and urgent_waiting > 0 then
            return vim.defer_fn(go, 20)
        end
        local retry_at = lib.rate_take(rate, core.now(), 0)
        if retry_at == retry_at then -- not NaN: refused until then
            if urgent and not job.counted then
                job.counted = true
                urgent_waiting = urgent_waiting + 1
            end
            return vim.defer_fn(go, math.max(10, retry_at - core.now()))
        end
        if job.counted then
            job.counted = nil
            urgent_waiting = urgent_waiting - 1
        end
        job.started_at = vim.uv.now()
        job.proc = request(M.account, method, path, params, function(err, reply, offline, code)
            if code == "RATE_LIMIT_HIT" then -- another user of the key used it up: nobody here starts a call for a while
                lib.rate_pause(rate, core.now() + 10000)
            end
            on_done(err, reply, offline, code)
        end, timeout_seconds)
    end
    function job.kill(_, signal)
        job.killed = true
        if job.counted then
            job.counted = nil
            urgent_waiting = urgent_waiting - 1
        end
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
