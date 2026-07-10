# topbar

An always-on, configurable shortcut bar pinned to the top of the editor, plus a
which-key-style menu rendered into that same bar.

- **At rest** it shows your top-level keys as a static cheatsheet — across
  multiple colored **bands** if you want, each with its own background.
- **Press a trigger** (the leader by default) and topbar grabs the keyboard: the
  bar becomes that menu and stays while you drill down. `<BS>` steps up, `<Esc>`
  cancels, a leaf key runs its command. Nothing closes on a timer.
- Neighbouring items alternate a subtle background shade (like zellij's hint bar)
  so a crowded line stays readable.

Triggering uses Neovim's normal mapping resolution: type a sequence quickly (e.g.
`<leader>w`) and it just runs; *pause* on the trigger and the menu opens (after
`timeoutlen`). `bindings` only **displays** shortcuts — the mappings themselves
live in your Neovim config, so list keys you've actually mapped.

## How it works

The bar is a real, reserved window (a full-width split at the top), not the
tabline — so content is pushed down (never hidden) and it can span multiple
lines. To avoid a per-window statusline appearing under it, topbar sets
`laststatus=3` and `showtabline=0`; if you use lualine etc., put it in global
mode too. Once a trigger fires, topbar reads keys itself (`vim.fn.getcharstr`)
and repaints the bar, running a leaf by invoking your existing mapping (never
re-feeding keys, so the trigger can't recurse). A `QuitPre` hook drops the bar
when a quit would leave only it, so closing your last file quits in one `:q`.

## Install

Pure Lua, no dependencies, Neovim 0.9+.

```lua
-- lazy.nvim
{ 'SamuelSill/topbar', opts = { config = vim.fn.stdpath('config') .. '/topbar.json' } }
```

`opts` is passed to `require('topbar').setup(...)`; `config` defaults to
`<nvim-config-dir>/topbar.json`. For a manual install, append the plugin dir to
`runtimepath` and call `require('topbar').setup{…}` yourself.

## Example layout

Drop this in `<nvim-config-dir>/topbar.json` and run `:TopbarReload` (also ships
as [`topbar.example.json`](topbar.example.json)):

```json
{
  "triggers": ["<leader>", "g"],
  "branch_marker": "›",
  "breadcrumb_separator": "▏",

  "pretty": { "<leader>": "SPC", "<CR>": "↵", "<Tab>": "⇥", "<Esc>": "ESC" },

  "lines": [
    { "bg": "#2b3a55", "bg_alt": "#3a4d73" },
    { "bg": "#3b2f52", "bg_alt": "#4f3f6e" }
  ],

  "highlights": {
    "key":    { "fg": "#a6e3a1", "bold": true },
    "desc":   { "fg": "#cdd6f4" },
    "title":  { "fg": "#f5c2e7", "bold": true },
    "branch": { "fg": "#89b4fa", "bold": true },
    "sep":    { "fg": "#585b70" }
  },

  "bindings": [
    ["gd", "def", 1], ["gr", "refs", 1], ["gi", "impl", 1],
    ["<leader>e", "explorer", 2], ["<leader>q", "quit", 2],
    ["<leader>ff", "files"], ["<leader>fg", "grep"], ["<leader>fh", "help"],
    ["<leader>?", "all keys"]
  ],

  "groups": [
    ["g", "goto", 1], ["<leader>", "menu", 2], ["<leader>f", "find"]
  ],

  "visual": {
    "bindings": [
      ["u", "lowercase", 1], ["U", "uppercase", 1], ["~", "toggle case", 1],
      [">", "indent", 2], ["<", "unindent", 2], ["y", "yank", 2], ["d", "delete", 2]
    ]
  }
}
```

## Configure

One external JSON file; edit and `:TopbarReload`. Split it across files with
`setup({ configs = { a, b } })` — later files win on scalars; `bindings` /
`groups` / `lines` are appended. Only the fields you set override the defaults
(`pretty` / `highlights` merge).

| Field | Meaning |
| --- | --- |
| `lines` | Bands: `[{ "bg", "bg_alt" }, …]`, one per line. `bg` = band background, `bg_alt` = the alternating shade (defaults to `bg`). The window is sized to the tallest at-rest layout — trailing empty bands are trimmed and blank lines render colorless, so extra `lines` cost nothing until used. |
| `bindings` | `["<keys>", "desc"[, line]]` — display-only leaves; submenus derive from the sequences. `line` picks the band at rest (default 1; `0` hides it but keeps it in the menu). |
| `groups` | `["<prefix>", "label"[, line]]` — submenu labels; `line` bands (or hides with `0`) the collapsed root branch. |
| `highlights` | `key`/`desc`/`title`/`sep`/`branch` set text **foreground** (the band supplies the background); `fill` is the window background. Each is an `nvim_set_hl` spec (`link`, or explicit `fg`/`bg`/`bold`). |
| `pretty` | How a key token displays (`"<leader>": "SPC"`); unlisted tokens fall back (`<C-p>` → `^P`). |
| `triggers` | Keys that open the menu. Adding `"g"`/`"["` shadows their native commands. |
| `branch_marker` / `breadcrumb_separator` | Marker after submenu entries / separator after the breadcrumb. |
| `visual` / `insert` | `{ bindings, groups }` shown while in visual / insert (or replace) mode instead of the normal cheatsheet — flat, no drill-down; bands by `line` too. |

## Commands

- `:TopbarReload` — re-read the JSON in place.
- `:TopbarMenu [keys]` — open the menu (default leader); e.g. `:TopbarMenu g`.

## License

[MIT](LICENSE)
