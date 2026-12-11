local uv = vim.uv
local fn, api, o = vim.fn, vim.api, vim.o

local M = {}

-- --- Types ------------------------------------------------------------------

---The window dimension being resized.
---`width` uses columns; `height` uses rows.
---@alias Dimension "width"|"height"

---The side of the current window.
---For width:  `before` = left, `after` = right.
---For height: `before` = top, `after` = bottom.
---@alias Side "before"|"after"

---`absolute` always grows or shrinks the current window as requested.
---
---`edge-mirrored` mirrors the resize effect at opposite layout boundaries.
---It is designed for mappings using pairs of opposing directional keys.
---@alias ResizeBehavior "absolute"|"edge-mirrored"

---@class AccelerateConfig
---@field enabled boolean Whether hold acceleration is enabled.
---@field threshold_ms integer Time in milliseconds before acceleration starts.
---A value of `0` applies maximum speed immediately after the threshold.
---@field ramp_ms integer Time in milliseconds required to reach maximum speed.
---@field max_multiplier number Maximum speed relative to the configured step.

---@class Config
---@field step integer Default number of cells moved per repetition.
---@field accelerate AccelerateConfig Settings controlling hold acceleration.

---@class ResizeOpts
---@field behavior? ResizeBehavior Resize behavior. Defaults to `"absolute"`.
---@field step? integer Number of cells moved per repetition. Defaults to `config.step`.
---@field count? integer Number of repetitions. Defaults to `vim.v.count1`.

---@class AccelerateOpts
---@field enabled? boolean Whether hold acceleration is enabled.
---@field threshold_ms? integer Delay before acceleration starts, in milliseconds.
---@field ramp_ms? integer Duration of the acceleration ramp, in milliseconds.
---@field max_multiplier? number Maximum speed relative to the configured step.

---@class SetupOpts
---@field step? integer Default number of cells moved per repetition.
---@field accelerate? AccelerateOpts Partial acceleration configuration.

---@class DimensionSpec
---@field width boolean Whether this dimension represents window width.
---@field limit "columns"|"lines" Screen dimension used to limit resizing.
---@field winmin "winminwidth"|"winminheight" Minimum-size option for this dimension.
---@field get fun(win: integer): integer Returns the current window dimension.
---@field key table<Side, string> Directional keys used to find neighbouring windows.
---@field anchor table<Side, table> Anchors used to keep the opposite edge fixed.

---@class HoldState
---@field win integer Window ID associated with the current hold.
---@field sign integer Resize direction: `1` for increase, `-1` for decrease.
---@field dim Dimension Dimension being resized.
---@field start number Timestamp when the hold started, in milliseconds.
---@field last number Timestamp of the previous resize operation, in milliseconds.
---@field carry number Fractional cells accumulated during acceleration.

-- --- Configuration ----------------------------------------------------------

---@type Config
local config = {
	-- Default number of cells moved by one repetition.
	step = 1,

	-- Increase movement speed when the same resize operation is repeated.
	accelerate = {
		enabled = true,
		threshold_ms = 110,
		ramp_ms = 1500,
		max_multiplier = 6,
	},
}

-- Maximum interval between consecutive calls that still belong to the same hold.
local HOLD_TIMEOUT_MS = 80

---@type HoldState?
local hold

-- --- Dimension operations ---------------------------------------------------

---Dimension-specific window operations and layout information.
---
---`before` and `after` identify the two sides of the current window:
---  - Width:  before = left, after = right.
---  - Height: before = top, after = bottom.
---
---The anchors keep the opposite edge fixed:
---  - before: keep the right/bottom edge fixed.
---  - after:  keep the left/top edge fixed.
---@type table<Dimension, DimensionSpec>
local DIMS = {
	width = {
		width = true,
		limit = "columns",
		winmin = "winminwidth",
		get = api.nvim_win_get_width,
		key = {
			before = "h",
			after = "l",
		},
		anchor = {
			before = { anchor = "right" },
			after = { anchor = "left" },
		},
	},

	height = {
		width = false,
		limit = "lines",
		winmin = "winminheight",
		get = api.nvim_win_get_height,
		key = {
			before = "k",
			after = "j",
		},
		anchor = {
			before = { anchor = "bottom" },
			after = { anchor = "top" },
		},
	},
}

-- Window navigation and ID lookup.
local winnr, win_getid = fn.winnr, fn.win_getid

-- --- Resize primitives ------------------------------------------------------

---Set a window to an absolute width or height.
---
---When `side` is provided, the corresponding anchor keeps the opposite edge fixed:
---  - `before`: keep the right/bottom edge fixed.
---  - `after`:  keep the left/top edge fixed.
---
---When `side` is omitted, Neovim uses its default resize anchor.
---@param d DimensionSpec Dimension-specific operations.
---@param win integer Window ID to resize.
---@param size integer Target width or height.
---@param side? Side Side from which the window is resized.
local function resize(d, win, size, side)
	local width, height = d.width and size or -1, d.width and -1 or size

	if side then
		api.nvim_win_resize(win, width, height, d.anchor[side])
	else
		api.nvim_win_resize(win, width, height)
	end
end

---Move one edge of a window by a relative number of cells.
---
---A positive `delta` grows the window; a negative `delta` shrinks it.
---
---The actual size change is measured after resizing because Neovim may apply
---layout constraints that prevent the requested size from being reached.
---@param d DimensionSpec Dimension-specific operations.
---@param win integer Window ID to resize.
---@param side? Side Edge from which the window is resized. `nil` uses Neovim's default anchor.
---@param delta integer Signed number of cells to move.
---@return integer actual_delta Actual size change. Positive means growth; negative means shrinkage.
local function stretch(d, win, side, delta)
	local size = d.get(win)
	local target = math.max(1, size + delta)

	if target == size then
		return 0
	end

	resize(d, win, target, side)

	return d.get(win) - size
end

---Divide a resize amount between the two sides of a window.
---
---Even amounts are split equally.
---
---For odd amounts, the extra cell is assigned according to the current
---window-size parity. After an odd resize, the size parity changes, so the
---extra cell naturally alternates sides on consecutive operations.
---@param step integer Total number of cells to distribute.
---@param size integer Current window dimension.
---@return integer before_amount Number of cells assigned to the before side.
---@return integer after_amount Number of cells assigned to the after side.
local function split_step(step, size)
	local half = math.floor(step / 2)

	if step % 2 == 0 then
		return half, half
	end

	if size % 2 == 0 then
		return half + 1, half
	end

	return half, half + 1
end

-- --- Available space --------------------------------------------------------

---Estimate how much space neighbouring windows can release on one side.
---
---Starting from the current window, this function traverses directional
---neighbours using `winnr()`.
---
---Each neighbour contributes the number of cells it can release without
---being reduced below `min_size`.
---
---Traversal stops when:
---  - The requested amount of space has been found.
---  - Navigation reaches a boundary or returns to the current window.
---  - A previously visited window is encountered.
---  - The traversal reaches the tab's window-count limit.
---
---This is an estimate rather than a guarantee. The actual resize result is
---measured by `stretch()` after Neovim applies the layout changes.
---@param d DimensionSpec Dimension-specific operations.
---@param win integer Current window ID.
---@param current_nr integer Current window number in the tab.
---@param window_count integer Number of windows in the current tab.
---@param side Side Direction in which neighbouring windows are searched.
---@param min_size integer Minimum size neighbouring windows must retain.
---@param want integer Maximum number of cells needed.
---@return integer available Estimated available space, capped at `want`.
local function room(d, win, current_nr, window_count, side, min_size, want)
	local direction = d.key[side]
	local total, last = 0, nil

	for distance = 1, window_count do
		local expression = distance == 1 and direction or distance .. direction
		local nr = winnr(expression)

		if nr == 0 or nr == current_nr then
			break
		end

		local id = win_getid(nr)

		if id == last or id == win then
			break
		end

		total = total + math.max(0, d.get(id) - min_size)

		if total >= want then
			return want
		end

		last = id
	end

	return total
end

---Grow the current window towards one side.
---
---The requested growth is limited to the space estimated by `room()`.
---The actual amount gained is returned because Neovim may apply additional
---layout constraints during resizing.
---@param d DimensionSpec Dimension-specific operations.
---@param win integer Current window ID.
---@param current_nr integer Current window number in the tab.
---@param window_count integer Number of windows in the current tab.
---@param side Side Side from which the current window should grow.
---@param want integer Requested number of cells to gain.
---@param min_size integer Minimum size neighbouring windows must retain.
---@return integer gained Actual number of cells gained by the current window.
local function grow(d, win, current_nr, window_count, side, want, min_size)
	if want <= 0 then
		return 0
	end

	local available = room(d, win, current_nr, window_count, side, min_size, want)

	if available <= 0 then
		return 0
	end

	return stretch(d, win, side, available)
end

---Shrink the current window from one side.
---
---The current window is never intentionally reduced below `min_size`.
---The released cells become available to the neighbouring layout on `side`.
---@param d DimensionSpec Dimension-specific operations.
---@param win integer Window ID to shrink.
---@param side Side Side from which the current window should shrink.
---@param want integer Requested number of cells to release.
---@param min_size integer Minimum allowed size of the current window.
---@return integer released Actual number of cells released.
local function shrink(d, win, side, want, min_size)
	local amount = math.min(want, d.get(win) - min_size)

	if amount <= 0 then
		return 0
	end

	return -stretch(d, win, side, -amount)
end

-- --- Resize strategies ------------------------------------------------------

---Increase the current window during one repetition.
---
---The requested growth is initially divided between both sides.
---
---If one side cannot provide its assigned share, the other side attempts
---to provide the remaining amount.
---
---If neither side provides any space, a final resize attempt lets Neovim
---redistribute the layout using its own resizing rules.
---@param d DimensionSpec Dimension-specific operations.
---@param step integer Number of cells to gain in this repetition.
---@param win integer Current window ID.
---@param size integer Current window dimension before this repetition.
---@param current_nr integer Current window number in the tab.
---@param window_count integer Number of windows in the current tab.
---@param min_size integer Minimum size neighbouring windows must retain.
local function increase_once(d, step, win, size, current_nr, window_count, min_size)
	local want_before, want_after = split_step(step, size)

	local taken_before = grow(
		d, win, current_nr, window_count, "before", want_before, min_size
	)
	local taken_after = grow(
		d, win, current_nr, window_count, "after", want_after, min_size
	)

	local remaining = step - taken_before - taken_after

	-- Let the after side provide any remaining space first.
	if remaining > 0 then
		remaining = remaining - grow(
			d, win, current_nr, window_count, "after", remaining, min_size
		)
	end

	-- Let the before side provide anything still remaining.
	if remaining > 0 then
		remaining = remaining - grow(
			d, win, current_nr, window_count, "before", remaining, min_size
		)
	end

	-- If neither side provided space, let Neovim attempt to redistribute the layout.
	if remaining == step then
		stretch(d, win, "after", step)
	end
end

---Decrease the current window during one repetition.
---
---The requested reduction is divided between both sides.
---
---If one side cannot receive its assigned share, the other side attempts
---to receive the remaining amount.
---
---The total reduction is limited so the current window does not intentionally
---go below `min_size`.
---@param d DimensionSpec Dimension-specific operations.
---@param step integer Maximum number of cells to release in this repetition.
---@param win integer Current window ID.
---@param size integer Current window dimension before this repetition.
---@param min_size integer Minimum allowed size of the current window.
local function decrease_once(d, step, win, size, min_size)
	local amount = math.min(step, size - min_size)

	if amount <= 0 then
		return
	end

	local want_before, want_after = split_step(amount, size)

	local given_before = shrink(d, win, "before", want_before, min_size)
	local given_after = shrink(d, win, "after", want_after, min_size)
	local remaining = amount - given_before - given_after

	-- Let the after side receive any remaining reduction first.
	if remaining > 0 then
		remaining = remaining - shrink(d, win, "after", remaining, min_size)
	end

	-- Let the before side receive anything still remaining.
	if remaining > 0 then
		shrink(d, win, "before", remaining, min_size)
	end
end

-- --- Acceleration -----------------------------------------------------------

---Calculate the movement step for a repeated resize operation.
---
---Acceleration is tracked separately for each combination of:
---  - Current window.
---  - Resize direction.
---  - Window dimension.
---
---A new hold begins when one of these changes or when the interval between
---consecutive calls exceeds `HOLD_TIMEOUT_MS`.
---
---The speed follows a quadratic ease-in curve:
---  - Before `threshold_ms`: use the normal step.
---  - During `ramp_ms`: gradually increase the speed.
---  - After `ramp_ms`: use `max_multiplier`.
---
---Fractional cells are carried between calls instead of being discarded
---by integer rounding. This keeps acceleration smooth at low multipliers.
---@param step integer Base number of cells per operation.
---@param sign integer Resize direction: `1` for increase, `-1` for decrease.
---@param dim Dimension Dimension being resized.
---@param win integer Window ID being resized.
---@return integer accelerated_step Number of whole cells to move this time.
local function accelerated(step, sign, dim, win)
	local acc = config.accelerate
	local now = uv.hrtime() / 1e6

	-- Start a new hold when the operation changes or the previous hold expires.
	if not hold
		or hold.win ~= win
		or hold.sign ~= sign
		or hold.dim ~= dim
		or now - hold.last > HOLD_TIMEOUT_MS
	then
		hold = {
			win = win,
			sign = sign,
			dim = dim,
			start = now,
			last = now,
			carry = 0,
		}
	end

	hold.last = now

	-- Keep the normal speed until the acceleration threshold is reached.
	local elapsed = now - hold.start - acc.threshold_ms

	if elapsed <= 0 then
		return step
	end

	-- Progress from 0 to 1 over the configured ramp duration.
	local t = acc.ramp_ms <= 0 and 1 or math.min(elapsed / acc.ramp_ms, 1)
	local multiplier = math.max(1, acc.max_multiplier)

	-- Quadratic ease-in: acceleration increases gradually over time.
	local speed = 1 + (multiplier - 1) * t * t

	-- Accumulate fractional movement and return only whole cells.
	hold.carry = hold.carry + step * speed

	local result = math.floor(hold.carry)
	hold.carry = hold.carry - result

	return result
end

-- --- Main operation ---------------------------------------------------------

---Execute a window resize operation.
---
---`absolute` (default):
---  - Increase always grows the current window.
---  - Decrease always shrinks the current window.
---  - The result is independent of the window's position in the layout.
---
---`edge-mirrored`:
---  - Designed for mappings that use pairs of opposing directional keys.
---    Map one direction to `decrease` and its opposite to `increase`.
---  - Between neighbouring windows, increase grows and decrease shrinks
---    the current window, distributing changes across both sides.
---  - At the before boundary (left/top), the same behavior is preserved.
---  - At the after boundary (right/bottom), the effects are reversed:
---      - Increase shrinks the current window.
---      - Decrease grows the current window.
---
---Floating windows are resized directly because they have no split neighbours.
---
---An explicit `opts.count` or Normal-mode count disables hold acceleration.
---Without an explicit count, `vim.v.count1` determines the repetition count.
---@param sign integer Resize direction: `1` for increase, `-1` for decrease.
---@param dim Dimension Dimension to resize: `"width"` or `"height"`.
---@param opts? ResizeOpts Per-call resize options.
local function run(sign, dim, opts)
	-- Validate the optional argument before accessing its fields.
	if opts ~= nil and type(opts) ~= "table" then
		error("opts must be a table", 3)
	end

	-- An omitted options table is equivalent to an empty one.
	opts = opts or {}

	-- Read per-call options and apply their defaults.
	local step = opts.step
	local repeats = opts.count
	local behavior = opts.behavior or "absolute"

	-- Reject unsupported resize behaviors.
	if behavior ~= "absolute" and behavior ~= "edge-mirrored" then
		error("behavior must be 'absolute' or 'edge-mirrored'", 3)
	end

	local d = assert(DIMS[dim], "dim must be 'width' or 'height'")

	-- The command-line window does not support normal window resizing.
	if fn.getcmdwintype() ~= "" then
		return
	end

	local win = api.nvim_get_current_win()
	local limit = o[d.limit]

	if limit <= 0 then
		return
	end

	-- Resolve the base step and keep it within the screen dimension.
	step = math.min(limit, math.max(1, math.floor(step or config.step)))

	-- An explicit count makes this a fixed-size operation, so disable acceleration.
	local has_count = repeats ~= nil or vim.v.count ~= 0

	if config.accelerate.enabled and not has_count then
		step = math.min(limit, accelerated(step, sign, dim, win))
	else
		hold = nil
	end

	-- Use the per-call count when provided; otherwise use Neovim's mapping count.
	repeats = math.max(0, math.floor(repeats or vim.v.count1))

	if repeats == 0 then
		return
	end

	-- Limit the total requested movement to the screen dimension.
	local n = math.min(repeats, math.ceil(limit / step))
	local total = math.min(step * n, limit)

	-- Floating windows have no split neighbours, so resize them directly.
	if api.nvim_win_get_config(win).relative ~= "" then
		stretch(d, win, nil, sign * total)
		return
	end

	-- Get the current window number and the number of windows in this tab.
	local current_nr = winnr()
	local window_count = winnr("$")

	-- A window is at an outer boundary when navigation returns itself.
	local at_before = current_nr == winnr(d.key.before)
	local at_after = current_nr == winnr(d.key.after)

	-- No separator exists along this dimension.
	if at_before and at_after then
		return
	end

	local min_size = math.max(1, o[d.winmin])

	-- Boundary windows have only one side available for resizing.
	if at_before or at_after then
		local side = at_before and "after" or "before"

		if behavior == "absolute" then
			-- Always preserve the requested effect on the current window.
			if sign > 0 then
				grow(d, win, current_nr, window_count, side, total, min_size)
			else
				shrink(d, win, side, total, min_size)
			end
		else
			-- Reverse the resize effect at the after boundary.
			local delta = sign * (at_before and 1 or -1) * total

			if delta > 0 then
				stretch(d, win, side, delta)
			else
				shrink(d, win, side, -delta, min_size)
			end
		end

		return
	end

	-- Interior windows distribute each repetition across both sides.
	for i = 1, n do
		local amount = math.min(step, limit - (i - 1) * step)
		local old_size = d.get(win)

		if sign > 0 then
			increase_once(
				d, amount, win, old_size, current_nr, window_count, min_size
			)
		else
			decrease_once(d, amount, win, old_size, min_size)
		end

		-- Stop when the current layout cannot make further progress.
		if d.get(win) == old_size then
			break
		end
	end
end

-- --- Public API -------------------------------------------------------------

---Increase the current window's width or height.
---
---`absolute` is the default behavior: the current window always grows.
---
---Use `behavior = "edge-mirrored"` for mappings using opposing directional
---keys. Map one direction to `decrease` and its opposite to `increase`.
---
---With this behavior:
---  - Between neighbours and at the before boundary, the current window grows.
---  - At the after boundary, the current window shrinks instead.
---
---Options:
---  - `behavior`: `"absolute"` or `"edge-mirrored"`; defaults to `"absolute"`.
---  - `step`: cells to gain per repetition; defaults to `config.step`.
---  - `count`: number of repetitions; defaults to `vim.v.count1`.
---
---Examples:
---  `increase("width")`
---  `increase("width", { behavior = "edge-mirrored" })`
---  `increase("width", { step = 2, count = 3 })`
---@param dim Dimension Dimension to increase: `"width"` or `"height"`.
---@param opts? ResizeOpts Per-call resize options.
function M.increase(dim, opts)
	run(1, dim, opts)
end

---Decrease the current window's width or height.
---
---`absolute` is the default behavior: the current window always shrinks.
---
---Use `behavior = "edge-mirrored"` for mappings using opposing directional
---keys. Map one direction to `decrease` and its opposite to `increase`.
---
---With this behavior:
---  - Between neighbours and at the before boundary, the current window shrinks.
---  - At the after boundary, the current window grows instead.
---
---The current window is not intentionally reduced below `winminwidth`
---or `winminheight`.
---
---Options:
---  - `behavior`: `"absolute"` or `"edge-mirrored"`; defaults to `"absolute"`.
---  - `step`: cells to release per repetition; defaults to `config.step`.
---  - `count`: number of repetitions; defaults to `vim.v.count1`.
---
---Examples:
---  `decrease("width")`
---  `decrease("width", { behavior = "edge-mirrored" })`
---  `decrease("height", { step = 2, count = 3 })`
---@param dim Dimension Dimension to decrease: `"width"` or `"height"`.
---@param opts? ResizeOpts Per-call resize options.
function M.decrease(dim, opts)
	run(-1, dim, opts)
end

---Update the module's default configuration.
---
---Provided values are deep-merged into the existing configuration.
---Unspecified fields keep their current values.
---
---Per-call options can still override `step` and `behavior`.
---
---Examples:
---  `setup({ step = 2 })`
---  `setup({ accelerate = { enabled = false } })`
---  `setup({ accelerate = { threshold_ms = 200, max_multiplier = 4 } })`
---@param opts? SetupOpts Configuration fields to override:
---  - `step`: default number of cells moved per repetition.
---  - `accelerate.enabled`: enable or disable hold acceleration.
---  - `accelerate.threshold_ms`: delay before acceleration starts.
---  - `accelerate.ramp_ms`: duration of the acceleration ramp.
---  - `accelerate.max_multiplier`: maximum speed multiplier.
function M.setup(opts)
	if opts and next(opts) then
		config = vim.tbl_deep_extend("force", config, opts)
	end
end

return M
