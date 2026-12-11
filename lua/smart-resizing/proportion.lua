---@class smart-resizing.proportion
---
---Tracks each window's width and height ratios relative to the editor size and
---restores those proportions when the editor or layout is resized.
local M = {}

local vim, math = vim, math
local api, o = vim.api, vim.o

-- --- Module -----------------------------------------------------------------

-- Store each window's width and height ratios relative to the editor size.
-- Each ratio is represented as { window_size, screen_size }.
local window_ratios = {}

-- Store the editor dimensions from the previous synchronization.
local screen_size

-- --- Window-ratio synchronization -------------------------------------------

---Restore and update window ratios after a layout or screen-size change.
local function sync_window_ratios()
    -- Get all windows in the current tabpage.
    local wins = api.nvim_tabpage_list_wins(0)

    -- Calculate the available editor dimensions.
    local width = o.columns
    local height = math.max(
        1,
        o.lines
        - o.cmdheight
        - (o.laststatus ~= 0 and 1 or 0)
        - ((o.showtabline == 2 or (o.showtabline == 1 and #api.nvim_list_tabpages() > 1)) and 1 or 0)
    )

    local win_count = #wins

    -- Ratio preservation is only necessary when multiple windows exist.
    if win_count > 1 then
        -- Determine which screen dimension has changed.
        local width_changed = screen_size and width ~= screen_size.width
        local height_changed = screen_size and height ~= screen_size.height

        -- Restore the affected dimensions using their previously captured ratios.
        if width_changed or height_changed then
            for i = 1, win_count do
                local win = wins[i]
                local ratios = window_ratios[win]

                -- -1 indicates that the corresponding dimension should remain unchanged.
                local target_width, target_height = -1, -1

                if ratios then
                    local width_ratio = ratios.width
                    local height_ratio = ratios.height

                    -- Calculate the target width from the previous width ratio.
                    if width_changed and width_ratio then
                        target_width = math.max(1, math.floor(width * width_ratio[1] / width_ratio[2] + 0.5))
                    end

                    -- Calculate the target height from the previous height ratio.
                    if height_changed and height_ratio then
                        target_height = math.max(1, math.floor(height * height_ratio[1] / height_ratio[2] + 0.5))
                    end
                end

                -- Resize only when at least one target dimension was calculated.
                if target_width ~= -1 or target_height ~= -1 then
                    if api.nvim_win_is_valid(win) then
                        api.nvim_win_resize(win, target_width, target_height)
                    else
                        -- Remove stale ratio data for windows that no longer exist.
                        window_ratios[win] = nil
                    end
                end
            end
        end

        -- Capture the actual window dimensions after resizing.
        -- These ratios become the baseline for the next synchronization.
        for i = 1, win_count do
            local win = wins[i]
            window_ratios[win] = {
                width = { api.nvim_win_get_width(win), width },
                height = { api.nvim_win_get_height(win), height },
            }
        end
    end

    -- Update the screen-size baseline for future change detection.
    screen_size = { width = width, height = height }
end

-- --- Configuration ----------------------------------------------------------

---Register autocmds for maintaining window proportions.
function M.setup()
    local sync_pending = false
    api.nvim_create_autocmd({ "VimResized", "WinResized", "WinClosed", "TabEnter" }, {
        group = api.nvim_create_augroup("smart-resizing.win-ratio-presere", { clear = true }),
        desc = "Preserve window proportions when the editor is resized",
        callback = function(args)
            -- Remove the stored ratio when a window is closed.
            if args.event == "WinClosed" then
                window_ratios[tonumber(args.match)] = nil
                return
            end

            -- Schedule synchronization once to coalesce consecutive autocmd events.
            if not sync_pending then
                sync_pending = true
                vim.schedule(function()
                    sync_pending = false
                    sync_window_ratios()
                end)
            end
        end,
    })

    -- Capture the initial window ratios and editor dimensions.
    sync_window_ratios()
end

return M
