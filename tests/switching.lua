--- Run with `nvim --headless -u NONE -l tests/switching.lua`: buffer position across every way of switching, and the picker order.
--- Stubs the Zulip API; prints failures and exits non-zero.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api, conv = require("zulip.api"), require("zulip.conversation")
local queue, served = {}, {}
api.request = function(method, path, params, cb)
  if path == "/messages" and method == "GET" then
    local key = params.narrow[1].operand .. ""
    queue[#queue+1] = function() cb(nil, { messages = vim.deepcopy(served[key]) }) end
  else cb(nil, {}) end
end
local function msgs(n, nread) local t = {} for i=1,n do t[i] = {id=i, sender_full_name="P", timestamp=0, content="a\nb\nc", flags = i<=nread and {"read"} or {}} end return t end
local function flush() while #queue>0 do table.remove(queue,1)() end end
local function mk(k) return {key=k.."/t", name="c > "..k, stream_id=tonumber(k), topic="t"} end
local A, B = mk("1"), mk("2")
local fails = 0
local function row() return vim.api.nvim_win_get_cursor(0)[1] end
local function ck(n, got, want) if not vim.deep_equal(got, want) then fails = fails + 1 print("FAIL "..n.."\n  got  "..vim.inspect(got).."\n  want "..vim.inspect(want)) end end
local methods = {
  ["b N"] = function(b) vim.cmd("buffer "..b) end,
  ["bnext/prev"] = function(b) vim.cmd("bnext") if vim.api.nvim_get_current_buf()~=b then vim.cmd("bnext") end end,
  ["C-^"] = function(b) vim.cmd("buffer "..b) end,
  ["e #"] = function(b) vim.cmd("edit #") end,
  ["picker/open"] = function(b, c) conv.open(c) end,
  -- fzf-lua's buffer picker: `:buffer N`, then the cursor goes to the line Neovim remembers (1 after a reload while hidden)
  ["fzf-lua"] = function(b) vim.cmd("buffer "..b) vim.api.nvim_win_set_cursor(0, {1, 0}) end,
}
for name, go in pairs(methods) do
  served = { ["1"]=msgs(20,10), ["2"]=msgs(20,20) }
  conv.bufs, conv.shown, conv.left, conv.entering = {}, {}, {}, {}
  vim.cmd("silent! %bwipeout!")
  conv.open(A) flush()
  local ba = conv.bufs[A.key]
  vim.api.nvim_win_set_cursor(0, {40,0}); vim.cmd("normal! zt")
  conv.open(B) flush()
  vim.api.nvim_win_set_cursor(0, {30,0})
  if name=="bnext/prev" then vim.cmd("buffer "..ba) elseif name=="C-^" then vim.cmd("execute \"normal! \\<C-^>\"") elseif name=="e #" then vim.cmd("edit #") else go(ba, A) end
  flush()
  vim.wait(20)
  ck(name.." plain", row(), 40)
  -- 🧑 2026-12-02 "It mismatches which agent it displays versus which agent I'm sending to": the shown conversation is the current one, whatever switched to it
  ck(name.." target is the shown conversation", conv.current and conv.current.key, A.key)
  -- reload delivered while hidden
  conv.open(B) flush()
  conv.load(A) flush()
  served["1"] = msgs(21,10)
  conv.load(A); conv.open(B); flush()   -- request in flight while leaving... 
  if name=="picker/open" then conv.open(A) elseif name=="fzf-lua" then go(ba) else vim.cmd("buffer "..ba) end
  flush()
  vim.wait(20)
  ck(name.." reload-hidden/inflight", row(), 40)
end
-- first load pending while leaving
served = { ["1"]=msgs(20,10), ["2"]=msgs(20,20) }
conv.bufs, conv.shown, conv.left, conv.entering = {}, {}, {}, {}
vim.cmd("silent! %bwipeout!")
conv.open(B) flush()
conv.open(A)           -- load of A pending
conv.open(B) flush()   -- leave A before reply
vim.cmd("buffer "..conv.bufs[A.key]) flush()
ck("first-load interrupted: unread mark", vim.api.nvim_get_current_line(), "════════ new messages ════════")

-- picker / voice order: the sidebar order, the query only filters
local switch = require("zulip.switch")
local names = function(l) return vim.tbl_map(function(r) return r.topic end, l) end
local rows = {
  { name = "s > nvim_old", topic = "nvim_old", n_unread = 0, newest_id = 9 },
  { name = "s > nvim_unread", topic = "nvim_unread", n_unread = 3, newest_id = 1 },
  { name = "s > nvim", topic = "nvim", n_unread = 0, newest_id = 2 },
  { name = "s > other", topic = "other", n_unread = 5, newest_id = 8 },
}
ck("unread first, query filters", names(switch.matches("nvim", rows)), { "nvim", "nvim_unread", "nvim_old" })
rows[3].n_unread = 0
ck("exact name only moves itself first", names(switch.matches("nvim", rows))[1], "nvim")
table.remove(rows, 3)
ck("order is unread then newest", names(switch.matches("nvim", rows)), { "nvim_unread", "nvim_old" })
vim.cmd("cquit " .. (fails > 0 and 1 or 0))
