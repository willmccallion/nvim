--- The changed files panel, driven through its command and keys in a throwaway repo.

local TIMEOUT_MS = 5000

local h = require("helpers")
local assert_equal, assert_contains, refute_contains = h.assert_equal, h.assert_contains, h.refute_contains
local capture_notifications, press = h.capture_notifications, h.press

local function fail(message)
	error(message, 2)
end

---@param condition fun(): any
---@param what string
local function wait_for(condition, what)
	if not vim.wait(TIMEOUT_MS, condition, 10) then
		fail("timed out waiting for " .. what)
	end
end

---@param root string
---@param ... string
---@return string
local function git(root, ...)
	local result = vim.system({ "git", ... }, { cwd = root, text = true }):wait()
	if result.code ~= 0 then
		error(("git %s: %s"):format(table.concat({ ... }, " "), result.stderr))
	end
	return vim.trim(result.stdout)
end

---@param root string
---@param path string
---@param lines string[]
local function write(root, path, lines)
	local full = vim.fs.joinpath(root, path)
	vim.fn.mkdir(vim.fs.dirname(full), "p")
	vim.fn.writefile(lines, full)
end

local ORIGINAL = { "one", "two", "three", "four", "five", "six", "seven", "eight" }
local EDITED = { "one", "two", "THREE", "four", "five", "six", "seven", "eight" }

--- A repo with two commits and a.txt open: `first` made every file, `second`
--- changed a.txt's third line. The working tree matches `second`.
---@return string root
local function repo()
	local root = vim.fn.tempname()
	vim.fn.mkdir(root, "p")
	git(root, "init", "-q", "-b", "main")
	git(root, "config", "user.name", "Test")
	git(root, "config", "user.email", "test@example.com")
	write(root, "a.txt", ORIGINAL)
	write(root, "gone.txt", { "going away" })
	write(root, "old_name.txt", { "keeps", "its", "words", "when", "renamed" })
	write(root, "lib/b.txt", { "in a folder" })
	git(root, "add", "-A")
	git(root, "commit", "-qm", "first")
	write(root, "a.txt", EDITED)
	git(root, "commit", "-qam", "second")

	vim.cmd.cd(root)
	vim.cmd.edit(vim.fs.joinpath(root, "a.txt"))
	require("gitsigns").setup({})
	return root
end

---@return integer?
local function panel_buf()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "gitchanges" then
			return buf
		end
	end
	return nil
end

---@return string[]
local function panel_lines()
	return vim.api.nvim_buf_get_lines(assert(panel_buf(), "no panel is open"), 0, -1, false)
end

---@return integer
local function panel_win()
	local buf = assert(panel_buf(), "no panel is open")
	return vim.fn.win_findbuf(buf)[1]
end

--- The window beside the panel, where files preview.
---@return integer
local function preview_win()
	local panel = panel_win()
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if win ~= panel then
			return win
		end
	end
	fail("nothing beside the panel")
	return panel
end

---@return integer
local function preview_buf()
	return vim.api.nvim_win_get_buf(preview_win())
end

---@param buf integer
---@return vim.api.keyset.get_extmark_item[]
local function tint_marks(buf)
	local ns = vim.api.nvim_get_namespaces()["git-changes-tint"]
	return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

---@param buf integer
---@return string[] the removed lines the tint draws above the new ones
local function removed_lines_shown(buf)
	local shown = {}
	for _, mark in ipairs(tint_marks(buf)) do
		for _, chunks in ipairs(mark[4].virt_lines or {}) do
			local text = {}
			for i = 1, #chunks - 1 do
				table.insert(text, chunks[i][1])
			end
			table.insert(shown, table.concat(text))
		end
	end
	return shown
end

---@param file string the end of a panel line
local function select_file(file)
	for line, text in ipairs(panel_lines()) do
		if vim.endswith(text, " " .. file) then
			vim.api.nvim_win_set_cursor(panel_win(), { line, 0 })
			vim.api.nvim_exec_autocmds("CursorMoved", { buffer = panel_buf() })
			return
		end
	end
	fail(("no %s in %s"):format(file, vim.inspect(panel_lines())))
end

local function wait_for_preview()
	wait_for(function()
		return panel_buf() and #vim.api.nvim_tabpage_list_wins(0) > 1 and #tint_marks(preview_buf()) > 0
	end, "a tinted preview")
end

---@param lines_of_pick table[] filled with what each picker offered
---@param choose fun(rows: table[], title: string): table the row to pick
local function stub_picker(lines_of_pick, choose)
	require("plugins.editor.git_changes")
	local commits = require("plugins.editor.git_changes.commits")
	---@diagnostic disable-next-line: duplicate-set-field
	commits.pick = function(title, rows_for, preview_command, on_pick)
		local rows = rows_for(false)
		table.insert(lines_of_pick, { title = title, rows = rows, preview_command = preview_command })
		on_pick(choose(rows, title))
	end
end

--- Writes lines with no newline after the last, as some tools leave files.
---@param root string
---@param path string
---@param lines string[]
local function write_without_final_newline(root, path, lines)
	vim.fn.writefile(lines, vim.fs.joinpath(root, path), "b")
end

local NO_FINAL_NEWLINE = { "first", "middle", "} // namespace x" }
local NO_FINAL_NEWLINE_EDITED = { "FIRST", "middle", "} // namespace x" }

--- Commits c.txt without a final newline, then changes its first line on disk, still without one.
---@param root string
local function edit_a_file_without_a_final_newline(root)
	write_without_final_newline(root, "c.txt", NO_FINAL_NEWLINE)
	git(root, "add", "c.txt")
	git(root, "commit", "-qm", "no final newline")
	write_without_final_newline(root, "c.txt", NO_FINAL_NEWLINE_EDITED)
end

--- A fish on PATH standing in for the real one, which runs g c's message checks: it logs
--- the message it was given and prints each of problems.
---@param problems string[]
---@return string log the file the messages are logged to
local function stub_message_checks(problems)
	local bin = vim.fn.tempname()
	vim.fn.mkdir(bin, "p")
	local log = bin .. "/checked"
	local lines = { "#!/bin/sh", 'shift 2; [ "$1" = -- ] && shift; printf "%s\\n" "$1" >> ' .. vim.fn.shellescape(log) }
	for _, problem in ipairs(problems) do
		table.insert(lines, "echo " .. vim.fn.shellescape(problem))
	end
	vim.fn.writefile(lines, bin .. "/fish")
	vim.fn.setfperm(bin .. "/fish", "rwxr-xr-x")
	vim.env.PATH = bin .. ":" .. vim.env.PATH
	return log
end

--- Answers vim.ui.input with each of answers in turn, recording the defaults offered.
---@param answers string[]
---@return string[] defaults
local function stub_input(answers)
	local defaults = {}
	vim.ui.input = function(opts, on_confirm)
		table.insert(defaults, opts.default or "")
		on_confirm(table.remove(answers, 1))
	end
	return defaults
end

--- Answers vim.ui.select with the choice named, recording the prompts.
---@param choice string?
---@return string[] prompts
local function stub_select(choice)
	local prompts = {}
	vim.ui.select = function(items, opts, on_choice)
		table.insert(prompts, opts.prompt)
		on_choice(vim.list_contains(items, choice) and choice or nil)
	end
	return prompts
end

---@param root string
---@return string[] the paths staged
local function staged_paths(root)
	local out = git(root, "diff", "--cached", "--name-only")
	return out == "" and {} or vim.split(out, "\n")
end

--- The staged mark on a panel line: "●", "◐" or " " for none.
---@param line string
---@return string
local function staged_mark(line)
	for _, mark in ipairs({ "●", "◐" }) do
		if line:find(mark, 1, true) then
			return mark
		end
	end
	return " "
end

--- Presses a key in the panel's window, as typed there.
---@param lhs string
local function press_in_panel(lhs)
	vim.api.nvim_set_current_win(panel_win())
	press(lhs)
end

--- Presses a key in the preview's window, as typed there.
---@param lhs string
local function press_in_preview(lhs)
	vim.api.nvim_set_current_win(preview_win())
	press(lhs)
end

--- The name of the preview's read-only copy of path as it is now.
---@param path string
---@return string
local function live_copy_name(path)
	return "git-preview://" .. path
end

---@param name string
---@return integer?
local function buffer_named(name)
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_get_name(buf) == name then
			return buf
		end
	end
	return nil
end

local tests = {}

function tests.lists_uncommitted_changes_with_folders_after_root_files()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	write(root, "new.txt", { "brand new" })
	write(root, "lib/b.txt", { "changed" })
	press("<leader>gd")
	local icon = require("nvim-web-devicons").get_icon("a.txt", nil, { default = true })
	assert_equal(panel_lines(), {
		("M   %s a.txt"):format(icon),
		("?   %s new.txt"):format(icon),
		"lib/",
		("  M   %s b.txt"):format(icon),
	}, "panel lines, the blank after each letter where a staged file has its mark")
end

function tests.previews_a_change_with_the_removed_line_above_the_new_one()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "one", "two", "3", "four", "five", "six", "seven", "eight" })
	press("<leader>gd")
	wait_for_preview()
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), live_copy_name("a.txt"), "previewed file")
	assert_equal(removed_lines_shown(preview_buf()), { "THREE" }, "removed lines")
	assert_equal(vim.api.nvim_win_get_cursor(preview_win())[1], 3, "cursor on the first change")
	local removed = vim.tbl_filter(function(mark)
		return mark[4].virt_lines ~= nil
	end, tint_marks(preview_buf()))
	assert_equal(removed[1][4].virt_lines_above, true, "removed line sits above the new one")
end

function tests.a_change_marks_only_the_part_of_the_line_that_differs()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "one", "two", "THxEE", "four", "five", "six", "seven", "eight" })
	press("<leader>gd")
	wait_for_preview()
	local inline = vim.tbl_filter(function(mark)
		return mark[4].hl_group == "GitSignsAddInline"
	end, tint_marks(preview_buf()))
	assert_equal(#inline, 1, "inline marks")
	assert_equal({ inline[1][3], inline[1][4].end_col }, { 2, 3 }, "marked columns")
end

function tests.filling_in_a_stub_marks_only_the_brace_that_went_away()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "stub.cpp", {
		"#include <x>",
		"// TODO: Due by part 1",
		"void PassCodeGen::operator()(ast::FunctionCall &node) {}",
		"int after;",
	})
	git(root, "add", "-A")
	git(root, "commit", "-qm", "stub")
	write(root, "stub.cpp", {
		"#include <x>",
		"void PassCodeGen::operator()(ast::FunctionCall &node) {",
		"  emitCall(node.name, node.funcParams);",
		"}",
		"int after;",
	})
	press("<leader>gd")
	wait_for_preview()
	local marked_new, marked_old = {}, {}
	for _, mark in ipairs(tint_marks(preview_buf())) do
		if mark[4].hl_group == "GitSignsAddInline" then
			table.insert(marked_new, mark[2])
		end
		for _, chunks in ipairs(mark[4].virt_lines or {}) do
			for _, chunk in ipairs(chunks) do
				if chunk[2] == "GitSignsDeleteVirtLnInLine" and chunk[1] ~= "" then
					table.insert(marked_old, chunk[1])
				end
			end
		end
	end
	assert_equal(marked_new, {}, "nothing was added to the signature")
	assert_equal(marked_old, { "}" }, "only the brace is marked as removed")
end

function tests.a_preview_folds_away_lines_far_from_the_change_until_closed()
	local root = repo()
	require("plugins.editor.git_changes")
	local long = {}
	for line = 1, 40 do
		long[line] = "line " .. line
	end
	write(root, "a.txt", long)
	git(root, "commit", "-qam", "long")
	long[2] = "changed"
	write(root, "a.txt", long)
	vim.cmd.edit({ bang = true })
	press("<leader>gd")
	wait_for_preview()
	local win = preview_win()
	local closed_at_end = function()
		return vim.api.nvim_win_call(win, function()
			return vim.fn.foldclosed(30) ~= -1
		end)
	end
	assert_equal(closed_at_end(), true, "far lines folded in the review")
	press("<leader>gd")
	assert_equal(closed_at_end(), false, "folds gone after closing")
end

--- A 40-line a.txt committed, then its second line changed and the panel opened on it.
---@return string root
local function review_a_long_file()
	local root = repo()
	require("plugins.editor.git_changes")
	local long = {}
	for line = 1, 40 do
		long[line] = "line " .. line
	end
	write(root, "a.txt", long)
	git(root, "commit", "-qam", "long")
	long[2] = "changed"
	write(root, "a.txt", long)
	vim.cmd.edit({ bang = true })
	press("<leader>gd")
	wait_for_preview()
	return root
end

---@return boolean
local function far_lines_folded()
	return vim.api.nvim_win_call(preview_win(), function()
		return vim.fn.foldclosed(30) ~= -1
	end)
end

function tests.whole_files_unfold_the_preview_on_show_and_fold_it_again_when_toggled_back()
	review_a_long_file()
	local notified = capture_notifications()

	press("<leader>gz")
	local whole = far_lines_folded()
	press("<leader>gz")

	assert_equal(whole, false, "whole file shown")
	assert_equal(far_lines_folded(), true, "folded again")
	assert_contains(notified, "Git changes previews show whole files", "message")
end

function tests.z_in_the_panel_toggles_whole_files()
	review_a_long_file()

	press_in_panel("z")
	local whole = far_lines_folded()
	press("z")

	assert_equal(whole, false, "whole file shown")
	assert_equal(far_lines_folded(), true, "folded again")
end

function tests.whole_files_last_into_the_next_review()
	review_a_long_file()
	press("<leader>gz")
	press("<leader>gd")

	press("<leader>gd")
	wait_for_preview()

	assert_equal(far_lines_folded(), false, "whole file in the next review")
end

function tests.previews_a_deleted_file_from_git()
	local root = repo()
	require("plugins.editor.git_changes")
	vim.fn.delete(vim.fs.joinpath(root, "gone.txt"))
	press("<leader>gd")
	wait_for(function()
		return panel_buf() and vim.api.nvim_buf_get_name(preview_buf()) == "git-deleted://gone.txt"
	end, "the deleted file's preview")
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, -1, false), { "going away" }, "preview text")
	assert_equal(vim.bo[preview_buf()].modifiable, false, "read-only")
end

function tests.tints_a_real_file_again_as_it_is_edited()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "one", "two", "3", "four", "five", "six", "seven", "eight" })
	vim.cmd.edit({ bang = true })
	press("<leader>gd")
	wait_for_preview()
	press_in_preview("e")
	local buf = preview_buf()
	vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "ONE" })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
	assert_equal(removed_lines_shown(buf), { "one", "THREE" }, "removed lines after the edit")
end

function tests.a_preview_is_a_read_only_copy_that_leaves_the_file_unopened()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	press("<leader>gd")
	wait_for_preview()

	select_file("new.txt")

	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), live_copy_name("new.txt"), "preview")
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, -1, false), { "brand new" }, "its text")
	assert_equal(vim.bo[preview_buf()].modifiable, false, "read-only")
	assert_equal(buffer_named(vim.fs.joinpath(root, "new.txt")), nil, "the real file is not opened")
end

function tests.a_preview_copy_is_gone_once_another_file_shows()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	press("<leader>gd")
	wait_for_preview()
	select_file("new.txt")
	local copy = preview_buf()

	select_file("a.txt")

	assert_equal(vim.api.nvim_buf_is_valid(copy), false, "superseded copy")
end

function tests.enter_in_the_panel_opens_the_real_file_to_edit_and_it_stays_open()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	press("<leader>gd")
	wait_for_preview()
	select_file("new.txt")

	press_in_panel("<CR>")
	local edited = vim.api.nvim_get_current_buf()
	select_file("a.txt")

	assert_equal(vim.api.nvim_buf_get_name(edited), vim.fs.joinpath(root, "new.txt"), "<CR> opened the real file")
	assert_equal(vim.bo[edited].modifiable, true, "editable")
	assert_equal(vim.api.nvim_buf_is_valid(edited), true, "it stays open once another file shows")
end

function tests.e_in_a_preview_edits_the_real_file_at_the_same_line()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "one", "two", "3", "four", "five", "six", "seven", "eight" })
	vim.cmd.edit({ bang = true })
	press("<leader>gd")
	wait_for_preview()
	vim.api.nvim_win_set_cursor(preview_win(), { 3, 0 })

	press_in_preview("e")

	assert_equal(vim.api.nvim_buf_get_name(0), vim.fs.joinpath(root, "a.txt"), "the real file")
	assert_equal(vim.api.nvim_get_current_win(), preview_win(), "in the preview's window")
	assert_equal(vim.fn.line("."), 3, "line")
	assert_equal(removed_lines_shown(0), { "THREE" }, "its changes drawn")
end

function tests.a_commit_copy_has_nothing_to_edit_so_enter_only_moves_into_it()
	repo()
	require("plugins.editor.git_changes")
	vim.cmd.GitChanges({ args = { "--commit", "HEAD" } })
	wait_for_preview()
	local copy = preview_buf()

	press_in_panel("<CR>")

	assert_equal(vim.api.nvim_get_current_buf(), copy, "moved into the copy")
	assert_equal(vim.fn.maparg("e", "n", false, true).buffer, nil, "no e to edit it")
end

function tests.a_live_copy_shows_unsaved_edits_to_the_file()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	vim.cmd.edit({ bang = true })
	local real = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(real, 0, 1, false, { "ONE" })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = real })
	press("<leader>gd")
	wait_for_preview()

	vim.api.nvim_buf_set_lines(real, 7, 8, false, { "EIGHT" })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = real })

	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, 1, false), { "ONE" }, "edit made before")
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 7, 8, false), { "EIGHT" }, "edit made while previewed")
	assert_equal(removed_lines_shown(preview_buf()), { "one", "THREE", "eight" }, "tint follows")
end

--- Waits for the preview to hold lines, as it does once it has read a write to its file.
---@param lines string[]
local function wait_for_preview_text(lines)
	wait_for(function()
		return vim.deep_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, -1, false), lines)
	end, "the preview to show " .. vim.inspect(lines))
end

function tests.a_live_copy_follows_writes_to_the_file_on_disk()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	write(root, "a.txt", { "written", "by an agent" })

	wait_for_preview_text({ "written", "by an agent" })
	assert_equal(removed_lines_shown(preview_buf()), EDITED, "tint follows")
end

function tests.a_live_copy_follows_a_file_replaced_by_a_rename()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	write(root, "a.txt.tmp", { "renamed over it" })
	assert(vim.uv.fs_rename(vim.fs.joinpath(root, "a.txt.tmp"), vim.fs.joinpath(root, "a.txt")))

	wait_for_preview_text({ "renamed over it" })
end

function tests.closing_the_review_stops_following_the_file()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	press("<leader>gd")

	local following = vim.tbl_filter(function(autocmd)
		return autocmd.desc == "Show unsaved edits to a file in the changes panel's copy of it"
	end, vim.api.nvim_get_autocmds({ event = "TextChanged" }))
	assert_equal(#following, 0, "autocmds left following a.txt")
end

function tests.tab_moves_from_the_panel_to_the_preview_and_back()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	press_in_panel("<Tab>")
	local after_first = vim.api.nvim_get_current_win()
	press("<Tab>")

	assert_equal(after_first, preview_win(), "to the preview")
	assert_equal(vim.api.nvim_get_current_win(), panel_win(), "back to the panel")
end

function tests.q_in_the_panel_closes_it_and_returns_to_the_file()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	local origin = vim.api.nvim_get_current_buf()
	press("<leader>gd")
	wait_for_preview()

	press_in_panel("q")

	assert_equal(panel_buf(), nil, "panel")
	assert_equal(vim.api.nvim_get_current_buf(), origin, "back on the file")
end

function tests.q_in_the_preview_closes_the_panel_and_returns_to_the_file()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	local origin = vim.api.nvim_get_current_buf()
	press("<leader>gd")
	wait_for_preview()

	press_in_preview("q")

	assert_equal(panel_buf(), nil, "panel")
	assert_equal(vim.api.nvim_get_current_buf(), origin, "back on the file")
end

--- Records quits in vim.g.quit rather than ending the test's nvim.
local function stub_quit()
	vim.g.quit = false
	vim.cmd.quitall = function()
		vim.g.quit = true
	end
end

function tests.q_quits_nvim_when_the_panel_has_no_file_to_return_to()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	vim.cmd.enew()
	press("<leader>gd")
	wait_for_preview()
	stub_quit()

	press_in_panel("q")

	assert_equal(vim.g.quit, true, "quit")
end

function tests.leader_gd_only_closes_the_panel_with_no_file_to_return_to()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	vim.cmd.enew()
	press("<leader>gd")
	wait_for_preview()
	stub_quit()

	press_in_panel("<leader>gd")

	assert_equal({ vim.g.quit, panel_buf() }, { false, nil }, "closed without quitting")
end

function tests.q_stays_in_the_review_and_says_why_when_a_file_has_unsaved_edits()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	vim.cmd.enew()
	press("<leader>gd")
	wait_for_preview()
	press_in_preview("e")
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
	local notified = capture_notifications()

	press_in_panel("q")

	assert_contains(notified, "E37", "the refusal")
	assert_equal(panel_buf() ~= nil, true, "panel still open")
end

function tests.the_preview_leaves_z_to_its_fold_commands()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	vim.api.nvim_set_current_win(preview_win())

	assert_equal(vim.fn.maparg("z", "n", false, true).buffer, nil, "no z mapping")
end

function tests.a_review_starts_in_the_first_file_s_preview()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })

	press("<leader>gd")
	wait_for_preview()

	assert_equal(vim.api.nvim_get_current_win(), preview_win(), "current window")
end

--- Evaluates a window's bar or status line as nvim draws it.
---@param win integer
---@param option "winbar"|"statusline"
---@return string
local function drawn(win, option)
	return vim.api.nvim_eval_statusline(vim.wo[win][option], { winid = win, use_winbar = option == "winbar" }).str
end

function tests.the_preview_bar_names_the_file_and_the_changes_out_of_sight()
	local root = repo()
	require("plugins.editor.git_changes")
	local long = {}
	for line = 1, 200 do
		long[line] = "line " .. line
	end
	write(root, "a.txt", long)
	git(root, "commit", "-qam", "long")
	long[2], long[190] = "changed", "changed too"
	write(root, "a.txt", long)
	write(root, "new.txt", { "brand new" })
	vim.cmd.edit({ bang = true })
	press("<leader>gz")
	press("<leader>gd")
	wait_for_preview()
	vim.api.nvim_win_set_cursor(preview_win(), { 1, 0 })
	vim.api.nvim_win_call(preview_win(), function()
		vim.cmd("normal! zt")
	end)

	assert_equal(drawn(preview_win(), "winbar"), "a.txt · file 1 of 2 · 2 changes · ↓ 1 below", "bar")
end

function tests.the_panel_status_says_how_many_files_are_out_of_sight()
	local root = repo()
	require("plugins.editor.git_changes")
	for n = 1, 60 do
		write(root, ("f%02d.txt"):format(n), { "new" })
	end
	press("<leader>gd")
	wait_for_preview()

	local status = drawn(panel_win(), "statusline")

	assert_contains({ status }, "60 files", "count")
	assert_contains({ status }, "below", "the files out of sight")
end

function tests.the_bar_stays_on_the_preview_and_off_real_files()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	local win = preview_win()
	local on_preview = vim.wo[win].winbar ~= ""

	press_in_preview("e")
	local on_edited_file = vim.wo[win].winbar
	press("<leader>gd")

	assert_equal(on_preview, true, "on the preview")
	assert_equal(on_edited_file, "", "on the file opened to edit")
	assert_equal(vim.wo[win].winbar, "", "after closing")
end

function tests.j_and_k_in_the_preview_show_the_next_and_previous_files_and_stop_at_the_ends()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	write(root, "lib/b.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	local function shown()
		return vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
	end

	press_in_preview("J")
	local second = shown()
	press("J")
	local third = shown()
	press("J")
	local past_the_end = shown()
	press("K")

	assert_equal(second, live_copy_name("new.txt"), "next file")
	assert_equal(third, live_copy_name("lib/b.txt"), "over the folder line")
	assert_equal(past_the_end, live_copy_name("lib/b.txt"), "stays on the last")
	assert_equal(shown(), live_copy_name("new.txt"), "previous file")
	assert_equal(vim.api.nvim_get_current_win(), preview_win(), "still in the preview")
	assert_equal(vim.api.nvim_win_get_cursor(panel_win())[1], 2, "the panel follows")
end

function tests.hunk_keys_in_a_read_only_copy_visit_each_change_and_stop_at_the_ends()
	local root = repo()
	require("plugins.editor.git_changes")
	local older = git(root, "rev-parse", "--short", "HEAD")
	write(root, "a.txt", { "ONE", "two", "3", "four", "five", "six", "seven", "EIGHT" })
	git(root, "commit", "-qam", "three changes")
	vim.cmd.GitChanges({ args = { older, git(root, "rev-parse", "--short", "HEAD") } })
	wait_for_preview()
	vim.api.nvim_set_current_win(preview_win())
	vim.api.nvim_win_set_cursor(0, { 1, 0 })

	press("]h")
	assert_equal(vim.fn.line("."), 3, "next change")
	press("]h")
	assert_equal(vim.fn.line("."), 8, "last change")
	press("]h")
	assert_equal(vim.fn.line("."), 8, "stays at the last")
	press("[h")
	assert_equal(vim.fn.line("."), 3, "previous change")
	press("[h")
	press("[h")
	assert_equal(vim.fn.line("."), 1, "stays at the first")
end

function tests.dot_and_comma_in_a_preview_go_to_the_next_and_previous_change()
	local root = repo()
	require("plugins.editor.git_changes")
	local older = git(root, "rev-parse", "--short", "HEAD")
	write(root, "a.txt", { "ONE", "two", "3", "four", "five", "six", "seven", "EIGHT" })
	git(root, "commit", "-qam", "three changes")
	vim.cmd.GitChanges({ args = { older, git(root, "rev-parse", "--short", "HEAD") } })
	wait_for_preview()
	vim.api.nvim_set_current_win(preview_win())
	vim.api.nvim_win_set_cursor(0, { 1, 0 })

	vim.cmd.normal(".")
	local next_change = vim.fn.line(".")
	vim.cmd.normal(".")
	local last_change = vim.fn.line(".")
	vim.cmd.normal(",")

	assert_equal(next_change, 3, "next change")
	assert_equal(last_change, 8, "last change")
	assert_equal(vim.fn.line("."), 3, "previous change")
end

--- Lua for the whole config's nvim, run in an empty folder: commits a.lua with three
--- functions, at lines 1, 5 and 9, changes each one's body, on lines 2, 6 and 10, then
--- runs before_open, previews the change and runs after_open there.
---@param before_open string[]
---@param after_open string[]
---@return string[]
local function three_changed_functions_probe(before_open, after_open)
	local probe = {
		"local function git(...)",
		"  local done = vim.system({ 'git', ... }, { text = true }):wait()",
		"  assert(done.code == 0, done.stderr)",
		"end",
		"local function write_functions(returns)",
		"  local lines = {}",
		"  for _, name in ipairs({ 'alpha', 'beta', 'gamma' }) do",
		"    vim.list_extend(lines, { 'local function ' .. name .. '()', '\\treturn ' .. returns, 'end', '' })",
		"  end",
		"  vim.fn.writefile(lines, 'a.lua')",
		"end",
		"git('init', '-q', '-b', 'main')",
		"git('config', 'user.name', 'Test')",
		"git('config', 'user.email', 'test@example.com')",
		"write_functions(1)",
		"git('add', '-A')",
		"git('commit', '-qm', 'first')",
		"write_functions(2)",
		"git('commit', '-qam', 'second')",
	}
	vim.list_extend(probe, before_open)
	vim.list_extend(probe, {
		"vim.cmd.GitChanges({ args = { 'HEAD~1', 'HEAD' } })",
		"assert(vim.wait(5000, function() return vim.api.nvim_buf_get_name(0):match('^git%-') end, 10))",
	})
	return vim.list_extend(probe, after_open)
end

function tests.greater_and_less_than_in_a_preview_go_to_the_next_and_previous_function()
	local probe = three_changed_functions_probe({}, {
		"vim.api.nvim_win_set_cursor(0, { 1, 0 })",
		"local lines = {}",
		"for _, key in ipairs({ '>', '>', '<' }) do",
		"  vim.cmd.normal(key)",
		"  table.insert(lines, vim.fn.line('.'))",
		"end",
		"io.write(table.concat(lines, ' '))",
	})

	local result = h.start_config(probe)

	assert_equal(result.stderr, "", "errors")
	assert_equal(result.stdout, "5 9 5", "lines visited")
end

function tests.comma_in_a_preview_moves_at_once_when_the_file_type_has_local_leader_keys()
	local nvim = h.start_config_in_terminal()
	local mapped_by_the_file_type = {
		"vim.api.nvim_create_autocmd('FileType', { pattern = 'lua', callback = function(event)",
		"  vim.keymap.set('n', '<localleader>x', '<Nop>', { buffer = event.buf })",
		"end })",
	}
	local report_cursor_lines = {
		"vim.o.timeoutlen = 60000",
		"vim.api.nvim_win_set_cursor(0, { 6, 0 })",
		"local test_channel = ...",
		"vim.api.nvim_create_autocmd('CursorMoved', { buffer = 0, callback = function()",
		"  vim.rpcnotify(test_channel, 'nvim_set_var', 'preview_line', vim.fn.line('.'))",
		"end })",
	}
	local probe = three_changed_functions_probe(mapped_by_the_file_type, report_cursor_lines)
	-- The line comes back as the cursor moves: a request would wait behind a key that
	-- is waiting for the rest of a mapping. This is the test's own channel there.
	local test_channel = vim.rpcrequest(nvim.channel, "nvim_get_api_info")[1]
	vim.rpcrequest(nvim.channel, "nvim_exec_lua", table.concat(probe, "\n"), { test_channel })

	vim.rpcrequest(nvim.channel, "nvim_input", ",")
	local moved = vim.wait(2000, function()
		return vim.g.preview_line == 2
	end, 20)
	vim.fn.jobstop(nvim.job)

	assert_equal(moved, true, "at the previous change without waiting")
end

function tests.a_file_edited_from_the_review_keeps_its_unsaved_edits_when_another_file_shows()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	press("<leader>gd")
	wait_for_preview()
	select_file("new.txt")
	press_in_preview("e")
	local edited = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_lines(edited, 0, -1, false, { "unsaved work" })

	select_file("a.txt")

	assert_equal(vim.api.nvim_buf_is_valid(edited), true, "edited buffer")
	assert_equal(vim.api.nvim_buf_get_lines(edited, 0, -1, false), { "unsaved work" }, "edits")
end

function tests.a_closed_preview_window_gets_a_new_split_beside_the_panel()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	write(root, "new.txt", { "brand new" })
	press("<leader>gd")
	wait_for_preview()
	local width = vim.api.nvim_win_get_width(panel_win())
	vim.api.nvim_win_close(preview_win(), true)
	assert_equal(#vim.api.nvim_tabpage_list_wins(0), 1, "only the panel left")

	select_file("new.txt")

	assert_equal(#vim.api.nvim_tabpage_list_wins(0), 2, "windows")
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), live_copy_name("new.txt"), "preview")
	assert_equal(vim.api.nvim_win_get_width(panel_win()), width, "panel width")
end

function tests.the_panel_window_is_a_plain_list_of_fixed_width()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()

	local opts = vim.wo[panel_win()]
	assert_equal({ opts.number, opts.signcolumn, opts.wrap }, { false, "no", false }, "chrome")
	assert_equal({ opts.cursorline, opts.winfixwidth }, { true, true }, "list behaviour")
	assert_equal(vim.bo[panel_buf()].modifiable, false, "read-only")
end

function tests.the_panel_as_the_last_window_gives_way_to_an_empty_buffer()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	vim.api.nvim_win_close(preview_win(), true)

	press("<leader>gd")

	assert_equal(panel_buf(), nil, "panel")
	assert_equal(#vim.api.nvim_tabpage_list_wins(0), 1, "windows")
end

function tests.closing_returns_to_the_file_and_clears_the_review()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "new.txt", { "brand new" })
	write(root, "a.txt", { "changed" })
	vim.cmd.edit(vim.fs.joinpath(root, "lib/b.txt"))
	local origin = vim.api.nvim_get_current_buf()
	press("<leader>gd")
	wait_for_preview()
	local copy = preview_buf()
	press_in_preview("e")
	local edited = vim.api.nvim_get_current_buf()

	press("<leader>gd")

	assert_equal(panel_buf(), nil, "panel closed")
	assert_equal(vim.api.nvim_get_current_buf(), origin, "back on the original file")
	assert_equal(vim.api.nvim_buf_is_valid(copy), false, "copy gone")
	assert_equal(#tint_marks(edited), 0, "tint cleared from the file edited")
end

function tests.changes_since_a_commit_list_committed_and_untracked_files()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "new.txt", { "brand new" })
	vim.cmd.GitChanges("HEAD~1")
	wait_for_preview()
	local lines = panel_lines()
	assert_contains(lines, "since " .. git(root, "rev-parse", "--short", "HEAD~1") .. " first", "title")
	assert_contains(lines, "a.txt", "committed change")
	assert_contains(lines, "new.txt", "untracked file")
	assert_equal(removed_lines_shown(preview_buf()), { "three" }, "tint against that commit")
	wait_for(function()
		return require("gitsigns.config").config.base == git(root, "rev-parse", "--short", "HEAD~1")
	end, "gitsigns' base to follow the panel")
	press("<leader>gd")
	wait_for(function()
		return require("gitsigns.config").config.base == nil
	end, "gitsigns' base to go back")
end

function tests.a_commit_range_previews_read_only_copies_with_hunk_keys()
	local root = repo()
	require("plugins.editor.git_changes")
	local older, newer = git(root, "rev-parse", "--short", "HEAD~1"), git(root, "rev-parse", "--short", "HEAD")
	write(root, "a.txt", { "the working tree must not show" })
	vim.cmd.GitChanges({ args = { older, newer } })
	wait_for_preview()
	assert_contains(panel_lines(), ("%s → %s"):format(older, newer), "title")
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), ("git-%s://a.txt"):format(newer), "copy's name")
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, -1, false), EDITED, "copy's text")
	assert_equal(vim.bo[preview_buf()].modifiable, false, "read-only")
	assert_equal(removed_lines_shown(preview_buf()), { "three" }, "tint")
	vim.api.nvim_buf_call(panel_buf(), function()
		assert_equal(vim.fn.maparg("]h", "n", false, true).buffer, nil, "panel has no hunk keys")
	end)
	vim.api.nvim_buf_call(preview_buf(), function()
		assert_equal(vim.fn.maparg("]h", "n", false, true).buffer, 1, "copy has hunk keys")
	end)
	assert_equal(require("gitsigns.config").config.base, nil, "gitsigns' base untouched")
end

function tests.one_commit_shows_only_what_it_changed()
	local root = repo()
	require("plugins.editor.git_changes")
	vim.cmd.GitChanges({ args = { "--commit", "HEAD" } })
	wait_for_preview()
	local lines = panel_lines()
	assert_contains(lines, "a.txt", "changed file")
	refute_contains(lines, "gone.txt", "file from the earlier commit")
	assert_equal(#vim.tbl_keys(lines), 2, "title and one file")
	assert_contains(lines, git(root, "rev-parse", "--short", "HEAD"), "title")
end

--- Copies to the + register land in vim.g.copied.
local function stub_clipboard()
	vim.g.clipboard = {
		name = "test",
		copy = {
			["+"] = function(lines)
				vim.g.copied = lines[1]
			end,
			["*"] = function() end,
		},
		paste = {
			["+"] = function()
				return {}
			end,
			["*"] = function()
				return {}
			end,
		},
	}
end

--- Copies the open panel's commit hash with its key, once the panel has its preview.
---@return string[] notified
local function copy_commit_hash_from_panel()
	stub_clipboard()
	local notified = capture_notifications()
	wait_for_preview()
	vim.api.nvim_set_current_win(panel_win())
	press("<leader>yc")
	return notified
end

function tests.the_panel_copies_the_hash_of_the_commit_it_shows()
	local root = repo()
	require("plugins.editor.git_changes")

	vim.cmd.GitChanges({ args = { "--commit", "HEAD~1" } })
	local notified = copy_commit_hash_from_panel()

	assert_equal(vim.g.copied, git(root, "rev-parse", "HEAD~1"), "full hash")
	assert_contains(notified, "Copied the hash of " .. git(root, "log", "-1", "--format=%h %s", "HEAD~1"), "message")
end

function tests.a_commit_range_copies_its_later_commit()
	local root = repo()
	require("plugins.editor.git_changes")

	vim.cmd.GitChanges({ args = { "HEAD~1", "HEAD" } })
	copy_commit_hash_from_panel()

	assert_equal(vim.g.copied, git(root, "rev-parse", "HEAD"), "the later commit")
end

function tests.changes_since_a_commit_copy_that_commit()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "new.txt", { "brand new" })

	vim.cmd.GitChanges("HEAD~1")
	copy_commit_hash_from_panel()

	assert_equal(vim.g.copied, git(root, "rev-parse", "HEAD~1"), "the commit they are since")
end

function tests.uncommitted_changes_copy_the_commit_they_sit_on()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })

	press("<leader>gd")
	copy_commit_hash_from_panel()

	assert_equal(vim.g.copied, git(root, "rev-parse", "HEAD"), "HEAD")
end

function tests.the_first_commit_compares_against_the_empty_tree()
	local root = repo()
	require("plugins.editor.git_changes")
	vim.cmd.GitChanges({ args = { "--commit", "HEAD~1" } })
	wait_for_preview()
	local lines = panel_lines()
	assert_contains(lines, "empty → " .. git(root, "rev-parse", "--short", "HEAD~1"), "title")
	assert_contains(lines, "gone.txt", "every file is new")
end

function tests.staged_changes_preview_the_index_copy()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "one", "two", "staged", "four", "five", "six", "seven", "eight" })
	git(root, "add", "a.txt")
	write(root, "a.txt", { "only in the working tree" })
	vim.cmd.GitChanges("--cached")
	wait_for_preview()
	assert_contains(panel_lines(), git(root, "rev-parse", "--short", "HEAD") .. " → staged", "title")
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), "git-staged://a.txt", "copy's name")
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 2, 3, false), { "staged" }, "index text")
	assert_equal(removed_lines_shown(preview_buf()), { "THREE" }, "tint")
end

function tests.nothing_staged_says_so_and_leaves_the_open_panel()
	local root = repo()
	require("plugins.editor.git_changes")
	local notified = capture_notifications()
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	local open = panel_buf()
	vim.cmd.GitChanges("--cached")
	assert_contains(notified, "Nothing staged", "notification")
	assert_equal(panel_buf(), open, "panel left open")
end

function tests.an_empty_range_says_so_and_leaves_the_open_panel()
	local root = repo()
	require("plugins.editor.git_changes")
	local notified = capture_notifications()
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	local open = panel_buf()
	vim.cmd.GitChanges({ args = { "HEAD", "HEAD" } })
	assert_contains(notified, "No changes since", "notification")
	assert_equal(panel_buf(), open, "panel left open")
end

function tests.a_file_name_with_spaces_is_listed_and_previewed_whole()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "with a space.txt", { "new" })
	press("<leader>gd")
	wait_for_preview()
	assert_contains(panel_lines(), "with a space.txt", "row")
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), live_copy_name("with a space.txt"), "preview")
end

function tests.a_removed_tab_is_drawn_as_the_spaces_the_buffer_would_show()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "tabbed.txt", { "\tindented", "kept" })
	git(root, "add", "-A")
	git(root, "commit", "-qm", "tabs")
	write(root, "tabbed.txt", { "kept" })
	vim.o.tabstop = 4
	press("<leader>gd")
	wait_for_preview()
	assert_equal(removed_lines_shown(preview_buf()), { "    indented" }, "removed line")
end

function tests.removing_the_first_line_draws_it_above_the_top_of_the_file()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", vim.list_slice(EDITED, 2))
	press("<leader>gd")
	wait_for_preview()
	local mark = tint_marks(preview_buf())[1]
	assert_equal({ mark[2], mark[4].virt_lines_above }, { 0, true }, "row and side")
end

function tests.removing_a_later_line_draws_it_below_the_line_before()
	local root = repo()
	require("plugins.editor.git_changes")
	local without_three = { "one", "two", "four", "five", "six", "seven", "eight" }
	write(root, "a.txt", without_three)
	press("<leader>gd")
	wait_for_preview()
	local mark = tint_marks(preview_buf())[1]
	assert_equal({ mark[2], mark[4].virt_lines_above or false }, { 1, false }, "row and side")
end

function tests.no_changes_says_so_without_opening_a_panel()
	repo()
	require("plugins.editor.git_changes")
	local notified = capture_notifications()
	press("<leader>gd")
	assert_contains(notified, "No changes", "notification")
	assert_equal(panel_buf(), nil, "panel")
end

function tests.nothing_since_a_commit_shows_what_that_commit_changed()
	local root = repo()
	require("plugins.editor.git_changes")
	local notified = capture_notifications()
	vim.cmd.GitChanges("HEAD")
	wait_for_preview()
	assert_contains(notified, "Nothing has changed since", "notification")
	assert_contains(panel_lines(), git(root, "rev-parse", "--short", "HEAD~1") .. " → ", "title")
end

function tests.a_rename_previews_against_the_old_path()
	local root = repo()
	require("plugins.editor.git_changes")
	git(root, "mv", "old_name.txt", "new_name.txt")
	write(root, "new_name.txt", { "keeps", "its", "words", "when", "renamed", "and more" })
	git(root, "add", "-A")
	vim.cmd.GitChanges({ args = { "--cached" } })
	wait_for_preview()
	local lines = panel_lines()
	assert_contains(lines, "new_name.txt", "new name")
	refute_contains(lines, "old_name.txt", "old name")
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), "git-staged://new_name.txt", "copy's name")
	assert_equal(#tint_marks(preview_buf()), 1, "one added line, not a whole new file")
end

function tests.a_staged_rename_lists_one_file_among_uncommitted_changes()
	local root = repo()
	require("plugins.editor.git_changes")
	git(root, "mv", "old_name.txt", "new_name.txt")
	write(root, "new_name.txt", { "keeps", "its", "words", "when", "renamed", "and more" })
	press("<leader>gd")
	wait_for_preview()
	local lines = panel_lines()
	assert_contains(lines, "new_name.txt", "new name")
	refute_contains(lines, "old_name.txt", "old name")
	assert_equal(#lines, 1, "one row")
	assert_equal(removed_lines_shown(preview_buf()), {}, "compared with the old path, nothing was removed")
end

function tests.saving_a_file_relists_the_changes()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", { "changed" })
	press("<leader>gd")
	wait_for_preview()
	write(root, "new.txt", { "appeared" })
	vim.api.nvim_exec_autocmds("BufWritePost", { pattern = "*" })
	assert_contains(panel_lines(), "new.txt", "relisted file")
end

function tests.the_uncommitted_row_opens_the_uncommitted_changes()
	local root = repo()
	local pickers = {}
	stub_picker(pickers, function(rows)
		return rows[1]
	end)
	write(root, "a.txt", { "changed" })
	vim.cmd.GitChanges("--commit")
	assert_equal(pickers[1].rows[1].subject, "<Uncommitted>", "first row")
	assert_equal(pickers[1].rows[1].commit, nil, "row has no commit")
	wait_for_preview()
	refute_contains(panel_lines(), "since", "uncommitted panel has no title")
end

function tests.the_commit_picker_has_no_uncommitted_row_on_a_clean_tree()
	local root = repo()
	local pickers = {}
	stub_picker(pickers, function(rows)
		return rows[1]
	end)
	vim.cmd.GitChanges("--commit")
	assert_equal(pickers[1].rows[1].commit, git(root, "rev-parse", "--short", "HEAD"), "first row")
	assert_equal(#pickers[1].rows, 2, "only the commits")
end

function tests.previews_of_a_commit_and_of_uncommitted_changes_are_different_commands()
	local root = repo()
	local pickers = {}
	stub_picker(pickers, function(rows)
		return rows[1]
	end)
	write(root, "a.txt", { "changed" })
	vim.cmd.GitChanges("--commit")
	assert_equal(pickers[1].preview_command("abc123"), { "git", "-C", root, "show", "abc123" }, "commit preview")
	assert_contains(pickers[1].preview_command(nil), "git -C", "uncommitted preview runs a shell")
end

function tests.picking_two_commits_opens_the_range_between_them()
	local root = repo()
	local older, newer = git(root, "rev-parse", "--short", "HEAD~1"), git(root, "rev-parse", "--short", "HEAD")
	local pickers = {}
	stub_picker(pickers, function(rows, title)
		if title == "Diff Changes Since Commit" then
			return rows[#rows]
		end
		return rows[#rows]
	end)
	vim.cmd.GitChanges()
	assert_equal(pickers[2].rows[1].subject, "Your files as they are now", "first later row")
	wait_for_preview()
	assert_contains(panel_lines(), ("%s → %s"):format(older, newer), "title")
end

function tests.picking_the_newest_commit_skips_the_second_picker()
	local root = repo()
	local pickers = {}
	stub_picker(pickers, function(rows)
		return rows[1]
	end)
	write(root, "a.txt", { "changed" })
	vim.cmd.GitChanges()
	assert_equal(#pickers, 1, "pickers shown")
	wait_for_preview()
	assert_contains(panel_lines(), "since " .. git(root, "rev-parse", "--short", "HEAD"), "title")
end

function tests.opening_a_second_review_replaces_the_first()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "new.txt", { "brand new" })
	vim.cmd.GitChanges("HEAD~1")
	wait_for_preview()
	vim.cmd.GitChanges({ args = { "--commit", "HEAD" } })
	wait_for(function()
		return panel_buf() and not vim.tbl_contains(panel_lines(), "new.txt")
	end, "the second panel")
	local panels = vim.tbl_filter(function(buf)
		return vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "gitchanges"
	end, vim.api.nvim_list_bufs())
	assert_equal(#panels, 1, "open panels")
end

function tests.a_file_without_a_final_newline_shows_only_its_real_change()
	local root = repo()
	require("plugins.editor.git_changes")
	edit_a_file_without_a_final_newline(root)
	press("<leader>gd")
	wait_for_preview()
	assert_equal(vim.api.nvim_buf_get_name(preview_buf()), live_copy_name("c.txt"), "previewed file")
	assert_equal(removed_lines_shown(preview_buf()), { "first" }, "removed lines")
end

function tests.an_unsaved_edit_counts_the_final_newline_saving_will_add()
	local root = repo()
	require("plugins.editor.git_changes")
	edit_a_file_without_a_final_newline(root)
	press("<leader>gd")
	wait_for_preview()
	press_in_preview("e")
	local buf = preview_buf()
	vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "MIDDLE" })
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
	assert_equal(removed_lines_shown(buf), { "first", "middle", "} // namespace x" }, "removed lines")
end

function tests.a_commit_range_shows_only_real_changes_to_a_file_without_a_final_newline()
	local root = repo()
	require("plugins.editor.git_changes")
	edit_a_file_without_a_final_newline(root)
	local older = git(root, "rev-parse", "--short", "HEAD")
	git(root, "commit", "-qam", "edit the first line")
	vim.cmd.GitChanges({ args = { older, git(root, "rev-parse", "--short", "HEAD") } })
	wait_for_preview()
	assert_equal(vim.api.nvim_buf_get_lines(preview_buf(), 0, -1, false), NO_FINAL_NEWLINE_EDITED, "copy's text")
	assert_equal(removed_lines_shown(preview_buf()), { "first" }, "removed lines")
end

function tests.the_panel_marks_staged_and_partly_staged_files()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	write(root, "lib/b.txt", { "staged" })
	git(root, "add", "a.txt", "lib/b.txt")
	write(root, "lib/b.txt", { "staged, then changed again" })
	write(root, "new.txt", { "untracked" })
	press("<leader>gd")
	local lines = panel_lines()
	assert_equal(
		vim.tbl_map(staged_mark, { lines[1], lines[2], lines[4] }),
		{ "●", " ", "◐" },
		"marks of a.txt, new.txt and lib/b.txt"
	)
end

function tests.s_stages_the_file_under_the_cursor_and_again_unstages_it()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	write(root, "new.txt", { "untracked" })
	press("<leader>gd")
	select_file("new.txt")
	press_in_panel("s")
	assert_equal(staged_paths(root), { "new.txt" }, "staged after s")
	assert_equal(staged_mark(panel_lines()[2]), "●", "new.txt's mark")
	press_in_panel("s")
	assert_equal(staged_paths(root), {}, "staged after s again")
end

function tests.s_unstages_before_the_first_commit()
	local root = vim.fn.tempname()
	vim.fn.mkdir(root, "p")
	git(root, "init", "-q", "-b", "main")
	write(root, "first.txt", { "never committed" })
	git(root, "add", "first.txt")
	vim.cmd.cd(root)
	vim.cmd.edit(vim.fs.joinpath(root, "first.txt"))
	require("gitsigns").setup({})
	require("plugins.editor.git_changes")
	press("<leader>gd")
	press_in_panel("s")
	assert_equal(staged_paths(root), {}, "staged after s")
end

function tests.dot_stages_everything_with_untracked_and_deleted_files()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	write(root, "new.txt", { "untracked" })
	vim.fn.delete(vim.fs.joinpath(root, "gone.txt"))
	press("<leader>gd")
	press_in_panel(".")
	assert_equal(staged_paths(root), { "a.txt", "gone.txt", "new.txt" }, "staged")
	assert_equal(git(root, "status", "--porcelain"), "M  a.txt\nD  gone.txt\nA  new.txt", "nothing left unstaged")
end

function tests.c_commits_what_is_staged_with_the_message_typed()
	local root = repo()
	require("plugins.editor.git_changes")
	local checked = stub_message_checks({})
	stub_input({ "Put the third line back" })
	local prompts = stub_select(nil)
	write(root, "a.txt", ORIGINAL)
	git(root, "add", "a.txt")
	press("<leader>gd")
	press_in_panel("c")
	wait_for(function()
		return git(root, "log", "-1", "--format=%s") == "Put the third line back"
	end, "the commit")
	assert_equal(vim.fn.readfile(checked), { "Put the third line back" }, "message checked")
	assert_equal(git(root, "status", "--porcelain"), "", "nothing left")
	wait_for(function()
		return vim.list_contains(panel_lines(), "No changes")
	end, "the panel relisted")
	assert_equal(prompts, {}, "no push offered without a remote")
end

function tests.a_message_with_problems_can_be_edited_before_committing()
	local root = repo()
	require("plugins.editor.git_changes")
	stub_message_checks({ "Subject ends with a period" })
	local defaults = stub_input({ "Put it back.", "Put it back" })
	local prompts = stub_select("Edit the message")
	write(root, "a.txt", ORIGINAL)
	git(root, "add", "a.txt")
	press("<leader>gd")
	press_in_panel("c")
	assert_equal({ defaults[1], defaults[2] }, { "", "Put it back." }, "the second box starts with what was typed")
	assert_equal(prompts[1], "Subject ends with a period. Commit anyway?", "problems shown")
	assert_equal(git(root, "log", "-1", "--format=%s"), "second", "no commit while the message is edited")
end

function tests.a_message_with_problems_commits_anyway_when_told_to()
	local root = repo()
	require("plugins.editor.git_changes")
	stub_message_checks({ "Subject ends with a period" })
	stub_input({ "Put it back." })
	stub_select("Commit anyway")
	write(root, "a.txt", ORIGINAL)
	git(root, "add", "a.txt")
	press("<leader>gd")
	press_in_panel("c")
	wait_for(function()
		return git(root, "log", "-1", "--format=%s") == "Put it back."
	end, "the commit")
end

function tests.c_with_nothing_staged_picks_files_first()
	local root = repo()
	require("plugins.editor.git_changes")
	stub_message_checks({})
	stub_input({ "Put the third line back" })
	stub_select(nil)
	local offered
	require("plugins.editor.git_changes.staging").pick_files = function(_, files, on_pick)
		offered = vim.tbl_map(function(file)
			return file.path
		end, files)
		on_pick({ "a.txt" })
	end
	write(root, "a.txt", ORIGINAL)
	write(root, "new.txt", { "left out" })
	press("<leader>gd")
	press_in_panel("c")
	assert_equal(offered, { "a.txt", "new.txt" }, "files offered")
	wait_for(function()
		return git(root, "log", "-1", "--format=%s") == "Put the third line back"
	end, "the commit")
	assert_equal(git(root, "show", "--name-only", "--format=", "HEAD"), "a.txt", "committed files")
end

function tests.a_commit_offers_to_push_and_pushes()
	local root = repo()
	require("plugins.editor.git_changes")
	local remote = vim.fn.tempname()
	git(root, "init", "-q", "--bare", remote)
	git(root, "remote", "add", "origin", remote)
	git(root, "push", "-q", "-u", "origin", "main")
	stub_message_checks({})
	stub_input({ "Put the third line back" })
	local prompts = stub_select("Push")
	write(root, "a.txt", ORIGINAL)
	git(root, "add", "a.txt")
	press("<leader>gd")
	press_in_panel("c")
	wait_for(function()
		return git(remote, "log", "-1", "--format=%s", "main") == "Put the third line back"
	end, "the push")
	assert_equal(prompts, { "Push to origin/main?" }, "push offered")
end

function tests.staging_keys_work_from_any_file_and_relist_an_open_panel()
	local root = repo()
	require("plugins.editor.git_changes")
	write(root, "a.txt", ORIGINAL)
	write(root, "new.txt", { "untracked" })
	local offered
	require("plugins.editor.git_changes.staging").pick_files = function(_, files, on_pick)
		offered = #files
		on_pick({ "new.txt" })
	end
	press("<leader>gf")
	assert_equal(offered, 2, "files offered")
	assert_equal(staged_paths(root), { "new.txt" }, "staged by the pick")
	press("<leader>gd")
	vim.cmd.wincmd("p")
	press("<leader>g.")
	assert_equal(staged_paths(root), { "a.txt", "new.txt" }, "staged by <leader>g.")
	assert_equal(staged_mark(panel_lines()[1]), "●", "the open panel shows it")
end

function tests.a_range_of_commits_has_no_staging_keys()
	local root = repo()
	require("plugins.editor.git_changes")
	vim.cmd.GitChanges({ args = { "--commit", "HEAD" } })
	wait_for_preview()
	vim.api.nvim_buf_call(panel_buf(), function()
		assert_equal(vim.fn.maparg("s", "n", false, true).buffer, nil, "no s")
	end)
	assert_equal(git(root, "status", "--porcelain"), "", "untouched")
end

return tests
