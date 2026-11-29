-- Load file
local path = arg[0] or ""
if path:sub(1) == "-" then
    path = ""
    table.insert(arg, 0, "")
end
if #path > 0 and path:sub(-1) ~= "/" then
    path = path .. "/"
end
local entry_point = {
    "main.lua",
    "main.ljbc",
    "main.luac",
}
local code
for i = 1, #entry_point do
    local fullpath = path .. entry_point[i]
    local chunk, err = loadfile(fullpath)
    if chunk then
        code = chunk
        arg[0] = fullpath
        break
    end
    if (err or ""):sub(1, 12) ~= "cannot open " then
        return err
    end
end
if not code then
    return "sgr_init: Can't find any entry point file(main.lua or main.ljbc or main.luac)"
end
local ok, err = xpcall(code, debug.traceback)
if not ok then
    return err
end
return true
