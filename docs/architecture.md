# Architecture & Build Pipeline

`shellossus` uses a **dual-distribution architecture**: contributors work in 71 small, focused PowerShell modules under [`src/`](../src/), while [`build.ps1`](../build.ps1) compiles them into the standalone, pure 7-bit ASCII `shellossus.ps1` artifact in the repository root. The artifact is ignored by Git. CI builds it from source on each host. The release job builds the tagged source again and publishes the verified script with its SHA-256 checksum.

This design gives maintainers clean separation of concerns and fast unit testing without sacrificing single-file deployment on locked-down Windows desktops, Citrix/VDI sessions, and jump hosts.

---

## Module Map (`src/` -> `shellossus.ps1`)

`build.ps1` concatenates the 71 modules below in exact dependency order and fails if any `.ps1` file under `src/` is unlisted or contains non-ASCII characters:

### 1. Core Foundation & Theme
- [`src/Config.ps1`](../src/Config.ps1) — Configuration, API credentials, private storage and endpoint validation.
- [`src/Paths.ps1`](../src/Paths.ps1) — Error formatting, secret-file guards, workspace resolution, reparse checks and UTF-8 staging.
- **[`src/Theme.ps1`](../src/Theme.ps1):** 9 built-in 24-bit TrueColor palettes (`gruvbox-material` default, `catppuccin-mocha`, `tokyo-night`, `dracula`, `nord`, `one-dark`, `rose-pine`, `kanagawa`, `catppuccin-latte`), palette switching (`Set-AgentTheme`), and terminal box-drawing glyphs.

### 2. Terminal UI (`src/ui/`)
- **[`src/ui/Ansi.ps1`](../src/ui/Ansi.ps1):** ANSI escape stripping/wrapping, locale-independent timing (`Format-AgentSeconds`), terminal width detection (`Get-TerminalWidth`), framed card boxes (`Format-TuiCardBox`), context token gauge, permission badges, and REPL prompt frame (`Write-TuiPromptFrame`).
- **[`src/ui/Cards.ps1`](../src/ui/Cards.ps1):** Tool execution cards, `todo` task boards, `ask_user` plan review cards, memory cards, and unified diff formatting (`Format-UnifiedDiff`).
- **[`src/ui/Input.ps1`](../src/ui/Input.ps1):** Multi-line fenced/paste input (`Read-TuiMultilineInput`), interactive numbered/fuzzy selector (`Invoke-TuiSelector`), and confirmation prompts (`Read-TuiConfirmation`).
- **[`src/ui/Markdown.ps1`](../src/ui/Markdown.ps1):** Markdown headings, lists, code blocks, inline styles, visible-width-aligned tables (`Get-VisibleLength`, `Format-MarkdownTable`), incremental line-buffered Markdown streaming (`New-AgentMarkdownStreamState`, `Write-AgentMarkdownStreamLine`, `Flush-AgentMarkdownStream`), `reasoning_content` blocks (`Write-AgentReasoning`), and the half-block pixel mascot (`Write-TuiMascotCard`).

### 3. Tool Runtime & Built-in Tools (`src/tools/`)
- [`src/tools/Common.ps1`](../src/tools/Common.ps1) — Runtime defaults and JSON parsing with lossless timestamp strings.
- [`src/tools/ApiSettings.ps1`](../src/tools/ApiSettings.ps1) — Request limits, streaming, model settings, API headers and redaction.
- [`src/tools/ExecutionContext.ps1`](../src/tools/ExecutionContext.ps1) — Turn write tracking and subagent execution state. An in-process child gets an ephemeral session with a distinct ID, blank session file and independent task board. The parent session is restored on exit, including exceptions.
- [`src/tools/ToolRegistry.ps1`](../src/tools/ToolRegistry.ps1) — Tool aliases and enabled-tool filters.
- [`src/tools/FileDigest.ps1`](../src/tools/FileDigest.ps1) — UTF-8 byte counts and file digests, including the CLM fallback.
- [`src/tools/Truncation.ps1`](../src/tools/Truncation.ps1) — Output size labels, line clipping and head/tail truncation.
- [`src/tools/WorkerRuntime.ps1`](../src/tools/WorkerRuntime.ps1) — Host discovery, worker arguments and scoped process environments.
- **[`src/tools/Schemas.ps1`](../src/tools/Schemas.ps1):** Single source of truth for OpenAI function schemas and parameter rules (`Get-AgentToolSpecifications`, `Get-AgentTools`, `Get-AgentCapabilities`).
- **[`src/tools/Normalizers.ps1`](../src/tools/Normalizers.ps1):** Tolerant parameter alias/camelCase normalizers prior to validation (`Format-AgentToolArguments`).
- **[`src/tools/Validation.ps1`](../src/tools/Validation.ps1):** Checks the entire live tool batch before accepting an assistant message. `ConvertFrom-AgentToolArguments` parses, normalizes, and validates each call. Session replay checks the stored call structure without applying current argument schemas.
- **[`src/tools/Ignore.ps1`](../src/tools/Ignore.ps1):** Hierarchical `.gitignore` / `.ignore` / `.fdignore` compiler, turn-scoped directory walk cache, and workspace traversal (`Invoke-WorkspaceWalk`).
- [`src/tools/EditMatcher.ps1`](../src/tools/EditMatcher.ps1) — Exact, newline-aware and unambiguous fuzzy edit matching.
- [`src/tools/FileEncoding.ps1`](../src/tools/FileEncoding.ps1) — Newline conversion, encoding detection and byte-verified editable snapshots.
- [`src/tools/StagedWrite.ps1`](../src/tools/StagedWrite.ps1) — Confirmation, staged replacement, journal entries and cleanup.
- [`src/tools/Files.ps1`](../src/tools/Files.ps1) — File creation, overwrite and non-overlapping batch edits.
- [`src/tools/FileOperations.ps1`](../src/tools/FileOperations.ps1) — Confirmation, identity checks, delete and recoverable move.
- [`src/tools/Search.ps1`](../src/tools/Search.ps1) — Directory listings, candidate globs and paginated find_files.
- [`src/tools/GrepFiles.ps1`](../src/tools/GrepFiles.ps1) — Candidate checks, literal prefiltering and paginated content search.
- [`src/tools/ReadFile.ps1`](../src/tools/ReadFile.ps1) — Line and character pagination for read_file.
- **[`src/tools/Shell.ps1`](../src/tools/Shell.ps1):** Sanitized child PowerShell execution, disk-backed stdout/stderr logs, and PID/start-time descendant tree termination (`Invoke-ShellCommand`, `Invoke-AgentCommand`).
- **[`src/tools/Undo.ps1`](../src/tools/Undo.ps1):** Verified backup creation, reverse-chain preflight validation, manual-edit conflict detection, turn transaction rollback, and recovery manifests (`Invoke-AgentUndo`, `Undo-AgentTurnTransaction`).
- [`src/tools/WebRedirects.ps1`](../src/tools/WebRedirects.ps1) — HTTP redirect extraction and target resolution.
- [`src/tools/WebValidation.ps1`](../src/tools/WebValidation.ps1) — Address classification, URL checks and DNS preflight.
- [`src/tools/Web.ps1`](../src/tools/Web.ps1) — Web approvals, error formatting and HTML extraction.
- [`src/tools/WebWorker.ps1`](../src/tools/WebWorker.ps1) — Isolated web worker and bounded downloads.
- [`src/tools/FetchUrl.ps1`](../src/tools/FetchUrl.ps1) — Page retrieval and text conversion for fetch_url.
- **[`src/tools/WebSearch.ps1`](../src/tools/WebSearch.ps1):** Pure-PowerShell UTF-8 percent-encoding/decoding, `SHELLOSSUS_SEARCH_URL` validation, and JSON/HTML search result extraction (`Invoke-AgentWebSearch`).
- **[`src/tools/Todo.ps1`](../src/tools/Todo.ps1):** Session task board tool (`Invoke-AgentTodo`).
- **[`src/tools/AskUser.ps1`](../src/tools/AskUser.ps1):** Interactive user question and strict plan-approval tool (`Invoke-AgentAskUser`).
- **[`src/tools/Memory.ps1`](../src/tools/Memory.ps1):** Workspace and global `MEMORY.md` tool with staged writes, backups, and live system-prompt sync (`Invoke-AgentMemory`).
- **[`src/tools/AgentWorkers.ps1`](../src/tools/AgentWorkers.ps1):** Internal `subagent` worker entrypoint (`Invoke-InternalSubagentWorker`), aggregate status resolution, and parallel `ReadOnly` worker process pool.
- **[`src/tools/Agents.ps1`](../src/tools/Agents.ps1):** Scoped in-process subagent execution, forked history boundary slicing, and `run_agent` orchestration (`single`, `parallel[]`, `pipeline[]`).
- **[`src/tools/Dispatch.ps1`](../src/tools/Dispatch.ps1):** Master tool call router (`Invoke-AgentTool`).

### 4. Context, Session Tree & Compaction (`src/context/`)
- **[`src/context/Prompt.ps1`](../src/context/Prompt.ps1):** Layered system prompt builder (`Build-SystemPrompt`), path-scoped nested `AGENTS.md` loader (`Get-ScopedAgentInstructions`), and live capability/memory synchronization (`Sync-AgentCapabilities`, `Sync-AgentMemoryContext`).
- **[`src/context/Catalog.ps1`](../src/context/Catalog.ps1):** Discovery and slash-command expansion for `SKILL.md` skills and built-in/custom subagent roles (`Get-SkillsCatalog`, `Get-AgentRolesCatalog`).
- **[`src/context/Templates.ps1`](../src/context/Templates.ps1):** Single-pass argument expansion for `.shellossus/prompts/*.md` (`Expand-TemplateArgs`) and explicit user `@file` attachment injection (`Expand-UserPrompt`).
- **[`src/context/SessionTree.ps1`](../src/context/SessionTree.ps1):** Parent-linked conversation DAG (`id`, `parent_id`), valid tool-boundary checks (`Test-ValidConversationBoundary`), and branch context reconstruction (`Switch-SessionBranch`, `Build-BranchContextMessages`).
- [`src/context/SessionLock.ps1`](../src/context/SessionLock.ps1) — Revision checks, stale locks and exclusive writer ownership.
- [`src/context/SessionStorage.ps1`](../src/context/SessionStorage.ps1) — Atomic session persistence, metadata and JSONL parsing.
- [`src/context/Session.ps1`](../src/context/Session.ps1) — Workspace session selection, resume and fork.
- [`src/context/SessionExport.ps1`](../src/context/SessionExport.ps1) — Standalone themed HTML export.
- [`src/context/ContextBudget.ps1`](../src/context/ContextBudget.ps1) — Window settings and history token estimates.
- [`src/context/CompactionHistory.ps1`](../src/context/CompactionHistory.ps1) — Valid compaction boundaries and cumulative file operations.
- [`src/context/Compaction.ps1`](../src/context/Compaction.ps1) — Transcript batching, summary requests and creation of compaction entries.

### 5. Diagnostics & CLI Runtime (`src/Doctor.ps1`, `src/cli/`, `src/Cli.ps1`)
- **[`src/Doctor.ps1`](../src/Doctor.ps1):** Non-mutating runtime, configuration, workspace, session-storage, and `GET /models` health diagnostics (`Get-AgentDoctorReport`, `Write-AgentDoctorReport`).
- **[`src/cli/Install.ps1`](../src/cli/Install.ps1):** `$PROFILE` launcher installer (`Invoke-AgentProfileInstall`) with `Get-Command -All` shortcut conflict checks.
- [`src/cli/HttpRetry.ps1`](../src/cli/HttpRetry.ps1) — Transport defaults and Retry-After parsing.
- [`src/cli/JsonEvents.ps1`](../src/cli/JsonEvents.ps1) — API message projection, ASCII escaping and JSONL events.
- [`src/cli/SseParser.ps1`](../src/cli/SseParser.ps1) — Bounded JSON and SSE response parsing and final stream validation.
- [`src/cli/LiveStream.ps1`](../src/cli/LiveStream.ps1) — Incremental SSE reads, terminal rendering and spinner wait loop.
- [`src/cli/HttpWorker.ps1`](../src/cli/HttpWorker.ps1) — Private queue lifecycle and internal HTTP worker modes.
- [`src/cli/Http.ps1`](../src/cli/Http.ps1) — Persistent and one-shot request dispatch and timeout handling.
- [`src/cli/ToolLoop.ps1`](../src/cli/ToolLoop.ps1) — Canonical tool-call signatures for the repetition guard.
- [`src/cli/TurnTransaction.ps1`](../src/cli/TurnTransaction.ps1) — Snapshots, undo frames, transaction lifecycle and recovery.
- [`src/cli/RequestBudget.ps1`](../src/cli/RequestBudget.ps1) — Request serialization, preflight budgets and overflow recovery.
- [`src/cli/Turn.ps1`](../src/cli/Turn.ps1) — Retry delays, outcome events, scoped rules and the model/tool loop.
- [`src/cli/Repl.ps1`](../src/cli/Repl.ps1) — Aliases, status, tree, and interactive help.
- [`src/cli/Help.ps1`](../src/cli/Help.ps1) — Standalone CLI reference, startup banner and catalog cards.
- [`src/cli/Settings.ps1`](../src/cli/Settings.ps1) — Interactive memory, permissions, diagnostics, reasoning, context, model and theme.
- [`src/cli/Commands.ps1`](../src/cli/Commands.ps1) — Session creation, branching, import, export, clipboard, reload and save.
- [`src/cli/Journal.ps1`](../src/cli/Journal.ps1) — Local file changes, verified diff previews, checkpoints and usage totals. A checkpoint travels with the next undo frame. Restoring that frame returns its markers to the active turn boundary.
- [`src/cli/SessionCommands.ps1`](../src/cli/SessionCommands.ps1) — Undo, model switching, compaction, resume, continuation and operator commands.
- [`src/cli/Startup.ps1`](../src/cli/Startup.ps1) — Worker and utility modes, setup wizard and configuration resolution.
- [`src/Cli.ps1`](../src/Cli.ps1) — Workspace and session startup, one-shot prompts and interactive command loop.

---

## Agent Turn Lifecycle

Compaction pairs tool IDs with results from the same assistant response. Later responses may reuse an ID.

`ConvertFrom-AgentJson` keeps timestamps as strings when reading model replies, tool arguments and session records. Hosts that support `ConvertFrom-Json -DateKind String` use it directly. On older hosts the parser temporarily prefixes string values to preserve their exact text through date inference.

```mermaid
flowchart TD
    A["User Input / -Prompt"] --> B["Expand /template, /skill, /agent & explicit @file"]
    B --> C["Start Turn Transaction (snapshot messages, todos, permissions)"]
    C --> D["Preflight Context Budget & Auto-Compact if over threshold"]
    D --> E["Isolated HTTP Worker POST /chat/completions (JSON or verified SSE)"]
    E --> F{"Valid finish_reason, call limits and argument schemas for the entire batch?"}
    F -- "No (truncated / malformed / error)" --> R["Rollback Turn Transaction & Restore Backups"]
    F -- "No tool_calls" --> S["Save Atomic Session JSONL & Commit Undo Frame"]
    F -- "Has tool_calls" --> G["Loop-Guard + Scoped Nested AGENTS.md Check"]
    G --> H["Check permissions and dispatch each tool in order (record file and memory backups)"]
    H --> D
```

---

## Built-in Tool Reference

All 15 canonical tools defined in [`src/tools/Schemas.ps1`](../src/tools/Schemas.ps1) (subject to active `-Permission` and `-Tools` / `-ExcludeTools` / `-NoTools`):

| Tool | Purpose | Filesystem & Undo Scope |
| :--- | :--- | :--- |
| `list_files` | List directory entries | Workspace; read-only |
| `read_file` | Read text with 300-line / 20k-char & `start_char` pagination | Workspace + registered global `SKILL.md`; read-only |
| `find_files` | Glob search honoring `.gitignore` / `.ignore` / `.fdignore`. Pass `next_file_offset` as `file_offset` with the same path and pattern to resume. | Workspace; read-only |
| `grep_files` | Regex/literal search with context & `file_offset` + `start_line` continuation | Workspace; read-only |
| `write_file` | Create or overwrite a text file (staged, encoding-preserving) | Workspace; tracked by `/undo` |
| `edit_file` | Exact, CRLF, or fuzzy replacement + bottom-to-top batch `edits[]` | Workspace; tracked by `/undo` |
| `delete_file` | Delete a regular file up to 1 MiB with verified backup | Workspace; tracked by `/undo` |
| `move_file` | Move/rename a regular file (creates missing parents, optional `overwrite`) | Workspace; tracked by `/undo` |
| `run_command` | Execute PowerShell with timeout, tree cleanup, and `.shellossus/output/` logs | User OS permissions; outside `/undo` |
| `run_agent` | Single, `parallel[]` (`ReadOnly`), or `pipeline[]` subagent delegation | Clamped to parent permissions; in-process edits join `/undo` |
| `fetch_url` | Fetch HTTP(S) page text with SSRF preflight and 2 MiB cap | Outbound network; outside `/undo` |
| `web_search` | Query web search results with SSRF preflight | Outbound network; outside `/undo` |
| `todo` | Update the structured session task checklist | Saved in session JSONL; restored by `/undo` |
| `ask_user` | Ask multiple-choice questions or request explicit plan review | Interactive UI; outside `/undo` |
| `memory` | `view`, `append`, `set`, or `clear` workspace/global `MEMORY.md` | Fixed memory paths; tool writes tracked by `/undo` |

`read_file` character cursors count UTF-16 code units starting at 1. Page boundaries leave a surrogate pair together. Before reading, the loop estimates the next request with pending tool envelopes, allocates extra space for requested grep context lines in mixed batches, shares the remainder across calls and checks the escaped page including cursor metadata. Dispatch still checks the final body.

`find_files` retains `files` and `matches` for JSONL and saved sessions. The API request omits `files` when it duplicates `matches`.

For `find_files`, offsets count eligible files and directories in traversal order. `files_scanned` includes the extra match used to detect a following page. `total_files` is a lower bound while `total_files_exact` is false. Use the returned cursor on an unchanged workspace. For `context_budget` pages the cursor points to the first omitted match even when traversal went further. `grep_files` also records its line number in `next_start_line`.

---

## Build & Verification Pipeline

1. **Edit modular sources** in [`src/`](../src/).
2. **Bundle the artifact** via `.\build.ps1`, which validates 7-bit ASCII across `build.ps1`, `src/*.ps1`, and `tests/*.ps1`, ensures every `src/**/*.ps1` file is listed in `$modules`, normalizes line endings to LF, and writes `shellossus.ps1`.
3. **Run the verification suite** via `.\tests\smoke.ps1`:
   - Builds a missing script on fresh checkouts and runs `.\build.ps1 -Check` to confirm `shellossus.ps1` is byte-for-byte in sync with `src/*.ps1`.
   - Discovers `*.Tests.ps1` under `tests/` recursively. Each file runs in a fresh PowerShell process with `-NoProfile -NonInteractive`. The `theme` group covers terminal interaction and rendering. Shared fixtures live in [TestHelpers.ps1](../tests/TestHelpers.ps1) and [helpers](../tests/helpers/).
   - Repeats Doctor and [reliability](../tests/reliability/) tests in ConstrainedLanguage. [Dedicated CLM suites](../tests/constrainedlanguage/) also exercise a cold start before loading the agent.
   - Matches `-Filter` against the relative path, filename, or group (including the old group filename). Use `-Filter 'tools/*'` for a group or `-Filter 'tools/FileOperations.Tests.ps1'` for one suite. The summary counts suite runs, reports failures and elapsed time, and returns a failing exit code for any failure or empty selection.

CI ([`.github/workflows/check.yml`](../.github/workflows/check.yml)) runs `tests/smoke.ps1` on Windows PowerShell 5.1 (`windows-latest`) and PowerShell 7 (`pwsh`) across Windows, Linux, and macOS.

### Editing benchmark

[`tests/benchmark.ps1`](../tests/benchmark.ps1) lists 30 small editing tasks by default. To send them to a provider, configure `SHELLOSSUS_API_KEY` and explicitly opt in. Each case uses a fresh temporary workspace and up to ten model steps. Only file tools are enabled. Generated code is never executed. Live runs may incur charges.

```powershell
.\tests\benchmark.ps1 -ListScenarios
.\tests\benchmark.ps1 -Live -Gateway https://api.example.com/v1 -ModelId your-model-id -CaseId inclusive | ConvertTo-Json -Depth 6
```

Omit `-CaseId` to run the full set. A pass requires a completed turn and the exact expected files and text, normalizing CRLF and an optional final newline. The report includes pass rate, per-case elapsed time, steps, tool calls, tool errors and provider-reported tokens (null if unavailable). Equivalent implementations can score differently. Smoke tests check scoring with mock HTTP only.

### Opt-In Live Gateway Validation (`tests/live-e2e.ps1`)
For manual pre-release validation against a real OpenAI-compatible API endpoint (excluded from `smoke.ps1` and CI), run [`tests/live-e2e.ps1`](../tests/live-e2e.ps1) with `-BaseUrl`, `-Model`, and `$env:SHELLOSSUS_API_KEY` (or `-ConfigPath`):

```powershell
.\tests\live-e2e.ps1 -BaseUrl https://api.example.com/v1 -Model your-model-id -IncludeConstrainedLanguage
```

The subprocess helpers live in [`tests/helpers/LiveRunner.ps1`](../tests/helpers/LiveRunner.ps1). The suite exercises `-Doctor -Mode json`, Cyrillic UTF-8 chat, tool-calling roundtrips (`write_file` -> `read_file` -> `edit_file` -> `grep_files`), `-Stream` SSE assembly, `Invoke-AgentCompact`, and optional cold-start `ConstrainedLanguage` execution inside an isolated temporary workspace.
