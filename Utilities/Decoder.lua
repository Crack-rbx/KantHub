local Source=""

local DECIMAL_TO_CHAR = {}
for n = 0, 255 do
    local ch = string.char(n)
    DECIMAL_TO_CHAR[tostring(n)] = ch
    DECIMAL_TO_CHAR[string.format("%02d", n)] = ch
    DECIMAL_TO_CHAR[string.format("%03d", n)] = ch
end

local function decodeDecimalEscapes(code)
    return (code:gsub("\\(%d%d?%d?)", DECIMAL_TO_CHAR))
end

local decoded = decodeDecimalEscapes(source)

print("===== DECODED CODE =====")
setclipboard(decoded)
