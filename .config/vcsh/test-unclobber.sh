#!/bin/sh
# Test vcsh hooks and overlays.
#
# Covered scenarios:
#   1. vcsh init                                    — post-init-add-origin hook
#   2. vcsh clone (default + non-master + symlinks) — pre/post-merge hooks
#   3. standalone pre/post-merge with origin/HEAD   — ref resolution without FETCH_HEAD
#   4. pre-merge with HEAD-tracked / staged files   — anomalous index states
#   5. checkout / co / switch / checkout - / subdir — run-unclobber overlay
#   6. vcsh <repo> pull / p (single fetch + subdir) — run-unclobber overlay
#   7. diverged pull --rebase + dirty + untracked   — run-unclobber overlay
#   8. pull with conflicting tracked modifications  — autostash ownership
#   9. failed checkout after moving untracked file  — restore from target tree
#  10. pull with staged changes                     — autostash index behavior

set -e

PASS=0
FAIL=0

pass() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }

check_eq() {
	desc=$1; expected=$2; actual=$3
	if [ "$actual" = "$expected" ]; then pass "$desc"
	else fail "$desc (expected: '$expected', got: '$actual')"
	fi
}
check_not_exists() {
	if [ ! -e "$2" ] && [ ! -L "$2" ]; then pass "$1"
	else fail "$1 ($2 should not exist)"
	fi
}
check_modified() {
	_status=$(git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" status --porcelain)
	if printf '%s\n' "$_status" | grep --quiet -- "$2"; then pass "$1"
	else fail "$1 (not modified: $2)"
	fi
}

# ── Setup ────────────────────────────────────────────────────────────────────

TESTDIR=$(mktemp --directory /tmp/vcsh-test.XXXXXX)
WORKTREE="$TESTDIR/home"
REMOTE="$TESTDIR/remote.git"
REPO_D="$TESTDIR/repo.d"
FETCH_LOG="$TESTDIR/fetch.log"
UPLOAD_PACK="$TESTDIR/upload-pack-wrapper"
mkdir -p "$WORKTREE/subdir" "$REPO_D"

cat > "$UPLOAD_PACK" <<EOF
#!/bin/sh
echo fetch >> "$FETCH_LOG"
exec git-upload-pack "\$@"
EOF
chmod +x "$UPLOAD_PACK"

cleanup() { unset VCSH_BASE VCSH_REPO_D; rm -rf "$TESTDIR"; }
trap cleanup EXIT

export VCSH_BASE="$WORKTREE"
export VCSH_REPO_D="$REPO_D"
GIT_DIR="$REPO_D/test-repo.git"

# ── Build remote ─────────────────────────────────────────────────────────────
# master:  .bashrc, notes.txt, 'my café.txt', broken-link
# feature: .bashrc (modified), notes.txt, 'my café.txt', broken-link, extra.txt

WORK=$(mktemp --directory)
git -C "$WORK" init --quiet
git -C "$WORK" checkout --quiet -b master
printf 'repo .bashrc\n'   > "$WORK/.bashrc"
printf 'repo notes.txt\n' > "$WORK/notes.txt"
printf 'repo cafe\n'      > "$WORK/my café.txt"
printf 'repo link\n'      > "$WORK/broken-link"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message master
git -C "$WORK" checkout --quiet -b feature
printf 'repo extra.txt\n'      > "$WORK/extra.txt"
printf 'feature .bashrc\n'     > "$WORK/.bashrc"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'feature adds extra.txt'
git clone --quiet --bare "$WORK" "$REMOTE"
git -C "$REMOTE" symbolic-ref HEAD refs/heads/master
rm -rf "$WORK"

# ── 1. vcsh init (post-init-add-origin) ──────────────────────────────────────

printf '\n=== 1. vcsh init (post-init-add-origin) ===\n'
VCSH_REMOTE_BASE=git@example.com:testuser vcsh init init-test >/dev/null 2>&1
_origin=$(git --git-dir "$REPO_D/init-test.git" remote get-url origin 2>/dev/null)
check_eq 'vcsh init configures origin' 'git@example.com:testuser/init-test' "$_origin"

# ── 2. clone (pre/post-merge hooks + non-ASCII + dangling symlink) ───────────

printf '\n=== 2. clone (pre/post-merge hooks) ===\n'
printf 'my .bashrc\n'   > "$WORKTREE/.bashrc"
printf 'my notes.txt\n' > "$WORKTREE/notes.txt"
printf 'my cafe\n'      > "$WORKTREE/my café.txt"
ln --symbolic /nonexistent/target "$WORKTREE/broken-link"
vcsh clone "$REMOTE" test-repo 2>&1 | grep --invert-match '^vcsh: info'

check_eq    '.bashrc original content after clone'     'my .bashrc'           "$(cat "$WORKTREE/.bashrc")"
check_eq    'notes.txt original content after clone'   'my notes.txt'         "$(cat "$WORKTREE/notes.txt")"
check_eq    'non-ASCII file preserved after clone'     'my cafe'              "$(cat "$WORKTREE/my café.txt")"
check_eq    'dangling symlink preserved after clone'   '/nonexistent/target'  "$(readlink "$WORKTREE/broken-link")"
check_eq    'clone origin not overwritten by post-init' "$REMOTE"             "$(git --git-dir "$GIT_DIR" remote get-url origin)"
check_not_exists 'no .bashrc.vcsh-unclobber'           "$WORKTREE/.bashrc.vcsh-unclobber"
check_not_exists 'no notes.txt.vcsh-unclobber'         "$WORKTREE/notes.txt.vcsh-unclobber"
check_not_exists 'no café.vcsh-unclobber'              "$WORKTREE/my café.txt.vcsh-unclobber"
check_not_exists 'no broken-link.vcsh-unclobber'       "$WORKTREE/broken-link.vcsh-unclobber"
check_modified   'git sees .bashrc modified'           '.bashrc'
check_modified   'git sees notes.txt modified'         'notes.txt'

# Non-master branch clone
BRANCH_WT="$TESTDIR/branch-home"
BRANCH_RD="$TESTDIR/branch-repo.d"
mkdir -p "$BRANCH_WT" "$BRANCH_RD"
printf 'my feature extra\n' > "$BRANCH_WT/extra.txt"
VCSH_BASE="$BRANCH_WT" VCSH_REPO_D="$BRANCH_RD" \
	vcsh clone -b feature "$REMOTE" branch-repo 2>&1 | grep --invert-match '^vcsh: info'

check_eq    'non-master clone preserves extra.txt' 'my feature extra' "$(cat "$BRANCH_WT/extra.txt")"
check_not_exists 'no extra.txt.vcsh-unclobber after non-master clone' "$BRANCH_WT/extra.txt.vcsh-unclobber"

# ── 3. pre/post-merge hooks with refs/remotes/origin/HEAD (no FETCH_HEAD) ────

printf '\n=== 3. pre/post-merge hooks with refs/remotes/origin/HEAD set ===\n'

UNCLOBBER_TEST=$(mktemp --directory /tmp/vcsh-unclobber-test.XXXXXX)
UNCLOBBER_WT="$UNCLOBBER_TEST/home"
UNCLOBBER_GIT="$UNCLOBBER_TEST/repo.git"
mkdir -p "$UNCLOBBER_WT"

git init --quiet --bare "$UNCLOBBER_GIT"
git --git-dir "$UNCLOBBER_GIT" fetch --quiet "$REMOTE" master:refs/remotes/origin/master >/dev/null 2>&1
rm -f "$UNCLOBBER_GIT/FETCH_HEAD"
git --git-dir "$UNCLOBBER_GIT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master

printf 'my .bashrc\n'   > "$UNCLOBBER_WT/.bashrc"
printf 'my notes.txt\n' > "$UNCLOBBER_WT/notes.txt"

GIT_DIR="$UNCLOBBER_GIT" VCSH_BASE="$UNCLOBBER_WT" \
	"$HOME/.config/vcsh/hooks-available/pre-merge-unclobber"

check_eq    'pre-merge moves .bashrc with origin/HEAD' \
	'my .bashrc' "$(cat "$UNCLOBBER_WT/.bashrc.vcsh-unclobber" 2>/dev/null)"
check_eq    'pre-merge moves notes.txt with origin/HEAD' \
	'my notes.txt' "$(cat "$UNCLOBBER_WT/notes.txt.vcsh-unclobber" 2>/dev/null)"
check_not_exists 'pre-merge clears .bashrc'   "$UNCLOBBER_WT/.bashrc"
check_not_exists 'pre-merge clears notes.txt' "$UNCLOBBER_WT/notes.txt"

rm -f "$UNCLOBBER_WT/.bashrc" "$UNCLOBBER_WT/notes.txt" \
      "$UNCLOBBER_WT/.bashrc.vcsh-unclobber" "$UNCLOBBER_WT/notes.txt.vcsh-unclobber"
printf 'my .bashrc\n'   > "$UNCLOBBER_WT/.bashrc.vcsh-unclobber"
printf 'my notes.txt\n' > "$UNCLOBBER_WT/notes.txt.vcsh-unclobber"

GIT_DIR="$UNCLOBBER_GIT" VCSH_BASE="$UNCLOBBER_WT" \
	"$HOME/.config/vcsh/hooks-available/post-merge-unclobber"

check_eq    'post-merge restores .bashrc with origin/HEAD' \
	'my .bashrc' "$(cat "$UNCLOBBER_WT/.bashrc" 2>/dev/null)"
check_eq    'post-merge restores notes.txt with origin/HEAD' \
	'my notes.txt' "$(cat "$UNCLOBBER_WT/notes.txt" 2>/dev/null)"
check_not_exists 'no .bashrc.vcsh-unclobber after post-merge'   "$UNCLOBBER_WT/.bashrc.vcsh-unclobber"
check_not_exists 'no notes.txt.vcsh-unclobber after post-merge' "$UNCLOBBER_WT/notes.txt.vcsh-unclobber"

rm -rf "$UNCLOBBER_TEST"

# ── 4. pre-merge leaves HEAD-tracked and index-staged files alone ────────────

printf '\n=== 4. pre-merge-unclobber leaves HEAD-tracked and staged files alone ===\n'

STAGED_TEST=$(mktemp --directory /tmp/vcsh-staged-test.XXXXXX)
STAGED_WT="$STAGED_TEST/home"
STAGED_GIT="$STAGED_TEST/repo.git"
mkdir -p "$STAGED_WT"

git init --quiet --bare "$STAGED_GIT"
git --git-dir "$STAGED_GIT" fetch --quiet "$REMOTE" master:refs/remotes/origin/master >/dev/null 2>&1
git --git-dir "$STAGED_GIT" fetch --quiet "$REMOTE" feature:refs/remotes/origin/feature >/dev/null 2>&1
git --git-dir "$STAGED_GIT" update-ref refs/heads/master refs/remotes/origin/master
git --git-dir "$STAGED_GIT" symbolic-ref HEAD refs/heads/master
git --git-dir "$STAGED_GIT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/feature
rm -f "$STAGED_GIT/FETCH_HEAD"
GIT_DIR="$STAGED_GIT" GIT_WORK_TREE="$STAGED_WT" git read-tree HEAD
GIT_DIR="$STAGED_GIT" GIT_WORK_TREE="$STAGED_WT" git checkout-index --all --prefix="$STAGED_WT/" --force

# Stage .bashrc for deletion (in HEAD, absent from index) and stage new extra.txt (in index, absent from HEAD)
git --git-dir "$STAGED_GIT" --work-tree "$STAGED_WT" rm --cached -- .bashrc >/dev/null 2>&1
printf 'staged extra\n' > "$STAGED_WT/extra.txt"
git --git-dir "$STAGED_GIT" --work-tree "$STAGED_WT" add -- extra.txt

GIT_DIR="$STAGED_GIT" VCSH_BASE="$STAGED_WT" \
	"$HOME/.config/vcsh/hooks-available/pre-merge-unclobber"

check_not_exists 'HEAD-tracked .bashrc left alone despite staged deletion' "$STAGED_WT/.bashrc.vcsh-unclobber"
check_eq 'tracked .bashrc still on disk' yes "$([ -e "$STAGED_WT/.bashrc" ] && echo yes)"
check_not_exists 'index-staged extra.txt left alone' "$STAGED_WT/extra.txt.vcsh-unclobber"
check_eq 'staged extra.txt still on disk' 'staged extra' "$(cat "$STAGED_WT/extra.txt")"

rm -rf "$STAGED_TEST"

# ── 5. branch switch (checkout, co, switch, checkout -, from subdir) ─────────

printf '\n=== 5. branch switch (run-unclobber overlay) ===\n'
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout --quiet -- .bashrc notes.txt 'my café.txt' broken-link
git --git-dir "$GIT_DIR" fetch --quiet origin feature

# DWIM checkout from subdirectory
printf 'my extra.txt\n' > "$WORKTREE/extra.txt"
(cd "$WORKTREE/subdir" && vcsh run test-repo git checkout feature 2>&1)

check_eq    'extra.txt preserved after subdir checkout' 'my extra.txt' "$(cat "$WORKTREE/extra.txt")"
check_not_exists 'no extra.txt.vcsh-unclobber after subdir checkout' "$WORKTREE/extra.txt.vcsh-unclobber"
check_modified   'git sees extra.txt modified after checkout' 'extra.txt'

# Shorthand checkout + co alias + checkout -
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout --quiet -- extra.txt
vcsh test-repo checkout master 2>&1
printf 'my extra via co\n' > "$WORKTREE/extra.txt"
(cd "$WORKTREE/subdir" && vcsh test-repo co feature 2>&1)

check_eq    'extra.txt preserved via co alias from subdir' 'my extra via co' "$(cat "$WORKTREE/extra.txt")"
check_not_exists 'no extra.txt.vcsh-unclobber via co' "$WORKTREE/extra.txt.vcsh-unclobber"

git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout --quiet -- extra.txt
vcsh test-repo switch master 2>&1
printf 'my extra via dash\n' > "$WORKTREE/extra.txt"
vcsh test-repo checkout - 2>&1

check_eq    'extra.txt preserved via checkout -' 'my extra via dash' "$(cat "$WORKTREE/extra.txt")"
check_not_exists 'no extra.txt.vcsh-unclobber via checkout -' "$WORKTREE/extra.txt.vcsh-unclobber"

# ── 6. vcsh <repo> pull and p (single fetch + subdir) ────────────────────────

printf '\n=== 6. vcsh <repo> pull and p (single fetch + subdir) ===\n'

git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout --quiet -- extra.txt
vcsh test-repo checkout master 2>&1
git --git-dir "$GIT_DIR" config remote.origin.uploadpack "$UPLOAD_PACK"

WORK=$(mktemp --directory)
git clone --quiet "$REMOTE" "$WORK"
git -C "$WORK" checkout --quiet master
printf 'repo new.txt\n' > "$WORK/new.txt"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'master adds new.txt'
git -C "$WORK" push --quiet origin master
rm -rf "$WORK"

printf 'my new.txt\n' > "$WORKTREE/new.txt"
rm -f "$FETCH_LOG"
(cd "$WORKTREE/subdir" && vcsh test-repo pull 2>&1)

check_eq    'new.txt preserved after first pull from subdir' 'my new.txt' "$(cat "$WORKTREE/new.txt")"
check_not_exists 'no new.txt.vcsh-unclobber after pull' "$WORKTREE/new.txt.vcsh-unclobber"
check_modified   'git sees new.txt modified after pull' 'new.txt'
check_eq    'pull unclobber fetched only once' '1' "$(wc -l < "$FETCH_LOG" | tr -d ' ')"

# Aliased pull (vcsh <repo> p)
WORK=$(mktemp --directory)
git clone --quiet "$REMOTE" "$WORK"
git -C "$WORK" checkout --quiet master
printf 'repo aliased.txt\n' > "$WORK/aliased.txt"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'master adds aliased.txt'
git -C "$WORK" push --quiet origin master
rm -rf "$WORK"

printf 'my aliased.txt\n' > "$WORKTREE/aliased.txt"
rm -f "$FETCH_LOG"
vcsh test-repo p 2>&1

check_eq    'aliased.txt preserved after vcsh <repo> p' 'my aliased.txt' "$(cat "$WORKTREE/aliased.txt")"
check_not_exists 'no aliased.txt.vcsh-unclobber after p' "$WORKTREE/aliased.txt.vcsh-unclobber"
check_modified   'git sees aliased.txt modified after p' 'aliased.txt'
check_eq    'aliased pull fetched only once' '1' "$(wc -l < "$FETCH_LOG" | tr -d ' ')"

# ── 7. diverged pull --rebase + dirty tracked + untracked collision ──────────

printf '\n=== 7. diverged pull --rebase + dirty tracked + untracked ===\n'

git --git-dir "$GIT_DIR" config pull.rebase true
git --git-dir "$GIT_DIR" config rebase.autostash true
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout --quiet -- new.txt aliased.txt

# Local ahead commit
printf 'local only\n' > "$WORKTREE/local.txt"
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" add -- local.txt
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" -c user.email=t@t -c user.name=t commit --quiet --message 'local commit'

# Remote adds diverged.txt
WORK=$(mktemp --directory)
git clone --quiet "$REMOTE" "$WORK"
git -C "$WORK" checkout --quiet master
printf 'repo diverged\n' > "$WORK/diverged.txt"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'remote adds diverged.txt'
git -C "$WORK" push --quiet origin master
rm -rf "$WORK"

# Dirty tracked file + untracked colliding file
printf 'dirty notes\n'  > "$WORKTREE/notes.txt"
printf 'my diverged\n'  > "$WORKTREE/diverged.txt"
rm -f "$FETCH_LOG"
vcsh test-repo pull 2>&1

check_eq    'diverged.txt preserved after rebased pull' 'my diverged' "$(cat "$WORKTREE/diverged.txt")"
check_eq    'dirty tracked notes.txt preserved'         'dirty notes' "$(cat "$WORKTREE/notes.txt")"
check_eq    'local ahead commit replayed'               'local only'  "$(cat "$WORKTREE/local.txt")"
check_not_exists 'no diverged.txt.vcsh-unclobber'       "$WORKTREE/diverged.txt.vcsh-unclobber"
check_eq    'diverged pull fetched only once'           '1'           "$(wc -l < "$FETCH_LOG" | tr -d ' ')"

# Reset local ahead commit before subsequent tests
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" reset --hard --quiet origin/master

# ── 8. pull with tracked files locally modified ──────────────────────────────

printf '\n=== 8. pull with locally modified tracked files ===\n'

printf 'my .bashrc\n' > "$WORKTREE/.bashrc"

WORK=$(mktemp --directory)
git clone --quiet "$REMOTE" "$WORK"
git -C "$WORK" checkout --quiet master
printf 'repo .bashrc v2\n' > "$WORK/.bashrc"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'update .bashrc'
git -C "$WORK" push --quiet origin master
rm -rf "$WORK"

vcsh test-repo p 2>&1 || true

check_not_exists 'no .bashrc.vcsh-unclobber after tracked pull' "$WORKTREE/.bashrc.vcsh-unclobber"
check_modified   'git sees .bashrc modified after tracked pull' '.bashrc'
_stash_count=$(git --git-dir "$GIT_DIR" stash list 2>/dev/null | wc -l | tr -d ' ')
check_eq 'autostash preserved user changes' '1' "$_stash_count"

git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout HEAD -- .bashrc 2>/dev/null || true
git --git-dir "$GIT_DIR" stash drop --quiet 2>/dev/null || true

# ── 9. cleanup on failed operation after moving untracked file ───────────────

printf '\n=== 9. cleanup on failed operation after moving untracked file ===\n'

# .bashrc differs between master and feature; dirtying .bashrc causes checkout feature
# to fail even after untracked extra.txt has been moved to .vcsh-unclobber.
printf 'dirty .bashrc blocking checkout\n' > "$WORKTREE/.bashrc"
printf 'my untracked extra\n'              > "$WORKTREE/extra.txt"

vcsh test-repo checkout feature 2>&1 || true

check_eq 'HEAD stayed on master after failed checkout' 'master' \
	"$(git --git-dir "$GIT_DIR" symbolic-ref --short HEAD)"
check_eq 'untracked extra.txt restored after failed checkout' 'my untracked extra' \
	"$(cat "$WORKTREE/extra.txt")"
check_not_exists 'no extra.txt.vcsh-unclobber stranded after failed checkout' \
	"$WORKTREE/extra.txt.vcsh-unclobber"

git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" checkout HEAD -- .bashrc 2>/dev/null || true
rm -f "$WORKTREE/extra.txt"

# ── 10. pull with staged changes ─────────────────────────────────────────────

printf '\n=== 10. pull with staged changes (autostash drops index status) ===\n'

WORK=$(mktemp --directory)
git clone --quiet "$REMOTE" "$WORK"
git -C "$WORK" checkout --quiet master
printf 'repo staged-test.txt\n' > "$WORK/staged-test.txt"
git -C "$WORK" add .
git -C "$WORK" -c user.email=t@t -c user.name=t commit --quiet --message 'add staged-test.txt'
git -C "$WORK" push --quiet origin master
rm -rf "$WORK"

printf 'my staged .bashrc\n' > "$WORKTREE/.bashrc"
git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" add -- .bashrc

_staged_before=$(git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" diff --cached --name-only 2>/dev/null)
check_eq '.bashrc is staged before pull' '.bashrc' "$_staged_before"

vcsh test-repo pull 2>&1 || true

check_eq '.bashrc change preserved in working tree after pull' \
	'my staged .bashrc' "$(cat "$WORKTREE/.bashrc")"
_staged_after=$(git --git-dir "$GIT_DIR" --work-tree "$WORKTREE" diff --cached --name-only 2>/dev/null)
check_eq '.bashrc no longer staged after pull' '' "$_staged_after"

# ── Summary ──────────────────────────────────────────────────────────────────

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
