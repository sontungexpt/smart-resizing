local M = {}

---@class smart-resizing.Config
---@field proportion? boolean Preserve window ratio when the editor is resized.
local config = {
    proportion = true,
}

---Increase the current window's width or height.
---Delegates to `smart-resizing.resizer.increase`.
---@param dim smart-resizing.resizer.Dimension Dimension to increase: `"width"` or `"height"`.
---@param opts? smart-resizing.resizer.Opts Per-call resize options.
function M.increase(dim, opts)
    require("smart-resizing.resizer").increase(dim, opts)
end

---Decrease the current window's width or height.
---Delegates to `smart-resizing.resizer.decrease`.
---@param dim smart-resizing.resizer.Dimension Dimension to decrease: `"width"` or `"height"`.
---@param opts? smart-resizing.resizer.Opts Per-call resize options.
function M.decrease(dim, opts)
    require("smart-resizing.resizer").decrease(dim, opts)
end

---Set up the smart-resizing plugin.
---
---Merges user-supplied options into the default configuration. When
---`keep_ratio` is enabled, registers a one-shot `WinNew` autocmd that
---initializes window-ratio tracking so window proportions are preserved
---across future editor resizes.
---@param opts? smart-resizing.Config User configuration overrides.
function M.setup(opts)
    if opts and next(opts) then
        config = vim.tbl_deep_extend("force", config, opts)
    end

    if config.proportion then
        vim.api.nvim_create_autocmd('WinNew', {
            once = true,
            callback = function()
                require("smart-resizing.proportion").setup()
            end,
        })
    end
end

return M
