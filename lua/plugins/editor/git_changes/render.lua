--- The panel's text: a file list as lines and highlights, and the width to show them.

local devicons = require("nvim-web-devicons")

local M = {}

local MIN_WIDTH = 25
local MAX_WIDTH = 50

--- How much of an uncommitted file is staged, in a column after its status letter.
---@type table<StagedState, {text: string, group: string?}>
local STAGED_MARKS = {
	all = { text = "●", group = "GitSignsAdd" },
	part = { text = "◐", group = "GitSignsChange" },
	none = { text = " " },
}

local STATUS_HIGHLIGHTS = {
	["?"] = "GitSignsAdd",
	A = "GitSignsAdd",
	D = "GitSignsDelete",
	U = "DiagnosticError",
}

---@class PanelMark
---@field row integer 0-based
---@field col_start integer byte offset
---@field col_end integer byte offset
---@field group string

---@class PanelContent
---@field lines string[]
---@field marks PanelMark[]
---@field files_by_line table<integer, ChangedFile> keyed by 1-based line number

---@param files ChangedFile[]
---@param title string? a line above the list
---@return PanelContent
function M.content(files, title)
	local content = { lines = {}, marks = {}, files_by_line = {} }
	local notes = {}
	if title then
		table.insert(notes, title)
	end
	if #files == 0 then
		table.insert(notes, "No changes")
	end
	for _, note in ipairs(notes) do
		table.insert(content.lines, note)
		table.insert(content.marks, { row = #content.lines - 1, col_start = 0, col_end = #note, group = "Comment" })
	end
	if #files == 0 then
		return content
	end

	local current_dir = "."
	for _, file in ipairs(files) do
		local dir = vim.fs.dirname(file.path)
		if dir ~= current_dir and dir ~= "." then
			local header = dir .. "/"
			table.insert(content.lines, header)
			table.insert(
				content.marks,
				{ row = #content.lines - 1, col_start = 0, col_end = #header, group = "Directory" }
			)
		end
		current_dir = dir

		local name = vim.fs.basename(file.path)
		local icon, icon_group = devicons.get_icon(name, nil, { default = true })
		local indent = dir == "." and "" or "  "
		local staged = file.staged and STAGED_MARKS[file.staged]
		local status = staged and ("%s %s"):format(file.status, staged.text) or file.status
		local status_col = #indent
		local icon_col = status_col + #status + 1
		table.insert(content.lines, ("%s%s %s %s"):format(indent, status, icon, name))

		local row = #content.lines - 1
		local status_group = STATUS_HIGHLIGHTS[file.status] or "GitSignsChange"
		table.insert(
			content.marks,
			{ row = row, col_start = status_col, col_end = status_col + #file.status, group = status_group }
		)
		if staged and staged.group then
			local staged_col = status_col + #file.status + 1
			table.insert(
				content.marks,
				{ row = row, col_start = staged_col, col_end = staged_col + #staged.text, group = staged.group }
			)
		end
		table.insert(content.marks, { row = row, col_start = icon_col, col_end = icon_col + #icon, group = icon_group })
		content.files_by_line[#content.lines] = file
	end
	return content
end

---@param content PanelContent
---@return integer
function M.width(content)
	local widest = 0
	for _, line in ipairs(content.lines) do
		widest = math.max(widest, vim.fn.strdisplaywidth(line))
	end
	return math.min(math.max(widest + 2, MIN_WIDTH), MAX_WIDTH)
end

---@param files_by_line table<integer, ChangedFile>
---@param path string?
---@return integer?
function M.line_of(files_by_line, path)
	local first_file_line = nil
	for line, file in pairs(files_by_line) do
		if file.path == path then
			return line
		end
		first_file_line = math.min(first_file_line or line, line)
	end
	return first_file_line
end

--- The nearest file's line after line, or before it when step is -1, skipping folder
--- lines; nil past the last file or the first.
---@param files_by_line table<integer, ChangedFile>
---@param line integer
---@param step 1|-1
---@return integer?
function M.next_file_line(files_by_line, line, step)
	local last_line = 0
	for file_line in pairs(files_by_line) do
		last_line = math.max(last_line, file_line)
	end
	for candidate = line + step, step > 0 and last_line or 1, step do
		if files_by_line[candidate] then
			return candidate
		end
	end
	return nil
end

---@param files_by_line table<integer, ChangedFile>
---@return integer[] the lines with a file, in order
function M.file_lines(files_by_line)
	local lines = vim.tbl_keys(files_by_line)
	table.sort(lines)
	return lines
end

---@param count integer
---@param noun string
---@return string
local function count_of(count, noun)
	return ("%d %s%s"):format(count, noun, count == 1 and "" or "s")
end

--- How many of lines lie above top and below bottom, the window's first and last lines.
---@param lines integer[]
---@param top integer
---@param bottom integer
---@return integer above
---@return integer below
local function off_screen(lines, top, bottom)
	local above, below = 0, 0
	for _, line in ipairs(lines) do
		if line < top then
			above = above + 1
		elseif line > bottom then
			below = below + 1
		end
	end
	return above, below
end

--- "how many: all on screen", or with how many lie above and below the window.
---@param lines integer[]
---@param noun string
---@param top integer
---@param bottom integer
---@return string
local function on_screen_summary(lines, noun, top, bottom)
	local above, below = off_screen(lines, top, bottom)
	local parts = { count_of(#lines, noun) }
	if above == 0 and below == 0 then
		return parts[1] .. ", all on screen"
	end
	if above > 0 then
		table.insert(parts, ("↑ %d above"):format(above))
	end
	if below > 0 then
		table.insert(parts, ("↓ %d below"):format(below))
	end
	return table.concat(parts, " · ")
end

--- The panel's status line: its files, and how many are scrolled out of sight.
---@param file_lines integer[]
---@param top integer the first line on screen
---@param bottom integer the last line on screen
---@return string
function M.list_status(file_lines, top, bottom)
	return on_screen_summary(file_lines, "file", top, bottom)
end

---@class PreviewPlace
---@field path string
---@field file_number integer its place in the list
---@field file_count integer
---@field change_lines integer[] the first line of each change
---@field top integer the first line on screen
---@field bottom integer the last line on screen

--- The bar above the preview: which file of the list it is, and its changes out of sight.
---@param place PreviewPlace
---@return string
function M.preview_bar(place)
	local changes = #place.change_lines == 0 and "no changes"
		or on_screen_summary(place.change_lines, "change", place.top, place.bottom)
	return ("%s · file %d of %d · %s"):format(place.path, place.file_number, place.file_count, changes)
end

return M
