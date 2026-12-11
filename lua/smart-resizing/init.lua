local M = {}

---@class smart-resizing.Config
---@field proportion? boolean Preserve window ratio when the editor is resized.
local config = {
    proportion = true,
}

---Set up the smart-resizing plugin.
---
---Configures window-ratio preservation. When `proportion` is enabled,
---registers a one-shot `WinNew` autocmd that initializes window-ratio
---tracking so window proportions are preserved across future editor resizes.
---
---Resize functions are not re-exported. Use `require("smart-resizing.resizer")`
---directly:
---
---```lua
---local resizer = require("smart-resizing.resizer")
---resizer.increase("width")
---resizer.decrease("height", { step = 3 })
---```
---@param opts? Config User configuration overrides.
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
