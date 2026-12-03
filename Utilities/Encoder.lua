local URL = ""

local function encodeDecimalEscapes(code)
    return (code:gsub(".", function(ch)
        return string.format("\\%03d", string.byte(ch))
    end))
end

local ok, source = pcall(function()
    return game:HttpGet(URL)
end)

if not ok or type(source) ~= "string" or source == "" then
    warn("Error downloading the code:" .. tostring(source))
    return
end

local encoded = encodeDecimalEscapes(source)
local runnable = 'loadstring("' .. encoded .. '")()'

print("===== SCRIPT READY =====")
print(("Original: %d bytes | Final: %d bytes"):format(#source, #runnable))
setclipboard(runnable)
