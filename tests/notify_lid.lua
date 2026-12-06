-- A closed lid skips the urgent notice (desktop notification and sound); an open lid shows it.
vim.opt.rtp:prepend(".")
local notify = require("zulip.notify")
local shown = 0
notify.show_now = function() shown = shown + 1 end
package.loaded["zulip.voice"] = { log = function() end }
for _, case in ipairs({ { closed = true, want = 0 }, { closed = false, want = 1 } }) do
    shown = 0
    notify.lid_closed = function(cb) cb(case.closed) end
    notify.show("t", "b", "topic")
    assert(shown == case.want, ("lid closed=%s: shown %d, want %d"):format(tostring(case.closed), shown, case.want))
end
print("notify_lid ok")
