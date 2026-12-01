# Design: Manual Memory Branch Management & Passive Drift Hook

**Date:** 2026-11-30
**Status:** Proposed (Awaiting Approval)
**Scope:** Focused feature upgrade to `ai-workspace` CLI, provisioner, and Git hooks

## 1. Intent & Why

`ai-workspace` stores codebase memory (`.ai/` and `AGENTS.md`) in an independent out-of-tree Git repository (`EXTERNAL_BASE`). Today, that memory repository stays on a single default branch regardless of which branch the target codebase checks out.

When switching the codebase to another branch, `.ai/` no longer matches the checked-out source code, yet rebuilding or updating the knowledge base on every branch switch is undesirable. The user wants to keep knowledge isolated per branch as needed, perform memory branch switches and commits **manually**, and have ergonomic helper commands in `ai-workspace` plus a non-intrusive warning hook when branches diverge.

## 2. Goals, Non-Goals, and Anti-Goals

**Goals:**
- Provide ergonomic CLI helpers in `ai-workspace` to inspect, switch, create, delete, and commit changes in the external memory repository without leaving the codebase directory.
- Detect and warn when the codebase branch and memory branch diverge (via a passive `post-checkout` hook and `ai-workspace status`).
- Prevent automated `ai-workspace sync` hooks (`pre-commit`, `post-merge`) from mutating a mismatched memory branch by accident.
- Align the initial memory branch name with the codebase's active branch during `ai-workspace init`.

**Non-Goals:**
- Automatic `git checkout`, `git stash`, or `git commit` of the memory repository inside Git hooks.
- Automatic three-way merging of Markdown domain files across memory branches.
- Per-worktree isolated memory directories (shared `EXTERNAL_BASE` model remains unchanged).

**Anti-Goals:**
- Mutating or polluting a base memory branch (e.g., `main`) when the user checks out a different codebase branch and intentionally chooses not to update `.ai/`.
- Creating stray memory branches for every short-lived feature, review, or detached-HEAD checkout.
- Failing or blocking target codebase `git checkout` commands due to hook errors.

## 3. Constraints

- Pure Bash (`set -Eeuo pipefail`), consistent with existing `ai-workspace` and `lib/*.sh` modules, supporting Linux environments and older Git versions (pre-2.28 compatibility for `git init`).
- Strictly non-destructive: never discard, auto-stash, or auto-commit uncommitted memory WIP without explicit user invocation.
- Idempotent hook installation in `lib/workspace_provisioner.sh` that preserves existing user hooks in `git_common_dir/hooks/`.
- Full `--dry-run` (`-d`) support across mutating commands.

## 4. Approaches Considered

1. **Hybrid Auto-Switch (Existing Branches Only) + CLI Helpers:** `post-checkout` automatically switches memory if a matching branch already exists and memory is clean; warns otherwise. Paired with CLI helpers.
   - *Trade-off:* Convenient when toggling between established branches, but performs implicit Git state changes during `git checkout`, which can surprise users or conflict across Git worktrees sharing one `EXTERNAL_BASE`.
2. **Manual CLI Helpers + Passive Warning Hook (Selected):** `post-checkout` is strictly read-only and emits an advisory warning when codebase and memory branches differ. All switching, branching, and committing happen explicitly via `ai-workspace` helper commands.
   - *Trade-off:* Requires one explicit CLI command when switching memory branches, in exchange for 100% user control, zero hidden side effects, and full safety with multi-worktree workflows.
3. **Full Auto-Fork & Auto-Commit WIP on `post-checkout`:** Automatically commits dirty WIP and creates new memory branches on every checkout.
   - *Trade-off:* Zero manual steps, but pollutes memory Git history with incomplete WIP, spawns throwaway branches, and risks branching from the previously active memory branch instead of the intended base branch.

**Decision:** Selected **Approach 2** because it guarantees explicit user control over branch switching and commits while eliminating the friction of managing the out-of-tree Git repository manually.

## 5. Decided Design

### 5.1 New Module: `lib/branch_manager.sh`

Encapsulates all memory-branch inspection, checkout, creation, deletion, and commit operations so `ai-workspace` remains thin and modular (matching `lib/knowledge_registry.sh` and `lib/workspace_provisioner.sh`).

### 5.2 CLI Commands

1. **`ai-workspace checkout [-b] [branch_name] [--from <base_branch>]`**
   - Default (no `branch_name`): targets the current codebase branch. Fails with a clear message if the codebase is in detached HEAD (suggesting passing an explicit branch name).
   - Refuses to switch if `EXTERNAL_BASE` has uncommitted changes (staged, unstaged, or untracked) and instructs the user to run `ai-workspace save` first.
   - Without `-b`: switches to an existing memory branch; if missing, fails cleanly and suggests `ai-workspace checkout -b [branch] [--from <base>]`.
   - With `-b`: creates the memory branch (inheriting from `--from <base_branch>` if provided, otherwise from current memory HEAD) and switches to it. Validates branch name with `git check-ref-format --branch`.
   - Supports `-d/--dry-run`.

2. **`ai-workspace branch [list | delete [-D] <branch_name> | --check [flag]]`**
   - Default (`branch` or `branch list`): prints codebase branch, memory branch, alignment state (`[MATCH]` / `[MISMATCH]` / `[DETACHED]`), memory dirty state, and lists all local memory branches.
   - `branch delete [-D] <branch_name>`: safely deletes a memory branch (`-d`, or `-D` for force). Refuses to delete the currently checked-out memory branch. Supports `--dry-run`.
   - `branch --check [branch_flag]`: internal helper invoked by the `post-checkout` hook. Read-only, always exits `0`.

3. **`ai-workspace save [-m <message>] [paths...]`**
   - Convenience wrapper to stage and commit manual memory edits in `EXTERNAL_BASE` without `cd`-ing out of the codebase.
   - Stages specified paths (resolved relative to `EXTERNAL_BASE`) or all changes in `EXTERNAL_BASE` if no paths are given.
   - If working tree is clean, prints an informational message and exits `0`.
   - Uses `-m <message>` when provided, or defaults to `chore(kb): save knowledge snapshot on branch '<mem_branch>' (<YYYY-MM-DD>)`.
   - Ensures local `user.name` / `user.email` fallback config exists (matching `registry_commit_changes`).
   - Supports `-d/--dry-run` (displays `git status --short` preview without staging/committing).

### 5.3 Passive `post-checkout` Hook (`templates/hooks/post-checkout`)

- Installed and upgraded idempotently by `provision_workspace` (`init` and `migrate`) alongside `pre-commit` and `post-merge`.
- Passes `$3` (Git's branch-checkout flag) to `ai-workspace branch --check "$3"`.
- Ignores file checkouts (`$3 == "0"`).
- Silent when `codebase_branch == memory_branch`.
- On mismatch or detached HEAD: prints a concise notice to `stderr` showing both branches, whether a matching memory branch already exists, whether memory has uncommitted WIP, and the exact next command (`ai-workspace save`, `ai-workspace checkout`, or `ai-workspace checkout -b`).
- Never writes to `EXTERNAL_BASE` and never returns a non-zero exit code.

### 5.4 Integration with Existing Commands

- **`ai-workspace init` (`lib/workspace_provisioner.sh`):**
  - When creating a new `EXTERNAL_BASE/.git`, initializes its first branch to match the codebase's current branch (if on a named branch), falling back to Git's default branch otherwise.
  - Installs `templates/hooks/post-checkout` into `${git_common_dir}/hooks/post-checkout` (appending cleanly if a custom `post-checkout` hook already exists).
- **`ai-workspace migrate` (`lib/workspace_provisioner.sh`):**
  - Automatically deploys `lib/branch_manager.sh`, updated `ai-workspace`, and `templates/hooks/post-checkout` without changing the active memory branch.
- **`ai-workspace status` (`lib/knowledge_registry.sh`):**
  - Displays Codebase Branch, Memory Branch, alignment indicator (`[MATCH]` / `[MISMATCH]`), and uncommitted memory file count (with hint to run `ai-workspace save` or `ai-workspace checkout` when relevant).
- **`ai-workspace sync [--force] [DIFF_MODE]` (`ai-workspace`):**
  - Before marking domains `[NEEDS_REVERIFY]` and auto-committing, checks branch alignment.
  - If codebase and memory branches differ (or codebase is detached HEAD) and `--force` is not set: skips modifying `.ai/`, logs a warning, and exits `0` so `pre-commit`/`post-merge` hooks never block codebase Git operations or pollute a mismatched memory branch.

### 5.5 Builder Discretion

- Exact stderr formatting/symbols (following `log_info`, `log_warn`, `log_error`, `log_success` in `lib/common.sh`).
- Helper function naming inside `lib/branch_manager.sh` and exact wording of help/usage examples and `README.md` / `docs/user_guide.md` updates.
- Automated shell test suite structure (e.g., temporary Git repo integration tests verifying all commands, hook output, dirty guards, and `sync` mismatch guard).
