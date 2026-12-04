local URL = ""

-- true : remove spaces between tokens whenever that cannot merge or change tokens.
-- false: keep a single space wherever the original had whitespace/comments (more conservative).
local TIGHTEN_SPACES = true

local find, sub, byte, rep = string.find, string.sub, string.byte, string.rep

------------------------------------------------------------------------
-- Decimal encoder
------------------------------------------------------------------------

-- Byte -> "\DDD" lookup, built once. gsub resolves table replacements natively,
-- avoiding a Lua function call and string.format per byte.
local ESCAPES = {}
for value = 0, 255 do
    ESCAPES[string.char(value)] = string.format("\\%03d", value)
end

local function encodeDecimalEscapes(code)
    return (code:gsub(".", ESCAPES))
end

------------------------------------------------------------------------
-- Lexer (comments, strings and long brackets are recognised, never guessed)
------------------------------------------------------------------------

local TWO_CHAR_OPS = {
    ["=="] = true, ["~="] = true, ["<="] = true, [">="] = true, [".."] = true,
    ["::"] = true, ["//"] = true, ["+="] = true, ["-="] = true, ["*="] = true,
    ["/="] = true, ["%="] = true, ["^="] = true, ["->"] = true,
}

-- Character pairs that would form a different token (or a comment / long bracket)
-- if the whitespace between them were removed.
local MERGING_PAIRS = { ["--"] = true, ["[["] = true, ["[="] = true }
for op in pairs(TWO_CHAR_OPS) do
    MERGING_PAIRS[op] = true
end

local WORD_CHAR = "[%w_\128-\255]"
local IGNORED_KINDS = { ws = true, comment = true, directive = true }

local function countNewlines(text)
    local count, pos = 0, 1
    while true do
        pos = find(text, "\n", pos, true)
        if not pos then
            return count
        end
        count = count + 1
        pos = pos + 1
    end
end

local function lineAt(source, pos)
    return countNewlines(sub(source, 1, pos - 1)) + 1
end

-- start: index of the opening quote. Returns the index of the closing quote.
local function scanQuoted(source, start, quote)
    local pattern = quote == 34 and '[\\"]' or "[\\']"
    local pos = start + 1
    while true do
        local hit = find(source, pattern, pos)
        if not hit then
            return nil
        end
        if byte(source, hit) == 92 then -- backslash: skip the escaped character
            pos = hit + 2
        else
            return hit
        end
    end
end

-- Luau interpolated string `text {expr} text`. The whole literal is kept as one
-- opaque token; braces and nested strings inside {} are tracked so we find its end.
local function scanInterpolated(source, start)
    local pos, depth = start + 1, 0
    while true do
        local hit = find(source, "[\\`{}\"']", pos)
        if not hit then
            return nil
        end
        local c = byte(source, hit)
        if c == 92 then
            pos = hit + (depth == 0 and 2 or 1)
        elseif depth == 0 then
            if c == 96 then
                return hit
            end
            depth = (c == 123) and 1 or 0
            pos = hit + 1
        elseif c == 123 then
            depth = depth + 1
            pos = hit + 1
        elseif c == 125 then
            depth = depth - 1
            pos = hit + 1
        elseif c == 96 then
            local close = scanInterpolated(source, hit)
            if not close then
                return nil
            end
            pos = close + 1
        elseif c == 34 or c == 39 then
            local close = scanQuoted(source, hit, c)
            if not close then
                return nil
            end
            pos = close + 1
        else
            pos = hit + 1
        end
    end
end

-- Returns { kinds, texts, n } or nil, message, position.
local function tokenize(source)
    local kinds, texts, n = {}, {}, 0
    local len = #source
    local i = 1

    local function push(kind, last)
        n = n + 1
        kinds[n] = kind
        texts[n] = sub(source, i, last)
        i = last + 1
    end

    while i <= len do
        local c = byte(source, i)

        if c == 32 or (c >= 9 and c <= 13) then
            local _, last = find(source, "^%s+", i)
            push("ws", last)

        elseif c == 45 and byte(source, i + 1) == 45 then -- "--"
            local _, openEnd, level = find(source, "^%[(=*)%[", i + 2)
            if openEnd then
                local _, closeEnd = find(source, "]" .. level .. "]", openEnd + 1, true)
                if not closeEnd then
                    return nil, "unterminated long comment", i
                end
                push("comment", closeEnd)
            else
                local lineBreak = find(source, "[\r\n]", i + 2)
                local last = lineBreak and (lineBreak - 1) or len
                push(byte(source, i + 2) == 33 and "directive" or "comment", last) -- "--!strict" etc.
            end

        elseif c == 34 or c == 39 then
            local last = scanQuoted(source, i, c)
            if not last then
                return nil, "unterminated string", i
            end
            push("str", last)

        elseif c == 96 then
            local last = scanInterpolated(source, i)
            if not last then
                return nil, "unterminated interpolated string", i
            end
            push("str", last)

        elseif c == 91 and find(source, "^%[=*%[", i) then
            local _, openEnd, level = find(source, "^%[(=*)%[", i)
            local _, closeEnd = find(source, "]" .. level .. "]", openEnd + 1, true)
            if not closeEnd then
                return nil, "unterminated long string", i
            end
            push("long", closeEnd)

        elseif (c >= 48 and c <= 57) or (c == 46 and find(source, "^%d", i + 1)) then
            local _, last = find(source, "^[%w_%.]+", i)
            push("num", last)

        elseif (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c >= 128 then
            local _, last = find(source, "^[%a_\128-\255][%w_\128-\255]*", i)
            push("word", last)

        else
            local three = sub(source, i, i + 2)
            if three == "..." or three == "..=" then
                push("sym", i + 2)
            elseif TWO_CHAR_OPS[sub(source, i, i + 1)] then
                push("sym", i + 1)
            else
                push("sym", i)
            end
        end
    end

    return { kinds = kinds, texts = texts, n = n }
end

------------------------------------------------------------------------
-- Cleanup
------------------------------------------------------------------------

local function needsSpace(prevKind, prevText, nextText)
    local last, first = sub(prevText, -1), sub(nextText, 1, 1)
    if find(last, WORD_CHAR) and find(first, WORD_CHAR) then
        return true -- would fuse two names/numbers/keywords
    end
    if MERGING_PAIRS[last .. first] then
        return true -- e.g. "- -", "> =", "[ ["
    end
    if prevKind == "num" and first == "." then
        return true -- "1 .. x" must not become "1..x"
    end
    return false
end

local function rebuild(tokens)
    local kinds, texts = tokens.kinds, tokens.texts
    local out, outN = {}, 0
    local stats = { comments = 0, commentBytes = 0, whitespaceBytes = 0 }

    local prevKind, prevText
    local gapAny, gapNewline, gapBytes = false, false, 0
    local forceNewline = false

    for k = 1, tokens.n do
        local kind, text = kinds[k], texts[k]

        if kind == "ws" then
            gapAny = true
            gapBytes = gapBytes + #text
            if not gapNewline and find(text, "[\r\n]") then
                gapNewline = true
            end
        elseif kind == "comment" then
            gapAny = true
            stats.comments = stats.comments + 1
            stats.commentBytes = stats.commentBytes + #text
        else
            local separator = ""
            if outN > 0 then
                if kind == "directive" or forceNewline or gapNewline then
                    separator = "\n"
                elseif gapAny and (not TIGHTEN_SPACES or needsSpace(prevKind, prevText, text)) then
                    separator = " "
                end
            end

            if separator ~= "" then
                outN = outN + 1
                out[outN] = separator
            end
            outN = outN + 1
            out[outN] = text

            if gapBytes > #separator then
                stats.whitespaceBytes = stats.whitespaceBytes + gapBytes - #separator
            end
            prevKind, prevText = kind, text
            forceNewline = (kind == "directive") -- a line comment must end its line
            gapAny, gapNewline, gapBytes = false, false, 0
        end
    end

    stats.whitespaceBytes = stats.whitespaceBytes + gapBytes -- trailing whitespace
    return table.concat(out), stats
end

local function sameCode(a, b)
    local ia, ib = 1, 1
    while true do
        while ia <= a.n and IGNORED_KINDS[a.kinds[ia]] do
            ia = ia + 1
        end
        while ib <= b.n and IGNORED_KINDS[b.kinds[ib]] do
            ib = ib + 1
        end
        if ia > a.n or ib > b.n then
            return ia > a.n and ib > b.n
        end
        if a.kinds[ia] ~= b.kinds[ib] or a.texts[ia] ~= b.texts[ib] then
            return false
        end
        ia, ib = ia + 1, ib + 1
    end
end

-- Returns cleaned, stats  or  nil, reason (caller then keeps the original code).
local function cleanSource(source)
    local original, err, errPos = tokenize(source)
    if not original then
        return nil, ("%s (line %d)"):format(err, lineAt(source, errPos))
    end

    local cleaned, stats = rebuild(original)
    if not cleaned:find("%S") then
        return nil, "no executable code would remain"
    end

    -- Safety net: the cleaned code must contain exactly the same tokens.
    local check = tokenize(cleaned)
    if not check or not sameCode(original, check) then
        return nil, "verification failed (token mismatch after cleanup)"
    end

    stats.lineBreaks = countNewlines(source) - countNewlines(cleaned)
    return cleaned, stats
end

------------------------------------------------------------------------
-- Download
------------------------------------------------------------------------

-- Returns the source code, or nil + error message.
local function fetchSource(url)
    if type(url) ~= "string" or not url:match("^https?://") then
        return nil, "invalid or missing URL"
    end

    local ok, result = pcall(function()
        return game:HttpGet(url)
    end)

    if not ok then
        return nil, "request failed: " .. tostring(result)
    end
    if type(result) ~= "string" then
        return nil, "unexpected response type: " .. type(result)
    end
    if not result:find("%S") then
        return nil, "empty response"
    end
    if result:find("^%s*<") then
        return nil, "response looks like HTML, not Lua code"
    end

    return result
end

------------------------------------------------------------------------
-- Main
------------------------------------------------------------------------

local source, fetchError = fetchSource(URL)
if not source then
    warn("Error downloading the code: " .. fetchError)
    return
end

local cleaned, stats = cleanSource(source)
if not cleaned then
    warn("Cleanup skipped, encoding the original code: " .. stats)
    cleaned, stats = source, nil
end

local runnable = 'loadstring("' .. encodeDecimalEscapes(cleaned) .. '")()'

print("===== SCRIPT READY =====")
print(("Original:        %d bytes"):format(#source))
print(("After cleanup:   %d bytes (%d saved)"):format(#cleaned, #source - #cleaned))
print(("Final (encoded): %d bytes"):format(#runnable))
if stats then
    print(("Comments removed:    %d (%d bytes)"):format(stats.comments, stats.commentBytes))
    print(("Whitespace removed:  %d bytes"):format(stats.whitespaceBytes))
    print(("Line breaks removed: %d"):format(stats.lineBreaks))
end

if typeof(setclipboard) ~= "function" then
    warn("setclipboard is not available in this environment")
    return
end

local copied, copyError = pcall(setclipboard, runnable)
if not copied then
    warn("Failed to copy to clipboard: " .. tostring(copyError))
end
