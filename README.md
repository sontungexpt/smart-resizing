# smart-resizing.nvim

A lightweight Neovim plugin for balanced window resizing and window-proportion preservation.

Unlike a plain `:resize`, `smart-resizing.nvim` considers where your window sits in the layout. When a window has neighbours on both sides, it shares the size change between them instead of pushing only one separator. At outer edges you can choose `absolute` (always grow/shrink the current window) or `edge-mirrored` (good for opposing directional keys).

## Requirements

- Neovim 0.13 or later.

## Features

- **Balanced resizing:** When a window has neighbours on both sides, the size change is shared between them instead of pushing only one separator.
- **Edge behaviors:** `absolute` (always grow/shrink the current window) or `edge-mirrored` (effect reverses at the right/bottom edge, ideal for opposing directional keys).
- **Hold-to-accelerate:** Repeated resize calls speed up gradually — great for holding down a key to resize quickly.
- **Proportion preservation:** With `setup()`, window proportions are remembered and restored when the editor is resized.
- **Vim counts:** Pressing a number before your keymap repeats the resize that many times.
- **Floating windows:** Resized directly without tiled-window balancing.

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "sontungexpt/smart-resizing.nvim",
    lazy = false,  -- Set this to true if you set proportion = false 
    opts = {
        -- Preserve window proportions when the editor is resized.
        proportion = true,
    },
},
```

## Configuration

`setup()` only controls whether window proportions are preserved when the editor is resized. The resize functions themselves work without calling `setup()`.

```lua
require("smart-resizing").setup({
    proportion = true,   -- default: true
})
```

Set `proportion = false` to disable ratio preservation.

## Usage

The plugin does not define keymaps. Bind its functions to the keys you prefer.

### Recommended keymaps

Move the split separator with opposite directional keys. `edge-mirrored` keeps the separator moving in the same visual direction even at the right/bottom edge:

```lua
local opts = { behavior = "edge-mirrored" }

-- Width:  <A-h> left,  <A-l> right
vim.keymap.set("n", "<A-h>", function()
    require("smart-resizing").decrease("width", opts)
end, { desc = "Move vertical separator left" })

vim.keymap.set("n", "<A-l>", function()
    require("smart-resizing").increase("width", opts)
end, { desc = "Move vertical separator right" })

-- Height: <A-k> up, <A-j> down
vim.keymap.set("n", "<A-k>", function()
    require("smart-resizing").decrease("height", opts)
end, { desc = "Move horizontal separator up" })

vim.keymap.set("n", "<A-j>", function()
    require("smart-resizing").increase("height", opts)
end, { desc = "Move horizontal separator down" })
```

With `lazy.nvim`, requiring the module inside the callback means the plugin loads on first keypress.

### Change the step size

```lua
local resize = require("smart-resizing")

-- Move 3 cells per keypress
resize.increase("width", { step = 3 })
resize.decrease("height", { step = 3 })
```

### Repeat a fixed number of times

Use a Vim count (`5` + your mapping) or pass `count` explicitly:

```lua
-- Increase width by 1 cell, repeated 5 times
resize.increase("width", { count = 5 })
```

When a count is used, acceleration is skipped so the result is predictable.

### Adjust acceleration

Repeated resize calls without a count speed up over time. Tune it per call:

```lua
resize.increase("width", {
    acceleration = {
        delay_ms = 80,   -- ms before acceleration starts
        ramp_ms = 700,   -- ms to reach full speed
        max_factor = 5,  -- maximum speed multiplier
    },
})
```

## API

### `setup(opts?)`

Configure window-ratio preservation.

```lua
require("smart-resizing").setup({
    proportion = true,   -- default: true
})
```

| Option     | Type    | Default | Description                                     |
|------------|---------|---------|-------------------------------------------------|
| `proportion` | boolean | `true`  | Preserve window proportions on editor resize.   |

Set `proportion = false` to disable ratio preservation.

### `increase(dim, opts?)`

Grow the current window's width or height.

| Option      | Type                          | Default           | Description                            |
|-------------|-------------------------------|-------------------|----------------------------------------|
| `dim`       | `"width"` \| `"height"`       | (required)        | Dimension to resize.                   |
| `behavior`  | `"absolute"` \| `"edge-mirrored"` | `"absolute"`  | Edge behavior (see below).             |
| `step`      | integer                       | `1`               | Cells per repetition.                  |
| `count`     | integer                       | `vim.v.count1`    | Number of repetitions.                 |
| `acceleration` | table                      | —                 | Per-call acceleration tuning.          |

### `decrease(dim, opts?)`

Shrink the current window's width or height. Same options as `increase()`.

### Edge behaviors

| Behavior    | What it does                                                            |
|-------------|-------------------------------------------------------------------------|
| `absolute`  | `increase()` always grows, `decrease()` always shrinks the current window. |
| `edge-mirrored` | Like `absolute` at the left/top edge. At the right/bottom edge the effect reverses, so a mapped key keeps moving the separator in the same visual direction. |

## Preview

- https://github.com/user-attachments/assets/0c87fc05-2415-4470-823e-f88b15e68465
- https://github.com/user-attachments/assets/3a958a6b-59c6-433b-9585-0afe02ed49b6
- https://github.com/user-attachments/assets/a0d5861c-930f-4ee9-b558-feaa786bed81

## License

[MIT](./LICENSE)
