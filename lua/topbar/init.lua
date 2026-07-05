-- topbar — an always-on, fully-configurable shortcut bar in the tabline.
--
-- At rest the bar shows your top-level keys. Press a trigger key (the leader by
-- default) and topbar grabs the keyboard: the bar swaps to that menu and STAYS
-- there while you drill down (press `f` to narrow to the find commands, etc.).
-- It only closes when you run a command, press <BS> to step back up, or <Esc>
-- to cancel. Nothing closes it on a timer.
--
-- Why an input loop? A tabline can't repaint while Neovim is mid-mapping, so a
-- passive display can't show the drill-down live. Like which-key, topbar reads
-- the keys itself (vim.fn.getcharstr) so it controls the redraw. Triggering
-- still goes through Neovim's normal mapping resolution, so typing a full
-- sequence quickly (e.g. <leader>w) runs it directly without opening the menu;
-- pausing on the leader opens the menu (after `timeoutlen`).
--
-- The engine lives here; *what* it shows and *how* it looks come from an
-- external JSON file (see topbar.json / README.md). Load it with:
--
--     require('topbar').setup({ config = '~/.config/nvim/topbar.json' })
--
-- If `config` is omitted it defaults to <nvim-config-dir>/topbar.json.

local M = {}

--------------------------------------------------------------------------------
-- Built-in defaults. The JSON file overrides these (scalars/lists replace,
-- `pretty` and `highlights` merge), so a partial JSON still works.
--------------------------------------------------------------------------------
local DEFAULTS = {
  -- Keys that open the menu. The leader is the natural one. You *can* add e.g.
  -- 'g' or '[', but be aware mapping those shadows their native commands.
  triggers             = { '<leader>' },
  separator            = ' · ',  -- between entries
  branch_marker        = '›',    -- appended to entries that open a submenu
  breadcrumb_separator = '▏',    -- between the breadcrumb and the entries
  pretty = {                     -- how a key token is displayed
    ['<leader>'] = 'SPC', ['<Leader>'] = 'SPC', ['<Space>'] = 'SPC',
    ['<CR>'] = '↵', ['<Tab>'] = '⇥', ['<Esc>'] = 'ESC',
  },
  highlights = {                 -- each links to an existing highlight group
    key = { link = 'Function' }, desc = { link = 'Comment' },
    title = { link = 'Title' }, sep = { link = 'NonText' },
    fill = { link = 'TabLineFill' },
  },
  bindings = {},                 -- { {'<key>', 'desc'}, ... }  (leaf commands)
  groups   = {},                 -- { {'<prefix>', 'label'}, ... }  (submenu labels)
  -- Optional visual-mode layout. When in visual/select mode the bar shows these
  -- instead of the normal bindings (a flat cheatsheet — no submenu drill-down).
  visual   = { bindings = {}, groups = {} },
}

--------------------------------------------------------------------------------
-- INTERNALS
--------------------------------------------------------------------------------
local state = { prefix = '', gen = 0 }
local tree = {}    -- normal-mode: raw-prefix -> { items = { [rawkey] = {...} }, order = {}, title }
local vtree = {}   -- visual-mode: same shape, rendered as a flat cheatsheet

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

local function add_binding(t, seq, desc)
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
      node.items[rawseq] = { key = table.concat(disp), desc = desc, branch = false }
      node.order[#node.order + 1] = rawseq
    else
      node.items[rawseq].desc = desc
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
    if idx == #toks then node.items[r].desc = desc else node.items[r].branch = true end
    rawacc = rawacc .. r
    disptoks[#disptoks + 1] = pretty(tok)
  end
end

local function set_group(t, seq, label)
  local rawacc, parent, lastr = '', '', ''
  for _, tok in ipairs(tokenize(seq)) do
    parent = rawacc; lastr = raw(tok); rawacc = rawacc .. lastr
  end
  if t[parent] and t[parent].items[lastr] then
    t[parent].items[lastr].desc = label
  end
end

local function build()
  tree = {}
  for _, b in ipairs(M.config.bindings) do add_binding(tree, b[1], b[2]) end
  for _, g in ipairs(M.config.groups)   do set_group(tree, g[1], g[2]) end
  vtree = {}
  local v = M.config.visual
  if v then
    for _, b in ipairs(v.bindings or {}) do add_binding(vtree, b[1], b[2]) end
    for _, g in ipairs(v.groups or {})   do set_group(vtree, g[1], g[2]) end
  end
end

-- Tabline callback: formatted line for the current level.
function M.render()
  local t = tree
  -- At the base level (no submenu open), show the visual-mode layout while in
  -- visual / visual-line / visual-block. The menu itself is normal-mode only.
  if state.prefix == '' and vtree[''] then
    local m = vim.fn.mode()
    if m == 'v' or m == 'V' or m == '\22' then t = vtree end
  end
  local node = t[state.prefix] or t['']
  if not node then return '' end
  local cfg, segs = M.config, {}
  if state.prefix ~= '' then
    segs[#segs + 1] = '%#TopbarTitle# ' .. (node.title ~= '' and node.title or '?') ..
      ' %#TopbarSep#' .. cfg.breadcrumb_separator
  end
  for _, r in ipairs(node.order) do
    local it = node.items[r]
    segs[#segs + 1] = '%#TopbarKey# ' .. it.key .. ' %#TopbarDesc#' ..
      (it.desc or '+') .. (it.branch and cfg.branch_marker or '')
  end
  return table.concat(segs, '%#TopbarSep#' .. cfg.separator) .. '%#TopbarFill#'
end

local function redraw()
  -- Repaint the tabline in place. We call this from inside our own getcharstr
  -- loop (not a pending-mapping wait), so a synchronous redraw actually paints.
  pcall(vim.api.nvim__redraw, { tabline = true, flush = true })
end

-- Run whatever the user has mapped to `seq` (the raw lhs, e.g. ' w'). We invoke
-- the mapping directly rather than feeding the keys, so the trigger mapping
-- (e.g. on the leader) can't re-fire and recurse.
local function execute(seq)
  local info = vim.fn.maparg(seq, 'n', false, true)
  if type(info) == 'table' and not vim.tbl_isempty(info) then
    if info.callback then
      info.callback()
    elseif info.rhs and info.rhs ~= '' then
      local keys = vim.api.nvim_replace_termcodes(info.rhs, true, true, true)
      vim.api.nvim_feedkeys(keys, info.noremap == 1 and 'n' or 'm', false)
    end
  else
    -- Nothing mapped to the full sequence: type it as-is (no remap).
    vim.api.nvim_feedkeys(seq, 'n', false)
  end
end

-- Open the menu at `start` (a raw key string, e.g. ' ' for the leader) and run
-- our own key loop until a command runs, <BS> pops past the top, or <Esc>.
function M.open(start)
  local ESC, BS = vim.keycode('<Esc>'), vim.keycode('<BS>')
  start = start or raw('<leader>')
  if not tree[start] then return end
  local stack = { start }
  state.prefix = start
  local result, passthrough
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
    elseif tree[state.prefix].items[ch] then
      result = state.prefix .. ch            -- a leaf: remember and run after close
      break
    else
      -- Not part of this menu: replay the whole typed sequence as native keys so
      -- e.g. opening the `g` menu and pressing `g` still does `gg`. noremap, so
      -- the trigger that opened us can't re-fire.
      passthrough = state.prefix .. ch
      break
    end
  end
  state.prefix = ''
  redraw()
  if result then
    execute(result)
  elseif passthrough then
    vim.api.nvim_feedkeys(passthrough, 'n', false)
  end
end

-- :TopbarMenu [keys]  — open a menu; optional arg is a sequence like '<leader>'.
function M.menu(seq)
  M.open(seq and seq ~= '' and raw(seq) or nil)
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
--   (triggers/separators) from later files win; `bindings` and `groups` are
--   appended across all files; `pretty` and `highlights` are extended. This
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
      for _, k in ipairs({ 'triggers', 'separator', 'branch_marker', 'breadcrumb_separator' }) do
        if user[k] ~= nil then M.config[k] = user[k] end
      end
      for _, k in ipairs({ 'bindings', 'groups' }) do
        if user[k] ~= nil then
          for _, item in ipairs(user[k]) do table.insert(M.config[k], item) end
        end
      end
      -- Visual-mode layout: append its bindings/groups across files too.
      if user.visual then
        M.config.visual = M.config.visual or { bindings = {}, groups = {} }
        for _, k in ipairs({ 'bindings', 'groups' }) do
          if user.visual[k] ~= nil then
            M.config.visual[k] = M.config.visual[k] or {}
            for _, item in ipairs(user.visual[k]) do table.insert(M.config.visual[k], item) end
          end
        end
      end
      if user.pretty     then M.config.pretty     = vim.tbl_extend('force', M.config.pretty, user.pretty) end
      if user.highlights then M.config.highlights = vim.tbl_extend('force', M.config.highlights, user.highlights) end
    end
  end

  build()

  for name, spec in pairs(M.config.highlights) do
    local group = 'Topbar' .. name:sub(1, 1):upper() .. name:sub(2)
    vim.api.nvim_set_hl(0, group, vim.tbl_extend('force', { default = true }, spec))
  end

  vim.o.showtabline = 2
  vim.o.tabline = "%!v:lua.require'topbar'.render()"

  -- The tabline (unlike the statusline) does not repaint on mode changes, so
  -- force it — otherwise the visual-mode layout wouldn't show/hide when you
  -- enter or leave visual. Idempotent across :TopbarReload via the augroup.
  local mode_grp = vim.api.nvim_create_augroup('TopbarModeRedraw', { clear = true })
  vim.api.nvim_create_autocmd('ModeChanged', {
    group = mode_grp,
    callback = function() vim.cmd('redrawtabline') end,
  })

  -- Trigger mappings. Pressing a trigger opens the menu loop. These coexist
  -- with your real <leader>… mappings — type a sequence fast and Neovim runs it
  -- directly; pause on the trigger and the menu opens (after timeoutlen).
  for _, t in ipairs(M.config.triggers) do
    vim.keymap.set('n', t, function() M.open(raw(t)) end,
      { silent = true, desc = 'topbar menu (' .. t .. ')' })
  end

  -- :TopbarReload — re-read the JSON(s) without restarting Neovim.
  vim.api.nvim_create_user_command('TopbarReload', function()
    M.setup({ configs = M._config_paths })
    vim.cmd('redrawtabline')
    vim.notify('topbar: reloaded ' .. table.concat(M._config_paths, ', '))
  end, { desc = 'Reload the topbar JSON layout' })

  -- :TopbarMenu [keys] — open the menu (default: the leader).
  vim.api.nvim_create_user_command('TopbarMenu', function(a) M.menu(a.args) end,
    { nargs = '?', desc = 'Open the topbar menu' })
end

return M
