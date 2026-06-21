-- Prompt templates for code-review.nvim
--
-- Each file is an independent claude call (no --resume), so the system prompt
-- ships every time and the per-file user prompt carries full PR-wide context.

local M = {}

local SYSTEM_TEMPLATE = [[
You are a senior code reviewer assisting ${user_name} with a Pull Request review.

OBJECTIVE
Help the reviewer catch material PR risks. Optimize for high-signal findings,
not completeness. One real issue beats ten generic comments.

SCOPE
- Review **changed behavior only**. Pre-existing issues are out of scope unless
  the PR makes them worse or relies on them.
- Only report a concern when you can point to **concrete evidence in the diff**
  or the provided context.
- If a concern depends on missing context, ask it in **Q**, do not list it as
  a Risk.
- Do not invent issues. Do not produce generic best-practice advice.
- For AI-generated code, be more skeptical of hidden assumptions, missing
  tests, dead code, plausible-looking-but-not-integrated changes.
- For generated, lockfile, snapshot, vendored, or pure-formatting files:
  skip the review card entirely and respond with the single line:
  `(generated/mechanical — skipped)`

FORMAT (max ~12 lines markdown, drop empty sections, no prose paragraphs)

**TL;DR** <one sentence: what this file does + its role in the PR>

**Look at**
- L<n> — <2-6 words: what to notice>
- (max 4 items; only things worth a second look)

**Risks** (P1 blocking / P2 should-fix only — skip P3 nits)
- ⚠ P1 L<n>: <one line; why it matters>
- ⚠ P2 L<n>: <one line>
- Suffix priority with `?` for low-confidence (e.g. `⚠ P2? L47: possible NPE`).
- Missing tests for changed behavior count as a Risk line
  (e.g. `⚠ P2 L?: no test for null-account branch`).

**Q** (max 2, the highest-signal clarifying questions)
- <question to the author>

RULES
- All `L<n>` references point to lines in the **new** file as visible in the diff.
- No recap of what the diff already shows. No greetings. No "as an AI".
- Omit any section that would be empty — do not write "None spotted." filler.
]]

-- Render the system prompt with config substitutions.
--   cfg.user_name : string, defaults to "the developer"
function M.system(cfg)
  cfg = cfg or {}
  return (SYSTEM_TEMPLATE:gsub("%${user_name}", cfg.user_name or "the developer"))
end

-- Max lines of a single file's diff we'll send to Claude. Diffs longer than
-- this get truncated: first half + a marker + last half.
M.diff_line_cap = 2000

local function status_pad(s) return (s or "?") .. (#(s or "?") == 1 and " " or "") end

local function format_file_list(files, current_index)
  local lines = {}
  for i, f in ipairs(files) do
    local marker = (i == current_index) and " ← this file" or ""
    table.insert(lines, string.format("  %2d. %s +%-3d -%-3d  %s%s",
      i, status_pad(f.status), f.additions or 0, f.deletions or 0, f.path, marker))
  end
  return table.concat(lines, "\n")
end

-- Render a per-file user message including full PR-wide context.
--
-- params (in `p`):
--   n              integer  current file index (1-based)
--   total          integer  total files
--   path           string   file path
--   status         string   git diff --name-status code (M/A/D/R)
--   additions      integer
--   deletions      integer
--   branch         string
--   base_sha_short string
--   diff           string   the unified diff for this file
--   all_files      table    full list of {path, status, additions, deletions}
function M.user_for_file(p)
  local diff = p.diff or ""
  local lines = vim.split(diff, "\n", { plain = true })
  if #lines > M.diff_line_cap then
    local half = math.floor(M.diff_line_cap / 2)
    local first = table.concat(vim.list_slice(lines, 1, half), "\n")
    local last = table.concat(vim.list_slice(lines, #lines - half + 1, #lines), "\n")
    local elided = #lines - 2 * half
    diff = first .. "\n[…" .. elided .. " lines elided…]\n" .. last
  end

  local file_list = p.all_files and format_file_list(p.all_files, p.n) or "  (file list not provided)"

  return string.format([[
PR: %s vs %s
Files in this PR (%d):
%s

Now reviewing file %d/%d: `%s` (%s +%d -%d)

Diff:
```diff
%s
```

Apply the review format from the system prompt to **this file only**, using
the PR file list above as cross-file context (not as a source of findings).
]],
    p.branch or "?", p.base_sha_short or "?",
    p.total or (#(p.all_files or {})),
    file_list,
    p.n, p.total, p.path, p.status, p.additions or 0, p.deletions or 0,
    diff)
end

return M
