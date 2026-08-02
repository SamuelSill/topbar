-- topbar — an always-on, fully-configurable shortcut bar pinned to the top of
-- the editor, plus a which-key-style drill-down menu rendered into that bar.
--
-- At rest the bar shows your top-level keys. Press a trigger key (the leader by
-- default) and topbar grabs the keyboard: the bar swaps to that menu and STAYS
-- there while you drill down (press `f` to narrow to the find commands, etc.).
-- It only closes when you run a command, press <BS> to step back up, or <Esc>
-- to cancel. Nothing closes it on a timer.
--
-- Why an input loop? A passive display can't repaint while Neovim is mid-mapping,
-- so it can't show the drill-down live. Like which-key, topbar reads the keys
-- itself (vim.fn.getcharstr) so it controls the redraw. Triggering still goes
-- through Neovim's normal mapping resolution, so typing a full sequence quickly
-- (e.g. <leader>w) runs it directly without opening the menu; pausing on the
-- leader opens the menu (after `timeoutlen`).
--
-- RENDERING: the bar is a real, reserved window (a full-width, fixed-height
-- split at the very top). It is NOT the tabline — the tabline is a single screen
-- line and cannot show the multi-line banded layout this plugin supports. Using
-- a real window means content below is pushed down (never hidden). Because a
-- window under `laststatus=2` would draw its own statusline as an extra row just
-- below the bar, topbar forces `laststatus=3` (one global statusline at the very
-- bottom). Content is drawn with extmark highlights, which layer: a per-line
-- background (the band), an alternating background on every other item, and
-- foreground-only highlights for the key/description text on top.
--
-- The engine lives here; *what* it shows and *how* it looks come from an
-- external JSON file (see topbar.json / README.md). Load it with:
--
--     require('topbar').setup({ config = '~/.config/nvim/topbar.json' })
--
-- If `config` is omitted it defaults to <nvim-config-dir>/topbar.json.

local M = {}

local api = vim.api

--------------------------------------------------------------------------------
-- Built-in defaults. The JSON file overrides these (scalars/lists replace,
-- `pretty`, `highlights` and `lines` merge/append), so a partial JSON still
-- works.
--------------------------------------------------------------------------------
local DEFAULTS = {
  -- Keys that open the menu. The leader is the natural one. You *can* add e.g.
  -- 'g' or '[', but be aware mapping those shadows their native commands.
  triggers             = { '<leader>' },
  branch_marker        = '›',    -- appended to entries that open a submenu
  breadcrumb_separator = '▏',    -- between the breadcrumb and the entries
  pretty = {                     -- how a key token is displayed
    ['<leader>'] = 'SPC', ['<Leader>'] = 'SPC', ['<Space>'] = 'SPC',
    ['<CR>'] = '↵', ['<Tab>'] = '⇥', ['<Esc>'] = 'ESC',
  },
  -- Foreground / attributes for each role. Each links to (or specifies) an
  -- existing highlight; only the FOREGROUND and attributes are used — the
  -- background comes from the line band / alternating shade (see `lines`), so
  -- these layer cleanly on top of any band color. `fill` is the exception: it is
  -- the window background (used for any area not covered by a band).
  highlights = {
    key    = { link = 'Function' }, desc = { link = 'Comment' },
    title  = { link = 'Title' },    sep  = { link = 'NonText' },
    branch = { link = 'Special' },  fill = { link = 'Normal' },
  },
  -- Per-line background bands, 1-based. Each entry: { bg = '#..', bg_alt = '#..' }.
  -- `bg` is the base band color (and trailing fill); `bg_alt` is the alternating
  -- shade applied to every other item so neighbours are visually separated (like
  -- the zellij action-hint bar). `bg_alt` defaults to `bg` (no alternation).
  -- The number of lines the bar reserves == the number of entries here (min 1).
  lines    = {},
  bindings = {},                 -- { {'<key>', 'desc'[, line]}, ... }  (leaf commands)
  groups   = {},                 -- { {'<prefix>', 'label'[, line]}, ... }  (submenu labels)
  -- Optional visual-mode layout. When in visual/select mode the bar shows these
  -- instead of the normal bindings (a flat cheatsheet — no submenu drill-down).
  visual   = { bindings = {}, groups = {} },
  -- Optional insert-mode layout, shown while in insert/replace mode (e.g. the
  -- keys for your completion menu / AI ghost text). Same flat-cheatsheet shape.
  insert   = { bindings = {}, groups = {} },
}

--------------------------------------------------------------------------------
-- INTERNALS
--------------------------------------------------------------------------------
local state = { prefix = '', gen = 0 }
local tree = {}    -- normal-mode: raw-prefix -> { items = { [rawkey] = {...} }, order = {}, title }
local vtree = {}   -- visual-mode: same shape, rendered as a flat cheatsheet
local itree = {}   -- insert-mode: same shape, rendered as a flat cheatsheet

local function tokenize(seq)
  local tokens, i = {}, 1
  while i <= #seq do
    if seq:sub(i, i) == '<' then
      local j = seq:find('>', i + 1, true)
      if j then tokens[#tokens + 1] = seq:sub(i, j); i = j + 1
      else tokens[#tokens + 1] = '<'; i = i + 1 end
    else
      tokens[#tokens + 1] = seq:sub(i, i); i = i + 1
    end
  end
  return tokens
end

-- Token -> the raw bytes vim.on_key reports for it.
local function raw(token)
  if token == '<leader>' or token == '<Leader>' then
    local l = vim.g.mapleader
    return (l == nil or l == '') and ' ' or l
  end
  return vim.keycode(token)   -- '<C-p>' -> '\16', 'f' -> 'f', ' ' -> ' '
end

local function pretty(token)
  local p = M.config.pretty[token]
  if p then return p end
  local ctrl = token:match('^<[Cc]%-(.+)>$')
  if ctrl then return '^' .. ctrl:upper() end
  local inner = token:match('^<(.+)>$')
  if inner then return inner end
  return token
end

local function is_trigger_raw(r)
  for _, t in ipairs(M.config.triggers or {}) do
    if raw(t) == r then return true end
  end
  return false
end

local function add_binding(t, seq, desc, line)
  local toks = tokenize(seq)

  -- A multi-key binding whose first key is NOT a menu trigger can't be navigated
  -- into (nothing intercepts that first key), so render it as a single flat hint
  -- at the root instead of a phantom submenu. e.g. ">>" shows as ">> indent",
  -- not "> ›". Trigger-prefixed sequences (g…, <leader>…) still build submenus.
  if #toks > 1 and not is_trigger_raw(raw(toks[1])) then
    local rawseq, disp = '', {}
    for _, tok in ipairs(toks) do
      rawseq = rawseq .. raw(tok)
      disp[#disp + 1] = pretty(tok)
    end
    t[''] = t[''] or { items = {}, order = {}, title = '' }
    local node = t['']
    if not node.items[rawseq] then
      node.items[rawseq] = { key = table.concat(disp), desc = desc, branch = false, line = line }
      node.order[#node.order + 1] = rawseq
    else
      node.items[rawseq].desc = desc
      if line ~= nil then node.items[rawseq].line = line end
    end
    return
  end

  local rawacc, disptoks = '', {}
  for idx, tok in ipairs(toks) do
    local parent = rawacc
    t[parent] = t[parent] or { items = {}, order = {}, title = table.concat(disptoks, ' ') }
    local r = raw(tok)
    local node = t[parent]
    if not node.items[r] then
      node.items[r] = { key = pretty(tok), desc = nil, branch = false }
      node.order[#node.order + 1] = r
    end
    if idx == #toks then
      node.items[r].desc = desc
      if line ~= nil then node.items[r].line = line end
    else
      node.items[r].branch = true
    end
    rawacc = rawacc .. r
    disptoks[#disptoks + 1] = pretty(tok)
  end
end

-- Set the label (and optionally the display line) for a submenu prefix. This is
-- how a collapsed root branch such as `SPC›` gets both its label and its line.
local function set_group(t, seq, label, line)
  local rawacc, parent, lastr = '', '', ''
  for _, tok in ipairs(tokenize(seq)) do
    parent = rawacc; lastr = raw(tok); rawacc = rawacc .. lastr
  end
  if t[parent] and t[parent].items[lastr] then
    t[parent].items[lastr].desc = label
    if line ~= nil then t[parent].items[lastr].line = line end
  end
end

-- Number of bands configured (== number of line styles, min 1). This is the
-- ceiling; the window may reserve fewer rows (see rows()).
local function nlines()
  return math.max(1, #(M.config.lines or {}))
end

-- Highest at-rest line index actually used by a node's entries (line 0 = hidden,
-- so it doesn't count). Used to trim trailing empty bands off the window height.
local function max_used_line(node)
  local m = 0
  if node then
    for _, r in ipairs(node.order) do
      local li = node.items[r].line or 1
      if li >= 1 and li > m then m = li end
    end
  end
  return m
end

-- Rows the window actually reserves: the tallest AT-REST layout (normal + visual),
-- clamped to the configured band count. Based on the static at-rest content only,
-- so it never changes as menus open/close — the window doesn't jump. Trailing
-- unused bands are dropped; short menus just leave a colorless blank row.
local function rows()
  return M._rows or nlines()
end

local function build()
  tree = {}
  for _, b in ipairs(M.config.bindings) do add_binding(tree, b[1], b[2], b[3]) end
  for _, g in ipairs(M.config.groups)   do set_group(tree, g[1], g[2], g[3]) end
  vtree = {}
  local v = M.config.visual
  if v then
    for _, b in ipairs(v.bindings or {}) do add_binding(vtree, b[1], b[2], b[3]) end
    for _, g in ipairs(v.groups or {})   do set_group(vtree, g[1], g[2], g[3]) end
  end
  itree = {}
  local ins = M.config.insert
  if ins then
    for _, b in ipairs(ins.bindings or {}) do add_binding(itree, b[1], b[2], b[3]) end
    for _, g in ipairs(ins.groups or {})   do set_group(itree, g[1], g[2], g[3]) end
  end
  local used = math.max(max_used_line(tree['']), max_used_line(vtree['']), max_used_line(itree['']))
  M._rows = math.max(1, math.min(nlines(), used))
end

--------------------------------------------------------------------------------
-- RENDERING (into the reserved bar window's scratch buffer, via extmarks)
--------------------------------------------------------------------------------
local bar = { buf = nil, ns = nil }   -- shared scratch buffer + highlight namespace
local BARVAR = 'topbar_bar'           -- window-var marking our reserved window(s)

-- The display pieces for one entry: { text, fg_group_or_nil }, wrapped in one
-- leading + trailing space so the alternating band reads as a padded chip.
local function entry_pieces(e)
  local p = { { ' ', nil } }
  if e.title then
    p[#p + 1] = { e.text, 'TopbarTitle' }
    if e.sep and e.sep ~= '' then
      p[#p + 1] = { ' ', nil }
      p[#p + 1] = { e.sep, 'TopbarSep' }
    end
  else
    p[#p + 1] = { e.key, 'TopbarKey' }
    p[#p + 1] = { ' ', nil }
    p[#p + 1] = { e.desc or '+', 'TopbarDesc' }
    if e.branch then p[#p + 1] = { M.config.branch_marker, 'TopbarBranch' } end
  end
  p[#p + 1] = { ' ', nil }
  return p
end

local function entry_width(e)
  local w = 0
  for _, pc in ipairs(entry_pieces(e)) do w = w + vim.fn.strdisplaywidth(pc[1]) end
  return w
end

-- Turn a list of entries into one buffer line: the text plus byte-ranged
-- foreground spans and the alternating-background spans (every 2nd entry).
local function build_line(entries)
  local parts, fgspans, altspans = {}, {}, {}
  local col = 0
  for idx, e in ipairs(entries) do
    local estart = col
    for _, pc in ipairs(entry_pieces(e)) do
      local s = col
      parts[#parts + 1] = pc[1]
      col = col + #pc[1]
      if pc[2] then fgspans[#fgspans + 1] = { s, col, pc[2] } end
    end
    if idx % 2 == 0 then altspans[#altspans + 1] = { estart, col } end
  end
  return table.concat(parts), fgspans, altspans
end

-- At rest: bucket the root entries by their assigned line (clamped to N). A line
-- of 0 (or any value < 1) hides the entry from the at-rest bar — handy for a
-- trigger branch you still want reachable in the menu but not shown as a chip.
local function collect_root(node)
  local n, buckets = rows(), {}
  for _, r in ipairs(node.order) do
    local it = node.items[r]
    local li = it.line or 1
    if li >= 1 then
      li = math.min(n, li)
      buckets[li] = buckets[li] or {}
      buckets[li][#buckets[li] + 1] = { key = it.key, desc = it.desc, branch = it.branch }
    end
  end
  local out = {}
  for i = 1, n do out[i] = buckets[i] or {} end
  return out
end

-- Menu (drill-down): the submenu's entries are dynamic, so line assignment can't
-- apply — wrap them greedily across the N reserved lines (breadcrumb title first).
local function collect_menu(node)
  local entries = {
    { title = true, text = (node.title ~= '' and node.title or '?'),
      sep = M.config.breadcrumb_separator },
  }
  for _, r in ipairs(node.order) do
    local it = node.items[r]
    entries[#entries + 1] = { key = it.key, desc = it.desc or '+', branch = it.branch }
  end

  local n, width = rows(), vim.o.columns
  local lines, cur, curw = {}, {}, 0
  for _, e in ipairs(entries) do
    local w = entry_width(e)
    if #cur > 0 and curw + w > width then
      lines[#lines + 1] = cur
      if #lines >= n then break end
      cur, curw = {}, 0
    end
    cur[#cur + 1] = e; curw = curw + w
  end
  if #cur > 0 and #lines < n then lines[#lines + 1] = cur end
  for i = 1, n do lines[i] = lines[i] or {} end
  return lines
end

-- Decide what to show (visual layout at rest, otherwise root or the open menu)
-- and return a list of up to N lines, each a list of entries.
local function render_lines()
  local t = tree
  -- The menu (state.prefix ~= '') is normal-mode only. At the base level, swap in
  -- the visual or insert cheatsheet to match the current mode.
  if state.prefix == '' then
    local m = vim.fn.mode()
    if (m == 'v' or m == 'V' or m == '\22') and vtree[''] then
      t = vtree
    elseif (m:sub(1, 1) == 'i' or m:sub(1, 1) == 'R') and itree[''] then
      t = itree
    end
  end
  local node = t[state.prefix] or t['']
  if not node then
    local out = {}
    for i = 1, rows() do out[i] = {} end
    return out
  end
  if state.prefix == '' then return collect_root(node) end
  return collect_menu(node)
end

-- Write the computed lines into the scratch buffer and paint the extmarks. All
-- three are CHAR-range highlights (not line_hl_group) so their priority order is
-- well-defined — line_hl_group wins the background over char hl_group regardless
-- of priority, which would hide the alternating shade. Each line is padded to
-- the full window width so the band bg covers the whole row. Priority order:
--   TopbarLine{i}      band background, full width      (100)
--   TopbarLine{i}Alt   alternating background, 2nd item (200, overrides the band)
--   TopbarKey/Desc/..  foreground-only text             (300, band shows through)
local function paint()
  if not (bar.buf and api.nvim_buf_is_valid(bar.buf)) then return end
  local n = rows()
  local width = vim.o.columns
  local lines_entries = render_lines()

  local texts, meta = {}, {}
  for i = 1, n do
    local entries = lines_entries[i] or {}
    local blank = #entries == 0
    local text, fgspans, altspans = build_line(entries)
    -- Only pad a line that has content, so its band bg fills the whole row. A
    -- blank line stays empty and gets no band — it renders as the window
    -- background (the editor's Normal), i.e. colorless.
    if not blank then
      local pad = width - vim.fn.strdisplaywidth(text)
      if pad > 0 then text = text .. string.rep(' ', pad) end
    end
    texts[i] = text
    meta[i] = { fgspans = fgspans, altspans = altspans, bandend = #text, blank = blank }
  end

  vim.bo[bar.buf].modifiable = true
  api.nvim_buf_set_lines(bar.buf, 0, -1, false, texts)
  vim.bo[bar.buf].modifiable = false

  api.nvim_buf_clear_namespace(bar.buf, bar.ns, 0, -1)
  for i = 1, n do
    local row = i - 1
    local band, alt = 'TopbarLine' .. i, 'TopbarLine' .. i .. 'Alt'
    if M._linehl[i] and not meta[i].blank then
      api.nvim_buf_set_extmark(bar.buf, bar.ns, row, 0,
        { end_col = meta[i].bandend, hl_group = band, hl_mode = 'combine', priority = 100 })
      for _, a in ipairs(meta[i].altspans) do
        api.nvim_buf_set_extmark(bar.buf, bar.ns, row, a[1],
          { end_col = a[2], hl_group = alt, hl_mode = 'combine', priority = 200 })
      end
    end
    for _, s in ipairs(meta[i].fgspans) do
      api.nvim_buf_set_extmark(bar.buf, bar.ns, row, s[1],
        { end_col = s[2], hl_group = s[3], hl_mode = 'combine', priority = 300 })
    end
  end
end

--------------------------------------------------------------------------------
-- The reserved top window
--------------------------------------------------------------------------------
local busy = false      -- reentrancy guard: our own window ops fire autocmds
local quitting = false   -- true while a quit is tearing the bar down (see QuitPre)

local function make_buf()
  if bar.buf and api.nvim_buf_is_valid(bar.buf) then return bar.buf end
  local b = api.nvim_create_buf(false, true)
  vim.bo[b].buftype = 'nofile'
  vim.bo[b].bufhidden = 'hide'
  vim.bo[b].swapfile = false
  vim.bo[b].buflisted = false
  vim.bo[b].modifiable = false
  pcall(api.nvim_buf_set_name, b, 'topbar://bar')
  bar.buf = b
  return b
end

local function is_bar_win(w)
  local ok, v = pcall(api.nvim_win_get_var, w, BARVAR)
  return ok and v == true
end

local function find_bar_win()
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if is_bar_win(w) then return w end
  end
end

-- Windows in the current tab that are neither our bar nor floating.
local function normal_wins()
  local out = {}
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    local cfg = api.nvim_win_get_config(w)
    if not is_bar_win(w) and (cfg.relative == nil or cfg.relative == '') then
      out[#out + 1] = w
    end
  end
  return out
end

-- Create the reserved bar window in the current tabpage if it doesn't have one.
-- Restores focus so the user never lands in the bar.
local function ensure_bar()
  if busy then return end
  -- Need at least one normal window to split off of; skip during odd states.
  if #normal_wins() == 0 then return end
  local existing = find_bar_win()
  if existing then
    if api.nvim_win_get_height(existing) <= rows() then paint(); return end
    busy = true
    pcall(api.nvim_win_close, existing, true)
    busy = false
  end
  busy = true
  local ok = pcall(function()
    local cur = api.nvim_get_current_win()
    local buf = make_buf()
    vim.cmd('noautocmd keepalt topleft ' .. rows() .. 'split')
    local w = api.nvim_get_current_win()
    api.nvim_win_set_buf(w, buf)
    api.nvim_win_set_var(w, BARVAR, true)
    api.nvim_win_set_height(w, rows())
    local wo = vim.wo[w]
    wo.winfixheight = true
    if vim.fn.exists('&winfixbuf') == 1 then wo.winfixbuf = true end  -- Neovim 0.10+
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = 'no'
    wo.foldcolumn = '0'
    wo.cursorline = false
    wo.cursorcolumn = false
    wo.list = false
    wo.wrap = false
    wo.spell = false
    wo.winhighlight = 'Normal:TopbarFill,NormalNC:TopbarFill,EndOfBuffer:TopbarFill'
    if api.nvim_win_is_valid(cur) then api.nvim_set_current_win(cur) end
  end)
  busy = false
  if ok then paint() end
end

-- If the cursor lands inside the bar, bounce it back to a normal window.
local function focus_guard()
  if busy then return end
  local w = api.nvim_get_current_win()
  if not is_bar_win(w) then return end
  for _, o in ipairs(normal_wins()) do
    busy = true
    pcall(api.nvim_set_current_win, o)
    busy = false
    return
  end
end

-- Close bar windows: in `tp` (a tabpage handle) if given, else in every tabpage.
local function close_all_bars(tp)
  busy = true
  local tabs = tp and { tp } or api.nvim_list_tabpages()
  for _, t in ipairs(tabs) do
    if api.nvim_tabpage_is_valid(t) then
      for _, w in ipairs(api.nvim_tabpage_list_wins(t)) do
        if is_bar_win(w) then pcall(api.nvim_win_close, w, true) end
      end
    end
  end
  busy = false
end

-- Count real, editable windows (not our bar, not floating) in the current
-- tabpage. Used to decide whether the bar is all that's left.
local function content_win_count()
  local n = 0
  for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
    if not is_bar_win(w) then
      local cfg = api.nvim_win_get_config(w)
      if cfg.relative == nil or cfg.relative == '' then n = n + 1 end
    end
  end
  return n
end

-- Synchronous repaint from inside our getcharstr loop (not a pending-mapping
-- wait), so the drill-down actually shows.
local function redraw()
  paint()
  pcall(api.nvim__redraw, { flush = true })
end

--------------------------------------------------------------------------------
-- Menu input loop
--------------------------------------------------------------------------------
-- Run whatever the user has mapped to `seq` (the raw lhs, e.g. ' w'). We invoke
-- the mapping directly rather than feeding the keys, so the trigger mapping
-- (e.g. on the leader) can't re-fire and recurse.
local function execute(seq)
  local info = vim.fn.maparg(seq, 'n', false, true)
  if type(info) == 'table' and not vim.tbl_isempty(info) then
    if info.callback then
      info.callback()
    elseif info.rhs and info.rhs ~= '' then
      local keys = api.nvim_replace_termcodes(info.rhs, true, true, true)
      api.nvim_feedkeys(keys, info.noremap == 1 and 'n' or 'm', false)
    end
  else
    -- Nothing mapped to the full sequence: type it as-is (no remap).
    api.nvim_feedkeys(seq, 'n', false)
  end
end

-- Open the menu at `start` (a raw key string, e.g. ' ' for the leader) and run
-- our own key loop until a command runs, <BS> pops past the top, or <Esc>.
function M.open(start)
  local ESC, BS = vim.keycode('<Esc>'), vim.keycode('<BS>')
  start = start or raw('<leader>')
  if not tree[start] then return end
  ensure_bar()
  local stack = { start }
  state.prefix = start
  local result
  while true do
    redraw()
    local ok, ch = pcall(vim.fn.getcharstr)
    if not ok or ch == '' or ch == ESC then break end
    if ch == BS then
      table.remove(stack)
      if #stack == 0 then break end
      state.prefix = table.concat(stack)
    elseif tree[state.prefix .. ch] then
      stack[#stack + 1] = ch                 -- drill into a submenu
      state.prefix = table.concat(stack)
    else
      -- Any other key closes the bar and runs the full sequence, whether or not
      -- it's shown as a hint. execute() dispatches whatever is wired to it (e.g.
      -- an unshown `gr`) and only falls back to native keys when nothing is
      -- mapped — so the bar is a passive hint, never a gate on behavior.
      result = state.prefix .. ch
      break
    end
  end
  state.prefix = ''
  redraw()
  if result then execute(result) end
end

-- :TopbarMenu [keys]  — open a menu; optional arg is a sequence like '<leader>'.
function M.menu(seq)
  M.open(seq and seq ~= '' and raw(seq) or nil)
end

--------------------------------------------------------------------------------
-- Highlight groups
--------------------------------------------------------------------------------
-- Foreground-only role group: copy the fg + attributes from the configured spec
-- (resolving a `link` to its real attributes) but drop the background, so the
-- band / alternating shade painted underneath shows through.
local function set_fg_group(role, spec)
  local group = 'Topbar' .. role:sub(1, 1):upper() .. role:sub(2)
  local attrs = { default = true }
  local src = spec
  if spec.link then
    local ok, r = pcall(api.nvim_get_hl, 0, { name = spec.link, link = false })
    src = ok and r or {}
  end
  for _, a in ipairs({ 'fg', 'bold', 'italic', 'underline', 'undercurl', 'reverse', 'standout', 'strikethrough' }) do
    if src[a] ~= nil then attrs[a] = src[a] end
  end
  api.nvim_set_hl(0, group, attrs)
end

local function apply_highlights()
  for role, spec in pairs(M.config.highlights) do
    if role == 'fill' then
      api.nvim_set_hl(0, 'TopbarFill', vim.tbl_extend('force', { default = true }, spec))
    else
      set_fg_group(role, spec)
    end
  end
  -- Per-line band backgrounds. `M._linehl[i]` records which lines actually have a
  -- band color so paint() knows whether to emit the background extmark.
  M._linehl = {}
  for i, ln in ipairs(M.config.lines or {}) do
    if ln.bg then
      api.nvim_set_hl(0, 'TopbarLine' .. i, { bg = ln.bg })
      api.nvim_set_hl(0, 'TopbarLine' .. i .. 'Alt', { bg = ln.bg_alt or ln.bg })
      M._linehl[i] = true
    end
  end
end

--------------------------------------------------------------------------------
-- JSON layout loading
--------------------------------------------------------------------------------
local function load_json(path)
  path = vim.fn.expand(path)
  if vim.fn.filereadable(path) == 0 then
    vim.schedule(function()
      vim.notify('topbar: config file not found, using defaults: ' .. path, vim.log.levels.WARN)
    end)
    return nil
  end
  local ok, data = pcall(function()
    local text = table.concat(vim.fn.readfile(path), '\n')
    return vim.json.decode(text, { luanil = { object = true, array = true } })
  end)
  if not ok then
    vim.schedule(function()
      vim.notify('topbar: invalid JSON in ' .. path .. ': ' .. tostring(data), vim.log.levels.ERROR)
    end)
    return nil
  end
  return data
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------
-- opts.config  : path to a single JSON layout file
-- opts.configs : list of JSON layout files, merged in order. Scalars
--   (triggers/separators) from later files win; `bindings`, `groups` and `lines`
--   are appended across all files; `pretty` and `highlights` are extended. This
--   lets a general layout and a machine-specific layout live in separate files
--   yet drive one unified topbar. Defaults to <nvim config>/topbar.json.
function M.setup(opts)
  opts = opts or {}
  M.config = vim.deepcopy(DEFAULTS)
  M._config_paths = opts.configs
    or { opts.config or (vim.fn.stdpath('config') .. '/topbar.json') }

  for _, path in ipairs(M._config_paths) do
    local user = load_json(path)
    if user then
      for _, k in ipairs({ 'triggers', 'branch_marker', 'breadcrumb_separator' }) do
        if user[k] ~= nil then M.config[k] = user[k] end
      end
      for _, k in ipairs({ 'bindings', 'groups', 'lines' }) do
        if user[k] ~= nil then
          for _, item in ipairs(user[k]) do table.insert(M.config[k], item) end
        end
      end
      -- Visual/insert-mode layouts: append their bindings/groups across files too.
      for _, mode in ipairs({ 'visual', 'insert' }) do
        if user[mode] then
          M.config[mode] = M.config[mode] or { bindings = {}, groups = {} }
          for _, k in ipairs({ 'bindings', 'groups' }) do
            if user[mode][k] ~= nil then
              M.config[mode][k] = M.config[mode][k] or {}
              for _, item in ipairs(user[mode][k]) do table.insert(M.config[mode][k], item) end
            end
          end
        end
      end
      if user.pretty     then M.config.pretty     = vim.tbl_extend('force', M.config.pretty, user.pretty) end
      if user.highlights then M.config.highlights = vim.tbl_extend('force', M.config.highlights, user.highlights) end
    end
  end

  build()
  bar.ns = bar.ns or api.nvim_create_namespace('topbar')
  apply_highlights()

  -- A reserved top window under laststatus=2 would render its own statusline as
  -- an extra row right below the bar. laststatus=3 (one global statusline at the
  -- very bottom) avoids that. We don't use the tabline anymore, so hide it.
  vim.o.laststatus = 3
  vim.o.showtabline = 0

  -- Rebuild the bar window(s) fresh (also handles :TopbarReload resizing it when
  -- the number of lines changed).
  close_all_bars()

  local grp = api.nvim_create_augroup('TopbarBar', { clear = true })
  -- Keep a bar in every tabpage; bounce the cursor out if it lands in one.
  api.nvim_create_autocmd({ 'VimEnter', 'TabEnter', 'TabNew', 'WinEnter', 'BufWinEnter', 'WinClosed' }, {
    group = grp,
    callback = function()
      vim.schedule(function()
        if quitting then return end   -- don't rebuild the bar while quitting
        focus_guard()
        ensure_bar()
      end)
    end,
  })
  -- The bar is a real window, so closing your last file would otherwise leave
  -- Neovim sitting in the bar (a second :q needed). When a quit is about to
  -- close the last content window, drop the bar first and let the user's own
  -- quit command finish the job — so :q / :q! / :wq / ZZ all behave normally and
  -- the editor exits in one go. QuitPre fires even on an aborted quit (e.g. :q on
  -- a modified buffer), so we schedule a check and put the bar back if the
  -- content window is still there afterwards.
  api.nvim_create_autocmd('QuitPre', {
    group = grp,
    callback = function()
      if quitting or content_win_count() > 1 then return end
      quitting = true
      close_all_bars(api.nvim_get_current_tabpage())
      vim.schedule(function()
        quitting = false
        if content_win_count() >= 1 then ensure_bar() end
      end)
    end,
  })
  -- The bar isn't a statusline/tabline, so it doesn't repaint on mode changes or
  -- resize — force it (visual-mode layout swap; width-dependent menu wrapping).
  api.nvim_create_autocmd({ 'ModeChanged', 'VimResized' }, {
    group = grp,
    callback = function() paint() end,
  })

  vim.schedule(ensure_bar)

  -- Trigger mappings. Pressing a trigger opens the menu loop. These coexist
  -- with your real <leader>… mappings — type a sequence fast and Neovim runs it
  -- directly; pause on the trigger and the menu opens (after timeoutlen).
  for _, t in ipairs(M.config.triggers) do
    vim.keymap.set('n', t, function() M.open(raw(t)) end,
      { silent = true, desc = 'topbar menu (' .. t .. ')' })
  end

  -- :TopbarReload — re-read the JSON(s) without restarting Neovim.
  api.nvim_create_user_command('TopbarReload', function()
    M.setup({ configs = M._config_paths })
    vim.notify('topbar: reloaded ' .. table.concat(M._config_paths, ', '))
  end, { desc = 'Reload the topbar JSON layout' })

  -- :TopbarMenu [keys] — open the menu (default: the leader).
  api.nvim_create_user_command('TopbarMenu', function(a) M.menu(a.args) end,
    { nargs = '?', desc = 'Open the topbar menu' })
end

return M
