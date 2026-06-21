# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] — 2026-06-03

Initial public release.

### Added
- Guided, file-by-file PR review driven by the local `claude` CLI.
- Per-file findings in a floating annotation pane (TL;DR / look-at / risks / questions).
- File navigation (`<leader>cn` / `<leader>cp`, `]f` / `[f`) with cached analysis.
- Mark cycle per file: unmarked → approved → concerns → skip (`<leader>cm`).
- Edit mode toggle (`<leader>ce` / `<leader>cv`), regenerate (`<leader>cG`),
  full report render (`<leader>cR`), quit (`<leader>cq`).
- `setup()` with configurable `model`, `effort`, `tools`, `user_name`, `log_file`.
- Base-branch detection via `git merge-base` against origin's default branch.
