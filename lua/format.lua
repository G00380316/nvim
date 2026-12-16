---Formatting files with the tool the project uses instead of the language
---server's plainer formatting. TypeScript, TSX, JavaScript, JSX, JSON, CSS and
---HTML: Biome when the project has a biome.json, otherwise Prettier (its own copy
---first). Python: Ruff. Lua: StyLua. Shell: shfmt. Saving a file runs it; `:Format` runs it by hand. A file
---of another kind, or no formatter at all, falls back to the language server.
local M = {}

local filetypes = {
    typescript = true, typescriptreact = true, javascript = true, javascriptreact = true,
    json = true, jsonc = true, css = true, scss = true, html = true,
    python = true, lua = true, sh = true, bash = true,
}

-- The tools for languages that have just one, and the install they are offered.
local single = {
    lua = { exe = "stylua", reason = "formatting Lua", args = function(file) return { "--stdin-filepath", file, "-" } end },
    sh = { exe = "shfmt", reason = "formatting shell scripts", args = function(file) return { "-filename", file } end },
    bash = { exe = "shfmt", reason = "formatting shell scripts", args = function(file) return { "-filename", file } end },
}

local function find_up(start, names)
    return vim.fs.find(names, { path = start, upward = true, limit = 1 })[1]
end

---The command that formats `file`'s text from stdin, and what it is called.
---@param file string
---@return string[]? command
---@return string? name
function M.command_for(file)
    local dir = vim.fs.dirname(file)
    local function local_bin(name)
        local found = find_up(dir, { "node_modules/.bin/" .. name })
        if found then return found end
        if vim.fn.executable(name) == 1 then return name end
    end

    local bufnr = vim.fn.bufnr(file)
    local filetype = bufnr > 0 and vim.bo[bufnr].filetype or vim.filetype.match({ filename = file }) or ""
    local one = single[filetype]
    if one then
        local bin = local_bin(one.exe)
        if bin then
            local command = { bin }
            vim.list_extend(command, one.args(file))
            return command, one.exe
        end
        return
    end
    if filetype == "python" then
        -- Ruff reads the project's own settings (pyproject.toml, ruff.toml).
        local ruff = local_bin("ruff")
        if ruff then return { ruff, "format", "--stdin-filename", file, "-" }, "ruff" end
        return
    end

    local biome_config = find_up(dir, { "biome.json", "biome.jsonc" })
    if biome_config then
        local bin = local_bin("biome")
        if bin then return { bin, "format", "--stdin-file-path=" .. file }, "biome" end
    end
    local prettier = local_bin("prettier")
    if prettier then return { prettier, "--stdin-filepath", file }, "prettier" end
end

---Replace the buffer's text with `formatted`, changing only the lines that
---differ. The cursor stays on the same text and on the same row of the screen,
---so a save does not make the view jump.
local function apply(buf, formatted)
    local old = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
    if old == formatted then return end
    local hunks = vim.diff(old, formatted, { result_type = "indices", algorithm = "histogram" })
    local new_lines = vim.split(formatted:gsub("\n$", ""), "\n", { plain = true })

    -- Where the cursor is, as a mark that moves with the text around it.
    local win = vim.fn.bufwinid(buf)
    local namespace = vim.api.nvim_create_namespace("FormatCursor")
    local mark, view
    if win ~= -1 then
        view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
        local row = math.min(view.lnum, vim.api.nvim_buf_line_count(buf)) - 1
        mark = vim.api.nvim_buf_set_extmark(buf, namespace, row, 0, {})
    end

    for i = #hunks, 1, -1 do
        local start_a, count_a, start_b, count_b = unpack(hunks[i])
        local replacement = vim.list_slice(new_lines, start_b, start_b + count_b - 1)
        -- A hunk that only deletes reports its position as the line before it.
        local first = count_a == 0 and start_a or start_a - 1
        vim.api.nvim_buf_set_lines(buf, first, first + count_a, false, replacement)
    end

    if mark then
        local position = vim.api.nvim_buf_get_extmark_by_id(buf, namespace, mark, {})
        vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
        if position[1] then
            local lnum = math.min(position[1] + 1, vim.api.nvim_buf_line_count(buf))
            -- The row the cursor was on stays the row it is on.
            local offset = view.lnum - view.topline
            view.topline = math.max(1, lnum - offset)
            view.lnum = lnum
            view.col = math.min(view.col, #(vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""))
            pcall(vim.api.nvim_win_call, win, function() vim.fn.winrestview(view) end)
        end
    end
end

---Format a buffer. Returns true when a formatter handled it (even if nothing
---changed), false when there is none to use and the caller should fall back.
---@param buf? integer
---@param opts? { quiet?: boolean }
---@return boolean
function M.run(buf, opts)
    buf = buf or vim.api.nvim_get_current_buf()
    opts = opts or {}
    local file = vim.api.nvim_buf_get_name(buf)
    if not filetypes[vim.bo[buf].filetype] or file == "" or vim.bo[buf].buftype ~= "" then return false end

    local command, name = M.command_for(file)
    if not command then
        local filetype = vim.bo[buf].filetype
        local tool, reason = "prettier", "formatting TypeScript, JavaScript, CSS and JSON"
        if filetype == "python" then
            tool, reason = "ruff", "formatting Python"
        elseif single[filetype] then
            tool, reason = single[filetype].exe, single[filetype].reason
        end
        if not opts.quiet and vim.fn.executable(tool) == 0 and not vim.g["format_offered_" .. tool] then
            vim.g["format_offered_" .. tool] = true
            require("deps").ensure(tool, { reason = reason })
        end
        return false
    end

    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n"
    local result = vim.system(command, { stdin = text, text = true, cwd = vim.fs.dirname(file) }):wait(8000)
    if result.code ~= 0 or (result.stdout or "") == "" then
        -- A file with a syntax error cannot be formatted: leave it as it is.
        local first = vim.split(vim.trim(result.stderr or ""), "\n", { plain = true })[1] or ""
        vim.notify(("%s could not format this file: %s"):format(name, first), vim.log.levels.WARN, { title = "Format" })
        return true
    end
    apply(buf, result.stdout)
    return true
end

---For BufWritePre: format with the project's tool, else the language server.
---One or the other, never both (the server would undo the tool's style).
---@param buf integer
function M.on_write(buf, has_lsp)
    if M.run(buf) then return end
    if has_lsp then pcall(vim.lsp.buf.format, { async = false, bufnr = buf }) end
end

function M.setup()
    vim.api.nvim_create_user_command("Format", function()
        if not M.run(0, { quiet = false }) then
            local ok = pcall(vim.lsp.buf.format, { async = false })
            if not ok then vim.notify("Nothing to format this file with", vim.log.levels.INFO, { title = "Format" }) end
        end
    end, { desc = "Format this file (Prettier or Biome for web files, Ruff for Python, StyLua for Lua, shfmt for shell, else the language server)" })
end

return M
