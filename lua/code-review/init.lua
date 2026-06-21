-- code-review.nvim — guided file-by-file PR review with Claude
--
-- Public API:
--   M.start()        -- enter review mode (also bound to <leader>cr)
--   M.stop()         -- clean up and exit
--   M.next_file()    -- <leader>cn
--   M.prev_file()    -- <leader>cp
--   M.mark_current() -- <leader>cm
--   M.edit_mode()    -- <leader>ce
--   M.restore_view() -- <leader>cv
--   M.discuss()      -- <leader>cc
--   M.report()       -- <leader>cR
--   M.regenerate()   -- <leader>cR (re-run analysis on current file)
--
-- State is single-instance, module-scoped.

local prompts = require("code-review.prompts")

local M = {}

-- ----- Config (override via require('code-review').setup{...}) -----
M.config = {
  model = "opus",
  effort = "max",
  tools = "Read,Grep,Bash(git *)",
  user_name = "the developer",      -- substituted into the system prompt
  log_file = vim.fn.stdpath("cache") .. "/code-review.log",
}

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
end

-- ----- State -----
M.state = {
  active = false,
  branch = nil,
  base_sha = nil,
  base_short = nil,
  files = {},                      -- { {path, status, additions, deletions, mark, findings_md} }
  index = 1,
  claude_session_id = nil,
  current_job = nil,               -- vim.system handle for in-flight call
  windows = {
    annotation_win = nil,
    annotation_buf = nil,
    saved_layout = nil,
  },
  spinner_timer = nil,
  spinner_idx = 1,
  float_hidden_by_user = false,    -- if true, watchdog won't reopen
}

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local MARK_CYCLE = { nil, "approved", "concerns", "skip" }
local MARK_GLYPH = { approved = "✓", concerns = "⚠", skip = "○" }

-- ----- Logging -----
local function log(msg)
  local f = io.open(M.config.log_file, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. msg .. "\n")
    f:close()
  end
end

-- ----- Git helpers -----
local function trim(s) return (s or ""):gsub("%s+$", "") end

-- Resolve a cwd that's actually inside a git work tree. Try in order:
--   1. tab/window cwd (`:tcd` / `:lcd` aware)
--   2. global nvim cwd
--   3. current buffer's file directory
-- Cache the resolved value during a review so all subsequent git calls agree.
local _cached_cwd = nil

local function is_in_repo(dir)
  if not dir or dir == "" then return false end
  local r = vim.system({ "git", "rev-parse", "--is-inside-work-tree" },
    { text = true, cwd = dir }):wait()
  return r.code == 0 and trim(r.stdout) == "true"
end

local function resolved_cwd()
  if _cached_cwd then return _cached_cwd end

  local candidates = {
    vim.fn.getcwd(),         -- window/tab-aware
    vim.fn.getcwd(-1, -1),   -- global
    vim.fn.expand("%:p:h"),  -- current buffer's file dir
  }
  for _, d in ipairs(candidates) do
    if d and d ~= "" and is_in_repo(d) then
      _cached_cwd = d
      log("resolved cwd: " .. d)
      return d
    end
  end
  -- Last resort: return getcwd() so the caller can produce a useful error
  return vim.fn.getcwd()
end

local function git(args)
  local r = vim.system(vim.list_extend({ "git" }, args), {
    text = true,
    cwd = resolved_cwd(),
  }):wait()
  if r.code ~= 0 then
    return nil, trim(r.stderr)
  end
  return trim(r.stdout)
end

local function detect_base()
  -- Try origin/HEAD's symbolic ref first, fall back to origin/master
  local default = git({ "symbolic-ref", "refs/remotes/origin/HEAD", "--short" })
  if not default or default == "" then
    default = "origin/master"
  end
  local base = git({ "merge-base", default, "HEAD" })
  if not base or base == "" then
    return nil, "could not find merge-base with " .. default
  end
  return base
end

local function current_branch()
  return git({ "branch", "--show-current" })
end

local function enumerate_files(base)
  -- name-status output: "M\tpath" or "A\tpath" or "R100\told\tnew"
  local out = git({ "diff", "--name-status", base .. "...HEAD" })
  if not out then return {} end
  local files = {}
  for line in out:gmatch("[^\n]+") do
    local status, path = line:match("^(%S+)\t(.+)$")
    if status and path then
      -- For renames, path is "old\tnew"; take the new name
      local final_path = path:match("[^\t]+$") or path
      table.insert(files, {
        path = final_path,
        status = status:sub(1, 1),   -- M/A/D/R/C
        additions = 0,
        deletions = 0,
        mark = nil,
        findings_md = nil,
      })
    end
  end
  -- Augment with numstat (additions/deletions)
  local stat = git({ "diff", "--numstat", base .. "...HEAD" })
  if stat then
    local by_path = {}
    for line in stat:gmatch("[^\n]+") do
      local a, d, p = line:match("^(%S+)\t(%S+)\t(.+)$")
      if a and d and p then
        local final_p = p:match("[^\t]+$") or p
        by_path[final_p] = { tonumber(a) or 0, tonumber(d) or 0 }
      end
    end
    for _, f in ipairs(files) do
      local s = by_path[f.path]
      if s then f.additions, f.deletions = s[1], s[2] end
    end
  end
  return files
end

local function get_file_diff(base, path)
  local out = git({ "diff", base .. "...HEAD", "--", path })
  return out or ""
end

-- ----- Annotation float -----
-- Forward-declared: start_float_watchdog's closure (below) references these
-- before their definitions further down, so they must exist as upvalues now.
local set_annotation_text, update_title

local function open_annotation_window()
  if M.state.windows.annotation_win
     and vim.api.nvim_win_is_valid(M.state.windows.annotation_win) then
    return  -- already open
  end

  local buf = M.state.windows.annotation_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.api.nvim_create_buf(false, true)  -- scratch
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].filetype = "markdown"
    M.state.windows.annotation_buf = buf
  end

  local ui = vim.api.nvim_list_uis()[1] or { width = 200, height = 50 }
  -- Compact float: enough for ~12 lines of scannable review, leaves most
  -- screen real estate to the codediff layout underneath.
  local width = math.min(math.max(math.floor(ui.width * 0.30), 70), 90)
  local height = math.min(math.floor(ui.height * 0.45), 22)
  local col = ui.width - width - 2
  local row = 1

  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    width = width,
    height = height,
    col = col,
    row = row,
    border = "rounded",
    style = "minimal",
    title = " Code Review ",
    title_pos = "left",
    focusable = true,
    zindex = 100,  -- above codediff's own windows
  })
  M.state.windows.annotation_win = win

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].cursorline = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].winblend = 0
end

-- Re-open the float if codediff (or anything else) closes it during a review
local _watchdog_started = false
local function start_float_watchdog()
  if _watchdog_started then return end
  _watchdog_started = true
  local group = vim.api.nvim_create_augroup("CodeReviewFloatWatchdog", { clear = true })
  vim.api.nvim_create_autocmd({ "WinEnter", "TabEnter", "BufEnter" }, {
    group = group,
    callback = function()
      if not M.state.active then return end
      -- Respect explicit user-hide
      if M.state.float_hidden_by_user then return end
      -- Only act when we're inside the review tab
      local cur_tab = vim.api.nvim_get_current_tabpage()
      if cur_tab ~= M.state.windows.review_tab then return end
      -- If the float is gone, recreate it (idempotent — bails out if still open)
      if not M.state.windows.annotation_win
         or not vim.api.nvim_win_is_valid(M.state.windows.annotation_win) then
        vim.schedule(function()
          if not M.state.active or M.state.float_hidden_by_user then return end
          open_annotation_window()
          local f = M.state.files[M.state.index]
          if f and f.findings_md then
            set_annotation_text(f.findings_md)
          end
          update_title()
        end)
      end
    end,
  })
end

local function close_annotation_window()
  local win = M.state.windows.annotation_win
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_win_close(win, true)
  end
  M.state.windows.annotation_win = nil
end

local function set_annotation_lines(lines)
  local buf = M.state.windows.annotation_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

function set_annotation_text(text)
  local lines = vim.split(text or "", "\n", { plain = true })
  set_annotation_lines(lines)
end

function update_title()
  local win = M.state.windows.annotation_win
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  local f = M.state.files[M.state.index]
  if not f then return end
  local mark = f.mark and (" " .. (MARK_GLYPH[f.mark] or "?")) or ""
  pcall(vim.api.nvim_win_set_config, win, {
    title = string.format(" Code Review · %d/%d · %s%s ",
      M.state.index, #M.state.files, f.path, mark),
    title_pos = "left",
  })
end

-- ----- Spinner -----
local function start_spinner(message)
  M.state.spinner_idx = 1
  M.state.spinner_timer = vim.uv.new_timer()
  M.state.spinner_timer:start(0, 100, vim.schedule_wrap(function()
    local frame = SPINNER_FRAMES[M.state.spinner_idx]
    M.state.spinner_idx = (M.state.spinner_idx % #SPINNER_FRAMES) + 1
    set_annotation_lines({ frame .. "  " .. (message or "analyzing…"), "", "(press <leader>cn to skip, <leader>cq to abort review)" })
  end))
end

local function stop_spinner()
  if M.state.spinner_timer then
    M.state.spinner_timer:stop()
    M.state.spinner_timer:close()
    M.state.spinner_timer = nil
  end
end

-- ----- Claude invocation -----
local function build_prompt_for_file(idx)
  local f = M.state.files[idx]
  return prompts.user_for_file({
    n = idx,
    total = #M.state.files,
    path = f.path,
    status = f.status,
    additions = f.additions,
    deletions = f.deletions,
    branch = M.state.branch,
    base_sha_short = M.state.base_short,
    diff = get_file_diff(M.state.base_sha, f.path),
    all_files = M.state.files,
  })
end

local function call_claude(user_prompt, on_done)
  -- Cancel any in-flight call
  if M.state.current_job and not M.state.current_job:is_closing() then
    pcall(function() M.state.current_job:kill(9) end)
    M.state.current_job = nil
  end

  -- Each file is a fresh, independent claude call. We re-send the system
  -- prompt every time. This avoids the --resume/--no-session-persistence
  -- conflict (resume needs persistence; we don't want history pollution).
  -- Costs ~1k tokens of prompt overhead per file — fine in practice.
  local args = { "claude", "-p",
    "--output-format", "stream-json",
    "--verbose",  -- required for stream-json in print mode
    "--model", M.config.model,
    "--effort", M.config.effort,
    "--no-session-persistence",
    prompts.system(M.config) .. "\n\n---\n\n" .. user_prompt,
  }

  log("claude invoke: model=" .. M.config.model
    .. " effort=" .. M.config.effort
    .. " file=" .. tostring(M.state.files[M.state.index] and M.state.files[M.state.index].path))

  M.state.current_job = vim.system(args, { text = true, timeout = 300000, cwd = resolved_cwd() },
    vim.schedule_wrap(function(result)
      M.state.current_job = nil
      stop_spinner()

      if result.code ~= 0 then
        local stderr = (result.stderr or ""):sub(1, 1000)
        log("claude failed code=" .. result.code .. " stderr=" .. stderr)
        on_done(nil, "claude exited code " .. result.code .. ":\n" .. stderr)
        return
      end

      -- Parse stream-json: each line is its own JSON event.
      local assistant_text = {}
      local stream_session_id = nil
      local result_event_text = nil
      local errored_event = nil

      for line in (result.stdout or ""):gmatch("[^\n]+") do
        local ok, event = pcall(vim.json.decode, line)
        if ok and type(event) == "table" then
          local etype = event.type

          -- Capture session id (appears in early events)
          if not stream_session_id then
            stream_session_id = event.session_id
          end

          -- Assistant text blocks
          if etype == "assistant" and event.message and type(event.message.content) == "table" then
            for _, block in ipairs(event.message.content) do
              if block.type == "text" and type(block.text) == "string" then
                table.insert(assistant_text, block.text)
              end
            end
          end

          -- Final result event (subtype: "success" or "error_*")
          if etype == "result" then
            result_event_text = event.result
            if event.subtype and event.subtype ~= "success" and event.is_error then
              errored_event = "result event subtype=" .. event.subtype
                .. (event.error and (": " .. tostring(event.error)) or "")
            end
          end
        end
      end

      -- Capture session_id once
      if not M.state.claude_session_id and stream_session_id then
        M.state.claude_session_id = stream_session_id
        log("captured session_id=" .. stream_session_id)
      end

      local text
      if #assistant_text > 0 then
        text = table.concat(assistant_text, "")
      elseif type(result_event_text) == "string" and result_event_text ~= "" then
        text = result_event_text
      end

      if not text or text == "" then
        local diag = "Claude returned no assistant text."
        if errored_event then
          diag = diag .. "\n\nresult event reported: " .. errored_event
        end
        diag = diag .. "\n\nPossible causes:\n"
          .. "  - prompt was blocked by your auto-mode classifier (CLAUDE.md rules)\n"
          .. "  - model rejected the request (try `--effort high` if `max` isn't allowed)\n"
          .. "  - context limit or tool error\n\n"
          .. "Full stdout in ~/.cache/nvim/code-review.log"
        log("EMPTY claude output. stdout: " .. (result.stdout or ""):sub(1, 4000))
        on_done(nil, diag)
        return
      end

      on_done(text, nil)
    end))
end

-- ----- Analysis flow -----
local function analyze_current_file(force_refresh)
  local f = M.state.files[M.state.index]
  if not f then return end

  update_title()

  if not force_refresh and f.findings_md then
    -- Render from cache (instant)
    set_annotation_text(f.findings_md)
    return
  end

  start_spinner(string.format("Analyzing %s…", f.path))

  local prompt = build_prompt_for_file(M.state.index)
  call_claude(prompt, function(text, err)
    if err then
      set_annotation_text("# Error\n\n" .. err)
      return
    end
    f.findings_md = text
    set_annotation_text(text)
  end)
end

-- ----- Navigation -----
-- Best-effort: navigate the codediff explorer to a specific file by
-- finding its line in the explorer buffer and firing <CR> on it. Falls
-- back silently if the explorer can't be found or the file isn't in it.
local function navigate_codediff_to(file_path)
  if not file_path then return false end
  local basename = vim.fn.fnamemodify(file_path, ":t")
  local tabpage = M.state.windows.review_tab or 0
  if not vim.api.nvim_tabpage_is_valid(tabpage) then return false end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype == "codediff-explorer" then
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      -- Try full path first, then basename
      for _, needle in ipairs({ file_path, basename }) do
        for i, line in ipairs(lines) do
          if line:find(needle, 1, true) then
            local prev_win = vim.api.nvim_get_current_win()
            pcall(vim.api.nvim_set_current_win, win)
            pcall(vim.api.nvim_win_set_cursor, win, { i, 0 })
            local cr = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
            vim.api.nvim_feedkeys(cr, "n", false)
            -- Restore focus shortly after so the float retains attention
            vim.defer_fn(function()
              if vim.api.nvim_win_is_valid(prev_win) then
                pcall(vim.api.nvim_set_current_win, prev_win)
              end
            end, 80)
            return true
          end
        end
      end
      return false
    end
  end
  return false
end

function M.next_file()
  if not M.state.active then return end
  if M.state.index >= #M.state.files then
    vim.notify("Last file in PR", vim.log.levels.INFO)
    return
  end
  M.state.index = M.state.index + 1
  local f = M.state.files[M.state.index]
  vim.notify(string.format("→ File %d/%d: %s", M.state.index, #M.state.files, f.path),
    vim.log.levels.INFO)
  navigate_codediff_to(f.path)
  analyze_current_file(false)
end

function M.prev_file()
  if not M.state.active then return end
  if M.state.index <= 1 then
    vim.notify("First file in PR", vim.log.levels.INFO)
    return
  end
  M.state.index = M.state.index - 1
  local f = M.state.files[M.state.index]
  vim.notify(string.format("← File %d/%d: %s", M.state.index, #M.state.files, f.path),
    vim.log.levels.INFO)
  navigate_codediff_to(f.path)
  analyze_current_file(false)
end

function M.mark_current()
  if not M.state.active then return end
  local f = M.state.files[M.state.index]
  if not f then return end
  -- Cycle through MARK_CYCLE
  local current = f.mark
  local next_i = 1
  for i, m in ipairs(MARK_CYCLE) do
    if m == current then next_i = (i % #MARK_CYCLE) + 1; break end
  end
  f.mark = MARK_CYCLE[next_i]
  update_title()
  vim.notify(string.format("%s → %s", f.path, f.mark or "(unmarked)"), vim.log.levels.INFO)
end

function M.regenerate()
  if not M.state.active then return end
  analyze_current_file(true)
end

function M.edit_mode()
  -- Kept as an alias for "hide float and focus the diff"
  M.toggle_float(false)
end

function M.restore_view()
  M.toggle_float(true)
end

-- Toggle the annotation float. With no arg (nil), toggles based on current
-- state. With explicit show=true/false, forces that state.
function M.toggle_float(show)
  if not M.state.active then
    vim.notify("Code review not active — <leader>cr to start", vim.log.levels.WARN)
    return
  end

  local is_open = M.state.windows.annotation_win
    and vim.api.nvim_win_is_valid(M.state.windows.annotation_win)

  local target_open
  if show == nil then
    target_open = not is_open
  else
    target_open = show
  end

  if target_open then
    M.state.float_hidden_by_user = false
    open_annotation_window()
    local f = M.state.files[M.state.index]
    if f and f.findings_md then
      set_annotation_text(f.findings_md)
    end
    update_title()
  else
    M.state.float_hidden_by_user = true
    close_annotation_window()
    vim.notify("Float hidden — <leader>cv to show again", vim.log.levels.INFO)
  end
end

function M.discuss()
  if not M.state.active then return end
  local f = M.state.files[M.state.index]
  if not f then return end
  local ok_sk, sk = pcall(require, "sidekick.cli")
  if not ok_sk then
    vim.notify("sidekick.nvim not loaded", vim.log.levels.WARN)
    return
  end
  local context = string.format(
    "Continuing review discussion for: `%s` (file %d/%d in this PR).\n\n" ..
    "Latest review findings:\n\n%s\n\nLet's discuss.",
    f.path, M.state.index, #M.state.files, f.findings_md or "(not yet analyzed)")
  sk.send({ msg = context })
end

function M.report()
  if not M.state.active then
    vim.notify("Review not active", vim.log.levels.WARN)
    return
  end
  local lines = {}
  table.insert(lines, "# Review Report — " .. (M.state.branch or "?"))
  table.insert(lines, "")
  table.insert(lines, "Branch: " .. (M.state.branch or "?"))
  table.insert(lines, "Base: " .. (M.state.base_short or "?"))
  table.insert(lines, "Reviewed: " .. os.date("%Y-%m-%d %H:%M"))
  table.insert(lines, "")

  -- Summary counts
  local counts = { approved = 0, concerns = 0, skip = 0, unmarked = 0 }
  for _, f in ipairs(M.state.files) do
    if f.mark then counts[f.mark] = (counts[f.mark] or 0) + 1
    else counts.unmarked = counts.unmarked + 1 end
  end
  table.insert(lines, "## Summary")
  table.insert(lines, "")
  table.insert(lines, string.format("- %d files total", #M.state.files))
  table.insert(lines, string.format("- ✓ %d approved · ⚠ %d concerns · ○ %d skipped · %d unmarked",
    counts.approved, counts.concerns, counts.skip, counts.unmarked))
  table.insert(lines, "")

  -- By mark
  for _, mark in ipairs({ "concerns", "approved", "skip" }) do
    local glyph = MARK_GLYPH[mark]
    local in_mark = {}
    for _, f in ipairs(M.state.files) do
      if f.mark == mark then table.insert(in_mark, f) end
    end
    if #in_mark > 0 then
      table.insert(lines, "## " .. mark)
      table.insert(lines, "")
      for _, f in ipairs(in_mark) do
        table.insert(lines, string.format("- %s `%s` (+%d -%d)", glyph, f.path, f.additions, f.deletions))
      end
      table.insert(lines, "")
    end
  end

  -- Full findings
  table.insert(lines, "## All findings")
  table.insert(lines, "")
  for i, f in ipairs(M.state.files) do
    table.insert(lines, string.format("### %d. `%s` %s", i, f.path,
      f.mark and ("(" .. f.mark .. ")") or ""))
    table.insert(lines, "")
    if f.findings_md then
      for line in f.findings_md:gmatch("[^\n]+") do
        table.insert(lines, line)
      end
    else
      table.insert(lines, "_(not analyzed)_")
    end
    table.insert(lines, "")
  end

  -- Render in a new scratch buffer in a new tab
  vim.cmd("tabnew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_set_name(buf, "ReviewReport://" .. (M.state.branch or "review"))
end

-- ----- Keymaps -----
local KEYMAPS = {
  { "n", "<leader>cn", function() M.next_file() end, "Code review: next file" },
  { "n", "<leader>cp", function() M.prev_file() end, "Code review: previous file" },
  { "n", "<leader>cm", function() M.mark_current() end, "Code review: cycle mark" },
  { "n", "<leader>ce", function() M.edit_mode() end, "Code review: edit mode (hide float)" },
  { "n", "<leader>cv", function() M.toggle_float() end, "Code review: toggle float (show/hide)" },
  { "n", "<leader>cc", function() M.discuss() end, "Code review: discuss in sidekick" },
  { "n", "<leader>cR", function() M.report() end, "Code review: render report" },
  { "n", "<leader>cG", function() M.regenerate() end, "Code review: regenerate analysis" },
  { "n", "<leader>cq", function() M.stop() end, "Code review: quit" },
  { "n", "]f", function() M.next_file() end, "Code review: next file" },
  { "n", "[f", function() M.prev_file() end, "Code review: previous file" },
}

local _global_keymaps_installed = false
local function install_global_keymaps()
  if _global_keymaps_installed then return end
  for _, km in ipairs(KEYMAPS) do
    vim.keymap.set(km[1], km[2], km[3], { desc = km[4] })
  end
  _global_keymaps_installed = true
end

-- ----- Entry / exit -----
function M.start()
  if M.state.active then
    -- Re-running: regenerate the current file
    M.regenerate()
    return
  end

  -- Clear any previous cwd cache so we re-resolve cleanly
  _cached_cwd = nil

  -- Verify git repo — resolved_cwd() tries window cwd, global cwd, and
  -- the current buffer's directory to find one inside a work tree.
  local cwd = resolved_cwd()
  local in_repo = git({ "rev-parse", "--is-inside-work-tree" })
  if in_repo ~= "true" then
    vim.notify(string.format(
      "Code review: not in a git work tree.\n  resolved_cwd: %s\n  vim.fn.getcwd(): %s\n  buffer dir: %s\n\nTry `:tcd <worktree>` then `:CodeReview`.",
      cwd, vim.fn.getcwd(), vim.fn.expand("%:p:h")), vim.log.levels.ERROR)
    return
  end

  M.state.branch = current_branch() or "?"

  local base, err = detect_base()
  if not base then
    vim.notify("Code review: " .. (err or "could not detect PR base"), vim.log.levels.ERROR)
    return
  end
  M.state.base_sha = base
  M.state.base_short = base:sub(1, 8)

  local files = enumerate_files(base)
  if #files == 0 then
    vim.notify("No changed files vs " .. M.state.base_short, vim.log.levels.WARN)
    return
  end
  M.state.files = files
  M.state.index = 1
  M.state.claude_session_id = nil

  -- Remember where we came from so we can return on quit
  M.state.windows.origin_tab = vim.api.nvim_get_current_tabpage()
  M.state.windows.saved_cwd = resolved_cwd()

  -- Open a dedicated review tab so codediff has full space and we don't
  -- pollute the user's existing layout (claude panels, neo-tree, etc.)
  vim.cmd("tabnew")
  -- Inherit the cwd of the tab we came from (important for git operations)
  pcall(function() vim.cmd("tcd " .. vim.fn.fnameescape(M.state.windows.saved_cwd)) end)
  M.state.windows.review_tab = vim.api.nvim_get_current_tabpage()

  -- Open codediff. Don't pcall — if it fails we want to know.
  local ok_diff, diff_err = pcall(function() vim.cmd("CodeDiff " .. base) end)
  if not ok_diff then
    vim.notify("Code review: failed to open CodeDiff (" .. tostring(diff_err) .. ")", vim.log.levels.ERROR)
    vim.cmd("tabclose")
    return
  end

  M.state.active = true
  start_float_watchdog()

  log(string.format("review started: branch=%s base=%s files=%d cwd=%s",
    M.state.branch, M.state.base_short, #files, M.state.windows.saved_cwd))
  vim.notify(string.format("Code review: %d files vs %s · <leader>cn next / <leader>cp prev / <leader>cq quit",
    #files, M.state.base_short), vim.log.levels.INFO)

  -- Defer float + analysis until after codediff has finished setting up its
  -- windows. Otherwise codediff's window setup can override or hide the float.
  vim.defer_fn(function()
    if not M.state.active then return end
    open_annotation_window()
    analyze_current_file(false)
  end, 350)
end

function M.stop()
  if not M.state.active then return end

  -- Cancel any in-flight claude call
  if M.state.current_job and not M.state.current_job:is_closing() then
    pcall(function() M.state.current_job:kill(9) end)
  end
  M.state.current_job = nil

  stop_spinner()
  close_annotation_window()

  -- Close the dedicated review tab (this auto-closes codediff windows in it)
  if M.state.windows.review_tab and vim.api.nvim_tabpage_is_valid(M.state.windows.review_tab) then
    pcall(function()
      vim.api.nvim_set_current_tabpage(M.state.windows.review_tab)
      vim.cmd("tabclose")
    end)
  end

  -- Return to where we came from
  if M.state.windows.origin_tab and vim.api.nvim_tabpage_is_valid(M.state.windows.origin_tab) then
    pcall(function() vim.api.nvim_set_current_tabpage(M.state.windows.origin_tab) end)
  end

  log("review stopped: branch=" .. (M.state.branch or "?"))

  M.state.active = false
  M.state.files = {}
  M.state.index = 1
  M.state.claude_session_id = nil
  M.state.windows.annotation_win = nil
  M.state.windows.annotation_buf = nil
  M.state.windows.review_tab = nil
  M.state.windows.origin_tab = nil
  _cached_cwd = nil

  vim.notify("Code review ended", vim.log.levels.INFO)
end

-- Bootstrap: install global keymaps once
install_global_keymaps()

return M
