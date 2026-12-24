--- A reply while the calls of the minute are used up, headless, with a stubbed curl: `nvim --headless -u NONE -l tests/send_waiting.lua`.
--- playtest 2026-12-23: it waited 40 s behind polls and loads, and was posted twice: the first post still waited for the call cap when the core had it posted again.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
vim.fn.writefile({ vim.json.encode({ result = "success", id = 7, messages = {} }) }, bin .. "/reply.json")
vim.fn.writefile({ "#!/bin/sh", "cat >/dev/null", 'case "$*" in *"-X POST"*) echo x >> ' .. bin .. "/posts;; esac", "cat " .. bin .. "/reply.json" }, bin .. "/curl")
vim.fn.system({ "chmod", "+x", bin .. "/curl" })
vim.env.PATH = bin .. ":" .. vim.env.PATH
local api, outbox = require("zulip.api"), require("zulip.outbox")
api.no_count_log = true
api.account = { user_id = 1, email = "a@b", key = "k", site = "https://x.y" }
vim.notify = function() end
local fails = 0
local function ck(name, ok, info) if not ok then fails = fails + 1 print("FAIL " .. name .. ": " .. tostring(info)) end end
local function posts() local ok, l = pcall(vim.fn.readfile, bin .. "/posts") return ok and #l or 0 end
local function send(id, states)
    outbox.submit({ id = id, name = "t", params = { type = "stream", to = 1, topic = "t" .. id, content = "text " .. id }, on_state = function(_, s) states[#states + 1] = s end }, false)
end

-- 1. all shared calls are used up: a reply still goes at once
for _ = 1, 70 do api.request("GET", "/users/me", {}, function() end) end
vim.wait(300, function() return false end, 20)
local states, t0 = {}, vim.uv.now()
send("a", states)
vim.wait(3000, function() return vim.tbl_contains(states, "sent") end, 10)
ck("a reply goes at once in a busy minute", vim.tbl_contains(states, "sent") and vim.uv.now() - t0 < 2000, vim.inspect(states))
ck("posted once", posts() == 1, posts())

-- 2. the calls kept for sends are used up too: the waiting post is withdrawn, never left behind to go out beside the next try
for _ = 1, 30 do api.request("GET", "/users/me", {}, function() end, nil, "send") end
vim.wait(300, function() return false end, 20)
outbox.wait_ms = 300
local killed, real = 0, api.request
api.request = function(method, path, ...)
    local job = real(method, path, ...)
    if method == "POST" and path == "/messages" then
        local kill = job.kill
        job.kill = function(...) killed = killed + 1 return kill(...) end
    end
    return job
end
states = {}
send("b", states)
vim.wait(1000, function() return killed > 0 end, 10)
ck("a post that did not start is withdrawn", killed >= 1, killed)
ck("and stays queued", vim.deep_equal({ states[#states] }, { "queued" }) or vim.deep_equal({ states[#states] }, { "sending" }), vim.inspect(states))
ck("nothing more was posted", posts() == 1, posts())
print(fails == 0 and "ok send_waiting" or ("FAILED " .. fails))
os.exit(fails == 0 and 0 or 1)
