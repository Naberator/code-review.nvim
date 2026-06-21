# code-review.nvim

Guided, file-by-file PR review inside Neovim, driven by Claude Code.

Press a key. Claude opens the diff for the first changed file, drops a focused
review (TL;DR / what to look at / risks / questions) into a floating pane next
to it, and lets you advance file-by-file with one keystroke. Mark files as
approved, drop into edit mode, render a full report at the end.

Designed for reviewing AI-generated code where your own intuition is offset
because you didn't write it: a structured second-opinion pass catches more.

## Demo

<!--
  TODO: record a short (8-15s) GIF and drop it here. Suggested flow to capture:
    1. open a repo with changes on a branch
    2. <leader>cr  → codediff opens, float fills with Claude's review of file 1
    3. <leader>cn  → advance; float updates for file 2
    4. <leader>cm  → mark a file approved
    5. <leader>cR  → render the report
  Replace the line below with:  ![demo](docs/demo.gif)
  (GitHub auto-plays GIFs inline. Keep it under ~5 MB.)
-->

_Demo GIF coming soon._

## Requirements

- Neovim 0.10+ (uses `vim.system`)
- [Claude Code CLI](https://docs.claude.com/claude-code) on PATH, authenticated
- A git repo with an `origin` remote and a default branch (uses `git merge-base`)

## Install (lazy.nvim)

```lua
{
  "Naberator/code-review.nvim",
  cmd = { "CodeReview", "CodeReviewStop", "CodeReviewReport" },
  keys = { { "<leader>cr", desc = "Code review: start" } },
  opts = {
    -- Your name, substituted into Claude's system prompt
    user_name = "the developer",
  },
}
```

## Usage

In a git repo with changes on your branch:

```
<leader>cr
```

Claude reviews the first changed file and shows its findings in a float on
the right. Advance with `<leader>cn` (or `]f`), mark with `<leader>cm`,
render a report with `<leader>cR`, quit with `<leader>cq` or `q`.

## Keymaps (while review mode is active)

| Key | Action |
|---|---|
| `<leader>cr` | Start guided review (also re-runs on current file if active) |
| `<leader>cn` / `]f` | Next file |
| `<leader>cp` / `[f` | Previous file |
| `<leader>cm` | Cycle mark: unmarked → approved → concerns → skip |
| `<leader>ce` | Edit mode (hide annotation float) |
| `<leader>cv` | Restore annotation float after edit mode |
| `<leader>cG` | Regenerate Claude's analysis for the current file |
| `<leader>cR` | Render full review report |
| `<leader>cc` | Open sidekick Claude to discuss the current file (optional, requires sidekick.nvim) |
| `<leader>cq` / `q` (in float) | Quit |

## Configuration

All defaults, override via `setup()`:

```lua
require("code-review").setup({
  model = "opus",                   -- claude model
  effort = "max",                   -- claude effort level
  tools = "Read,Grep,Bash(git *)",  -- tools claude can use while reviewing
  user_name = "the developer",      -- name in Claude's system prompt
  log_file = vim.fn.stdpath("cache") .. "/code-review.log",
})
```

## Why not just paste diffs into a chat window?

Two reasons:

1. **Enforced walkthrough.** Every file gets attention, not just the ones you
   notice. The mark-cycle records what you decided.
2. **Compact, structured findings.** The system prompt is tuned for high-signal
   output (P1 / P2 only, max ~12 lines per file). No generic best-practice
   noise. AI-generated code is treated with extra skepticism.

## Companion plugin

If you use this with [sidekick.nvim](https://github.com/folke/sidekick.nvim),
`<leader>cc` opens a separate Claude conversation seeded with the current
file's diff — handy when a review finding needs a back-and-forth discussion.

## License

MIT
