local uv = vim.uv
local fn, api, o = vim.fn, vim.api, vim.o

local M = {}

---@alias Dimension "width"|"height"
---@alias Side "before"|"after"

---@class AccelerateConfig
---@field enabled boolean Speed up while a key is held
---@field threshold_ms integer Time before acceleration starts
---@field ramp_ms integer Time to reach maximum speed (0 = immediate)
---@field max_multiplier number Maximum speed relative to step

---@class Config
---@field step integer Default cells per repetition
---@field accelerate AccelerateConfig

---@type Config
local config = {
	step = 1,
	accelerate = {
		enabled = true,
		threshold_ms = 110,
		ramp_ms = 1500,
		max_multiplier = 6,
	},
}

-- Maximum interval between consecutive key repeats to consider
-- them part of the same continuous hold operation.
local HOLD_TIMEOUT_MS = 80

---@class HoldState
---@field win integer
---@field sign integer
---@field dim Dimension
---@field start number
---@field last number
---@field carry number

-- Acceleration state only. No window-layout information is cached.
---@type HoldState?
local hold

---Dimension-specific operations.
---
---`before` means left/top; `after` means right/bottom.
---
---The anchor is the edge that stays fixed:
---  before -> right/bottom
---  after  -> left/top
---
---The neighbour on the moving side is resized first by nvim_win_resize().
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

local winnr, win_getid = fn.winnr, fn.win_getid

---Resize a window to an absolute size.
---
---When `side` is provided, its opposite edge remains anchored.
---When `side` is nil, use the default anchor.
local function resize(d, win, size, side)
	local width, height

	if d.width then
		width, height = size, -1
	else
		width, height = -1, size
	end

	if side then
		api.nvim_win_resize(win, width, height, d.anchor[side])
	else
		api.nvim_win_resize(win, width, height)
	end
end

---Move one edge of a window by `delta` cells.
---
---Positive delta grows the window; negative delta shrinks it.
---Returns the actual size change, which may differ from the requested delta
---when minimum sizes or layout constraints prevent the requested resize.
local function stretch(d, win, side, delta)
	local size = d.get(win)
	local target = math.max(1, size + delta)

	if target == size then
		return 0
	end

	resize(d, win, target, side)

	return d.get(win) - size
end

---Split an amount between the before and after sides.
---
---Even amounts are divided equally.
---For odd amounts, the spare cell goes to the side selected by the
---current window-size parity. Since resizing changes the parity when
---an odd amount is applied, consecutive repetitions alternate sides.
---@return integer before_amount
---@return integer after_amount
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

---Estimate available space on one side.
---
---Walks through directional neighbours and sums the cells they can
---give before reaching `min_size`.
---
---Traversal is bounded by the number of windows in the current tab.
---Stops earlier when navigation reaches the current window, a boundary,
---or a previously visited neighbour.
---
---This is an estimate. The actual resize result is measured separately
---because layout constraints may differ from the estimate.
local function room(d, win, current_nr, window_count, side, min_size, want)
	local direction = d.key[side]
	local total, last = 0, nil

	for distance = 1, window_count do
		-- winnr() accepts "h", "2h", "3h", etc.
		local expression = distance == 1 and direction or distance .. direction
		local nr = winnr(expression)

		-- Directional navigation has reached its boundary.
		if nr == 0 or nr == current_nr then
			break
		end

		local id = win_getid(nr)

		-- Stop if directional navigation returns a repeated window.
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
---Only requests the amount that the directional neighbours are estimated
---to provide. Returns the actual number of cells gained.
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

---Shrink the current window towards one side.
---
---The neighbour on that side receives the released cells.
---Never shrinks the window below `min_size`.
---Returns the actual number of cells given away.
local function shrink(d, win, side, want, min_size)
	local amount = math.min(want, d.get(win) - min_size)

	if amount <= 0 then
		return 0
	end

	return -stretch(d, win, side, -amount)
end

---Increase the current window by one repetition.
---
---Initially divides the requested amount between both sides.
---If one side cannot provide its share, the other side covers the shortfall.
local function increase_once(d, step, win, size, current_nr, window_count, min_size)
	local want_before, want_after = split_step(step, size)

	local taken_before = grow(d, win, current_nr, window_count, "before", want_before, min_size)
	local taken_after = grow(d, win, current_nr, window_count, "after", want_after, min_size)

	local remaining = step - taken_before - taken_after

	-- Give the shortfall to the after side first.
	if remaining > 0 then
		remaining = remaining - grow(d, win, current_nr, window_count, "after", remaining, min_size)
	end

	-- Let the before side cover anything still remaining.
	if remaining > 0 then
		remaining = remaining - grow(d, win, current_nr, window_count, "before", remaining, min_size)
	end

	-- Fallback when directional neighbour detection cannot represent
	-- the actual split relationship. Let Neovim decide how to redistribute.
	if remaining == step then
		stretch(d, win, "after", step)
	end
end

---Decrease the current window by one repetition.
---
---Initially divides the released amount between both sides.
---If one side cannot receive its share, the other side receives the shortfall.
local function decrease_once(d, step, win, size, min_size)
	local amount = math.min(step, size - min_size)

	if amount <= 0 then
		return
	end

	local want_before, want_after = split_step(amount, size)

	local given_before = shrink(d, win, "before", want_before, min_size)
	local given_after = shrink(d, win, "after", want_after, min_size)

	local remaining = amount - given_before - given_after

	-- Give the shortfall to the after side first.
	if remaining > 0 then
		remaining = remaining - shrink(d, win, "after", remaining, min_size)
	end

	-- Let the before side receive anything still remaining.
	if remaining > 0 then
		shrink(d, win, "before", remaining, min_size)
	end
end

---Accelerate movement while the same operation is held.
---
---Uses a quadratic ease-in curve from 1x to max_multiplier.
---Fractional movement is carried across repetitions to avoid losing
---sub-cell speed increments during acceleration.
---
---A new hold begins when the direction, dimension, or window changes,
---or when the interval between repetitions exceeds HOLD_TIMEOUT_MS.
---@param step integer
---@param sign integer
---@param dim Dimension
---@param win integer
---@return integer
local function accelerated(step, sign, dim, win)
	local acc = config.accelerate
	local now = uv.hrtime() / 1e6

	if not hold or hold.win ~= win or hold.sign ~= sign or hold.dim ~= dim or now - hold.last > HOLD_TIMEOUT_MS then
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

	local elapsed = now - hold.start - acc.threshold_ms

	-- Keep the original speed until the threshold has passed.
	if elapsed <= 0 then
		return step
	end

	-- A non-positive ramp means immediate maximum speed.
	local t = acc.ramp_ms <= 0 and 1 or math.min(elapsed / acc.ramp_ms, 1)
	local multiplier = math.max(1, acc.max_multiplier)

	local speed = 1 + (multiplier - 1) * t * t

	hold.carry = hold.carry + step * speed

	local result = math.floor(hold.carry)
	hold.carry = hold.carry - result

	return result
end

---Execute a resize operation.
---
---`sign`:
---  1  = increase
--- -1  = decrease
---
---The count is read synchronously because vim.v.count1 is only valid
---while the mapping is executing.
local function run(sign, dim, step, count)
	local d = assert(DIMS[dim], "dim must be 'width' or 'height'")

	-- The command-line window does not allow resizing other windows.
	if fn.getcmdwintype() ~= "" then
		return
	end

	local win = api.nvim_get_current_win()
	local limit = o[d.limit]

	if limit <= 0 then
		return
	end

	step = math.min(limit, math.max(1, math.floor(step or config.step)))

	-- An explicit count disables acceleration.
	local has_count = count ~= nil or vim.v.count ~= 0

	if config.accelerate.enabled and not has_count then
		step = math.min(limit, accelerated(step, sign, dim, win))
	else
		hold = nil
	end

	local repeats = count

	if repeats == nil then
		repeats = vim.v.count1
	end

	repeats = math.max(0, math.floor(repeats))

	if repeats == 0 then
		return
	end

	-- No more than the available screen dimension can be moved.
	local n = math.min(repeats, math.ceil(limit / step))
	local total = math.min(step * n, limit)

	-- Floating windows have no split neighbours.
	-- Apply all repetitions in a single resize.
	if api.nvim_win_get_config(win).relative ~= "" then
		stretch(d, win, nil, sign * total)
		return
	end

	-- Capture the current tab's window count once.
	-- This also provides a strict upper bound for neighbour traversal.
	local current_nr = winnr()
	local window_count = winnr("$")

	-- When there is no neighbour in a direction, winnr(direction)
	-- returns the current window number.
	local at_before = current_nr == winnr(d.key.before)
	local at_after = current_nr == winnr(d.key.after)

	-- There is no separator along this dimension.
	if at_before and at_after then
		return
	end

	local min_size = math.max(1, o[d.winmin])

	-- Edge window: only one separator exists.
	--
	-- Preserve the original directional behavior:
	-- increase moves the separator towards the after side;
	-- decrease moves it towards the before side.
	if at_before or at_after then
		local side = at_before and "after" or "before"
		local delta = sign * (at_before and 1 or -1) * total

		if delta > 0 then
			stretch(d, win, side, delta)
		else
			shrink(d, win, side, -delta, min_size)
		end

		return
	end

	-- Both sides exist.
	-- Every repetition reads the live window size and distributes its
	-- cells between both sides. No layout information is cached.
	local once = sign > 0 and increase_once or decrease_once

	for i = 1, n do
		local amount = math.min(step, limit - (i - 1) * step)
		local old_size = d.get(win)

		if sign > 0 then
			once(d, amount, win, old_size, current_nr, window_count, min_size)
		else
			once(d, amount, win, old_size, min_size)
		end

		-- If the window did not change, remaining repetitions cannot
		-- make progress under the current layout.
		if d.get(win) == old_size then
			break
		end
	end
end

---Increase the current window.
---
---When the window has neighbours on both sides, space is taken from both.
---When the window touches an outer edge, the original directional
---separator behavior is preserved.
---@param dim Dimension
---@param step? integer Cells per repetition (default: config.step)
---@param count? integer Number of repetitions (default: vim.v.count1)
function M.increase(dim, step, count)
	run(1, dim, step, count)
end

---Decrease the current window.
---
---When the window has neighbours on both sides, space is given to both.
---When the window touches an outer edge, the original directional
---separator behavior is preserved.
---@param dim Dimension
---@param step? integer Cells per repetition (default: config.step)
---@param count? integer Number of repetitions (default: vim.v.count1)
function M.decrease(dim, step, count)
	run(-1, dim, step, count)
end

---@param opts? Config
function M.setup(opts)
	if opts and next(opts) then
		config = vim.tbl_deep_extend("force", config, opts)
	end
end

return M
