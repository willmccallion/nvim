--- A read-only copy of a file as it is now, which the changes panel previews so a file
--- under review can't be edited by accident. It follows the file: unsaved edits to it
--- in nvim, and writes to it on disk, from nvim or from anything else.

local file_buffers = require("plugins.editor.git_changes.file_buffers")
local git = require("plugins.editor.git_changes.git")

local M = {}

--- A write often comes as several events, or as a new file renamed over the old one, so
--- the copy rereads the file once its folder has been quiet this long.
local SETTLE_MS = 100

--- The file as nvim would write it when it has unsaved edits there, else as it is on
--- disk, or "" once it is gone.
---@param path string
---@return string
local function current_text(path)
	local buf = file_buffers.buffer_named(path)
	if buf and vim.bo[buf].modified then
		return git.text_of(buf)
	end
	local file = io.open(path, "rb")
	if not file then
		return ""
	end
	local text = file:read("a")
	file:close()
	return text
end

--- Reads the file into the copy again, keeping each window's view of it.
---@param copy integer
---@param path string
---@return boolean # whether the text changed
local function reread(copy, path)
	local text = current_text(path)
	if text == git.text_of(copy) then
		return false
	end
	local views = {}
	for _, win in ipairs(vim.fn.win_findbuf(copy)) do
		views[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
	end
	file_buffers.set_read_only_text(copy, text)
	for win, view in pairs(views) do
		vim.api.nvim_win_call(win, function()
			vim.fn.winrestview(view)
		end)
	end
	return true
end

--- Watches the file's folder rather than the file, since a file replaced by a rename
--- is a new file that a watch on the old one never hears about.
---@param path string
---@param on_write fun()
---@return uv.uv_fs_event_t? watcher, nil when the folder can't be watched, which it reports
---@return uv.uv_timer_t? settle
local function watch_folder(path, on_write)
	local watcher, settle = assert(vim.uv.new_fs_event()), assert(vim.uv.new_timer())
	local name = vim.fs.basename(path)
	local ok, err = watcher:start(vim.fs.dirname(path), {}, function(watch_err, changed)
		if watch_err then
			vim.schedule(function()
				vim.notify(
					("The preview of %s stopped following writes to it: %s"):format(path, watch_err),
					vim.log.levels.WARN
				)
			end)
		elseif changed == name then
			settle:stop()
			settle:start(SETTLE_MS, 0, vim.schedule_wrap(on_write))
		end
	end)
	if not ok then
		vim.notify(("The preview of %s won't follow writes to it: %s"):format(path, err), vim.log.levels.WARN)
		watcher:close()
		settle:close()
		return nil, nil
	end
	return watcher, settle
end

--- Keeps copy up to date with the file at path until copy is wiped.
---@param copy integer
---@param path string
---@param on_change fun(copy: integer)
local function follow(copy, path, on_change)
	local function update()
		if vim.api.nvim_buf_is_valid(copy) and reread(copy, path) then
			on_change(copy)
		end
	end
	local edits = vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		desc = "Show unsaved edits to a file in the changes panel's copy of it",
		callback = function(ev)
			if vim.api.nvim_buf_get_name(ev.buf) == path then
				update()
			end
		end,
	})
	local watcher, settle = watch_folder(path, update)
	vim.api.nvim_create_autocmd("BufWipeout", {
		desc = "Stop following the file once its copy is gone",
		buffer = copy,
		once = true,
		callback = function()
			vim.api.nvim_del_autocmd(edits)
			if watcher and settle then
				watcher:close()
				settle:close()
			end
		end,
	})
end

--- The copy named name of the file at path, made and followed the first time; on_change
--- runs after each change to the file shows in it.
---@param path string
---@param name string
---@param on_change fun(copy: integer)
---@return integer
function M.open(path, name, on_change)
	local existing = file_buffers.buffer_named(name)
	if existing then
		return existing
	end
	local copy = file_buffers.read_only_buffer(name, path, current_text(path))
	follow(copy, path, on_change)
	return copy
end

return M
