# Security Policy

## Reporting a vulnerability

Please report security issues privately through GitHub's built-in
**[Private vulnerability reporting](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)**:

1. Go to the repository's **Security** tab.
2. Click **Report a vulnerability**.
3. Describe the issue and, if possible, steps to reproduce.

Please do **not** open a public issue for security problems.

You can expect an initial response within a few days. Fixes for confirmed
issues are released as soon as practical, and reporters are credited in the
release notes unless they ask otherwise.

## Scope

This plugin runs entirely on your machine and shells out to the local
`claude` CLI using your own account. It makes no network calls of its own and
stores no credentials. Relevant trust boundaries:

- It runs `git` and `claude` as subprocesses (list-form arguments, no shell).
- It reads file diffs from the current repository and sends them to your
  local `claude` CLI for review.
- It writes a log to `$XDG_CACHE_HOME/nvim/code-review.log`.

If you find a way to make it execute unintended commands, leak data outside
the intended `claude` call, or write outside its log path, that's in scope.
