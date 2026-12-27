---@diagnostic disable: undefined-global, undefined-field
local diff = require("atone.diff")
local api = vim.api

--- The text of undo node `seq` of `buf`, read from a fresh copy of its undo history.
---@param buf integer
---@param seq integer
---@return string[]
local function reference_context(buf, seq)
    if seq < 0 then
        return {}
    end
    local tmp_undo_file = os.tmpname()
    local result
    local tmpbuf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(tmpbuf, 0, -1, false, api.nvim_buf_get_lines(buf, 0, -1, false))
    api.nvim_buf_call(buf, function()
        vim.cmd("silent wundo! " .. tmp_undo_file)
    end)
    api.nvim_buf_call(tmpbuf, function()
        vim.cmd("silent rundo " .. tmp_undo_file)
        vim.cmd("silent undo " .. seq)
        result = api.nvim_buf_get_lines(tmpbuf, 0, -1, false)
    end)
    api.nvim_buf_delete(tmpbuf, { force = true })
    os.remove(tmp_undo_file)
    return result
end

---@param buf integer
---@return integer[]
local function all_seqs(buf)
    local seqs = { 0 }
    local function walk(entries)
        for _, entry in ipairs(entries) do
            seqs[#seqs + 1] = entry.seq
            if entry.alt then
                walk(entry.alt)
            end
        end
    end
    walk(vim.fn.undotree(buf).entries)
    return seqs
end

---@param buf integer
local function assert_all_nodes_match(buf)
    for _, seq in ipairs(all_seqs(buf)) do
        assert.are.same(reference_context(buf, seq), diff.get_context_by_seq(buf, seq), "undo node " .. seq)
    end
end

--- How many times `f` copies an undo history (each copy goes through a temp file).
---@param f function
---@return integer
local function count_copies(f)
    local tmpname, n = os.tmpname, 0
    os.tmpname = function()
        n = n + 1
        return tmpname()
    end
    local ok, err = pcall(f)
    os.tmpname = tmpname
    assert(ok, err)
    return n
end

---@param undolevels integer
---@return integer
local function new_buf(undolevels)
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].undolevels = undolevels
    api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two", "three", "four", "five" })
    return buf
end

--- Make a change to `buf` in a new undo node.
local function edit(buf, start, end_, lines)
    api.nvim_buf_call(buf, function()
        vim.bo.undolevels = vim.bo.undolevels -- close the previous undo block
    end)
    api.nvim_buf_set_lines(buf, start, end_, false, lines)
end

--- What atone does on refresh: read the current undo node and its parent.
---@param buf integer
---@return integer copies
local function refresh(buf)
    local cur = vim.fn.undotree(buf).seq_cur
    return count_copies(function()
        diff.get_context_by_seq(buf, cur)
        diff.get_context_by_seq(buf, cur - 1)
    end)
end

describe("get_context_by_seq", function()
    before_each(function()
        require("atone").setup({ ui = { branch_symbols = false } })
    end)

    it("returns the text of every undo node", function()
        for i = 1, 9 do
            vim.cmd("noswapfile edit tests/test" .. i) -- other specs open the same fixtures concurrently
            local buf = api.nvim_get_current_buf()
            vim.cmd("silent rundo tests/test" .. i .. ".undo")
            assert_all_nodes_match(buf)
            vim.cmd("bwipeout!")
        end
    end)

    it("returns nothing for a negative undo node", function()
        assert.are.same({}, diff.get_context_by_seq(new_buf(100), -1))
    end)

    it("copies the undo history only once while browsing it", function()
        vim.cmd("noswapfile edit tests/test9")
        local buf = api.nvim_get_current_buf()
        vim.cmd("silent rundo tests/test9.undo")
        local seqs = all_seqs(buf)
        local copies = count_copies(function()
            for _, seq in ipairs(seqs) do
                diff.get_context_by_seq(buf, seq)
            end
            for i = #seqs, 1, -1 do
                diff.get_context_by_seq(buf, seqs[i])
            end
        end)
        assert.are.equal(1, copies)
        vim.cmd("bwipeout!")
    end)

    it("keeps up with edits, undo and new branches without copying the history again", function()
        local buf = new_buf(100)
        for i = 1, 5 do
            edit(buf, i - 1, i, { "edit " .. i })
        end
        refresh(buf)

        edit(buf, 0, 1, { "changed" })
        assert.are.equal(0, refresh(buf))
        edit(buf, 2, 2, { "inserted", "lines" })
        assert.are.equal(0, refresh(buf))
        edit(buf, 3, 5, {})
        assert.are.equal(0, refresh(buf))
        api.nvim_buf_call(buf, function()
            vim.cmd("silent undo 4")
        end)
        assert.are.equal(0, refresh(buf))
        edit(buf, 0, -1, { "a new branch" })
        assert.are.equal(0, refresh(buf))
        edit(buf, 0, -1, { "a", "whole", "new", "text" })
        assert.are.equal(0, refresh(buf))

        assert_all_nodes_match(buf)
    end)

    it("copies the history again when it changes in other ways", function()
        local buf = new_buf(100)
        edit(buf, 0, 1, { "edit" })
        refresh(buf)

        edit(buf, 1, 2, { "joined" })
        assert.are.equal(0, refresh(buf))
        api.nvim_buf_call(buf, function()
            vim.cmd("undojoin")
            api.nvim_buf_set_lines(buf, 2, 3, false, { "into one undo node" })
        end)
        assert.are.equal(1, refresh(buf))
        edit(buf, 3, 4, { "two edits" })
        edit(buf, 4, 5, { "between refreshes" })
        assert.are.equal(1, refresh(buf))

        assert_all_nodes_match(buf)
    end)

    it("drops the same old undo nodes as the buffer once 'undolevels' is reached", function()
        local buf = new_buf(3)
        refresh(buf)
        local copies = 0
        for i = 1, 6 do
            edit(buf, 0, 1, { "edit " .. i })
            copies = copies + refresh(buf)
        end
        assert.are.equal(0, copies)
        assert_all_nodes_match(buf)
    end)

    it("notices when `:rundo` replaces the history", function()
        local function buf_with(texts)
            local buf = new_buf(100)
            for _, text in ipairs(texts) do
                edit(buf, 0, -1, { text })
            end
            return buf
        end
        local buf = buf_with({ "a", "x" })
        diff.get_context_by_seq(buf, 0)
        local other = buf_with({ "q", "r", "x" })
        local undo_file = os.tmpname()
        api.nvim_buf_call(other, function()
            vim.cmd("silent wundo! " .. undo_file)
        end)
        local tick = api.nvim_buf_get_changedtick(buf)
        api.nvim_buf_call(buf, function()
            vim.cmd("silent rundo " .. undo_file)
        end)
        os.remove(undo_file)
        assert.are.equal(tick, api.nvim_buf_get_changedtick(buf)) -- the case this test is about
        assert.are.same({ "q" }, diff.get_context_by_seq(buf, 2))
        assert_all_nodes_match(buf)
    end)

    it("frees its buffer when the buffer it mirrors is unloaded", function()
        local buf = new_buf(100)
        edit(buf, 0, 1, { "edit" })
        diff.get_context_by_seq(buf, 0)
        local n_bufs = #api.nvim_list_bufs()
        api.nvim_buf_delete(buf, { force = true })
        assert.are.equal(n_bufs - 2, #api.nvim_list_bufs())
    end)
end)
