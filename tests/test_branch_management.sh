#!/usr/bin/env bash
# tests/test_branch_management.sh - Integration tests for manual memory branch management
set -Eeuo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
AI_WS="${REPO_ROOT}/ai-workspace"

TEST_TMP="$(mktemp -d)"
trap 'rm -rf -- "${TEST_TMP}"' EXIT

export HOME="${TEST_TMP}/home"
unset AI_WORKSPACE_ROOT AI_WORKSPACE_DIR || true
mkdir -p "${HOME}"
STORAGE_ROOT="${TEST_TMP}/storage"
mkdir -p "${STORAGE_ROOT}"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf "[PASS] %s\n" "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf "[FAIL] %s: %s\n" "$1" "$2" >&2
}

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        pass "${name}"
    else
        fail "${name}" "expected '${expected}', got '${actual}'"
    fi
}

assert_contains() {
    local name="$1" needle="$2" haystack="$3"
    if printf '%s' "${haystack}" | grep -Fq -- "${needle}"; then
        pass "${name}"
    else
        fail "${name}" "expected output to contain '${needle}', got: ${haystack}"
    fi
}

assert_not_contains() {
    local name="$1" needle="$2" haystack="$3"
    if ! printf '%s' "${haystack}" | grep -Fq -- "${needle}"; then
        pass "${name}"
    else
        fail "${name}" "expected output NOT to contain '${needle}', got: ${haystack}"
    fi
}

make_repo() {
    local dir="$1"
    local initial_branch="${2:-main}"
    mkdir -p "${dir}"
    git -C "${dir}" init -q
    git -C "${dir}" symbolic-ref HEAD "refs/heads/${initial_branch}"
    git -C "${dir}" config user.email "tester@example.com"
    git -C "${dir}" config user.name "Tester"
    mkdir -p "${dir}/src"
    cat > "${dir}/src/core.c" <<'EOF'
int core_init(void) {
    return 0;
}
EOF
    git -C "${dir}" add -A
    git -C "${dir}" commit -q -m "initial commit"
}

# --- Task 1 Tests: branch, checkout, save ---
test_task1_core_cli() {
    local proj="${TEST_TMP}/proj_t1"
    make_repo "${proj}" "main"
    local ext="${STORAGE_ROOT}/proj_t1"

    "${AI_WS}" --storage-root "${STORAGE_ROOT}" init "${proj}" >/dev/null 2>&1

    # Ensure memory starts on main for Task 1 isolation (Task 2 tests init branch alignment)
    git -C "${ext}" checkout -q -B main

    # 1. branch list shows alignment
    local out
    out="$(cd "${proj}" && "${AI_WS}" branch 2>&1)"
    assert_contains "T1.1 branch list shows MATCH" "[MATCH]" "${out}"
    assert_contains "T1.1 branch list shows main" "main" "${out}"

    # 2. Switch codebase to slash branch name and test checkout error when memory branch missing
    git -C "${proj}" checkout -q -b "feature/auth/v2"
    local rc=0
    out="$(cd "${proj}" && "${AI_WS}" checkout 2>&1)" || rc=$?
    assert_eq "T1.2 checkout missing branch fails" "1" "$([[ ${rc} -ne 0 ]] && echo 1 || echo 0)"
    assert_contains "T1.2 missing branch hints checkout -b" "checkout -b" "${out}"

    # 3. checkout -b --dry-run does not create branch
    out="$(cd "${proj}" && "${AI_WS}" --dry-run checkout -b 2>&1)"
    assert_contains "T1.3 checkout -b dry-run reports preview" "DRY-RUN" "${out}"
    assert_eq "T1.3 dry-run did not switch memory branch" "main" "$(git -C "${ext}" symbolic-ref --short HEAD)"

    # 4. checkout -b creates matching slash branch inheriting knowledge
    (cd "${proj}" && "${AI_WS}" checkout -b >/dev/null 2>&1)
    assert_eq "T1.4 memory switched to feature/auth/v2" "feature/auth/v2" "$(git -C "${ext}" symbolic-ref --short HEAD)"

    # 5. Dirty guard: untracked file blocks checkout
    printf "# Auth domain\n" > "${proj}/.ai/domains/auth.md"
    rc=0
    out="$(cd "${proj}" && "${AI_WS}" checkout main 2>&1)" || rc=$?
    assert_eq "T1.5 untracked file blocks checkout" "1" "$([[ ${rc} -ne 0 ]] && echo 1 || echo 0)"
    assert_contains "T1.5 dirty guard hints save" "save" "${out}"

    # 6. save --dry-run does not commit
    out="$(cd "${proj}" && "${AI_WS}" save --dry-run -m "add auth notes" 2>&1)"
    assert_contains "T1.6 save dry-run previews dirty file" "auth.md" "${out}"
    assert_eq "T1.6 save dry-run leaves file dirty" "1" "$([[ -n "$(git -C "${ext}" status --porcelain)" ]] && echo 1 || echo 0)"

    # 7. Scoped save commits only requested path
    printf "# Extra file\n" > "${proj}/.ai/domains/extra.md"
    (cd "${proj}" && "${AI_WS}" save -m "save auth only" .ai/domains/auth.md >/dev/null 2>&1)
    local remaining
    remaining="$(git -C "${ext}" status --porcelain)"
    assert_contains "T1.7 scoped save leaves extra.md untracked" "extra.md" "${remaining}"
    assert_not_contains "T1.7 scoped save committed auth.md" "auth.md" "${remaining}"

    # 8. Full save commits remaining changes
    (cd "${proj}" && "${AI_WS}" save -m "save extra" >/dev/null 2>&1)
    assert_eq "T1.8 full save cleans working tree" "" "$(git -C "${ext}" status --porcelain)"

    # 9. save on clean tree succeeds cleanly
    out="$(cd "${proj}" && "${AI_WS}" save 2>&1)"
    assert_contains "T1.9 clean save reports nothing to commit" "No uncommitted" "${out}"

    # 10. checkout -b with --from inherits from base branch, not current HEAD
    git -C "${proj}" checkout -q -b "feature/clean" main
    (cd "${proj}" && "${AI_WS}" checkout -b --from main >/dev/null 2>&1)
    assert_eq "T1.10 memory switched to feature/clean" "feature/clean" "$(git -C "${ext}" symbolic-ref --short HEAD)"
    assert_eq "T1.10 --from main did not inherit feature/auth/v2 files" "0" "$([[ -f "${ext}/.ai/domains/auth.md" ]] && echo 1 || echo 0)"

    # 11. checkout (no args) switches to existing matching branch
    git -C "${proj}" checkout -q "feature/auth/v2"
    (cd "${proj}" && "${AI_WS}" checkout >/dev/null 2>&1)
    assert_eq "T1.11 checkout with no args matches codebase" "feature/auth/v2" "$(git -C "${ext}" symbolic-ref --short HEAD)"
    assert_eq "T1.11 auth.md restored on feature/auth/v2" "1" "$([[ -f "${ext}/.ai/domains/auth.md" ]] && echo 1 || echo 0)"

    # 12. Detached HEAD blocks checkout without explicit branch name, allows explicit name
    local head_sha
    head_sha="$(git -C "${proj}" rev-parse HEAD)"
    git -C "${proj}" checkout -q "${head_sha}"
    rc=0
    out="$(cd "${proj}" && "${AI_WS}" checkout 2>&1)" || rc=$?
    assert_eq "T1.12 detached HEAD checkout without arg fails" "1" "$([[ ${rc} -ne 0 ]] && echo 1 || echo 0)"
    (cd "${proj}" && "${AI_WS}" checkout main >/dev/null 2>&1)
    assert_eq "T1.12 explicit checkout works during detached HEAD" "main" "$(git -C "${ext}" symbolic-ref --short HEAD)"

    # 13. branch delete refuses current branch, deletes merged/unmerged with -D
    rc=0
    out="$(cd "${proj}" && "${AI_WS}" branch delete main 2>&1)" || rc=$?
    assert_eq "T1.13 branch delete refuses active branch" "1" "$([[ ${rc} -ne 0 ]] && echo 1 || echo 0)"

    (cd "${proj}" && "${AI_WS}" branch delete feature/clean >/dev/null 2>&1)
    assert_eq "T1.13 branch delete removes merged branch" "0" "$(git -C "${ext}" show-ref --verify --quiet refs/heads/feature/clean && echo 1 || echo 0)"

    rc=0
    (cd "${proj}" && "${AI_WS}" branch delete feature/auth/v2 >/dev/null 2>&1) || rc=$?
    assert_eq "T1.13 safe delete refuses unmerged branch" "1" "$([[ ${rc} -ne 0 ]] && echo 1 || echo 0)"

    (cd "${proj}" && "${AI_WS}" branch delete -D feature/auth/v2 >/dev/null 2>&1)
    assert_eq "T1.13 force delete removes unmerged branch" "0" "$(git -C "${ext}" show-ref --verify --quiet refs/heads/feature/auth/v2 && echo 1 || echo 0)"
}

test_task1_core_cli

# --- Task 2 Tests: init branch alignment, post-checkout hook, migrate ---
test_task2_hooks_and_provisioner() {
    # 1. init on custom branch release/v1 aligns memory initial branch
    local proj="${TEST_TMP}/proj_t2"
    make_repo "${proj}" "release/v1"
    local ext="${STORAGE_ROOT}/proj_t2"

    "${AI_WS}" --storage-root "${STORAGE_ROOT}" init "${proj}" >/dev/null 2>&1
    assert_eq "T2.1 init aligns memory branch to release/v1" "release/v1" "$(git -C "${ext}" symbolic-ref --short HEAD)"
    assert_eq "T2.1 post-checkout hook installed and executable" "1" "$([[ -x "${proj}/.git/hooks/post-checkout" ]] && echo 1 || echo 0)"

    # 2. init on unborn branch (0 commits) aligns memory branch cleanly
    local proj_unborn="${TEST_TMP}/proj_unborn"
    mkdir -p "${proj_unborn}"
    git -C "${proj_unborn}" init -q
    git -C "${proj_unborn}" symbolic-ref HEAD refs/heads/develop
    "${AI_WS}" --storage-root "${STORAGE_ROOT}" init "${proj_unborn}" >/dev/null 2>&1
    assert_eq "T2.2 init on unborn branch aligns memory to develop" "develop" "$(git -C "${STORAGE_ROOT}/proj_unborn" symbolic-ref --short HEAD)"

    # 3. post-checkout warns when switching to new branch without memory branch, does not mutate memory
    local out
    out="$(git -C "${proj}" checkout -b feat/new 2>&1)"
    assert_contains "T2.3 post-checkout warns mismatch" "Branch mismatch" "${out}"
    assert_contains "T2.3 post-checkout hints checkout -b" "checkout -b" "${out}"
    assert_eq "T2.3 post-checkout does NOT mutate memory branch" "release/v1" "$(git -C "${ext}" symbolic-ref --short HEAD)"

    # 4. File-level checkout ($3 == 0) produces no mismatch warning
    out="$(git -C "${proj}" checkout -- src/core.c 2>&1)"
    assert_not_contains "T2.4 file checkout stays silent" "Branch mismatch" "${out}"

    # 5. Create memory branch feat/new, then switch codebase back to release/v1 -> warns matching branch exists
    (cd "${proj}" && "${AI_WS}" checkout -b >/dev/null 2>&1)
    assert_eq "T2.5 memory now on feat/new" "feat/new" "$(git -C "${ext}" symbolic-ref --short HEAD)"
    out="$(git -C "${proj}" checkout release/v1 2>&1)"
    assert_contains "T2.5 post-checkout detects existing matching memory branch" "Matching memory branch 'release/v1' exists" "${out}"
    assert_eq "T2.5 post-checkout still passive (memory stays feat/new)" "feat/new" "$(git -C "${ext}" symbolic-ref --short HEAD)"

    # 6. Dirty memory + checkout warns to save first
    printf "# wip\n" > "${proj}/.ai/domains/wip.md"
    out="$(git -C "${proj}" checkout feat/new >/dev/null 2>&1; git -C "${proj}" checkout release/v1 2>&1)"
    assert_contains "T2.6 dirty mismatch warns uncommitted changes" "uncommitted change(s)" "${out}"
    assert_contains "T2.6 dirty mismatch hints save" "ai-workspace save" "${out}"
    rm -f "${proj}/.ai/domains/wip.md"

    # 7. When codebase and memory match, post-checkout is silent
    (cd "${proj}" && "${AI_WS}" checkout release/v1 >/dev/null 2>&1)
    out="$(git -C "${proj}" checkout feat/new >/dev/null 2>&1; (cd "${proj}" && "${AI_WS}" checkout feat/new >/dev/null 2>&1); git -C "${proj}" checkout feat/new 2>&1)"
    assert_not_contains "T2.7 matched checkout emits no mismatch warning" "Branch mismatch" "${out}"

    # 8. Detached HEAD emits detached warning and does not mutate memory
    local sha
    sha="$(git -C "${proj}" rev-parse HEAD)"
    out="$(git -C "${proj}" checkout "${sha}" 2>&1)"
    assert_contains "T2.8 detached HEAD warns" "detached HEAD" "${out}"
    assert_eq "T2.8 detached HEAD leaves memory on feat/new" "feat/new" "$(git -C "${ext}" symbolic-ref --short HEAD)"
    git -C "${proj}" checkout -q feat/new

    # 9. Pre-existing custom post-checkout hook is preserved and idempotent across init/migrate
    local proj_custom="${TEST_TMP}/proj_custom_hook"
    make_repo "${proj_custom}" "main"
    cat > "${proj_custom}/.git/hooks/post-checkout" <<'EOF'
#!/usr/bin/env bash
echo "CUSTOM_HOOK_RAN"
EOF
    chmod +x "${proj_custom}/.git/hooks/post-checkout"

    "${AI_WS}" --storage-root "${STORAGE_ROOT}" init "${proj_custom}" >/dev/null 2>&1
    "${AI_WS}" --storage-root "${STORAGE_ROOT}" migrate "${proj_custom}" >/dev/null 2>&1

    local hook_occurrences
    hook_occurrences="$(grep -Fc "branch --check" "${proj_custom}/.git/hooks/post-checkout")"
    assert_eq "T2.9 post-checkout block appended exactly once across init+migrate" "1" "${hook_occurrences}"

    out="$(git -C "${proj_custom}" checkout -b other 2>&1)"
    assert_contains "T2.9 custom hook still executes" "CUSTOM_HOOK_RAN" "${out}"
    assert_contains "T2.9 appended ai-workspace hook executes" "Branch mismatch" "${out}"
    assert_eq "T2.9 migrate preserves memory branch" "main" "$(git -C "${STORAGE_ROOT}/proj_custom_hook" symbolic-ref --short HEAD)"
}

test_task2_hooks_and_provisioner

# --- Task 3 Tests: status branch info & sync mismatch guard ---
test_task3_status_and_sync_guard() {
    local proj="${TEST_TMP}/proj_t3"
    make_repo "${proj}" "main"
    local ext="${STORAGE_ROOT}/proj_t3"

    "${AI_WS}" --storage-root "${STORAGE_ROOT}" init "${proj}" >/dev/null 2>&1
    (cd "${proj}" && "${AI_WS}" bootstrap core src/core.c >/dev/null 2>&1)

    # Promote core domain to [STATIC] and save cleanly
    sed -i 's/\[SKELETON - UNVERIFIED\]/[STATIC]/g' "${ext}/.ai/domains/core.md"
    (cd "${proj}" && "${AI_WS}" reindex >/dev/null 2>&1)
    (cd "${proj}" && "${AI_WS}" save -m "promote core to static" >/dev/null 2>&1)

    # 1. status shows MATCH when aligned
    local out
    out="$(cd "${proj}" && "${AI_WS}" status 2>&1)"
    assert_contains "T3.1 status shows MATCH" "[MATCH]" "${out}"
    assert_contains "T3.1 status shows Codebase branch" "Codebase branch: main" "${out}"

    # 2. Switch codebase to new branch without switching memory -> status shows MISMATCH & dirty count
    git -C "${proj}" checkout -q -b feat/experiment 2>/dev/null
    printf "# scratch\n" > "${proj}/.ai/domains/scratch.md"
    out="$(cd "${proj}" && "${AI_WS}" status 2>&1)"
    assert_contains "T3.2 status shows MISMATCH" "[MISMATCH]" "${out}"
    assert_contains "T3.2 status shows uncommitted changes" "uncommitted change(s)" "${out}"
    rm -f "${proj}/.ai/domains/scratch.md"

    # 3. Modify tracked source on feat/experiment -> sync skips without touching main memory
    local mem_head_before
    mem_head_before="$(git -C "${ext}" rev-parse HEAD)"
    cat > "${proj}/src/core.c" <<'EOF'
int core_init(void) {
    return 42;
}
EOF
    git -C "${proj}" add src/core.c

    out="$(cd "${proj}" && "${AI_WS}" sync --cached 2>&1)"
    assert_contains "T3.3 sync warns and skips on branch mismatch" "Skipping sync" "${out}"
    assert_not_contains "T3.3 core.md not marked NEEDS_REVERIFY" "[NEEDS_REVERIFY]" "$(cat "${ext}/.ai/domains/core.md")"
    assert_eq "T3.3 memory repo commit unchanged" "${mem_head_before}" "$(git -C "${ext}" rev-parse HEAD)"

    # Real git commit invokes pre-commit hook and must succeed without mutating main memory
    git -C "${proj}" commit -q -m "change core on feat/experiment" 2>/dev/null
    assert_not_contains "T3.3 pre-commit hook leaves core.md untouched" "[NEEDS_REVERIFY]" "$(cat "${ext}/.ai/domains/core.md")"
    assert_eq "T3.3 pre-commit hook creates no memory commit on mismatch" "${mem_head_before}" "$(git -C "${ext}" rev-parse HEAD)"

    # 4. Detached HEAD also skips sync cleanly
    local sha
    sha="$(git -C "${proj}" rev-parse HEAD)"
    git -C "${proj}" checkout -q "${sha}" 2>/dev/null
    out="$(cd "${proj}" && "${AI_WS}" sync HEAD~1..HEAD 2>&1)"
    assert_contains "T3.4 sync skips on detached HEAD" "Skipping sync" "${out}"
    assert_not_contains "T3.4 detached HEAD leaves core.md untouched" "[NEEDS_REVERIFY]" "$(cat "${ext}/.ai/domains/core.md")"

    # 5. sync --force overrides mismatch guard
    git -C "${proj}" checkout -q feat/experiment 2>/dev/null
    out="$(cd "${proj}" && "${AI_WS}" sync --force HEAD~1..HEAD 2>&1)"
    assert_contains "T3.5 sync --force marks core.md NEEDS_REVERIFY" "[NEEDS_REVERIFY]" "$(cat "${ext}/.ai/domains/core.md")"
}

test_task3_status_and_sync_guard

printf "\n=== Test Summary: %d passed, %d failed ===\n" "${PASS_COUNT}" "${FAIL_COUNT}"
[[ "${FAIL_COUNT}" -eq 0 ]]
