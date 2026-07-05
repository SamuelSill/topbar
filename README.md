# topbar

An always-on, fully-configurable shortcut bar that lives in Neovim's tabline
(top of the screen), plus a which-key-style menu rendered into that same bar.

- **At rest** the bar shows your top-level keys as a static cheatsheet.
- **Press a trigger** (the leader by default) and topbar grabs the keyboard: the
  bar swaps to that menu and **stays** there while you drill down — `f` narrows
  to the find commands, etc. Press `<BS>` to step back up a level, `<Esc>` to
  cancel, or a leaf key to run its command. Nothing closes on a timer.

Triggering goes through Neovim's normal mapping resolution, so typing a full
sequence quickly (e.g. `<leader>w`) just runs it — the menu only opens if you
*pause* on the trigger (after `timeoutlen`). Once open, navigation has no
timeouts at all.

### How it works (and why)

A tabline can't repaint while Neovim is waiting mid-mapping, so a passive
display can't show the drill-down live. Like which-key, topbar reads the keys
itself (`vim.fn.getcharstr`) once a trigger fires, so it fully controls the
redraw. Leaf commands are run by looking up your existing mapping and invoking
it directly — topbar never re-feeds the keys, so the trigger can't recurse.

## Install

The engine is pure Lua with no dependencies. It needs Neovim 0.9+ (uses
`vim.keycode` and `nvim__redraw`).

### lazy.nvim

```lua
{
  'SamuelSill/topbar',
  opts = {
    -- Path to your layout file. Defaults to <nvim-config-dir>/topbar.json.
    config = vim.fn.stdpath('config') .. '/topbar.json',
  },
}
```

`opts` is passed straight to `require('topbar').setup(...)`. If you prefer to
call setup yourself:

```lua
{ 'SamuelSill/topbar', config = function() require('topbar').setup() end }
```

### packer.nvim

```lua
use {
  'SamuelSill/topbar',
  config = function()
    require('topbar').setup({ config = vim.fn.stdpath('config') .. '/topbar.json' })
  end,
}
```

### Manual / runtimepath

The plugin is a plain runtimepath directory — no build step. Clone it (or add it
as a git submodule) and point `runtimepath` at it:

```lua
local topbar_dir = vim.fn.expand('~/path/to/topbar')
vim.opt.runtimepath:append(topbar_dir)
require('topbar').setup({
  config = vim.fn.stdpath('config') .. '/topbar.json', -- layout file
})
```

## Example layout

Drop this in `<nvim-config-dir>/topbar.json` (e.g. `~/.config/nvim/topbar.json`)
to get started, then run `:TopbarReload`. A copy also ships as
[`topbar.example.json`](topbar.example.json) in this repo. Remember: `bindings`
only *displays* the shortcuts — the mappings themselves still live in your
Neovim config, so list keys you've actually mapped.

```json
{
  "triggers": ["<leader>", "g"],
  "separator": " · ",
  "branch_marker": "›",
  "breadcrumb_separator": "▏",

  "pretty": {
    "<leader>": "SPC",
    "<CR>": "↵",
    "<Tab>": "⇥",
    "<Esc>": "ESC"
  },

  "highlights": {
    "key":   { "link": "Function" },
    "desc":  { "link": "Comment" },
    "title": { "link": "Title" },
    "sep":   { "link": "NonText" },
    "fill":  { "link": "TabLineFill" }
  },

  "bindings": [
    ["gd", "def"],
    ["gr", "refs"],
    ["gi", "impl"],

    ["<leader>e",  "explorer"],
    ["<leader>q",  "quit"],

    ["<leader>ff", "files"],
    ["<leader>fg", "grep"],
    ["<leader>fb", "buffers"],
    ["<leader>fh", "help"],

    ["<leader>rn", "rename"],
    ["<leader>?",  "all keys"]
  ],

  "groups": [
    ["g",         "goto"],
    ["<leader>",  "menu"],
    ["<leader>f", "find"],
    ["<leader>r", "rename"]
  ],

  "visual": {
    "bindings": [
      ["u", "lowercase"],
      ["U", "uppercase"],
      ["~", "toggle case"],
      [">", "indent"],
      ["<", "unindent"],
      ["y", "yank"],
      ["d", "delete"]
    ]
  }
}
```

## Configure

Everything you'd tweak lives in an external JSON file. `setup({ config = ... })`
chooses the path; it defaults to `<nvim-config-dir>/topbar.json`. After editing,
run `:TopbarReload` — no restart needed. You can also split the layout across
several files with `setup({ configs = { a, b } })` — later files win on scalars
and their `bindings`/`groups` are appended (handy for a shared layout plus a
machine-specific overlay).

| Field                  | Meaning                                                        |
| ---------------------- | -------------------------------------------------------------- |
| `bindings`             | `["<key sequence>", "description"]` leaf commands. Submenus are derived automatically from the sequences. |
| `groups`               | `["<prefix>", "label"]` — labels for the submenus you drill into. |
| `pretty`               | How a key token is displayed (e.g. `"<leader>": "SPC"`). Unlisted tokens fall back to sensible defaults (`<C-p>` → `^P`). |
| `highlights`           | Each of `key`/`desc`/`title`/`sep`/`fill` is an `nvim_set_hl` spec; default links keep it matching your colorscheme. |
| `separator`            | String drawn between entries.                                   |
| `branch_marker`        | Appended to entries that open a submenu.                        |
| `breadcrumb_separator` | Drawn between the "what you've typed" breadcrumb and the entries. |
| `triggers`             | Keys that open the menu, e.g. `["<leader>"]`. You *can* add `"g"` or `"["`, but mapping those shadows their native commands. |
| `visual`               | Optional `{ bindings, groups }` shown while in visual mode — a flat cheatsheet, no drill-down. |

The JSON only needs the fields you want to change — anything omitted uses the
built-in default, and `pretty`/`highlights` are merged rather than replaced.

`bindings` is purely for *display*; it doesn't create the mappings themselves
(those still live in your Neovim config). Keep the two in sync. The menu runs a
leaf by invoking the mapping you already defined for that sequence, so make sure
each binding you list is actually mapped.

## Commands

- `:TopbarReload` — re-read the JSON layout file in place.
- `:TopbarMenu [keys]` — open the menu (default: the leader); e.g. `:TopbarMenu g`.

## License

[MIT](LICENSE)
