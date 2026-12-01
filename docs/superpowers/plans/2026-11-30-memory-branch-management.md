# Memory Branch Management Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add manual memory branch management helpers (`checkout`, `branch`, `save`), a passive `post-checkout` drift warning hook, `init`/`migrate` branch alignment, `status` branch reporting, and a `sync` branch-mismatch guard to `ai-workspace`.

**Architecture:** Introduce a focused `lib/branch_manager.sh` module encapsulating all Git branch inspection, switching, creation, deletion, commit, and passive hook-check logic against `EXTERNAL_BASE`. Wire it into the unified `ai-workspace` CLI, `lib/workspace_provisioner.sh` (for initial branch alignment and idempotent `post-checkout` hook installation), `lib/knowledge_registry.sh` (for `status`), and `ai-workspace sync` (for mismatch protection).

**Tech Stack:** Bash (`set -Eeuo pipefail`), Git CLI (compatible with Git < 2.28), standard POSIX utilities.

**Spec:** `docs/superpowers/specs/2026-11-30-memory-branch-management-design.md`

## Global Constraints

- Pure Bash (`set -Eeuo pipefail`), Linux-compatible, no external runtime dependencies beyond `git` and standard coreutils.
- Strictly non-destructive: never discard, auto-stash, or auto-commit uncommitted memory WIP without explicit user invocation.
- Passive `post-checkout` hook must be strictly read-only and always exit `0`.
- Full `-d`/`--dry-run` support across all mutating commands (`checkout`, `branch delete`, `save`, `init`, `migrate`, `sync`).
- All code, comments, tests, and documentation 100% English and fully sanitized (no vendor/client/proper names).

## Review Focus

- Unborn branch on target codebase (0 commits) during `ai-workspace init`: `git symbolic-ref --quiet --short HEAD` must resolve the branch name without crashing `set -e`.
- Branch names containing slashes (e.g., `feature/auth/v2`, `release/1.0`): all Git commands and regex/string comparisons must preserve slashes safely.
- Pre-existing custom `.git/hooks/post-checkout`: `init` and `migrate` must append idempotently without overwriting or duplicating the block on repeated runs.
- Dirty `EXTERNAL_BASE` with untracked files (e.g., newly created `.ai/domains/new.md`): `kb_memory_is_dirty` must detect untracked files too, blocking `checkout` until `save` is run.
- Detached HEAD on target codebase during `post-checkout`, `checkout`, and `sync`: must never treat literal `HEAD` as a branch name; `post-checkout` warns and exits `0`, `checkout` without explicit name fails clearly, `sync` skips unless `--force` is passed.

---

### Task 1: Core Branch Manager (`lib/branch_manager.sh`) & CLI Subcommands (`checkout`, `branch`, `save`)

**Files:**
- Create: `lib/branch_manager.sh`
- Modify: `ai-workspace` (source `lib/branch_manager.sh`, update `usage()`, add `checkout`, `branch`, `save` command dispatchers)
- Test: `tests/test_branch_management.sh`

**Interfaces:**
- Consumes: `lib/common.sh` (`log_info`, `log_success`, `log_warn`, `log_error`, `run_cmd`, `DRY_RUN`, `CODEBASE_ROOT`, `EXTERNAL_BASE`, `PROJECT_NAME`, `resolve_workspace_env`)
- Produces:
  - `kb_codebase_branch()` -> prints named branch of `CODEBASE_ROOT` or empty string
  - `kb_memory_branch()` -> prints named branch of `EXTERNAL_BASE` or empty string
  - `kb_memory_is_dirty()` -> returns `0` if `EXTERNAL_BASE` has staged/unstaged/untracked changes, `1` if clean
  - `kb_memory_dirty_count()` -> prints integer count of dirty paths in `EXTERNAL_BASE`
  - `kb_branch_exists <branch>` -> returns `0` if `refs/heads/<branch>` exists in `EXTERNAL_BASE`, `1` otherwise
  - `kb_branch_status_summary()` -> prints codebase branch, memory branch, alignment status (`[MATCH]`/`[MISMATCH]`/`[DETACHED]`), and uncommitted count
  - `kb_branch_list()` -> prints status summary and all local memory branches
  - `kb_branch_checkout <create_flag> <target_branch> <from_base>` -> switches or creates memory branch; fails if dirty, detached (when `target_branch` empty), invalid ref, or missing/duplicate branch; honors `DRY_RUN`
  - `kb_branch_delete <force_flag> <branch_name>` -> deletes memory branch (`-d` or `-D`); refuses current branch; honors `DRY_RUN`
  - `kb_branch_check_hook <branch_flag>` -> read-only advisory check for `post-checkout` hook; always exits `0`
  - `kb_save_changes <message> [paths...]` -> stages specified paths (normalized relative to `EXTERNAL_BASE`) or `-A` and commits to `EXTERNAL_BASE`; honors `DRY_RUN`

- [ ] **Step 1: Write failing tests in `tests/test_branch_management.sh` covering `checkout`, `branch`, `save`, dirty guard, slash branch names, detached HEAD, and `--dry-run`.**
- [ ] **Step 2: Run `bash tests/test_branch_management.sh` and verify Task 1 tests fail (unknown commands).**
- [ ] **Step 3: Implement `lib/branch_manager.sh` and wire `checkout`, `branch`, `save` into `ai-workspace`.**
- [ ] **Step 4: Run `bash -n ai-workspace lib/branch_manager.sh` and `bash tests/test_branch_management.sh` to verify Task 1 passes.**

---

### Task 2: Passive `post-checkout` Hook & Provisioner Updates

**Files:**
- Create: `templates/hooks/post-checkout`
- Modify: `lib/workspace_provisioner.sh` (`provision_workspace`: align initial memory branch on `init`, install/append/upgrade `post-checkout` hook idempotently)
- Test: `tests/test_branch_management.sh`

**Interfaces:**
- Consumes: `kb_branch_check_hook` via `ai-workspace branch --check "$3"`
- Produces:
  - `templates/hooks/post-checkout` (invokes `ai-workspace branch --check "${3:-1}" || true`, always exits `0`)
  - Initial memory repo branch matching `CODEBASE_ROOT` active branch on fresh `init`

- [ ] **Step 1: Add failing tests to `tests/test_branch_management.sh` for:**
  - `init` on custom branch `release/v1` and on unborn branch (0 commits)
  - `post-checkout` hook silent on match & file checkout (`$3 == 0`), warning on mismatch (existing vs non-existing branch, dirty vs clean), warning on detached HEAD, never mutating `EXTERNAL_BASE`
  - Preserving a pre-existing custom `post-checkout` hook without overwriting or duplicating on re-running `init`/`migrate`
- [ ] **Step 2: Run `bash tests/test_branch_management.sh` and verify new tests fail.**
- [ ] **Step 3: Create `templates/hooks/post-checkout` and update `lib/workspace_provisioner.sh`.**
- [ ] **Step 4: Run `bash -n lib/workspace_provisioner.sh templates/hooks/post-checkout` and `bash tests/test_branch_management.sh` to verify Task 2 passes.**

---

### Task 3: `status` Enhancement & `sync` Mismatch Guard

**Files:**
- Modify: `lib/knowledge_registry.sh` (`registry_print_status`)
- Modify: `ai-workspace` (`sync` dispatcher: add `--force`, branch alignment check)
- Test: `tests/test_branch_management.sh`

**Interfaces:**
- Consumes: `kb_branch_status_summary`, `kb_codebase_branch`, `kb_memory_branch`, `kb_memory_dirty_count` from `lib/branch_manager.sh`
- Produces:
  - Branch & dirty-state reporting in `ai-workspace status`
  - Branch-mismatch guard in `ai-workspace sync` with `--force` override

- [ ] **Step 1: Add failing tests to `tests/test_branch_management.sh` for:**
  - `ai-workspace status` reporting `[MATCH]`, `[MISMATCH]`, and uncommitted changes count
  - `ai-workspace sync` skipping stale marking on mismatched branch and detached HEAD (exiting `0` with warning, leaving `.ai/` untouched)
  - `ai-workspace sync --force` overriding the guard and marking stale domain
- [ ] **Step 2: Run `bash tests/test_branch_management.sh` and verify new tests fail.**
- [ ] **Step 3: Update `registry_print_status` in `lib/knowledge_registry.sh` and `sync` in `ai-workspace`.**
- [ ] **Step 4: Run `bash -n ai-workspace lib/knowledge_registry.sh` and `bash tests/test_branch_management.sh` to verify Task 3 passes.**

---

### Task 4: Documentation & Full Verification

**Files:**
- Modify: `README.md`
- Modify: `docs/user_guide.md`

- [ ] **Step 1: Update `README.md` and `docs/user_guide.md` with `lib/branch_manager.sh`, `templates/hooks/post-checkout`, and CLI documentation for `checkout`, `branch`, `save`, `status`, and `sync --force`.**
- [ ] **Step 2: Run syntax checks (`bash -n`) across all shell scripts and hooks, run full `tests/test_branch_management.sh`, and inspect `git diff --stat` and `git status`.**
