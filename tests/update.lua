-- Offline test of the self-update: a local bare repo stands in for GitHub. `nvim --headless -u NONE -l tests/update.lua`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then failures = failures + 1; print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
vim.notify = function() end
local u = require("zulip.update")
local function sh(cmd) local r = vim.system({ "sh", "-c", cmd }, { text = true }):wait(); assert(r.code == 0, cmd .. ": " .. (r.stderr or "")); return vim.trim(r.stdout) end
local dir = vim.fn.tempname()
sh(("mkdir -p %s && cd %s && git init -q --bare -b main remote.git && git clone -q remote.git work 2>/dev/null && cd work && git config user.email t@t && git config user.name t && echo 1 > f && git add f && git commit -qm one && git push -q origin main && cd .. && git clone -q remote.git plugin && cd work && echo 2 > f && git commit -qam two && git push -q origin main"):format(dir, dir))
u.root = function() return dir .. "/plugin" end
local head = function() return sh("git -C " .. dir .. "/plugin rev-parse --short HEAD") end
local before = head()
local function run(green)
    u.ci_green = function(_, done) done(green, 1) end
    u.pending = nil
    u.check(true)
    vim.wait(5000, function() return u.pending ~= nil end, 50)
    vim.wait(300)
end
run(false)
check("CI not green: stays", head(), before)
sh("echo local > " .. dir .. "/plugin/f")
run(true)
check("local changes: stays", head(), before)
sh("git -C " .. dir .. "/plugin checkout -q f")
run(true)
check("CI green, clean: fast-forwards", head(), sh("git -C " .. dir .. "/remote.git rev-parse --short main"))
print(failures == 0 and "update ok" or ("update: " .. failures .. " failure(s)"))
vim.cmd(failures == 0 and "qa!" or "cq!")
