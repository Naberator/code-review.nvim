-- code-review.nvim — guided file-by-file PR review with Claude
--
-- Loaded automatically at startup (standard nvim plugin/ directory).
-- Registers user commands and a default keymap. The real module is loaded
-- lazily on first invocation via require("code-review").

vim.api.nvim_create_user_command("CodeReview", function()
  require("code-review").start()
end, { desc = "Start guided PR code review" })

vim.api.nvim_create_user_command("CodeReviewStop", function()
  require("code-review").stop()
end, { desc = "Stop the active code review" })

vim.api.nvim_create_user_command("CodeReviewReport", function()
  require("code-review").report()
end, { desc = "Render the review report" })

vim.api.nvim_create_user_command("CodeReviewDebug", function()
  local cwd_window = vim.fn.getcwd()
  local cwd_global = vim.fn.getcwd(-1, -1)
  local buf_dir = vim.fn.expand("%:p:h")
  local function check(dir)
    local r = vim.system({ "git", "rev-parse", "--is-inside-work-tree" },
      { text = true, cwd = dir }):wait()
    return string.format("code=%d stdout=%q", r.code, (r.stdout or ""):gsub("\n", "\\n"))
  end
  vim.notify(string.format(
    "Code review debug:\n  window/tab cwd: %s\n    -> git: %s\n  global cwd: %s\n    -> git: %s\n  buffer dir: %s\n    -> git: %s",
    cwd_window, check(cwd_window),
    cwd_global, check(cwd_global),
    buf_dir, check(buf_dir)
  ), vim.log.levels.INFO)
end, { desc = "Show what code-review sees as cwd" })

vim.keymap.set("n", "<leader>cr", function()
  require("code-review").start()
end, { desc = "Code review: start" })
