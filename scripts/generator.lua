local api = vim.api
local fn = vim.fn
local loop = vim.uv or vim.loop

vim.opt.termguicolors = true
vim.opt.eventignore = 'all'

local injected_rtp = vim.env.MEOW_RTP
if injected_rtp and injected_rtp ~= "" then
    local paths = vim.split(injected_rtp, ',')
    for _, p in ipairs(paths) do vim.opt.rtp:append(p) end
else
    local packpaths = vim.split(vim.o.packpath, ',')
    for _, pp in ipairs(packpaths) do
        local real_pp = loop.fs_realpath(pp) or pp
        for _, p in ipairs(fn.glob(real_pp .. '/pack/*/start/*', true, true)) do vim.opt.rtp:append(p) end
        for _, p in ipairs(fn.glob(real_pp .. '/pack/*/opt/*', true, true)) do vim.opt.rtp:append(p) end
    end
end

local theme = vim.env.MEOW_THEME or "habamax"
if not pcall(vim.cmd, 'colorscheme ' .. theme) then
    vim.cmd('colorscheme habamax')
end

if vim.fn.exists("g:syntax_on") == 0 then vim.cmd('syntax on') end
vim.cmd('silent! filetype detect')

local ft = vim.bo.filetype
if ft and ft ~= "" then
    vim.b.current_syntax = nil
    pcall(vim.cmd, 'runtime! syntax/' .. ft .. '.vim')
end

local bufnr = api.nvim_get_current_buf()
local nlines = api.nvim_buf_line_count(bufnr)
local line_lens = {}
do
    local all = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    for i, l in ipairs(all) do line_lens[i] = #l end
end

-- Neovim's treesitter highlighter only ever draws "ephemeral" extmarks during
-- an actual screen redraw (on_win/on_line decoration-provider callbacks), so
-- they can't be read back afterwards with nvim_buf_get_extmarks(). Query the
-- syntax tree directly instead and resolve captures to highlight groups the
-- same way vim.treesitter.highlighter itself does (TSHighlighterQuery:get_hl_from_capture),
-- so headless output matches what an attached buffer shows.
local captures = {}
local line_has_ts = {}
local hl_exists_cache = {}
local function resolve_hlgroup(hlgroup)
    local cached = hl_exists_cache[hlgroup]
    if cached ~= nil then return cached end
    local hl = api.nvim_get_hl(0, { name = hlgroup, link = false })
    local exists = next(hl) ~= nil
    hl_exists_cache[hlgroup] = exists
    return exists
end

local ok_parser, parser = pcall(vim.treesitter.get_parser, bufnr)
if ok_parser and parser then
    local ok_parse = pcall(function() parser:parse(true) end)
    if ok_parse then
        parser:for_each_tree(function(tstree, ltree)
            local lang = ltree:lang()
            local ok_query, query = pcall(vim.treesitter.query.get, lang, 'highlights')
            if ok_query and query then
                local root = tstree:root()
                local rsrow, _, rerow, _ = root:range()
                local seq = 0
                for id, node, metadata in query:iter_captures(root, bufnr, rsrow, rerow + 1) do
                    local capture = query.captures[id]
                    -- Matches vim.treesitter.highlighter's own resolution: a
                    -- leading "_" means "don't highlight" (predicate-only
                    -- capture), and Neovim resolves "@capture.lang" against
                    -- its own built-in fallback chain internally, so no
                    -- manual "try unsuffixed" retry is needed here. Captures
                    -- like @spell/@nospell/@conceal legitimately resolve to
                    -- an empty definition (they aren't colors, just
                    -- spellcheck/conceal metadata) - skip those so they
                    -- can't blank out a real color painted underneath them.
                    if not vim.startswith(capture, '_') then
                        local hlgroup = '@' .. capture .. '.' .. lang
                        if resolve_hlgroup(hlgroup) then
                            local srow, scol, erow, ecol = node:range()
                            local prio = tonumber(metadata and metadata.priority) or 100
                            seq = seq + 1
                            table.insert(captures, { srow, scol, erow, ecol, hlgroup, prio, seq })
                            for row = srow, erow do
                                line_has_ts[row + 1] = true
                            end
                        end
                    end
                end
            end
        end)
    end
end

-- Stable sort: same priority keeps query order, so a later (usually more
-- specific, e.g. @function over @variable) capture wins on overlap, just
-- like the real highlighter.
table.sort(captures, function(a, b)
    if a[6] ~= b[6] then return a[6] < b[6] end
    return a[7] < b[7]
end)

local col_hl = {}
for i = 1, nlines do col_hl[i] = {} end

local function paint(row1, scol, ecol, hlgroup)
    local arr = col_hl[row1]
    if not arr then return end
    for c = scol + 1, ecol do arr[c] = hlgroup end
end

for _, cap in ipairs(captures) do
    local srow, scol, erow, ecol, hlgroup = cap[1], cap[2], cap[3], cap[4], cap[5]
    if srow == erow then
        paint(srow + 1, scol, ecol, hlgroup)
    else
        for row = srow, erow do
            local a = (row == srow) and scol or 0
            local b = (row == erow) and ecol or (line_lens[row + 1] or 0)
            paint(row + 1, a, b, hlgroup)
        end
    end
end

local hl_cache_by_name = {}
local function get_ansi_by_name(hlgroup)
    if not hlgroup then return "" end
    if hl_cache_by_name[hlgroup] then return hl_cache_by_name[hlgroup] end
    local hl = api.nvim_get_hl(0, { name = hlgroup, link = false })
    local parts = {}
    if hl.bold then table.insert(parts, "1") end
    if hl.italic then table.insert(parts, "3") end
    local function rgb(c) return bit.rshift(c, 16), bit.band(bit.rshift(c, 8), 0xFF), bit.band(c, 0xFF) end
    if hl.fg then local r, g, b = rgb(hl.fg); table.insert(parts, string.format("38;2;%d;%d;%d", r, g, b)) end
    if hl.bg then local r, g, b = rgb(hl.bg); table.insert(parts, string.format("48;2;%d;%d;%d", r, g, b)) end
    local code = (#parts == 0) and "" or ("\27[" .. table.concat(parts, ";") .. "m")
    hl_cache_by_name[hlgroup] = code
    return code
end

-- Legacy (non-treesitter) fallback for lines/files with no syntax tree at
-- all, e.g. filetypes with no installed parser.
local hl_cache_by_id = {}
local function get_ansi_by_id(hl_id)
    if not hl_id or hl_id <= 0 then return "" end
    if hl_cache_by_id[hl_id] then return hl_cache_by_id[hl_id] end
    local hl = api.nvim_get_hl(0, { id = hl_id, link = false })
    if (not hl.fg and not hl.bg) then hl = api.nvim_get_hl(0, { id = hl_id, link = true }) end
    local parts = {}
    if hl.bold then table.insert(parts, "1") end
    if hl.italic then table.insert(parts, "3") end
    local function rgb(c) return bit.rshift(c, 16), bit.band(bit.rshift(c, 8), 0xFF), bit.band(c, 0xFF) end
    if hl.fg then local r, g, b = rgb(hl.fg); table.insert(parts, string.format("38;2;%d;%d;%d", r, g, b)) end
    if hl.bg then local r, g, b = rgb(hl.bg); table.insert(parts, string.format("48;2;%d;%d;%d", r, g, b)) end
    local code = (#parts == 0) and "" or ("\27[" .. table.concat(parts, ";") .. "m")
    hl_cache_by_id[hl_id] = code
    return code
end

local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
local output = {}

for i, line in ipairs(lines) do
    if #line == 0 then
        table.insert(output, "")
    elseif line_has_ts[i] then
        local buffer = {}
        local arr = col_hl[i]
        local last_hl = nil
        local chunk_start = 1
        for col = 1, #line do
            local hlg = arr[col]
            if hlg ~= last_hl then
                if col > chunk_start then
                    if last_hl then table.insert(buffer, get_ansi_by_name(last_hl)) end
                    table.insert(buffer, string.sub(line, chunk_start, col - 1))
                    if last_hl then table.insert(buffer, "\27[0m") end
                end
                chunk_start = col
                last_hl = hlg
            end
        end
        if last_hl then table.insert(buffer, get_ansi_by_name(last_hl)) end
        table.insert(buffer, string.sub(line, chunk_start))
        if last_hl then table.insert(buffer, "\27[0m") end
        table.insert(output, table.concat(buffer))
    else
        local buffer = {}
        local last_id = -1
        local chunk_start = 1
        for col = 1, #line do
            local id = fn.synID(i, col, 1)
            if id ~= last_id then
                if col > chunk_start then
                    if last_id > 0 then table.insert(buffer, get_ansi_by_id(last_id)) end
                    table.insert(buffer, string.sub(line, chunk_start, col - 1))
                end
                chunk_start = col
                last_id = id
            end
        end
        if last_id > 0 then table.insert(buffer, get_ansi_by_id(last_id)) end
        table.insert(buffer, string.sub(line, chunk_start))
        table.insert(buffer, "\27[0m")
        table.insert(output, table.concat(buffer))
    end
end

io.stdout:write(table.concat(output, "\n"))
io.stdout:write("\n")
vim.cmd('qa!')
