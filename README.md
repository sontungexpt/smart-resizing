# smart-resizing.nvim

A lightweight Neovim plugin for balanced window resizing, edge-aware separator movement, and hold-to-accelerate support.

Unlike a simple window resize command, `smart-resizing.nvim` considers the active window's position in the current split layout. When the window has neighbours on both sides, it distributes the requested size change between them. When the window touches an outer edge, it preserves directional separator movement.

## Requirements

- Neovim 0.13 or later.

## Features

### Balanced window resizing

- **Two-sided space distribution:** Shares resizing between neighbours on both sides of the active window.
- **Uneven step distribution:** Splits odd-sized steps across both sides, alternating the extra cell according to the active window's size parity.
- **Shortfall redistribution:** When one side cannot provide or receive its requested share, the other side is asked to cover the remaining amount.
- **Edge-aware separator movement:** Preserves directional behavior when the active window touches an outer edge.
- **Minimum-size awareness:** Considers `winminwidth` and `winminheight` when estimating available space and shrinking the active window.
- **Floating-window support:** Resizes floating windows directly without tiled-window balancing.
- **Width and height support:** Resizes either dimension independently.
- **Vim count support:** Supports built-in counts, such as `5` followed by a resize mapping.

### Hold-to-accelerate

Repeated resize calls can progressively increase the resizing step while the same operation is held.

- **Continuous hold detection:** Treats consecutive calls as one hold operation while they arrive within an internal timeout.
- **Configurable threshold:** Controls how long the operation must be repeated before acceleration starts.
- **Smooth acceleration:** Uses a quadratic ease-in curve to increase the resizing step progressively.
- **Configurable maximum speed:** Sets the maximum speed relative to the base step.
- **Fractional step accumulation:** Carries fractional movement between calls instead of discarding it.
- **Predictable counts:** Explicit counts bypass acceleration.

Acceleration is enabled by default.

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "sontungexpt/smart-resizing.nvim",
    lazy = true,
    opts = {
        step = 1,
        accelerate = {
            enabled = true,
            threshold_ms = 110,
            ramp_ms = 1500,
            max_multiplier = 6,
        },
    },
}
```

The plugin exposes functions that can be called from keymaps. Requiring it inside a mapping callback allows it to remain unloaded until the mapping is used.

## Configuration

All configuration options are optional.

```lua
require("smart-resizing").setup({
    -- Default number of cells per resize repetition.
    step = 1,

    -- Hold-to-accelerate configuration.
    accelerate = {
        enabled = true,
        threshold_ms = 110,
        ramp_ms = 1500,
        max_multiplier = 6,
    },
})
```

### Configuration options

| Option                      | Type    | Default | Description                                                                                                                                |
| --------------------------- | ------- | ------: | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `step`                      | integer |     `1` | Default number of cells per resize repetition.                                                                                             |
| `accelerate.enabled`        | boolean |  `true` | Enables or disables hold-to-accelerate.                                                                                                    |
| `accelerate.threshold_ms`   | integer |   `110` | Hold duration required before acceleration starts.                                                                                         |
| `accelerate.ramp_ms`        | integer |  `1500` | Time taken to reach maximum acceleration after the threshold. A value of `0` applies maximum acceleration immediately after the threshold. |
| `accelerate.max_multiplier` | number  |     `6` | Maximum resizing speed relative to the base step. Values below `1` are treated as `1`.                                                     |

`accelerate` is a configuration table; use `accelerate.enabled = false` to disable acceleration.

### Acceleration tuning

| Parameter        | Increase                             | Decrease                      |
| ---------------- | ------------------------------------ | ----------------------------- |
| `threshold_ms`   | Acceleration starts later.           | Acceleration starts sooner.   |
| `ramp_ms`        | Takes longer to reach maximum speed. | Reaches maximum speed sooner. |
| `max_multiplier` | Increases maximum speed.             | Reduces maximum speed.        |

#### Faster, more aggressive

```lua
require("smart-resizing").setup({
    accelerate = {
        threshold_ms = 50,
        ramp_ms = 700,
        max_multiplier = 10,
    },
})
```

#### Slower, more precise

```lua
require("smart-resizing").setup({
    accelerate = {
        threshold_ms = 400,
        ramp_ms = 2000,
        max_multiplier = 3,
    },
})
```

#### Disable acceleration

```lua
require("smart-resizing").setup({
    accelerate = {
        enabled = false,
    },
})
```

Setting `max_multiplier = 1` also effectively disables progressive acceleration.

### Internal hold detection

The plugin uses an internal constant to decide whether consecutive resize calls belong to the same hold operation.

| Constant          | Default | Description                                                                           |
| ----------------- | ------: | ------------------------------------------------------------------------------------- |
| `HOLD_TIMEOUT_MS` | `80` ms | Maximum interval between consecutive resize calls before a new hold operation starts. |

This is an internal implementation detail, not a public configuration option. If acceleration frequently resets while repeating a mapping, the terminal or operating system may have a relatively slow key-repeat rate. You can increase `HOLD_TIMEOUT_MS` in the implementation if needed.

## Usage

The plugin does not define keymaps. Bind its functions to the keys that suit your workflow.

### Recommended keymaps

The following example uses opposite directional keys to move the split separator:

```lua
-- Width
vim.keymap.set("n", "<A-h>", function()
    require("smart-resizing").decrease("width")
end, { desc = "Move vertical separator left" })

vim.keymap.set("n", "<A-l>", function()
    require("smart-resizing").increase("width")
end, { desc = "Move vertical separator right" })

-- Height
vim.keymap.set("n", "<A-k>", function()
    require("smart-resizing").decrease("height")
end, { desc = "Move horizontal separator up" })

vim.keymap.set("n", "<A-j>", function()
    require("smart-resizing").increase("height")
end, { desc = "Move horizontal separator down" })
```

With `lazy.nvim`, requiring the module inside the callback lets the first keypress load the plugin.

### Custom step

You can override the configured step for an individual operation:

```lua
local resize = require("smart-resizing")

-- Resize by 3 cells per repetition.
resize.increase("width", 3)
resize.decrease("height", 3)
```

### Vim counts

The plugin supports Vim's built-in count. For example, pressing `5` followed by your resize mapping performs five repetitions using the configured step.

```lua
vim.keymap.set("n", "<A-l>", function()
    require("smart-resizing").increase("width")
end, { desc = "Increase window width" })
```

When a Vim count is supplied, acceleration is skipped so the number of repetitions remains predictable.

You can also pass the repetition count explicitly:

```lua
-- Increase width by 1 cell, repeated 5 times.
resize.increase("width", 1, 5)
```

### Combining a custom step and count

The public functions accept `dim`, `step`, and `count` as positional arguments:

```lua
-- Increase width by 2 cells per repetition, repeated 3 times.
resize.increase("width", 2, 3)

-- Decrease height by 1 cell, repeated 5 times.
resize.decrease("height", 1, 5)
```

## API

### `setup(opts?)`

Configure the plugin's default step and acceleration behavior.

```lua
require("smart-resizing").setup({
    step = 1,
    accelerate = {
        enabled = true,
        threshold_ms = 110,
        ramp_ms = 1500,
        max_multiplier = 6,
    },
})
```

### `increase(dim, step?, count?)`

Increase the active window's size.

| Parameter | Type                    | Description                                        |
| --------- | ----------------------- | -------------------------------------------------- |
| `dim`     | `"width"` or `"height"` | Dimension to resize.                               |
| `step`    | integer?                | Cells per repetition. Defaults to `config.step`.   |
| `count`   | integer?                | Number of repetitions. Defaults to `vim.v.count1`. |

Examples:

```lua
resize.increase("width")       -- Default step, one repetition.
resize.increase("height", 2)   -- Two cells, one repetition.
resize.increase("width", 1, 5) -- One cell, five repetitions.
```

### `decrease(dim, step?, count?)`

Decrease the active window's size. It accepts the same parameters as `increase()`.

```lua
resize.decrease("width")
resize.decrease("height", 2)
resize.decrease("width", 1, 5)
```

## Resizing behavior

### Windows with neighbours on both sides

When the active window has neighbours on both sides along the selected dimension, each repetition distributes its requested cells between the `before` and `after` sides.

- `increase()` takes space from both sides.
- `decrease()` gives space back to both sides.
- Even steps are split equally.
- For odd steps, the extra cell is assigned according to the active window's current size parity.
- If one side cannot provide or receive its share, the other side is asked to cover the shortfall.

### Windows at an outer edge

When the active window touches an outer edge, only one separator can move. The plugin preserves directional separator behavior:

| Active window position | Operation    | Effect on active window |
| ---------------------- | ------------ | ----------------------- |
| Left or top edge       | `increase()` | Grows                   |
| Left or top edge       | `decrease()` | Shrinks                 |
| Right or bottom edge   | `increase()` | Shrinks                 |
| Right or bottom edge   | `decrease()` | Grows                   |

This is intentional: the operation moves the available separator in the requested direction rather than always interpreting `increase()` as “make the active window larger.”

### Floating windows

Floating windows do not participate in tiled-window space distribution. The plugin resizes the floating window directly along the requested dimension.

### No separator along the selected dimension

If no neighbouring separator exists along the requested dimension, the operation does nothing.

## How acceleration works

Acceleration is based on the time between calls to the same resize operation.

After `threshold_ms`, speed follows a quadratic ease-in curve:

\[
speed(t) = 1 + (M - 1)t^2
\]

Where:

- `M` is `max_multiplier`.
- `t` is the elapsed acceleration time after the threshold, divided by `ramp_ms` and clamped between `0` and `1`.

The calculated speed is applied to the base step. Fractional movement is carried between calls so that fractional increments are not discarded.

A new acceleration cycle starts when the direction, dimension, or active window changes, or when the interval between calls exceeds `HOLD_TIMEOUT_MS`. Explicit Vim counts and explicit `count` arguments bypass acceleration.

## Limitations

- Available space is estimated from directional neighbours. Neovim determines the actual result, so layout constraints can prevent the requested amount from being applied.
- Complex nested layouts may not distribute space exactly as expected in every situation.
- Minimum window sizes can prevent further growth or shrinking.
- Floating windows use direct resizing and do not participate in tiled-window space distribution.
- Acceleration depends on repeated key events and is affected by terminal and operating-system key-repeat settings.
- Explicit counts bypass acceleration.

The implementation keeps layout state live rather than caching window sizes or neighbour relationships between resize calls.

## Preview

### Preview 1

https://github.com/user-attachments/assets/0c87fc05-2415-4470-823e-f88b15e68465

### Preview 2

https://github.com/user-attachments/assets/3a958a6b-59c6-433b-9585-0afe02ed49b6

### Preview 3

https://github.com/user-attachments/assets/a0d5861c-930f-4ee9-b558-feaa786bed81

## License

[MIT](./LICENSE)
