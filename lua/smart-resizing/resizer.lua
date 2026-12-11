local bit = bit or require("bit")
local uv = vim.uv
local fn, api, o = vim.fn, vim.api, vim.o

local M = {}

-- --- Types ------------------------------------------------------------------

---The window dimension being resized.
---`width` uses columns; `height` uses rows.
---@alias smart-resizing.resizer.Dimension "width"|"height"

---The side of the current window.
---For width:  `before` = left, `after` = right.
---For height: `before` = top, `after` = bottom.
---@alias smart-resizing.resizer.Side "before"|"after"

---`absolute` always grows or shrinks the current window as requested.
---
---`edge-mirrored` mirrors the resize effect at opposite layout boundaries.
---It is designed for mappings using pairs of opposing directional keys.
---@alias smart-resizing.resizer.Behavior "absolute"|"edge-mirrored"

---@class smart-resizing.resizer.AccelerationOpts
---@field delay_ms? integer Delay before acceleration starts, in milliseconds.
---@field ramp_ms? integer Duration of the acceleration ramp, in milliseconds.
---@field max_factor? number Maximum speed relative to the base step.

---@class smart-resizing.resizer.Opts
---@field behavior? smart-resizing.resizer.Behavior Resize behavior. Defaults to `"absolute"`.
---@field step? integer Number of cells moved per repetition. Defaults to `DEFAULT_STEP`.
---@field count? integer Number of repetitions. Defaults to `vim.v.count1`.
---@field acceleration? smart-resizing.resizer.AccelerationOpts Per-operation acceleration settings.

---Per-dimension operations and layout information.
---@class smart-resizing.resizer.Spec
---@field is_width boolean Whether this dimension is the window width.
---@field screen "columns"|"lines" Option holding the screen size in this dimension.
---@field winmin "winminwidth"|"winminheight" Option holding the minimum window size.
---@field size fun(win: integer): integer Returns the window size in this dimension.
---@field nav table<smart-resizing.resizer.Side, string> Direction key used for `winnr()` navigation.
---@field anchor table<smart-resizing.resizer.Side, vim.api.keyset.win_resize> Options keeping the opposite edge fixed.

---Everything a resize strategy needs, computed once per operation.
---@class (private) smart-resizing.resizer.Ctx
---@field spec smart-resizing.resizer.Spec Dimension-specific operations.
---@field win integer Window ID being resized.
---@field min integer Minimum size any window must retain in this dimension.
---@field wins integer Number of windows in the current tab.

-- --- Defaults ---------------------------------------------------------------

local DEFAULT_STEP = 1

---@type smart-resizing.resizer.AccelerationOpts
local DEFAULT_ACCELERATION = {
    delay_ms = 80,
    ramp_ms = 700,
    max_factor = 5,
}

local HOLD_TIMEOUT_MS = 80

---@type table<smart-resizing.resizer.Behavior, true>
local BEHAVIORS = { ["absolute"] = true, ["edge-mirrored"] = true }

-- State of the held (repeated) resize key:
--   key:   identity of the hold (window, direction, dimension, settings).
--   start: timestamp when the hold started, in milliseconds.
--   last:  timestamp of the previous resize, in milliseconds.
--   carry: fractional cells accumulated during acceleration.
---@type { key: string, start: number, last: number, carry: number }?
local hold

-- --- Dimension operations ---------------------------------------------------

---`before` and `after` identify the two sides of the current window:
---  - Width:  before = left, after = right.
---  - Height: before = top, after = bottom.
---
---The anchors keep the opposite edge fixed:
---  - before: keep the right/bottom edge fixed.
---  - after:  keep the left/top edge fixed.
---@type table<smart-resizing.resizer.Dimension, smart-resizing.resizer.Spec>
local DIMS = {
    width = {
        is_width = true,
        screen = "columns",
        winmin = "winminwidth",
        size = api.nvim_win_get_width,
        nav = { before = "h", after = "l" },
        anchor = {
            before = { anchor = "right" },
            after = { anchor = "left" },
        },
    },

    height = {
        is_width = false,
        screen = "lines",
        winmin = "winminheight",
        size = api.nvim_win_get_height,
        nav = { before = "k", after = "j" },
        anchor = {
            before = { anchor = "bottom" },
            after = { anchor = "top" },
        },
    },
}

---Validator for `vim.validate()`. Checks that `v` is a valid dimension
---(`"width"` or `"height"`).
local function is_dim(v)
    return DIMS[v] ~= nil
end

---Validator for `vim.validate()`. Checks that `v` is a valid behavior
---(`"absolute"` or `"edge-mirrored"`).
local function is_behavior(v)
    return BEHAVIORS[v] ~= nil
end

-- --- Resize primitives ------------------------------------------------------

---Move one edge of a window by a relative number of cells.
---
---A positive `delta` grows the window; a negative `delta` shrinks it.
---When `side` is provided, the corresponding anchor keeps the opposite edge
---fixed; when omitted, Neovim uses its default resize anchor.
---
---The actual size change is measured after resizing because Neovim may apply
---layout constraints that prevent the requested size from being reached.
---@param spec smart-resizing.resizer.Spec Dimension-specific operations.
---@param win integer Window ID to resize.
---@param side? smart-resizing.resizer.Side Edge from which the window is resized.
---@param delta integer Signed number of cells to move.
---@return integer moved Actual size change. Positive means growth; negative means shrinkage.
local function resize_by(spec, win, side, delta)
    local size = spec.size(win)
    local target = math.max(1, size + delta)

    if target == size then
        return 0
    end

    -- `-1` leaves the other dimension unchanged.
    local width = spec.is_width and target or -1
    local height = spec.is_width and -1 or target

    if side then
        api.nvim_win_resize(win, width, height, spec.anchor[side])
    else
        api.nvim_win_resize(win, width, height)
    end

    return spec.size(win) - size
end

---Divide a non-negative amount between the two sides of a window.
---
---Even amounts are split equally.
---
---For odd amounts, the extra cell is assigned according to the current
---window-size parity. After an odd resize, the size parity changes, so the
---extra cell naturally alternates sides on consecutive operations.
---
---Bitwise operations are safe here because `amount` is never negative.
---@param amount integer Total number of cells to distribute (>= 0).
---@param size integer Current window size.
---@return integer before Number of cells assigned to the before side.
---@return integer after Number of cells assigned to the after side.
local function split(amount, size)
    local half, odd = bit.rshift(amount, 1), bit.band(amount, 1)

    if bit.band(size, 1) == 0 then
        return half + odd, half
    end

    return half, half + odd
end

-- --- Available space --------------------------------------------------------

---Estimate how much space neighbouring windows can release on one side.
---
---Starting from the current window, this function traverses directional
---neighbours using `winnr()`. Each neighbour contributes the number of cells
---it can release without going below `ctx.min`.
---
---Traversal stops when:
---  - The requested amount of space has been found.
---  - Navigation returns the current window (no neighbour on that side).
---  - Navigation returns the previously visited window (boundary reached).
---  - The window ID cannot be resolved.
---  - The traversal reaches the tab's window count.
---
---This is an estimate rather than a guarantee. The actual resize result is
---measured by `resize_by()` after Neovim applies the layout changes.
---@param ctx smart-resizing.resizer.Ctx Operation context.
---@param side smart-resizing.resizer.Side Direction in which neighbouring windows are searched.
---@param want integer Maximum number of cells needed.
---@return integer room Estimated available space, capped at `want`.
local function room(ctx, side, want)
    local key = ctx.spec.nav[side]
    local total, last = 0, nil

    for distance = 1, ctx.wins do
        -- `winnr("<n>h")` moves up to `n` windows and stops at the boundary,
        -- returning the same window again once there are no more neighbours.
        -- `win_getid()` returns `0` for a window number that does not exist.
        local id = fn.win_getid(fn.winnr(distance .. key))

        if id == 0 or id == ctx.win or id == last then
            break
        end

        total = total + math.max(0, ctx.spec.size(id) - ctx.min)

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
---@param ctx smart-resizing.resizer.Ctx Operation context.
---@param side smart-resizing.resizer.Side Side from which the current window should grow.
---@param want integer Requested number of cells to gain.
---@return integer gained Actual number of cells gained by the current window.
local function grow(ctx, side, want)
    -- Fast path: with small steps one side usually has nothing to gain, and
    -- searching for neighbours would cost several Vimscript calls for nothing.
    if want <= 0 then
        return 0
    end

    return resize_by(ctx.spec, ctx.win, side, room(ctx, side, want))
end

---Shrink the current window from one side.
---
---The current window is never intentionally reduced below `ctx.min`.
---The released cells become available to the neighbouring layout on `side`.
---@param ctx smart-resizing.resizer.Ctx Operation context.
---@param side smart-resizing.resizer.Side Side from which the current window should shrink.
---@param want integer Requested number of cells to release.
---@return integer released Actual number of cells released.
local function shrink(ctx, side, want)
    local amount = math.min(want, ctx.spec.size(ctx.win) - ctx.min)

    if amount <= 0 then
        return 0
    end

    return -resize_by(ctx.spec, ctx.win, side, -amount)
end

-- --- Resize strategy --------------------------------------------------------

---Apply one repetition across both sides of an interior window.
---
---The amount is initially divided between both sides.
---
---If one side cannot take its assigned share, the after side attempts to take
---the remainder first, then the before side.
---@param ctx smart-resizing.resizer.Ctx Operation context.
---@param amount integer Number of cells to move in this repetition (>= 0).
---@param size integer Current window size before this repetition.
---@param take fun(ctx: smart-resizing.resizer.Ctx, side: smart-resizing.resizer.Side, want: integer): integer `grow` or `shrink`.
---@return integer left Number of cells that could not be moved.
local function distribute(ctx, amount, size, take)
    local want_before, want_after = split(amount, size)

    local took_before = take(ctx, "before", want_before)
    local took_after = take(ctx, "after", want_after)
    local left = amount - took_before - took_after

    if left > 0 then
        left = left - take(ctx, "after", left)
    end

    if left > 0 then
        left = left - take(ctx, "before", left)
    end

    return left
end

-- --- Acceleration -----------------------------------------------------------

---Calculate the movement step for a repeated resize operation.
---
---Acceleration is tracked separately for each combination of:
---  - Current window.
---  - Resize direction.
---  - Window dimension.
---  - Acceleration settings.
---
---A new hold begins when one of these changes or when the interval between
---consecutive calls exceeds `HOLD_TIMEOUT_MS`.
---
---The speed follows a quadratic ease-in curve:
---  - Before `delay_ms`: use the normal step.
---  - During `ramp_ms`: gradually increase the speed.
---  - After `ramp_ms`: use `max_factor`.
---
---Fractional cells are carried between calls instead of being discarded
---by integer rounding. This keeps acceleration smooth at low multipliers.
---@param step integer Base number of cells per operation.
---@param sign integer Resize direction: `1` for increase, `-1` for decrease.
---@param dim smart-resizing.resizer.Dimension Dimension being resized.
---@param win integer Window ID being resized.
---@param opts? smart-resizing.resizer.AccelerationOpts Per-operation acceleration settings.
---@return integer accelerated Number of whole cells to move this time.
local function accelerate(step, sign, dim, win, opts)
    local a = vim.tbl_extend("force", DEFAULT_ACCELERATION, opts or {})
    ---@cast a { delay_ms: integer, ramp_ms: integer, max_factor: number }

    local now = uv.hrtime() / 1e6
    local key = table.concat({ win, sign, dim, a.delay_ms, a.ramp_ms, a.max_factor }, ":")

    -- Start a new hold when the operation or acceleration settings change.
    local h = hold

    if not h or h.key ~= key or now - h.last > HOLD_TIMEOUT_MS then
        h = { key = key, start = now, last = now, carry = 0 }
        hold = h
    end

    h.last = now

    -- Progress from 0 to 1 over the ramp. Clamping at 0 keeps the normal speed
    -- during the delay; the tiny divisor makes a non-positive ramp jump to 1.
    local elapsed = now - h.start - a.delay_ms
    local t = math.min(1, math.max(0, elapsed / math.max(a.ramp_ms, 1e-9)))

    -- Quadratic ease-in: acceleration increases gradually over time.
    local speed = 1 + (math.max(1, a.max_factor) - 1) * t * t

    -- Accumulate fractional movement and return only whole cells.
    h.carry = h.carry + step * speed

    local whole = math.floor(h.carry)
    h.carry = h.carry - whole

    return whole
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
---
---Acceleration is always enabled for repeated operations without a count.
---Its settings are provided through `opts.acceleration`.
---@param sign integer Resize direction: `1` for increase, `-1` for decrease.
---@param dim smart-resizing.resizer.Dimension Dimension to resize: `"width"` or `"height"`.
---@param opts? smart-resizing.resizer.Opts Per-call resize options.
local function run(sign, dim, opts)
    vim.validate("dim", dim, is_dim, false, "'width' or 'height'")
    vim.validate("opts", opts, "table", true)

    opts = opts or {}

    local behavior = opts.behavior or "absolute"

    vim.validate("behavior", behavior, is_behavior, false, "'absolute' or 'edge-mirrored'")

    -- The command-line window does not support normal window resizing.
    if fn.getcmdwintype() ~= "" then
        return
    end

    local d = DIMS[dim]
    local win = api.nvim_get_current_win()
    local limit = o[d.screen]
    local step = math.min(limit, math.max(1, math.floor(opts.step or DEFAULT_STEP)))

    -- An explicit count makes this a fixed-size operation, so disable acceleration.
    if opts.count == nil and vim.v.count == 0 then
        step = math.min(limit, accelerate(step, sign, dim, win, opts.acceleration))
    else
        hold = nil
    end

    local repeats = math.max(0, math.floor(opts.count or vim.v.count1))
    local n = math.min(repeats, math.ceil(limit / step))
    local total = math.min(step * n, limit)

    -- Floating windows have no split neighbours, so resize them directly.
    if api.nvim_win_get_config(win).relative ~= "" then
        resize_by(d, win, nil, sign * total)
        return
    end

    -- A window is at an outer boundary when navigation returns itself.
    local nr = fn.winnr()
    local at_before = nr == fn.winnr(d.nav.before)
    local at_after = nr == fn.winnr(d.nav.after)

    if at_before and at_after then
        return
    end

    ---@type smart-resizing.resizer.Ctx
    local ctx = {
        spec = d,
        win = win,
        min = math.max(1, o[d.winmin]),
        wins = fn.winnr("$"),
    }

    -- Boundary windows have only one side available for resizing.
    if at_before or at_after then
        ---@type smart-resizing.resizer.Side
        local side = at_before and "after" or "before"
        local mirrored = behavior == "edge-mirrored"

        -- Reverse the resize effect at the after boundary when mirrored.
        local direction = (mirrored and at_after) and -sign or sign

        if direction < 0 then
            shrink(ctx, side, total)
        elseif mirrored then
            -- Mirrored growth is requested as-is; Neovim applies its own limits.
            resize_by(d, win, side, total)
        else
            grow(ctx, side, total)
        end

        return
    end

    -- Interior windows distribute each repetition across both sides.
    for i = 1, n do
        local amount = math.min(step, limit - (i - 1) * step)
        local size = d.size(win)

        if sign > 0 then
            -- If neither side provided space, let Neovim redistribute the layout.
            if distribute(ctx, amount, size, grow) == amount then
                resize_by(d, win, "after", amount)
            end
        else
            -- Never intentionally reduce the window below its minimum size.
            distribute(ctx, math.max(0, math.min(amount, size - ctx.min)), size, shrink)
        end

        if d.size(win) == size then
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
---  - `behavior`: `"absolute"` or `"edge-mirrored"`.
---  - `step`: cells to gain per repetition; defaults to `1`.
---  - `count`: number of repetitions; defaults to `vim.v.count1`.
---  - `acceleration`: per-operation hold acceleration settings.
---
---Examples:
---  `increase("width")`
---  `increase("width", { step = 2 })`
---  `increase("width", { behavior = "edge-mirrored" })`
---  `increase("width", { acceleration = { max_factor = 4 } })`
---  `increase("width", { step = 2, count = 3 })`
---@param dim smart-resizing.resizer.Dimension Dimension to increase: `"width"` or `"height"`.
---@param opts? smart-resizing.resizer.Opts Per-call resize options.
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
---  - `behavior`: `"absolute"` or `"edge-mirrored"`.
---  - `step`: cells to release per repetition; defaults to `1`.
---  - `count`: number of repetitions; defaults to `vim.v.count1`.
---  - `acceleration`: per-operation hold acceleration settings.
---
---Examples:
---  `decrease("width")`
---  `decrease("width", { step = 2 })`
---  `decrease("width", { behavior = "edge-mirrored" })`
---  `decrease("height", { acceleration = { ramp_ms = 1000 } })`
---  `decrease("height", { step = 2, count = 3 })`
---@param dim smart-resizing.resizer.Dimension Dimension to decrease: `"width"` or `"height"`.
---@param opts? smart-resizing.resizer.Opts Per-call resize options.
function M.decrease(dim, opts)
    run(-1, dim, opts)
end

return M
