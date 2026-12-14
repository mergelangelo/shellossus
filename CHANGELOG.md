# Changelog

All notable changes to `shellossus` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- `/checkpoint [name]`, `/checkpoint list` and `/restore [name]` manage in-memory checkpoints within the undo journal.
- `/undo N` validates the complete chain of N turns before restoring files, conversation and tasks.
- `/changes`, `/diff [all]` and `/usage` inspect the local journal and reported session tokens.
- An opt-in 30-case benchmark measures file editing accuracy, model steps, tool calls, reported tokens and elapsed time.

### Changed
- Model requests omit duplicate `find_files` listings. Saved sessions and JSONL retain both fields.
- Split transport, session, file, web and CLI logic into focused source modules while retaining one standalone script.
- Smoke tests discover focused suites recursively, isolate each in a fresh process, and report pass/fail counts and timings. Use `-Filter` with a group, file, or relative path.
- Source checkouts generate `shellossus.ps1` locally. The standalone script and its checksum are distributed through GitHub Releases.

### Fixed
- Mixed tool batches reserve extra space for grep results with surrounding lines before sizing file reads.
- Moves check the full ordered set of source and destination instructions before execution.
- Edits ending at a CRLF boundary preserve the line break. New memory files use LF consistently even with multiline CRLF input.
- Single-turn undo also protects a manually restored intermediate version of a file.
- In-process subagents no longer inherit the parent session ID or session file.
- Search results paginate at the context limit and resume from the first omitted match.
- File reads adapt to the available context window, including multiple reads in a single response.
- The terminal context gauge uses the dispatch estimate including tool schemas, model settings and message overhead.
- Long-line pagination preserves supplementary Unicode characters across request boundaries.
- Compaction and subagent reports retain file changes when a provider reuses call IDs across responses.
- New or changed nested AGENTS.md rules are shown before the next file operation on that branch.
- Out-of-range tool arguments and oversized commands or search patterns reject the entire batch before execution.
- Updating MEMORY.md preserves UTF-8 or BOM-marked UTF-16 and the existing newline style.
- Edits and overwrites reject encoded files above 1 MiB before replacing the original.
- Edits spanning the start of a line now consume the entire CRLF pair without leaving a stray carriage return.
- A failed move restores its destination before returning an error. Conflicts stop the turn and keep recovery backups.
- JSON and streaming replies, tool arguments and session replay preserve ISO 8601 text exactly, including its original time zone offset and fractional precision.
- Staged edits and overwrites preserve Unix file permissions, including executable scripts and owner-only files.
- Quoted `@file` attachments now support paths with spaces, including `@"two words.txt"` and `"@two words.txt"`.
- `find_files` now returns a continuation offset at the first omitted match and distinguishes result limits from workspace traversal limits.
- Small context windows use shorter tool descriptions. Chat preflight reserves the configured `-MaxTokens` reply budget and rejects requests that leave no room for input.
- The standalone script now respects `-NoTools`, `-NoSkills`, `-NoPromptTemplates`, `-Diagnostics`, and `-ReasoningEffort` at startup.
- Forked subagents now report only their own replies, steps, and file operations, even after automatic context compaction.
- JSONL mode now emits one `turn_end` for the top-level prompt after commit or attempted rollback. A failed session save or a completed subagent can no longer signal premature success.
- A model response with malformed tool arguments or a schema error is now rejected before any tool in the batch runs, for both JSON and SSE responses.

## [0.10.0] - 2026-11-28

### Added
- PowerShell comment-based help (`Get-Help .\shellossus.ps1 [-Detailed|-Examples]`, `.\shellossus.ps1 -?`) and standalone `-Help` (`-h` / `--help`) launch switch (`text` and `-Mode json`) exiting immediately without reading configuration, workspace, or network state.
- Plain-terminal `-NoColor` launch switch and standard `NO_COLOR` environment variable support (with `-NoColor:$false` override), disabling ANSI color codes, OSC 0 window titles, and OSC 10/11 palette escapes with an ASCII mascot fallback while preserving theme metadata for HTML `/export`.
- Live incremental TUI streaming for `-Stream` in `text` mode (with ANSI sanitization, graceful spinner fallback under exclusive file locks, fail-closed post-stream verification with explicit rollback notices, and untouched `-Mode json` JSONL output).
- Corporate gateway & generation settings: `-AuthHeader` / `SHELLOSSUS_AUTH_HEADER` (e.g. `api-key` without `Bearer ` prefix), `-MaxTokens` / `SHELLOSSUS_MAX_TOKENS`, `-Temperature` / `SHELLOSSUS_TEMPERATURE`, and `SHELLOSSUS_EXTRA_HEADERS` (CRLF-safe JSON static headers with secret redaction and child-shell scrubbing); auth and extra headers propagate across chat turns, `-Doctor`, `/compact`, and `http`/`subagent` workers, while `max_tokens`/`temperature` apply to chat and subagent turns.
- `delete_file` and `move_file` workspace file tools with reparse-point/secret guards, `ReadOnly` blocking, verified backups, and conflict-aware `/undo` support.
- `Retry-After` header support (delta seconds and HTTP-date) with up to 3 transient HTTP retries and exponential backoff + jitter in `Invoke-AgentTurn` and the isolated `http` worker.
- Safe SSRF-validated redirect following (up to 3 hops, relative `Location` resolution, `https -> http` downgrade blocking, and per-hop `Test-SafeWebUrl` + `Assert-SafeWebResolution` checks with `-MaximumRedirection 0`) for `fetch_url`.
- Opt-in live OpenAI-compatible E2E validation script (`tests/live-e2e.ps1`) covering `-Doctor`, Cyrillic UTF-8 chat, tool calling, `-Stream`, compaction, and optional cold-start `ConstrainedLanguage`.
- Automated tag-triggered release workflow (`.github/workflows/release.yml`) publishing `shellossus.ps1` and `SHA256SUMS.txt`, plus enterprise SHA-256 verification and Authenticode signing guidance in `docs/security.md`.

### Changed
- Persistent reusable `-InternalWorker http` worker queue across requests within a session (using a private permission-verified temp queue directory, automatic recycling on credential/header changes, parent-PID watchdog, idle exit, immediate kill on timeout or 8 MiB cap, and automatic one-shot fallback) to eliminate per-step PowerShell cold starts and repeated AMSI/EDR rescans.
- SSE streaming (`-Stream`) now sends `stream_options.include_usage = true` across chat turns and compaction for accurate `/status` and context-budget token accounting, automatically disabling and retrying once on HTTP `400`/`422` gateways that reject `stream_options`.
- Incremental O(delta) live SSE file polling (`FileStream` with `FileShare.ReadWrite` in `FullLanguage` and offset slicing in `ConstrainedLanguage`) instead of quadratic full-file re-reads.
- Operator-initiated `/memory add|set|clear` REPL commands are now allowed in `ReadOnly` mode while model-initiated `memory` tool mutations remain blocked.

### Fixed
- `-NoPromptTemplates` no longer blocks `/skill:<name>` or `/agent:<role>` commands, and `/skill:<name>` now explicitly honors `-NoSkills`.
- Documented `security` (`audit`) and `implementer` (`craft`) subagent role aliases now resolve consistently across `/agent:<role>` and `run_agent`.
- World-readable `.env` files containing secret `SHELLOSSUS_EXTRA_HEADERS` now trigger `key_storage` privacy warnings at startup and in `-Doctor`, `Invoke-AgentWebDownload` scrubs `SHELLOSSUS_EXTRA_HEADERS` from web workers, and `tests/live-e2e.ps1` isolates, propagates, and redacts gateway/generation settings.
- Interactive REPL and `-Setup` now emit OSC 111/110 terminal palette resets on exit whenever OSC 10/11 theme colors were applied.
- `fetch_url` now rejects binary payloads containing NUL bytes (`\x00`) in both standard and `raw=true` modes.
- `Invoke-AgentStagedWrite` now cleans up newly created empty directories and avoids recording phantom undo entries if new-file creation fails before commit.
- Live `-Stream` TUI output now flushes compact `[reasoning]` ahead of streamed assistant content (without duplicates) and renders Markdown incrementally (headings, inline styles, lists, quotes, fenced code blocks, and aligned tables).
- `-Doctor` and REPL `/doctor` now report configured `auth_header`, `max_tokens`, `temperature`, and `extra_headers` (header names only, never values) as passing checks instead of only surfacing validation failures.
- Default `-ConfigPath` in `build.ps1` now uses native `Join-Path` on Linux/macOS and Windows, elapsed seconds formatting in shell/spinner output is locale-independent (dot decimal on comma-decimal locales such as `ru_RU`), and CLI `-Help`, `.env.example`, `docs/cli.md`, and `docs/security.md` are synchronized with implementation.

## [0.9.0] - 2026-11-19

### Added
- Standalone `-Version` launch switch (`text` and `-Mode json`), `version` metadata in `-Doctor` reports, and version display in the interactive TUI startup banner.
- `SHELLOSSUS_SEARCH_URL` configuration file (`.env`) support, `{query}` URL placeholder expansion, and JSON search response auto-detection (`results`, `web.results`, `items`, `data`, and top-level arrays) in `web_search`.
- Stale session `.lock` recovery: `.lock` files record writer PID, process start ticks, host, and UTC timestamp; stale locks from terminated processes, reused PIDs, or aged unreadable/foreign locks are safely reclaimed via atomic rename without touching active locks, directories, or reparse points.
- Optional SSE response assembly (`-Stream` / `SHELLOSSUS_STREAM`) with fail-closed `[DONE]` and `finish_reason` verification across turns, compaction, and subagents.
- Configurable model request timeout (`-RequestTimeoutSec` / `SHELLOSSUS_REQUEST_TIMEOUT_SEC`).
- Turn-scoped workspace walk cache and literal prefiltering in `grep_files`.

### Changed
- Updated `write_file` and `edit_file` tool schema path descriptions to accurately reflect automatic parent directory creation for `write_file` and existing-file requirement for `edit_file`.
- Hardened internal workers (`http`, `web`, `subagent`) to invoke `shellossus.ps1` via `-File -InternalWorker` instead of `-EncodedCommand`, with cold-start `ConstrainedLanguage` verification in CI across Windows PowerShell 5.1 and PowerShell 7 (Windows, Linux, macOS).
