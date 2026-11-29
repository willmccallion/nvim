--- The open panel and its preview: everything that depends on the panel's state.

local changes = require("plugins.editor.git_changes.changes")
local file_buffers = require("plugins.editor.git_changes.file_buffers")
local folds = require("plugins.editor.git_changes.folds")
local git = require("plugins.editor.git_changes.git")
local gitsigns_base = require("plugins.editor.git_changes.gitsigns_base")
local live_copy = require("plugins.editor.git_changes.live_copy")
local render = require("plugins.editor.git_changes.render")
local staging = require("plugins.editor.git_changes.staging")
local tint = require("plugins.editor.git_changes.tint")

local M = {}

local ns = vim.api.nvim_create_namespace("git-changes")

--- Evaluated on every redraw, so they follow the cursor and the scrolling. nvim makes
--- the window being drawn the current one while a %{} item is evaluated.
local PREVIEW_BAR = "%{%v:lua.require'plugins.editor.git_changes.panel'.preview_bar()%}"
local LIST_STATUS = "%{%v:lua.require'plugins.editor.git_changes.panel'.list_status()%}"
local edits_group = vim.api.nvim_create_augroup("git-changes-edits", { clear = true })

---@class Panel
---@field buf integer
---@field win integer
---@field root string
---@field width integer
---@field target_win integer the window files open in
---@field files_by_line table<integer, ChangedFile>
---@field shown_file ChangedFile? the file the target window was last given
---@field origin_buf integer the buffer the panel was opened from, shown again on close
---@field origin_view vim.fn.winsaveview.ret its view at the time
---@field since Since? nil for the uncommitted changes
---@field ready boolean false until gitsigns diffs against the panel's base, so no preview attaches early
---@field bases table<integer, BaseText> by buffer, each one tinted, to tint again as it changes
---@field hunks table<integer, GitHunk[]> by buffer, each one's changes as last drawn

---@class BaseText
---@field text string the file as the panel's base commit has it
---@field lines string[] the same, split into lines

---@type Panel?
local panel = nil

---@param content PanelContent
local function draw(content)
	assert(panel, "draw needs an open panel")
	local cursor_line = vim.api.nvim_win_get_cursor(panel.win)[1]
	local file_under_cursor = panel.files_by_line[cursor_line]

	vim.bo[panel.buf].modifiable = true
	vim.api.nvim_buf_set_lines(panel.buf, 0, -1, false, content.lines)
	vim.bo[panel.buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(panel.buf, ns, 0, -1)
	for _, mark in ipairs(content.marks) do
		vim.api.nvim_buf_set_extmark(panel.buf, ns, mark.row, mark.col_start, {
			end_col = mark.col_end,
			hl_group = mark.group,
		})
	end
	panel.files_by_line = content.files_by_line

	local line = render.line_of(content.files_by_line, file_under_cursor and file_under_cursor.path) or 1
	vim.api.nvim_win_set_cursor(panel.win, { line, 0 })
end

local function refresh()
	if not panel then
		return
	end
	local files = changes.list(panel.root, panel.since)
	if files then
		draw(render.content(files, changes.title_of(panel.since)))
	end
end

--- The window files open in: the one the panel was opened from while it lasts,
--- then any other window in the tabpage, then a new split on the right.
---@return integer
local function target_window()
	assert(panel, "target_window needs an open panel")
	local tabpage_wins = vim.api.nvim_tabpage_list_wins(0)
	if
		vim.api.nvim_win_is_valid(panel.target_win)
		and panel.target_win ~= panel.win
		and vim.list_contains(tabpage_wins, panel.target_win)
	then
		return panel.target_win
	end
	for _, win in ipairs(tabpage_wins) do
		if win ~= panel.win and vim.api.nvim_win_get_config(win).relative == "" then
			return win
		end
	end
	local placeholder = vim.api.nvim_create_buf(false, true)
	vim.bo[placeholder].bufhidden = "wipe"
	local win = vim.api.nvim_open_win(placeholder, false, { split = "right", win = -1 })
	vim.api.nvim_win_set_config(panel.win, { width = panel.width })
	return win
end

--- ]h and [h in a read-only copy, which gitsigns does not attach to: the first
--- line of the next or previous change.
---@param buf integer
---@param hunks GitHunk[]
local function map_hunk_motions(buf, hunks)
	local starts = {}
	for _, hunk in ipairs(hunks) do
		if hunk.added.count > 0 then
			table.insert(starts, hunk.added.start)
		end
	end
	local function go(forward)
		local line = vim.api.nvim_win_get_cursor(0)[1]
		local target
		for _, start in ipairs(starts) do
			if forward and start > line and not target then
				target = start
			elseif not forward and start < line then
				target = start
			end
		end
		if target then
			vim.api.nvim_win_set_cursor(0, { target, 0 })
		end
	end
	local next_hunk, prev_hunk = require("plugins.editor.motion_repeat").pair(function()
		go(true)
	end, function()
		go(false)
	end)
	vim.keymap.set("n", "]h", next_hunk, { buffer = buf, desc = "Git go to next changed hunk" })
	vim.keymap.set("n", "[h", prev_hunk, { buffer = buf, desc = "Git go to previous changed hunk" })
end

--- Collapses the file to its changes and puts the cursor on the first one.
---@param win integer
---@param buf integer
---@param hunks GitHunk[]
local function focus_changes(win, buf, hunks)
	folds.collapse(win, buf, hunks)
	if #hunks == 0 then
		return
	end
	vim.api.nvim_win_set_cursor(win, { math.max(hunks[1].added.start, 1), 0 })
	vim.api.nvim_win_call(win, function()
		vim.cmd("normal! zz")
	end)
end

---@param file ChangedFile
---@return string
local function buffer_name_of(file)
	assert(panel, "buffer_name_of needs an open panel")
	if file.status == "D" then
		return file_buffers.deleted_buffer_name(file)
	end
	if changes.shows_copies(panel.since) then
		return file_buffers.copy_buffer_name(changes.end_name(panel.since.to), file)
	end
	return file_buffers.live_copy_name(file)
end

---@param file ChangedFile
---@return string
local function real_path_of(file)
	assert(panel, "real_path_of needs an open panel")
	return vim.fs.joinpath(panel.root, file.path)
end

--- Whether buf shows file: its preview, or the real file opened from there for editing.
---@param buf integer
---@param file ChangedFile
---@return boolean
local function shows_file(buf, file)
	assert(panel, "shows_file needs an open panel")
	local name = vim.api.nvim_buf_get_name(buf)
	return name == buffer_name_of(file) or (panel.bases[buf] ~= nil and name == real_path_of(file))
end

--- Remembers the file as the panel's base has it, to draw buf's changes against.
---@param buf integer
---@param text string
---@return BaseText
local function remember_base(buf, text)
	assert(panel, "remember_base needs an open panel")
	panel.bases[buf] = { text = text, lines = vim.split(text, "\n", { plain = true }) }
	return panel.bases[buf]
end

--- Draws a read-only copy's changes against base, with the signs gitsigns would draw
--- were it attached to the copy, and ]h and [h to visit them.
---@param copy integer
---@param base BaseText
---@return GitHunk[]
local function draw_copy_changes(copy, base)
	assert(panel, "draw_copy_changes needs an open panel")
	local hunks = git.hunks_against(base.text, copy)
	panel.hunks[copy] = hunks
	tint.show(copy, hunks, base.lines, true)
	map_hunk_motions(copy, hunks)
	return hunks
end

--- Draws a live copy's changes again after the file changed, folding each window on it.
---@param copy integer
local function redraw_live_copy(copy)
	local base = panel and panel.bases[copy]
	if not base then
		return
	end
	local hunks = draw_copy_changes(copy, base)
	for _, win in ipairs(vim.fn.win_findbuf(copy)) do
		folds.collapse(win, copy, hunks)
	end
end

--- Keeps a real file's before and after up to date while it is edited in the review.
---@param buf integer
local function retint_on_edits(buf)
	if #vim.api.nvim_get_autocmds({ group = edits_group, buffer = buf }) > 0 then
		return
	end
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		desc = "Show the edited file's changes against the panel's base",
		group = edits_group,
		buffer = buf,
		callback = function()
			local base = panel and panel.bases[buf]
			if base then
				panel.hunks[buf] = git.hunks_against(base.text, buf)
				tint.show(buf, panel.hunks[buf], base.lines, false)
			end
		end,
	})
end

local map_preview_keys, map_live_copy_keys

--- Shows a preview's read-only buffer in win, with the bar above it. The bar is local to
--- the buffer there, so it goes when the buffer is wiped, never reaching a real file.
---@param win integer
---@param buf integer
local function show_preview_buffer(win, buf)
	vim.api.nvim_win_set_buf(win, buf)
	vim.wo[win][0].winbar = PREVIEW_BAR
end

---@param win integer
---@param file ChangedFile
local function show_deleted_file(win, file)
	assert(panel, "show_deleted_file needs an open panel")
	local buf = file_buffers.deleted_file_buffer(panel.root, panel.since, file)
	if buf then
		map_preview_keys(buf)
		show_preview_buffer(win, buf)
	end
end

--- Shows a copy of the file in win, at its first change against the panel's base.
---@param win integer
---@param file ChangedFile
---@param copy integer
local function show_copy(win, file, copy)
	assert(panel, "show_copy needs an open panel")
	map_preview_keys(copy)
	show_preview_buffer(win, copy)
	local base = remember_base(copy, git.text_at(panel.root, changes.base_rev(panel.since), file))
	focus_changes(win, copy, draw_copy_changes(copy, base))
end

---@param win integer
---@param file ChangedFile
local function show_commit_copy(win, file)
	assert(panel, "show_commit_copy needs an open panel")
	local to = panel.since.to
	local name = file_buffers.copy_buffer_name(changes.end_name(to), file)
	local copy = file_buffers.git_file_buffer(panel.root, { changes.end_source(to) }, file.path, name)
	if copy then
		show_copy(win, file, copy)
	end
end

---@param win integer
---@param file ChangedFile
local function show_live_copy(win, file)
	local copy = live_copy.open(real_path_of(file), file_buffers.live_copy_name(file), redraw_live_copy)
	map_live_copy_keys(copy)
	show_copy(win, file, copy)
end

--- Opens the real file in win in place of its copy, at the copy's cursor, with its
--- changes drawn as it is edited.
---@param win integer
---@param file ChangedFile
local function edit_real_file(win, file)
	assert(panel, "edit_real_file needs an open panel")
	local cursor = vim.api.nvim_win_get_cursor(win)
	vim.api.nvim_win_call(win, function()
		vim.cmd.edit(vim.fn.fnameescape(real_path_of(file)))
	end)
	local buf = vim.api.nvim_win_get_buf(win)
	local base = remember_base(buf, git.text_at(panel.root, changes.base_rev(panel.since), file))
	local hunks = git.hunks_against(base.text, buf)
	panel.hunks[buf] = hunks
	tint.show(buf, hunks, base.lines, false)
	retint_on_edits(buf)
	folds.collapse(win, buf, hunks)
	vim.api.nvim_win_set_cursor(win, { math.min(cursor[1], vim.api.nvim_buf_line_count(buf)), cursor[2] })
	vim.api.nvim_win_call(win, function()
		vim.cmd("normal! zvzz")
	end)
	vim.api.nvim_set_current_win(win)
end

--- Shows the file in the target window, at its first change, without moving there.
---@param file ChangedFile
---@return integer win
local function show_file(file)
	assert(panel, "show_file needs an open panel")
	local win = target_window()
	panel.target_win = win
	panel.shown_file = file
	if file.status == "D" then
		show_deleted_file(win, file)
	elseif changes.shows_copies(panel.since) then
		show_commit_copy(win, file)
	else
		show_live_copy(win, file)
	end
	return win
end

--- Shows the file under the panel's cursor unless it already is.
---@return integer? win showing it, or nil on a folder line
local function show_file_under_cursor()
	if not panel or not panel.ready then
		return nil
	end
	local file = panel.files_by_line[vim.api.nvim_win_get_cursor(panel.win)[1]]
	if not file then
		return nil
	end
	local target = panel.target_win
	if vim.api.nvim_win_is_valid(target) and shows_file(vim.api.nvim_win_get_buf(target), file) then
		return target
	end
	return show_file(file)
end

--- <Tab> in the panel: moves to the file under the cursor, or to the last one shown
--- when the cursor is on a folder.
local function enter_preview()
	assert(panel, "enter_preview needs an open panel")
	local win = show_file_under_cursor() or panel.target_win
	if vim.api.nvim_win_is_valid(win) and win ~= panel.win then
		vim.api.nvim_set_current_win(win)
	end
end

--- Moves into the file shown, swapping its live copy for the real file to edit. A
--- deleted file and a commit's copy have nothing to edit, so it only moves there.
local function edit_shown_file()
	assert(panel, "edit_shown_file needs an open panel")
	local file, win = panel.shown_file, panel.target_win
	if not file or not vim.api.nvim_win_is_valid(win) then
		return
	end
	if vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)) == file_buffers.live_copy_name(file) then
		edit_real_file(win, file)
	else
		vim.api.nvim_set_current_win(win)
	end
end

local function open_file_under_cursor()
	if show_file_under_cursor() then
		edit_shown_file()
	end
end

--- J and K in a preview: shows the next or previous file in the list, staying in the
--- preview.
---@param step 1|-1
local function preview_next_file(step)
	if not panel then
		return
	end
	local line = render.next_file_line(panel.files_by_line, vim.api.nvim_win_get_cursor(panel.win)[1], step)
	if not line then
		return
	end
	vim.api.nvim_win_set_cursor(panel.win, { line, 0 })
	local win = show_file_under_cursor()
	if win then
		vim.api.nvim_set_current_win(win)
	end
end

--- Switches previews between whole files and their changes, saying which.
function M.toggle_whole_files()
	if folds.toggle_whole_files() then
		vim.notify("Git changes previews show whole files")
	else
		vim.notify("Git changes previews fold to their changes")
	end
end

--- Whether buf is the empty buffer nvim starts with, as when g diff opens the panel.
---@param buf integer
---@return boolean
local function is_blank(buf)
	return vim.api.nvim_buf_is_valid(buf)
		and vim.api.nvim_buf_get_name(buf) == ""
		and vim.bo[buf].buftype == ""
		and not vim.bo[buf].modified
		and vim.api.nvim_buf_line_count(buf) == 1
		and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

--- q: closes the panel, back to the file it was opened from, or quits nvim when there
--- is none to go back to. Unsaved edits stop the quit, as they would :qa.
local function close_or_quit()
	if not panel then
		return
	end
	if not is_blank(panel.origin_buf) then
		M.close()
		return
	end
	local ok, err = pcall(vim.cmd.quitall)
	if not ok then
		vim.notify(tostring(err), vim.log.levels.ERROR)
	end
end

---@param win integer
local function set_panel_window_options(win)
	local opts = vim.wo[win][0]
	opts.number = false
	opts.relativenumber = false
	opts.signcolumn = "no"
	opts.foldcolumn = "0"
	opts.foldenable = false
	opts.list = false
	opts.wrap = false
	opts.cursorline = true
	opts.winfixwidth = true
	opts.statusline = LIST_STATUS
end

--- Puts the file and view the panel was opened from back in the target window,
--- then closes any preview and puts the folds and tint back.
---@param closed Panel
local function leave_review(closed)
	local win = closed.target_win
	if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(closed.origin_buf) then
		vim.api.nvim_win_set_buf(win, closed.origin_buf)
		vim.api.nvim_win_call(win, function()
			vim.fn.winrestview(closed.origin_view)
		end)
		vim.api.nvim_set_current_win(win)
	end
	folds.release_all()
	vim.api.nvim_clear_autocmds({ group = edits_group })
	for buf in pairs(closed.bases) do
		if vim.api.nvim_buf_is_valid(buf) then
			tint.clear(buf)
		end
	end
	-- Only the files as they are now were compared through gitsigns' base.
	if closed.since and not changes.shows_copies(closed.since) then
		gitsigns_base.set(nil, function() end)
	end
end

---@return integer
--- Copies the full hash of the commit the panel is about, naming it in the message.
local function copy_commit_hash()
	assert(panel, "copy_commit_hash needs an open panel")
	local commit = git.output(panel.root, { "log", "-1", "--format=%H%n%h %s", changes.commit_shown(panel.since) })
	if not commit then
		return
	end
	local hash, summary = unpack(vim.split(vim.trim(commit), "\n", { plain = true }))
	vim.fn.setreg("+", hash)
	vim.notify("Copied the hash of " .. summary)
end

--- s, . and c in a panel of the uncommitted changes: stage or unstage the file under the
--- cursor, stage everything, and commit.
---@param buf integer
local function map_staging_keys(buf)
	vim.keymap.set("n", "s", function()
		local file = panel and panel.files_by_line[vim.api.nvim_win_get_cursor(0)[1]]
		if file and staging.toggle_file(panel.root, file) then
			refresh()
		end
	end, { buffer = buf, desc = "Git stage or unstage the file" })
	vim.keymap.set("n", ".", function()
		if panel and staging.stage_all(panel.root) then
			refresh()
		end
	end, { buffer = buf, desc = "Git stage everything" })
	vim.keymap.set("n", "c", function()
		if panel then
			staging.commit(panel.root, refresh)
		end
	end, { buffer = buf, desc = "Git commit what is staged" })
end

--- Single keys in a preview for the bracket motions: . and , for the next and previous
--- change, > and < for the next and previous function.
local PREVIEW_MOTIONS = {
	{ lhs = ".", motion = "]h", desc = "Git go to next changed hunk" },
	{ lhs = ",", motion = "[h", desc = "Git go to previous changed hunk" },
	{ lhs = ">", motion = "]f", desc = "Jump to next function not in a closed fold" },
	{ lhs = "<lt>", motion = "[f", desc = "Jump to previous function not in a closed fold" },
}

--- Keys in every preview, which is read-only, so single keys can't cost an edit. z
--- stays the panel's, since here it would take zz, zo and the rest.
---@param buf integer
function map_preview_keys(buf)
	for _, key in ipairs(PREVIEW_MOTIONS) do
		-- , is the local leader; nowait beats a filetype's keys, mapped before these.
		local opts = { buffer = buf, remap = true, nowait = true, desc = key.desc }
		vim.keymap.set("n", key.lhs, key.motion, opts)
	end
	vim.keymap.set("n", "<Tab>", function()
		if panel and vim.api.nvim_win_is_valid(panel.win) then
			vim.api.nvim_set_current_win(panel.win)
		end
	end, { buffer = buf, desc = "Git move back to the changes panel" })
	vim.keymap.set("n", "q", close_or_quit, { buffer = buf, desc = "Git close the changes panel" })
	vim.keymap.set("n", "J", function()
		preview_next_file(1)
	end, { buffer = buf, desc = "Git preview the next changed file" })
	vim.keymap.set("n", "K", function()
		preview_next_file(-1)
	end, { buffer = buf, desc = "Git preview the previous changed file" })
end

--- e and <CR> in the copy of a file as it is now: edit the real file there instead.
---@param copy integer
function map_live_copy_keys(copy)
	for _, lhs in ipairs({ "e", "<CR>" }) do
		vim.keymap.set("n", lhs, edit_shown_file, { buffer = copy, desc = "Git edit the file at this line" })
	end
end

local function create_panel_buffer()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_name(buf, "Git changes")
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].filetype = "gitchanges"
	vim.bo[buf].modifiable = false

	vim.keymap.set("n", "<CR>", open_file_under_cursor, { buffer = buf, desc = "Git open the changed file to edit" })
	vim.keymap.set("n", "<Tab>", enter_preview, { buffer = buf, desc = "Git move to the file's preview" })
	vim.keymap.set("n", "q", close_or_quit, { buffer = buf, desc = "Git close the changes panel" })
	vim.keymap.set("n", "z", M.toggle_whole_files, { buffer = buf, desc = "Git toggle whole files in previews" })
	vim.keymap.set("n", "<leader>yc", copy_commit_hash, { buffer = buf, desc = "Git copy the commit's hash" })
	vim.api.nvim_create_autocmd("BufEnter", {
		desc = "Relist changes on returning to the panel, since staging or committing elsewhere changes them",
		buffer = buf,
		callback = refresh,
	})
	vim.api.nvim_create_autocmd("CursorMoved", {
		desc = "Preview the file under the cursor",
		buffer = buf,
		-- Without it, opening the file skips its BufRead autocmds: no filetype, no gitsigns.
		nested = true,
		callback = function()
			show_file_under_cursor()
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		desc = "Return to where the panel was opened from, however it was closed",
		buffer = buf,
		callback = function()
			local closed = panel
			panel = nil
			-- Switching buffers in other windows is not safe while this one is being wiped.
			vim.schedule(function()
				if closed then
					leave_review(closed)
				end
			end)
		end,
	})
	return buf
end

---@param root string
---@param since Since?
---@param files ChangedFile[] not empty
---@param focus_path string? the file to start on, when it is in the list
local function open_panel(root, since, files, focus_path)
	local origin_win = vim.api.nvim_get_current_win()
	local origin_buf = vim.api.nvim_get_current_buf()
	local origin_view = vim.fn.winsaveview()
	local buf = create_panel_buffer()
	local content = render.content(files, changes.title_of(since))
	local width = render.width(content)
	local win = vim.api.nvim_open_win(buf, true, { split = "left", win = -1, width = width })
	set_panel_window_options(win)
	panel = {
		buf = buf,
		win = win,
		root = root,
		width = width,
		target_win = origin_win,
		files_by_line = {},
		origin_buf = origin_buf,
		origin_view = origin_view,
		since = since,
		ready = false,
		bases = {},
		hunks = {},
	}
	draw(content)
	if not since then
		map_staging_keys(buf)
	end
	if focus_path then
		vim.api.nvim_win_set_cursor(win, { render.line_of(panel.files_by_line, focus_path) or 1, 0 })
	end
	local opened = panel
	--- Starts in the first file's preview, where J and K go through the rest.
	local function show_first_file()
		opened.ready = true
		local preview = show_file_under_cursor()
		if preview then
			vim.api.nvim_set_current_win(preview)
		end
	end
	if changes.shows_copies(since) then
		show_first_file()
		return
	end
	gitsigns_base.set(since and since.commit, function()
		if panel == opened then
			show_first_file()
		end
	end)
end

--- Leaves the review straight away, where the wipe handler would only schedule
--- it, so a panel opened next does not have its tint undone. As the last window
--- the panel cannot close, so it gives way to an empty buffer instead.
function M.close()
	assert(panel, "close needs an open panel")
	local closed = panel
	panel = nil
	local normal_wins = vim.tbl_filter(function(win)
		return vim.api.nvim_win_get_config(win).relative == ""
	end, vim.api.nvim_tabpage_list_wins(0))
	if #normal_wins == 1 and normal_wins[1] == closed.win then
		vim.api.nvim_win_set_buf(closed.win, vim.api.nvim_create_buf(true, false))
	else
		vim.api.nvim_win_close(closed.win, false)
	end
	leave_review(closed)
end

--- The preview's bar, for the window being drawn: "" once it shows something else.
---@return string
function M.preview_bar()
	local win = vim.api.nvim_get_current_win()
	local buf = vim.api.nvim_win_get_buf(win)
	local file = panel and panel.shown_file
	if not file or not shows_file(buf, file) then
		return ""
	end
	local file_lines = render.file_lines(panel.files_by_line)
	local change_lines = vim.tbl_map(function(hunk)
		return math.max(hunk.added.start, 1)
	end, panel.hunks[buf] or {})
	local bar = render.preview_bar({
		path = file.path,
		file_number = math.max(vim.fn.index(file_lines, render.line_of(panel.files_by_line, file.path)) + 1, 1),
		file_count = #file_lines,
		change_lines = change_lines,
		top = vim.fn.line("w0", win),
		bottom = vim.fn.line("w$", win),
	})
	return (bar:gsub("%%", "%%%%"))
end

--- The panel's status line, for the window being drawn.
---@return string
function M.list_status()
	local win = vim.api.nvim_get_current_win()
	if not panel or win ~= panel.win then
		return ""
	end
	return render.list_status(render.file_lines(panel.files_by_line), vim.fn.line("w0", win), vim.fn.line("w$", win))
end

--- Relists the open panel's changes, as after staging or committing from elsewhere.
M.refresh = refresh

---@return boolean
function M.is_open()
	return panel ~= nil and vim.api.nvim_win_is_valid(panel.win)
end

--- Opens the panel on since, replacing a panel already open.
---@param root string
---@param since Since?
---@param files ChangedFile[] not empty
---@param focus_path string?
function M.replace(root, since, files, focus_path)
	if M.is_open() then
		M.close()
	end
	open_panel(root, since, files, focus_path)
end

local group = vim.api.nvim_create_augroup("git-changes-panel", { clear = true })

vim.api.nvim_create_autocmd("BufWritePost", {
	desc = "Relist changes in the open panel after a save",
	group = group,
	callback = refresh,
})

return M
