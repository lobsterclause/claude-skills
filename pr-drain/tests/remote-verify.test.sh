#!/bin/bash
# remote-verify.test.sh — pins #204: remote-verify.sh exits with the remote
# verify's code (it used to always exit 0), and ships only tracked files unless
# RV_INCLUDE_UNTRACKED=1 (a stray untracked file used to become tracked on the
# box and fail `format (tracked)`).
#
# A fake ssh (RV_SSH) stands in for the box: it extracts the shipped tar into
# $SHIP and answers the verify step with $FAKE_RC. Nothing leaves the machine.
#
# Red control (run 2026-11-21 against the pre-#204 script with an RV_SSH seam
# added): 3 of 8 fail ("exit code = 1 on failed verify", "untracked file
# not shipped", "log WARNs about the untracked file"). Pass-1 review cases
# (ssh path with a space, inherited RV_INCLUDE_UNTRACKED, unwritable .out):
# 8 of 10 fail against the first #205 commit. Pass-2 cases (early failure
# with unwritable .out, unopenable log, relative RV_SSH): 4 fail against the
# pass-1 fix commit. Pass-4 cases (stale .out after an image build, tar
# recursion, masked tar failure, FIFO log): checked red against c6d811c.
# Pass-5: submodule contents (red against b2c919e's --no-recursion).
# Pass-6: a submodule's untracked file (red against 4b38fbc).
# Pass-7: submodule WARN/opt-in, git listing failure, relative RV_OUT_DIR
# (red against 5807820).
# Pass-8: inactive submodule, nested repository note (red against fdfd5b1).
# Pass-9: symlinked submodule, submodule without a checkout, locale-safe
# WARN count (red against d831fdb); 98/97 early-failure codes.
# Pass-10: a file replacing a submodule, box cleanup on a local failure
# (red against 1ddd75f).
# Pass-11: submodule list for the box (red against 14e5587).
# Pass-13: the `shipped head= dirty=` line written after the stream (for
# issue-drain's stamp-remote-pass); no such line before it existed.
# Pass-12: the box's own git setup, run locally on the shipped tree: an
# empty submodule and force-tracked ignored files (red against d04df8c).
#
# Prune: the wiring cases fail 5 of 5 against f36105a (no prune); the
# docker-ps-failure case was red until rverify-prune.sh set pipefail. Review
# pass 1: prune-before-failed-setup and the re-created-folder case are red
# against 1346f7b.
# Host limits: thunderbird's cpuset (red against 2a20878).
# CPU limit and the wait for a quiet firebird: red against a6716d2.
# Usage: bash pr-drain/tests/remote-verify.test.sh   (exit 0 = all pass)
set -u
S=${PROBE_S:-"$(cd "$(dirname "$0")/../scripts" && pwd)"}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# Keep the caller's git config out (a global excludes file listing .vitest/
# would make the fixture's stray file ignored instead of untracked).
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CONFIG_HOME="$T/xdg"
fail=0
REAL_TAR=$(command -v tar); export REAL_TAR
exists() { if [ -f "$1" ]; then echo 0; else echo 1; fi; }
isdir() { if [ -d "$1" ]; then echo 0; else echo 1; fi; }
check() { # name expected actual
  if [ "$2" = "$3" ]; then echo "ok   $1 ($3)"; else echo "FAIL $1 expected $2 got $3"; fail=1; fi
}

# A committed repo with one tracked file and one untracked stray.
R="$T/repo"; mkdir -p "$R"
git -C "$R" init -q
echo tracked > "$R/a.txt"
git -C "$R" add a.txt
git -C "$R" -c user.email=t@t -c user.name=t commit -q -m init
mkdir -p "$R/pkg/.vitest/json" && echo '{}' > "$R/pkg/.vitest/json/output.json"

mkdir -p "$T/sp ace"
FSSH="$T/sp ace/fake-ssh" # a space in the path: RV_SSH must not be word-split
cat > "$FSSH" <<'FAKE'
#!/bin/bash
cmd="$*"
case "$cmd" in
  # The gate. GATE_SEQ is a file of answers, one per look, "<rc> <text>"; the
  # last one repeats. Without it the box is quiet.
  *"bash -s -- "*" rv-hold-"*) [ -n "${GATELOG:-}" ] && { echo "$cmd" >> "$GATELOG.args"; cat > "$GATELOG"; } || cat >/dev/null
    [ -n "${GATE_SEQ:-}" ] || { echo "load 1.00"; exit 0; }
    ans=$(head -n 1 "$GATE_SEQ")
    [ "$(wc -l < "$GATE_SEQ")" -gt 1 ] && { tail -n +2 "$GATE_SEQ" > "$GATE_SEQ.n"; mv "$GATE_SEQ.n" "$GATE_SEQ"; }
    echo "${ans#* }"; exit "${ans%% *}" ;;
  # HOLD_GONE: a file that, while it exists, says the hold has ended (once).
  # HOLD_DOCKER: run the check itself, with this directory's docker first.
  *"docker ps --format "*"grep -qx rv-hold-"*) [ -n "${HOLD_DOCKER:-}" ] && { PATH="$HOLD_DOCKER:$PATH" bash -c "$cmd"; exit; }
    [ -n "${HOLD_GONE:-}" ] && [ -f "$HOLD_GONE" ] && { rm "$HOLD_GONE"; exit 1; }; exit "${HOLD_CHECK_RC:-0}" ;;
  *"docker rm -f rv-hold-"*) [ -n "${HOLDLOG:-}" ] && echo "$cmd" >> "$HOLDLOG"; exit 0 ;;
  *"tar -xzf -"*) mkdir -p "$SHIP" && "$REAL_TAR" -xzf - -C "$SHIP"; rc=$?
    # EDIT_FILE: an edit made while the working copy streams.
    [ -n "${EDIT_FILE:-}" ] && echo edit >> "$EDIT_FILE"; exit $rc ;;
  *"git init -q"*) [ -n "${CMDLOG:-}" ] && printf '%s' "$cmd" > "$CMDLOG"; exit "$FAKE_RC" ;;
  *"mkdir -p $"*|*"mkdir -p /"*) [ -n "${SETUPLOG:-}" ] && echo "$cmd" > "$SETUPLOG"
    [ -n "${FAKE_SETUP_FAIL:-}" ] && exit 1; exit 0 ;;
  *"rm -rf /b/"*) [ -n "${RMLOG:-}" ] && echo cleanup >> "$RMLOG"; exit 0 ;;
  *"cat > "*"/gitlinks") if [ -n "${GITLINKS:-}" ]; then cat > "$GITLINKS"; else cat >/dev/null; fi; exit 0 ;;
  *"cat > "*"/tok.env") if [ -n "${TOKLOG:-}" ]; then cat > "$TOKLOG"; else cat >/dev/null; fi; exit 0 ;;
  *"docker build -q"*) cat >/dev/null; exit 0 ;;
  # The prune: record its arguments and the script it was sent.
  *"bash -s -- "*) if [ -n "${PRUNELOG:-}" ]; then echo "$cmd" > "$PRUNELOG.args"; cat > "$PRUNELOG"; else cat >/dev/null; fi
    [ -n "${FAKE_PRUNE_FAIL:-}" ] && exit 1; exit 0 ;;
  # Anything else is a remote command the tests don't know: fail loudly.
  *) echo "fake-ssh: unexpected command: $cmd" >&2; exit 60 ;;
esac
FAKE
chmod +x "$FSSH"

run() { # rc ship-dir [env...]
  local rc=$1 ship=$2; shift 2
  # Pin the knobs a caller's shell may have exported; cases override after.
  env -u RV_CPUS -u RV_WAIT_SECONDS -u RV_PACKAGES_TOKEN_FILE RV_NO_WAIT=0 \
    RV_INCLUDE_UNTRACKED=0 RV_BUILD_IMAGE=0 RV_GH_TOKEN=0 RV_SSH="$FSSH" RV_OUT_DIR="${OUTDIR:-$T/out}" SHIP="$ship" FAKE_RC="$rc" "$@" \
    bash "$S/remote-verify.sh" "${REPO:-$R}" probe "${BOX:-firebird}"
}

run 1 "$T/ship1"; check "exit code = 1 on failed verify" 1 $?
check ".out records the failure" "verify exit=1" "$(cat "$T/out/rv-probe.out")"
check "untracked file not shipped" 1 "$(exists "$T/ship1/pkg/.vitest/json/output.json")"
check "tracked file shipped" 0 "$(exists "$T/ship1/a.txt")"
grep -q "WARN: not shipping 1 untracked path" "$T/out/rverify-probe.log"; check "log WARNs about the untracked file" 0 $?

# Passing control: a script that always failed would pass the checks above.
run 0 "$T/ship2"; check "exit code = 0 on passed verify" 0 $?

run 0 "$T/ship3" RV_INCLUDE_UNTRACKED=1; check "opt-in run exits 0" 0 $?
check "RV_INCLUDE_UNTRACKED=1 ships untracked" 0 "$(exists "$T/ship3/pkg/.vitest/json/output.json")"

# Inherited knobs are pinned: an exported RV_INCLUDE_UNTRACKED=1 must not leak in.
RV_INCLUDE_UNTRACKED=1 run 0 "$T/ship4" >/dev/null
check "inherited RV_INCLUDE_UNTRACKED ignored" 1 "$(exists "$T/ship4/pkg/.vitest/json/output.json")"

# A passed verify whose .out cannot be written is not reported as success.
mkdir -p "$T/out5/rv-probe.out"
OUTDIR="$T/out5" run 0 "$T/ship5"; check "unwritable .out exits 94" 94 $?

# Same for an early failure: setup fails (98) and .out can't be written.
mkdir -p "$T/out6/rv-probe.out"
OUTDIR="$T/out6" FAKE_SETUP_FAIL=1 run 0 "$T/ship6" 2>/dev/null; check "early failure with unwritable .out exits 94" 94 $?

# The log can't be opened: fail with 93, not a stale status.
mkdir -p "$T/out7/rverify-probe.log"
OUTDIR="$T/out7" run 0 "$T/ship7" 2>/dev/null; check "unopenable log exits 93" 93 $?
check "unopenable log still writes .out" "verify exit=93" "$(cat "$T/out7/rv-probe.out")"

# A relative RV_SSH resolves from the caller's directory, not the worktree.
( cd "$T/sp ace" && env -u RV_PACKAGES_TOKEN_FILE GIT_CONFIG_GLOBAL=/dev/null RV_INCLUDE_UNTRACKED=0 RV_BUILD_IMAGE=0 RV_GH_TOKEN=0 RV_SSH=./fake-ssh RV_OUT_DIR="$T/out8" SHIP="$T/ship8" FAKE_RC=0 bash "$S/remote-verify.sh" "$R" probe firebird ); check "relative RV_SSH resolves from caller dir" 0 $?

# Image-build mode leaves an earlier verify's log alone.
echo keep > "$T/out8/rverify-probe.log"
env -u RV_PACKAGES_TOKEN_FILE RV_GH_TOKEN=0 RV_BUILD_IMAGE=1 RV_SSH="$FSSH" RV_OUT_DIR="$T/out8" bash "$S/remote-verify.sh" "$R" probe firebird >/dev/null
check "image build keeps the verify log" keep "$(cat "$T/out8/rverify-probe.log")"
check "image build removes a stale .out" 1 "$(exists "$T/out8/rv-probe.out")"

# Pass-4 cases. A repo whose working copy has drifted from git's list:
# b.txt deleted, and tracked file d replaced by a directory of untracked files.
R2="$T/repo2"; mkdir -p "$R2"
git -C "$R2" init -q
echo a > "$R2/a.txt"; echo b > "$R2/b.txt"; echo d > "$R2/d"; echo u > "$R2/u.txt"
git -C "$R2" add a.txt b.txt d u.txt
git -C "$R2" -c user.email=t@t -c user.name=t commit -q -m init
rm "$R2/b.txt" "$R2/d"; mkdir "$R2/d"; echo secret > "$R2/d/secret.txt"
REPO="$R2" run 0 "$T/ship10"; check "locally deleted tracked file doesn't fail the ship" 0 $?
check "untracked file under a dir that replaced a tracked file not shipped" 1 "$(exists "$T/ship10/d/secret.txt")"
check "other tracked files still shipped" 0 "$(exists "$T/ship10/a.txt")"

# A submodule checkout is still shipped whole.
S3="$T/sub"; mkdir -p "$S3"; git -C "$S3" init -q; echo s > "$S3/s.txt"
git -C "$S3" add s.txt; git -C "$S3" -c user.email=t@t -c user.name=t commit -q -m s
git -C "$R2" -c protocol.file.allow=always submodule -q add "$S3" vendor 2>/dev/null
git -C "$R2" -c user.email=t@t -c user.name=t commit -q -m sub
echo stray > "$R2/vendor/stray.txt"
REPO="$R2" run 0 "$T/ship13" >/dev/null
check "submodule contents shipped" 0 "$(exists "$T/ship13/vendor/s.txt")"
check "untracked file inside a submodule not shipped" 1 "$(exists "$T/ship13/vendor/stray.txt")"
# Pass-7: a submodule's untracked file is named in the WARN, and the opt-in
# ships it (both red against 5807820).
grep -qx "  vendor/stray.txt" "$T/out/rverify-probe.log"; check "WARN names an untracked file inside a submodule" 0 $?
REPO="$R2" run 0 "$T/ship14" RV_INCLUDE_UNTRACKED=1 >/dev/null
check "RV_INCLUDE_UNTRACKED=1 ships a submodule's untracked file" 0 "$(exists "$T/ship14/vendor/stray.txt")"

# Pass-7: a git listing failure is 99, in both modes (a corrupt submodule
# index makes the recursive listing fail; red against 5807820).
R3="$T/repo3"; cp -R "$R2" "$R3"; echo garbage > "$R3/.git/modules/vendor/index"
REPO="$R3" OUTDIR="$T/out15" run 0 "$T/ship15" >/dev/null; check "git listing failure exits 99" 99 $?
REPO="$R3" OUTDIR="$T/out16" run 0 "$T/ship16" RV_INCLUDE_UNTRACKED=1 >/dev/null; check "git listing failure exits 99 with the opt-in" 99 $?

# Pass-7: a relative RV_OUT_DIR puts the .out and the log beside each other
# under the caller's cwd, not inside the worktree.
mkdir -p "$T/cwd/rel"
(cd "$T/cwd" && OUTDIR=rel run 0 "$T/ship17" >/dev/null); check "relative RV_OUT_DIR run exits 0" 0 $?
check "relative RV_OUT_DIR .out under the caller's cwd" "verify exit=0" "$(cat "$T/cwd/rel/rv-probe.out" 2>/dev/null)"
check "relative RV_OUT_DIR log under the caller's cwd" 0 "$(exists "$T/cwd/rel/rverify-probe.log")"

# Pass-8: a checked-out submodule marked inactive is still shipped (git's
# --recurse-submodules skips it; red against fdfd5b1).
git -C "$R2" config submodule.vendor.active false
REPO="$R2" run 0 "$T/ship18" >/dev/null
check "inactive submodule contents shipped" 0 "$(exists "$T/ship18/vendor/s.txt")"
git -C "$R2" config --unset submodule.vendor.active

# Pass-8: a nested repository that isn't a submodule is named in the log
# when the opt-in can't ship it.
mkdir -p "$R2/local-repo"; git -C "$R2/local-repo" init -q; echo n > "$R2/local-repo/n.txt"
REPO="$R2" OUTDIR="$T/out19" run 0 "$T/ship19" RV_INCLUDE_UNTRACKED=1 >/dev/null
grep -q "not shipping local-repo/" "$T/out19/rverify-probe.log"; check "nested repository named in the log" 0 $?
rm -rf "$R2/local-repo"

# Pass-9: a symlink where a submodule belongs is refused (it used to ship the
# link target's checkout, here outside the worktree), and a submodule with no
# checkout is named in the log (red against d831fdb).
R4="$T/repo4"; cp -R "$R2" "$R4"; rm -rf "$R4/vendor"; ln -s "$S3" "$R4/vendor"
REPO="$R4" OUTDIR="$T/out20" run 0 "$T/ship20" >/dev/null; check "symlinked submodule exits 99" 99 $?
check "symlinked submodule's target not shipped" 1 "$(exists "$T/ship20/vendor/s.txt")"
grep -q "submodule vendor is a symlink" "$T/out20/rverify-probe.log"; check "symlinked submodule named in the log" 0 $?
R5="$T/repo5"; cp -R "$R2" "$R5"; rm -rf "$R5/vendor"; mkdir "$R5/vendor"
REPO="$R5" OUTDIR="$T/out21" run 0 "$T/ship21" >/dev/null; check "submodule without a checkout still exits 0" 0 $?
grep -q "note: submodule vendor has no checkout" "$T/out21/rverify-probe.log"; check "submodule without a checkout named in the log" 0 $?

# Pass-14: an uninitialised submodule leaves git status clean but its contents
# never ship; the shipped line counts it (unshipped=), for stamp-remote-pass.
R7="$T/repo7"; mkdir -p "$R7"; git -C "$R7" init -q; echo t > "$R7/a.txt"
git -C "$R7" add a.txt
git -C "$R7" update-index --add --cacheinfo 160000,"$(git -C "$S3" rev-parse HEAD)",vendor
git -C "$R7" -c user.email=t@t -c user.name=t commit -q -m gitlink
H7=$(git -C "$R7" rev-parse HEAD)
mkdir "$R7/vendor"
REPO="$R7" OUTDIR="$T/out27" run 0 "$T/ship27" >/dev/null
check "uninitialised submodule: git status is clean" "host=firebird head=$H7 dirty=0" "$(sed -n 1p "$T/out27/rverify-probe.log")"
check "uninitialised submodule counted" "shipped head=$H7 dirty=0 unshipped=1" "$(grep '^shipped head=' "$T/out27/rverify-probe.log")"
rmdir "$R7/vendor"
REPO="$R7" OUTDIR="$T/out28" run 0 "$T/ship28" >/dev/null
check "missing submodule directory counted" 1 "$(grep -c '^shipped head=.* unshipped=1$' "$T/out28/rverify-probe.log")"

# Pass-11: the box is told which checked-out submodules to keep as gitlinks,
# innermost first (red against 14e5587).
S4="$T/inner"; mkdir -p "$S4"; git -C "$S4" init -q; echo i > "$S4/i.txt"
git -C "$S4" add i.txt; git -C "$S4" -c user.email=t@t -c user.name=t commit -q -m i
R8="$T/repo8"; cp -R "$R2" "$R8"
git -C "$R8/vendor" -c protocol.file.allow=always submodule -q add "$S4" deep 2>/dev/null
git -C "$R8/vendor" -c user.email=t@t -c user.name=t commit -q -m deep
REPO="$R8" OUTDIR="$T/out26" GITLINKS="$T/gl26" run 0 "$T/ship26" >/dev/null; check "nested submodules run exits 0" 0 $?
check "gitlinks list, innermost first" "vendor/deep|vendor|" "$(tr '\0' '|' < "$T/gl26" 2>/dev/null)"

# Pass-12: run the box's git setup itself on the shipped tree. An empty
# submodule ships no files, and a tracked file matching a .gitignore must
# stay tracked, in a submodule and at the top (red against d04df8c).
S5="$T/empty"; mkdir -p "$S5"; git -C "$S5" init -q
git -C "$S5" -c user.email=t@t -c user.name=t commit -q --allow-empty -m e
R9="$T/repo9"; cp -R "$R8" "$R9"
git -C "$R9" -c protocol.file.allow=always submodule -q add "$S5" empty 2>/dev/null
echo '*.log' > "$R9/vendor/.gitignore"; echo k > "$R9/vendor/keep.log"
git -C "$R9/vendor" add .gitignore; git -C "$R9/vendor" add -f keep.log
git -C "$R9/vendor" -c user.email=t@t -c user.name=t commit -q -m keep
echo '*.tmp' > "$R9/.gitignore"; echo t > "$R9/top.tmp"
git -C "$R9" add .gitignore vendor; git -C "$R9" add -f top.tmp
git -C "$R9" -c user.email=t@t -c user.name=t commit -q -m top
REPO="$R9" OUTDIR="$T/out27" GITLINKS="$T/gl27" CMDLOG="$T/cmd27" run 0 "$T/ship27" >/dev/null
check "box setup run exits 0" 0 $?
inner=$(sed -E "s/.*bash -c '//; s/ mkdir -p \/tmp\/bin.*//" "$T/cmd27" 2>/dev/null | sed "s|/m/gitlinks|$T/gl27|")
(cd "$T/ship27" && GIT_CONFIG_GLOBAL="$T/boxgitconfig" bash -c "$inner") >/dev/null 2>&1
check "box git setup succeeds with an empty submodule" 0 $?
check "empty submodule is a gitlink on the box" 160000 "$(git -C "$T/ship27" ls-files -s empty 2>/dev/null | cut -c1-6)"
check "nested submodule stays a gitlink" 160000 "$(git -C "$T/ship27/vendor" ls-files -s deep 2>/dev/null | cut -c1-6)"
check "ignored file tracked in a submodule stays tracked" keep.log "$(git -C "$T/ship27/vendor" ls-files keep.log 2>/dev/null)"
check "ignored file tracked at the top stays tracked" top.tmp "$(git -C "$T/ship27" ls-files top.tmp 2>/dev/null)"

# Pass-10: a file that replaced a submodule (unstaged) is shipped as itself
# (red against 1ddd75f).
R7="$T/repo7"; cp -R "$R2" "$R7"; rm -rf "$R7/vendor"; echo f > "$R7/vendor"
REPO="$R7" OUTDIR="$T/out25" run 0 "$T/ship25" >/dev/null; check "file replacing a submodule exits 0" 0 $?
check "file replacing a submodule shipped" 0 "$(exists "$T/ship25/vendor")"

# Pass-9: a filename that isn't valid in the caller's locale can't hide the
# untracked WARN (BSD tr stopped on it). Needs a non-UTF-8 locale installed.
if locale -a 2>/dev/null | grep -qx 'ja_JP.SJIS'; then
  R6="$T/repo6"; cp -R "$R" "$R6"; rm -rf "$R6/pkg"; touch "$R6/$(printf '\342\230\203')"
  REPO="$R6" OUTDIR="$T/out22" run 0 "$T/ship22" LC_ALL=ja_JP.SJIS >/dev/null
  grep -q "WARN: not shipping 1 untracked path" "$T/out22/rverify-probe.log"; check "WARN survives a filename invalid in the locale" 0 $?
else
  echo "skip WARN survives a filename invalid in the locale (no ja_JP.SJIS locale)"
fi

# Pass-9: early failures with a writable .out record their own code: 98 when
# the box setup fails, 97 when the worktree can't be entered.
OUTDIR="$T/out23" FAKE_SETUP_FAIL=1 run 0 "$T/ship23" >/dev/null; check "box setup failure exits 98" 98 $?
check "box setup failure .out" "verify exit=98" "$(cat "$T/out23/rv-probe.out" 2>/dev/null)"
REPO="$T/no-such-worktree" OUTDIR="$T/out24" run 0 "$T/ship24" >/dev/null 2>&1; check "missing worktree exits 97" 97 $?
check "missing worktree .out" "verify exit=97" "$(cat "$T/out24/rv-probe.out" 2>/dev/null)"

# A local tar failure is 99, not masked by ssh's 0. A tar stub that writes a
# good stream and then exits 2 keeps this independent of file permissions.
mkdir -p "$T/badtar"
printf '#!/bin/bash\n"%s" "$@"; exit 2\n' "$REAL_TAR" > "$T/badtar/tar"; chmod +x "$T/badtar/tar"
REPO="$R2" OUTDIR="$T/out11" RMLOG="$T/rm11" run 0 "$T/ship11" PATH="$T/badtar:$PATH"; check "local tar failure exits 99" 99 $?
# Pass-10: and the box copy is still cleaned up (red against 1ddd75f).
check "local tar failure cleans the box" cleanup "$(cat "$T/rm11" 2>/dev/null)"

# A FIFO log is opened once: a reader that stops at the first EOF still gets
# the whole run, and the script finishes instead of blocking on a second open.
mkdir -p "$T/out12"; mkfifo "$T/out12/rverify-probe.log"
cat "$T/out12/rverify-probe.log" > "$T/fifo.txt" & rpid=$!
# env execs bash, so $pid is the verifier itself.
env -u RV_PACKAGES_TOKEN_FILE RV_INCLUDE_UNTRACKED=0 RV_BUILD_IMAGE=0 RV_GH_TOKEN=0 RV_SSH="$FSSH" RV_OUT_DIR="$T/out12" SHIP="$T/ship12" FAKE_RC=0 \
  bash "$S/remote-verify.sh" "$R" probe firebird & pid=$!
for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$pid" 2>/dev/null; then kill "$pid" "$rpid" 2>/dev/null; wait "$pid" "$rpid" 2>/dev/null; check "FIFO log run finishes" finished hung
else wait "$pid"; check "FIFO log run finishes" 0 $?; fi
# Reap the reader before reading what it wrote (bounded: kill if it lingers).
for _ in $(seq 1 50); do kill -0 "$rpid" 2>/dev/null || break; sleep 0.1; done
kill "$rpid" 2>/dev/null; wait "$rpid" 2>/dev/null
grep -q "remote rc=0" "$T/fifo.txt"; check "FIFO reader saw the whole log" 0 $?

# Pass-13: after the stream the script records what was shipped, computed like
# the header, so a stamp cannot be written for a tree that changed meanwhile.
R13="$T/repo13"; mkdir -p "$R13"
git -C "$R13" init -q
echo tracked > "$R13/a.txt"
git -C "$R13" add a.txt
git -C "$R13" -c user.email=t@t -c user.name=t commit -q -m init
H13=$(git -C "$R13" rev-parse HEAD)
REPO="$R13" OUTDIR="$T/out13" run 0 "$T/ship13b"; check "clean run exits 0" 0 $?
check "log has the header first" "host=firebird head=$H13 dirty=0" "$(sed -n 1p "$T/out13/rverify-probe.log")"
check "log has one shipped line" 1 "$(grep -c '^shipped head=' "$T/out13/rverify-probe.log")"
check "shipped line says head, dirty=0 and unshipped=0" "shipped head=$H13 dirty=0 unshipped=0" "$(grep '^shipped head=' "$T/out13/rverify-probe.log")"
# An edit made while the stream runs shows in the shipped line, not the header.
REPO="$R13" OUTDIR="$T/out14" run 0 "$T/ship14b" EDIT_FILE="$R13/a.txt"; check "edit during stream: run still exits 0" 0 $?
check "edit during stream: header dirty=0" "host=firebird head=$H13 dirty=0" "$(sed -n 1p "$T/out14/rverify-probe.log")"
check "edit during stream: shipped line dirty=1" "shipped head=$H13 dirty=1 unshipped=0" "$(grep '^shipped head=' "$T/out14/rverify-probe.log")"
git -C "$R13" checkout -q a.txt
# A failed ship writes no shipped line.
REPO="$R2" OUTDIR="$T/out15" run 0 "$T/ship15" PATH="$T/badtar:$PATH" >/dev/null
check "failed ship has no shipped line" 0 "$(grep -c '^shipped head=' "$T/out15/rverify-probe.log")"

# Pass-15: a sparse checkout reads clean while tracked files are absent from
# the working copy (skip-worktree), so they never ship: the shipped line counts
# them, but not a file that was deleted locally (git status reports that one).
R16="$T/repo16"; mkdir -p "$R16/a" "$R16/b"; git -C "$R16" init -q
echo x > "$R16/a/x"; echo y > "$R16/b/y"; echo t > "$R16/top"
git -C "$R16" add -A
git -C "$R16" -c user.email=t@t -c user.name=t commit -q -m sparse
git -C "$R16" sparse-checkout set --no-cone a
H16=$(git -C "$R16" rev-parse HEAD)
REPO="$R16" OUTDIR="$T/out40" run 0 "$T/ship40" >/dev/null
check "sparse checkout: git status is clean" "host=firebird head=$H16 dirty=0" "$(sed -n 1p "$T/out40/rverify-probe.log")"
check "sparse checkout: absent tracked files counted" "shipped head=$H16 dirty=0 unshipped=2" "$(grep '^shipped head=' "$T/out40/rverify-probe.log")"
check "sparse checkout: the checked-out file still ships" 0 "$(exists "$T/ship40/a/x")"
# Control: a locally deleted tracked file is dirty, and not unshipped.
rm "$R16/a/x"
REPO="$R16" OUTDIR="$T/out41" run 0 "$T/ship41" >/dev/null; check "sparse checkout with a deleted file exits 0" 0 $?
check "deleted tracked file is dirty, not unshipped" "shipped head=$H16 dirty=1 unshipped=2" "$(grep '^shipped head=' "$T/out41/rverify-probe.log")"
REPO="$R2" OUTDIR="$T/out42" run 0 "$T/ship42" >/dev/null
check "ordinary deleted tracked file is not unshipped" 1 "$(grep -c '^shipped head=.* unshipped=0$' "$T/out42/rverify-probe.log")"

# Pass-6: a submodule configured ignore=dirty or ignore=all (or a global
# diff.ignoreSubmodules) makes plain `git status` read clean while a modified
# tracked file inside it is shipped; dirty must count it.
R17="$T/repo17"; S17="$T/sub17"; mkdir -p "$R17" "$S17"
git -C "$S17" init -q; echo s > "$S17/s.txt"; git -C "$S17" add s.txt
git -C "$S17" -c user.email=t@t -c user.name=t commit -q -m s
git -C "$R17" init -q; echo a > "$R17/a.txt"; git -C "$R17" add a.txt
git -C "$R17" -c protocol.file.allow=always submodule -q add "$S17" vendor 2>/dev/null
git -C "$R17" -c user.email=t@t -c user.name=t commit -q -m sub
H17=$(git -C "$R17" rev-parse HEAD)
echo changed > "$R17/vendor/s.txt"
for mode in dirty all; do
  git -C "$R17" config submodule.vendor.ignore $mode
  REPO="$R17" OUTDIR="$T/out50$mode" run 0 "$T/ship50$mode" >/dev/null
  check "submodule ignore=$mode: header counts the modified file" "host=firebird head=$H17 dirty=1" "$(sed -n 1p "$T/out50$mode/rverify-probe.log")"
  check "submodule ignore=$mode: shipped line counts it" "shipped head=$H17 dirty=1 unshipped=0" "$(grep '^shipped head=' "$T/out50$mode/rverify-probe.log")"
done
git -C "$R17" config --unset submodule.vendor.ignore
git -C "$R17" config diff.ignoreSubmodules all
REPO="$R17" OUTDIR="$T/out50g" run 0 "$T/ship50g" >/dev/null
check "diff.ignoreSubmodules=all: header counts the modified file" "host=firebird head=$H17 dirty=1" "$(sed -n 1p "$T/out50g/rverify-probe.log")"

# Automatic cleanup of folders an earlier, cut-off run left on the box.
OUTDIR="$T/out90" PRUNELOG="$T/prune90" run 0 "$T/ship90" >/dev/null; check "prune run: verify exits 0" 0 $?
check "prune gets base, image and minutes" "bash -s -- /srv/ci/work/rverify kma-verify:22-java 360" "$(cat "$T/prune90.args")"
cmp -s "$T/prune90" "$S/rverify-prune.sh"; check "prune is sent rverify-prune.sh" 0 $?
OUTDIR="$T/out91" PRUNELOG="$T/prune91" RV_PRUNE_HOURS=2 run 0 "$T/ship91" >/dev/null
check "RV_PRUNE_HOURS sets the age" "bash -s -- /srv/ci/work/rverify kma-verify:22-java 120" "$(cat "$T/prune91.args")"
OUTDIR="$T/out92" FAKE_PRUNE_FAIL=1 run 0 "$T/ship92" >/dev/null; check "failed prune: verify still exits 0" 0 $?
grep -q "WARN: pruning old verify folders on firebird failed" "$T/out92/rverify-probe.log"; check "failed prune is logged" 0 $?
# The prune comes before setup, so a box too full for setup still gets it.
OUTDIR="$T/out94" PRUNELOG="$T/prune94" FAKE_SETUP_FAIL=1 run 0 "$T/ship94" >/dev/null; check "setup failure exits 98" 98 $?
check "prune ran before the failed setup" 0 "$(exists "$T/prune94.args")"
OUTDIR="$T/out96" SETUPLOG="$T/setup96" run 0 "$T/ship96" >/dev/null
check "setup runs under the box lock" "mkdir -p /srv/ci/work/rverify && flock /srv/ci/work/rverify sh -c 'docker run --rm -v /srv/ci/work/rverify:/b kma-verify:22-java rm -rf /b/probe; mkdir -p /srv/ci/work/rverify/probe/w /srv/ci/work/rverify/probe/tmp'" "$(cat "$T/setup96")"
OUTDIR="$T/out97" RV_PRUNE_HOURS=0 run 0 "$T/ship97" 2>/dev/null; check "RV_PRUNE_HOURS=0 exits 2" 2 $?
OUTDIR="$T/out95" RV_PRUNE_HOURS=99999 run 0 "$T/ship95" 2>/dev/null; check "oversized RV_PRUNE_HOURS exits 2" 2 $?
mkdir -p "$T/out93"; echo "verify exit=0" > "$T/out93/rv-probe.out"
OUTDIR="$T/out93" RV_PRUNE_HOURS=6h run 0 "$T/ship93" 2>/dev/null; check "bad RV_PRUNE_HOURS exits 2" 2 $?
check "bad RV_PRUNE_HOURS replaces an old .out" "verify exit=2" "$(cat "$T/out93/rv-probe.out")"

# rverify-prune.sh itself, run locally with a stub docker: `docker ps` lists
# one container, `docker inspect` prints the mounts in $MOUNTS, `docker run`
# does the rm -rf as the real image would.
PB="$T/prunebox"; mkdir -p "$PB/bin" "$PB/base"
cat > "$PB/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
  ps) [ -n "${DOCKER_PS_FAIL:-}" ] && exit 1; echo c1 ;;
  inspect) printf '%s\n' "$MOUNTS" ;;
  # run: the in-container script runs locally with /b pointed at the volume.
  run) shift; while [ "$1" != sh ]; do [ "$1" = -v ] && { shift; vol=${1%%:*}; }; shift; done
    script=${3//\/b/$vol}; shift 3
    [ -f "$PB/locked" ] || { echo "docker run without the lock" >&2; exit 71; }
    sh -c "$script" "$@" ;;
  *) exit 70 ;;
esac
STUB
chmod +x "$PB/bin/docker"
# flock (absent on macOS) records that the lock was taken; find can be made
# to fail.
# shellcheck disable=SC2016 # expands in the stub, not here
printf '#!/bin/bash\ntouch "$PB/locked"\n' > "$PB/bin/flock"
# shellcheck disable=SC2016
printf '#!/bin/bash\n[ -n "${FIND_FAIL:-}" ] && exit 1\nexec /usr/bin/find "$@"\n' > "$PB/bin/find"
chmod +x "$PB/bin/flock" "$PB/bin/find"
export PB
prune_case() { # mounts minutes
  rm -rf "$PB/base" "$PB/locked"; mkdir -p "$PB/base/old" "$PB/base/live/w" "$PB/base/new" "$PB/base/odd name"
  touch -t 202601010000 "$PB/base/old" "$PB/base/live" "$PB/base/odd name"
  PATH="$PB/bin:$PATH" MOUNTS="$1" bash "$S/rverify-prune.sh" "$PB/base" img "$2"
}
prune_case "$PB/base/live" 360 >/dev/null; check "prune exits 0" 0 $?
check "old folder removed" 1 "$(isdir "$PB/base/old")"
check "old folder with a space removed" 1 "$(isdir "$PB/base/odd name")"
check "mounted old folder kept" 0 "$(isdir "$PB/base/live")"
check "new folder kept" 0 "$(isdir "$PB/base/new")"
# Control: the same tree with nothing mounted loses the live folder too, so
# the check above is the mount skip and not something else keeping it.
prune_case "" 360 >/dev/null
check "control: unmounted old folder removed" 1 "$(isdir "$PB/base/live")"
# A mount of a subfolder protects its parent; a sibling name prefix does not.
prune_case "$PB/base/live/w
$PB/base/liveX" 360 >/dev/null
check "mount of a subfolder keeps the folder" 0 "$(isdir "$PB/base/live")"
prune_case "$PB/base/livefoo" 360 >/dev/null
check "a mount whose name starts with the folder's does not keep it" 1 "$(isdir "$PB/base/live")"
# The prune removes only under the box lock that setup also takes (the stub
# docker refuses to run without it), and the lock file is not pruned.
check "prune takes the lock before removing" 0 "$(exists "$PB/locked")"
check "the lock leaves no file in the base dir" 1 "$(exists "$PB/base/.rv.lock")"
# A failed listing is a failed prune, not "nothing to remove".
rm -rf "$PB/base" "$PB/locked"; mkdir -p "$PB/base/old"; touch -t 202601010000 "$PB/base/old"
PATH="$PB/bin:$PATH" FIND_FAIL=1 MOUNTS='' bash "$S/rverify-prune.sh" "$PB/base" img 360 2>/dev/null
check "find failure exits 1" 1 $?
check "find failure removes nothing" 0 "$(isdir "$PB/base/old")"
PATH="$PB/bin:$PATH" MOUNTS='' bash "$S/rverify-prune.sh" "$PB/base" img 0 2>/dev/null
check "prune refuses age 0" 2 $?
# docker ps failing must remove nothing: no list, no proof a folder is free.
rm -rf "$PB/base"; mkdir -p "$PB/base/old"; touch -t 202601010000 "$PB/base/old"
PATH="$PB/bin:$PATH" DOCKER_PS_FAIL=1 MOUNTS='' bash "$S/rverify-prune.sh" "$PB/base" img 360 2>/dev/null
check "docker ps failure exits 1" 1 $?
check "docker ps failure removes nothing" 0 "$(isdir "$PB/base/old")"

# Host limits: a verify on thunderbird stays on the CPU and memory whose
# sticks are healthy; firebird is not pinned.
limits() { grep -o -- 'docker run --rm --cpus[^/]*--user' "$1" | sed 's/ *--user$//; s/^docker run --rm //'; }
BOX=thunderbird run 0 "$T/ship-tb" CMDLOG="$T/cmd-tb" >/dev/null 2>&1
check "thunderbird is pinned to its first half" "--cpus=14 --memory=12g --cpuset-cpus=0-7,16-23 --cpuset-mems=0" "$(limits "$T/cmd-tb")"
run 0 "$T/ship-fb" CMDLOG="$T/cmd-fb" >/dev/null 2>&1
check "firebird gets 6 CPUs and is not pinned" "--cpus=6 --memory=16g" "$(limits "$T/cmd-fb")"

# RV_CPUS: a whole number from 1 to 32, on either box.
for n in 1 9 10 32; do
  run 0 "$T/ship-c" CMDLOG="$T/cmd-c" RV_CPUS=$n >/dev/null 2>&1
  check "RV_CPUS=$n is used" "--cpus=$n --memory=16g" "$(limits "$T/cmd-c")"
done
BOX=thunderbird run 0 "$T/ship-c" CMDLOG="$T/cmd-c" RV_CPUS=8 >/dev/null 2>&1
check "RV_CPUS works on thunderbird" "--cpus=8 --memory=12g --cpuset-cpus=0-7,16-23 --cpuset-mems=0" "$(limits "$T/cmd-c")"
for n in 0 33 06 6.5 -1 100 "6 --privileged" abc; do
  rm -f "$T/cmd-c"
  run 0 "$T/ship-c" CMDLOG="$T/cmd-c" RV_CPUS="$n" >/dev/null 2>&1; check "RV_CPUS='$n' exits 2" 2 $?
  check "RV_CPUS='$n' starts nothing" 1 "$(exists "$T/cmd-c")"
done
check "bad RV_CPUS .out" "verify exit=2" "$(cat "$T/out/rv-probe.out")"

# The wait for a quiet firebird. A stub sleep records the pauses.
HRE='rv-hold-probe-[0-9]+-[0-9]+'
mkdir -p "$T/nosleep"
# shellcheck disable=SC2016 # expands in the stub, not here
printf '#!/bin/bash\necho "$1" >> "$SLEEPLOG"\n' > "$T/nosleep/sleep"; chmod +x "$T/nosleep/sleep"
printf '75 load 63.10, needs below 20\n75 running: rv-other\n0 load 4.20\n' > "$T/seq1"
OUTDIR="$T/outw1" run 0 "$T/shipw1" GATE_SEQ="$T/seq1" GATELOG="$T/gate1" HOLDLOG="$T/hold1" SLEEPLOG="$T/sleep1" PATH="$T/nosleep:$PATH"
check "busy then quiet: verify runs and exits 0" 0 $?
W="$T/outw1/rverify-probe.log"
check "looked three times" 3 "$(grep -c . "$T/gate1.args")"
check "paused 30s between looks" "30 30" "$(tr '\n' ' ' < "$T/sleep1" | sed 's/ $//')"
check "gate arguments, with a time limit" "timeout -k 5 90 bash -s -- /srv/ci/work/rverify kma-verify:22-java HOLD 20" "$(head -n 1 "$T/gate1.args" | sed -E "s/$HRE/HOLD/")"
cmp -s "$T/gate1" "$S/rverify-gate.sh"; check "gate is sent rverify-gate.sh" 0 $?
grep -q "^waiting for firebird: load 63.10, needs below 20 (up to" "$W"; check "log names the load" 0 $?
grep -q "^waiting for firebird: running: rv-other (up to" "$W"; check "log names the other verify" 0 $?
grep -q "^firebird is quiet (load 4.20)" "$W"; check "log says when it got quiet" 0 $?
check "the header is still the first line" "host=firebird" "$(sed -n '1s/ .*//p' "$W")"
check "the hold is dropped once" "timeout -k 5 30 docker rm -f HOLD" "$(sed -E "s/$HRE/HOLD/" "$T/hold1")"
check "the dropped hold is the one taken" "$(grep -oE "$HRE" "$T/gate1.args" | sort -u)" "$(grep -oE "$HRE" "$T/hold1")"

echo "75 load 63.10, needs below 20" > "$T/seq2"
OUTDIR="$T/outw2" run 0 "$T/shipw2" GATE_SEQ="$T/seq2" RV_WAIT_SECONDS=0 SETUPLOG="$T/setupw2" HOLDLOG="$T/hold2" 2> "$T/err2"
check "never quiet exits 95" 95 $?
check "never quiet .out" "verify exit=95" "$(cat "$T/outw2/rv-probe.out")"
grep -q "firebird never got quiet in 0s (load 63.10" "$T/outw2/rverify-probe.log"; check "never quiet: the log says so" 0 $?
grep -q "firebird never got quiet in 0s (load 63.10" "$T/err2"; check "never quiet: the caller's stderr says so" 0 $?
check "never quiet: nothing is set up on the box" 1 "$(exists "$T/setupw2")"
check "never quiet: no hold to drop" 1 "$(exists "$T/hold2")"
# A real, short wait ends too (no stub sleep).
OUTDIR="$T/outw3" run 0 "$T/shipw3" GATE_SEQ="$T/seq2" RV_WAIT_SECONDS=2 2>/dev/null; check "the wait is bounded" 95 $?

echo "255 " > "$T/seq4"
OUTDIR="$T/outw4" run 0 "$T/shipw4" GATE_SEQ="$T/seq4" GATELOG="$T/gate4" SLEEPLOG="$T/sleep4" PATH="$T/nosleep:$PATH"; check "a box that can't be checked exits 98" 98 $?
check "after three looks" 3 "$(grep -c . "$T/gate4.args")"
echo "255 " > "$T/seq8"
OUTDIR="$T/outw8" run 0 "$T/shipw8" GATE_SEQ="$T/seq8" RV_WAIT_SECONDS=0 2>/dev/null; check "unreachable with no time left is 98, not 95" 98 $?

# The hold ended before the verify could start (a laptop that slept).
touch "$T/gone9"
OUTDIR="$T/outw9" run 0 "$T/shipw9" HOLD_GONE="$T/gone9" GATELOG="$T/gate9"; check "ended hold: verify still runs" 0 $?
check "ended hold: the box is checked again" 2 "$(grep -c . "$T/gate9.args")"
touch "$T/gone10"; printf '0 load 1.00\n75 running: rv-other\n' > "$T/seq10"
OUTDIR="$T/outw10" run 0 "$T/shipw10" HOLD_GONE="$T/gone10" GATE_SEQ="$T/seq10" RV_WAIT_SECONDS=0 CMDLOG="$T/cmd10" RMLOG="$T/rm10" 2>/dev/null
check "ended hold on a busy box exits 95" 95 $?
check "ended hold on a busy box: no verify" 1 "$(exists "$T/cmd10")"
check "ended hold on a busy box: the box is cleaned" cleanup "$(cat "$T/rm10" 2>/dev/null)"
OUTDIR="$T/outw11" run 0 "$T/shipw11" HOLD_CHECK_RC=255 GATELOG="$T/gate11"; check "a failed hold check goes on" 0 $?
check "a failed hold check doesn't look again" 1 "$(grep -c . "$T/gate11.args")"
# The check as the box runs it: only a list without the hold means it ended.
mkdir -p "$T/hd"; export HDLOG="$T/hd/names"
printf '#!/bin/bash\nshift 3; exec "$@"\n' > "$T/hd/timeout"
# shellcheck disable=SC2016 # expands in the stub, not here
printf '#!/bin/bash\n[ -f "$HDLOG" ] || exit 1\ncat "$HDLOG"\n[ -z "${HD_LIVE:-}" ] || grep -oE "rv-hold-probe-[0-9]+-[0-9]+" "$HD_LIVE"\n' > "$T/hd/docker"
chmod +x "$T/hd/timeout" "$T/hd/docker"
OUTDIR="$T/outw12" run 0 "$T/shipw12" HOLD_DOCKER="$T/hd" GATELOG="$T/gate12"; check "docker ps failing at the hold check goes on" 0 $?
check "docker ps failing is not an ended hold" 1 "$(grep -c . "$T/gate12.args")"
echo web > "$HDLOG"
OUTDIR="$T/outw13" run 0 "$T/shipw13" HOLD_DOCKER="$T/hd" HD_LIVE="$T/gate13.args" GATELOG="$T/gate13"
check "a live hold is recognised" 1 "$(grep -c . "$T/gate13.args")"
OUTDIR="$T/outw14" run 0 "$T/shipw14" HOLD_DOCKER="$T/hd" GATELOG="$T/gate14"
check "a list without the hold is an ended hold" 2 "$(grep -c . "$T/gate14.args")"

OUTDIR="$T/outw5" run 0 "$T/shipw5" GATE_SEQ="$T/seq2" GATELOG="$T/gate5" RV_NO_WAIT=1; check "RV_NO_WAIT=1 runs on a busy box" 0 $?
check "RV_NO_WAIT=1 does not look" 1 "$(exists "$T/gate5.args")"
grep -q "^RV_NO_WAIT=1: not checking" "$T/outw5/rverify-probe.log"; check "RV_NO_WAIT=1 is logged" 0 $?
BOX=thunderbird OUTDIR="$T/outw6" run 0 "$T/shipw6" GATE_SEQ="$T/seq2" GATELOG="$T/gate6"; check "thunderbird does not wait" 0 $?
check "thunderbird is not checked" 1 "$(exists "$T/gate6.args")"
OUTDIR="$T/outw7" FAKE_SETUP_FAIL=1 run 0 "$T/shipw7" HOLDLOG="$T/hold7" >/dev/null; check "setup failure after the gate exits 98" 98 $?
check "a failed setup drops the hold" 1 "$(grep -cE "docker rm -f $HRE\$" "$T/hold7" 2>/dev/null)"
for n in -1 1h 08 86401 100000; do
  run 0 "$T/ship-c" RV_WAIT_SECONDS="$n" >/dev/null 2>&1; check "RV_WAIT_SECONDS=$n exits 2" 2 $?
done

# rverify-gate.sh itself, with stub docker and flock and a fake load file.
GB="$T/gatebox"; mkdir -p "$GB/bin"; export GB
cat > "$GB/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
  ps) [ -n "${DOCKER_PS_FAIL:-}" ] && exit 1; printf '%s\n' "$NAMES" ;;
  run) [ -f "$GB/locked" ] || exit 71
    [ -n "${DOCKER_RUN_FAIL:-}" ] && exit 125; echo "$*" > "$GB/run" ;;
  *) exit 70 ;;
esac
STUB
# shellcheck disable=SC2016 # expands in the stub, not here
printf '#!/bin/bash\n[ -z "${FLOCK_RC:-}" ] || exit "$FLOCK_RC"\ntouch "$GB/locked"\n' > "$GB/bin/flock"
chmod +x "$GB/bin/docker" "$GB/bin/flock"
gate() { # loadavg container-names [env...]
  local l=$1 names=$2; shift 2
  rm -f "$GB/run" "$GB/locked"; echo "$l 9.00 9.00 1/100 5" > "$GB/load"
  env PATH="$GB/bin:$PATH" LOADAVG_FILE="$GB/load" NAMES="$names" "$@" \
    bash "$S/rverify-gate.sh" "$GB/base" img rv-hold-x 20 2>/dev/null
}
out=$(gate 19.99 "web
my-rv-tool"); check "quiet box exits 0" 0 $?
check "quiet box reports its load" "load 19.99" "$out"
check "quiet box is held, under the lock" "run -d --rm --network none --name rv-hold-x img sleep 900" "$(cat "$GB/run" 2>/dev/null)"
out=$(gate 20.00 web); check "load 20.00 is busy" 75 $?
check "busy load is named" "load 20.00, needs below 20" "$out"
check "a busy box is not held" 1 "$(exists "$GB/run")"
gate 9.50 web >/dev/null; check "loads compare as numbers (9.50)" 0 $?
gate 100.00 web >/dev/null; check "loads compare as numbers (100.00)" 75 $?
out=$(gate 1.00 "rv-a
web
rv-hold-b"); check "another verify or hold is busy" 75 $?
check "both are named" "running: rv-a rv-hold-b" "$out"
out=$(gate 30.00 rv-a); check "both reasons are given" "load 30.00, needs below 20; running: rv-a" "$out"
gate 1.00 web FLOCK_RC=75 >/dev/null; check "a held lock is busy" 75 $?
gate 1.00 web FLOCK_RC=66 >/dev/null; check "a broken lock is not busy" 1 $?
gate 1.00 web DOCKER_PS_FAIL=1 >/dev/null; check "docker ps failure is not quiet" 1 $?
gate 1.00 web LOADAVG_FILE="$GB/none" >/dev/null; check "unreadable load is not quiet" 1 $?
gate 1.00 web DOCKER_RUN_FAIL=1 >/dev/null; check "a hold that can't start is not quiet" 1 $?

# RV_PACKAGES_TOKEN_FILE: the file's token reaches the box as NODE_AUTH_TOKEN,
# is used by the container, wins over the gh login and is never logged.
TK="$T/tok"; mkdir -p "$TK/bin"; printf '#!/bin/bash\necho gh-login-token\n' > "$TK/bin/gh"; chmod +x "$TK/bin/gh"
printf 'pkg-read-token\n' > "$TK/file"; printf 'pkg-read-token' > "$TK/noeol"
printf 'a b\n' > "$TK/words"; printf 'a\nb\n' > "$TK/lines"; : > "$TK/empty"
printf 'pkg-read-token\r\n' > "$TK/crlf"; printf 'a\n\nb\n' > "$TK/gap"; printf 'a\tb\n' > "$TK/tab"; printf 'a\rb\n' > "$TK/cr"; printf '\0a\n' > "$TK/nul"
for f in file noeol crlf; do
  OUTDIR="$T/out-tok" TOKLOG="$TK/$f.sent" CMDLOG="$TK/$f.cmd" run 0 "$T/ship-tok" PATH="$TK/bin:$PATH" RV_GH_TOKEN=1 RV_PACKAGES_TOKEN_FILE="$TK/$f"
  check "token file ($f): run passes" 0 $?
  check "token file ($f): sent as NODE_AUTH_TOKEN" "NODE_AUTH_TOKEN=pkg-read-token" "$(cat "$TK/$f.sent" 2>/dev/null)"
  grep -q -- "--env-file [^ ]*/tok.env" "$TK/$f.cmd"; check "token file ($f): the container gets it" 0 $?
  grep -q pkg-read-token "$T/out-tok/rverify-probe.log" "$TK/$f.cmd"; check "token file ($f): not logged, not on a command line" 1 $?
done
( cd "$TK" && OUTDIR="$T/out-tok" TOKLOG="$TK/rel.sent" run 0 "$T/ship-tok" RV_PACKAGES_TOKEN_FILE=file ); check "relative token file: run passes" 0 $?
check "relative token file resolves from caller dir" "NODE_AUTH_TOKEN=pkg-read-token" "$(cat "$TK/rel.sent" 2>/dev/null)"
OUTDIR="$T/out-tok" TOKLOG="$TK/gh.sent" run 0 "$T/ship-tok" PATH="$TK/bin:$PATH" RV_GH_TOKEN=1
check "without a file RV_GH_TOKEN still ships the login" "NODE_AUTH_TOKEN=gh-login-token" "$(cat "$TK/gh.sent" 2>/dev/null)"
for f in empty words lines gap tab cr nul missing; do
  OUTDIR="$T/out-tok" TOKLOG="$TK/$f.sent" run 0 "$T/ship-tok" RV_PACKAGES_TOKEN_FILE="$TK/$f" 2>/dev/null
  check "token file ($f): exits 96" 96 $?
  check "token file ($f): nothing sent" 1 "$(exists "$TK/$f.sent")"
done

exit $fail
