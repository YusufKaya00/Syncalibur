-- don't (
--[[ block it's (
]]
--[==[ ]] ( ]==]
local s = [[ it's { ]]
local t = { a = "it's (", b = 'say "hi" {', c = [=[ ]] ( ]=] }
print(#t, 7 // 2, t[s])
