#!/bin/bash
# Automated tests for the upstream-plugin-graft CLI and Omarchy 4.6 plugin.
#
# Everything runs in a throwaway directory against fixture git repos, with
# gum, gh and omarchy-shell stubbed so the suite is offline and
# deterministic. gum reads its scripted answers from $FAKE_GUM_QUEUE
# (one token per line: a menu line index, "*" for the last entry, and for
# confirm/input the answers come from FAKE_GUM_CONFIRM / FAKE_GUM_INPUT).
# gh answers repo queries from canned files in $FAKE_GH_DIR.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/graft-test.XXXXXX")"
export OMARCHY_PLUGINS_DIR="$WORK/plugins"
mkdir -p "$OMARCHY_PLUGINS_DIR" "$WORK/stubs" "$WORK/gh"

pass=0
failed=0
ok() { pass=$((pass + 1)); echo "  ok  - $1"; }
bad() { failed=$((failed + 1)); echo "  FAIL - $1"; }
check_eq() { # description expected actual
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected [$2], got [$3])"; fi
}

cleanup() { [[ ${KEEP_WORK:-} ]] || rm -rf "$WORK"; }
trap cleanup EXIT

# ---- stubs ---------------------------------------------------------------

cat >"$WORK/stubs/gum" <<'STUB'
#!/bin/bash
case "$1" in
choose)
  mapfile -t lines
  [[ -n ${FAKE_GUM_MENU:-} ]] && printf '%s\n' "${lines[@]}" >"$FAKE_GUM_MENU"
  if [[ -n ${FAKE_GUM_QUEUE:-} && -s $FAKE_GUM_QUEUE ]]; then
    tok=$(head -n1 "$FAKE_GUM_QUEUE")
    sed -i '1d' "$FAKE_GUM_QUEUE"
    if [[ $tok == "*" ]]; then
      echo "${lines[${#lines[@]} - 1]}"
    else
      echo "${lines[$tok]}"
    fi
  else
    # Queue exhausted: pick the last entry ("Done") so menu loops terminate.
    echo "${lines[${#lines[@]} - 1]}"
  fi
  ;;
confirm)
  [[ -n ${FAKE_GUM_CONFIRM_LOG:-} ]] && printf '%s\n' "$*" >>"$FAKE_GUM_CONFIRM_LOG"
  [[ ${FAKE_GUM_CONFIRM:-yes} == yes ]] && exit 0 || exit 1
  ;;
input)
  echo "${FAKE_GUM_INPUT:-}"
  ;;
esac
STUB

cat >"$WORK/stubs/gh" <<'STUB'
#!/bin/bash
[[ $1 == auth ]] && exit 0
if [[ "$1 $2" == "api repos/"* ]]; then
  repo="${2#repos/}"
  f="$FAKE_GH_DIR/${repo//\//_}"
  if [[ -f $f ]]; then cat "$f"; else printf '0\t'; fi
  exit 0
fi
exit 1
STUB

cat >"$WORK/stubs/omarchy-shell" <<'STUB'
#!/bin/bash
echo "shell $*" >>"${FAKE_SHELL_LOG:-/dev/null}"
exit 0
STUB

cat >"$WORK/stubs/omarchy-default-agent" <<'STUB'
#!/bin/bash
echo "${FAKE_DEFAULT_AGENT:-opencode}"
STUB

cat >"$WORK/stubs/omarchy-agent" <<'STUB'
#!/bin/bash
printf 'pwd=%s args=%s\n' "$PWD" "$*" >>"${FAKE_AGENT_LOG:-/dev/null}"
if [[ -n ${FAKE_AGENT_SCRIPT:-} && -x $FAKE_AGENT_SCRIPT ]]; then
  "$FAKE_AGENT_SCRIPT" "$PWD" "$@"
fi
exit 0
STUB

# Recording stub for the native updater: graft routes plain plugins
# (origin = creator, no fork, no local commits) to it. It honors
# OMARCHY_PLUGINS_DIR, which the real command hardcodes to
# ~/.config/omarchy/plugins, and performs a real fast-forward so later
# survey assertions see the synced state.
cat >"$WORK/stubs/omarchy-plugin-update" <<'STUB'
#!/bin/bash
echo "update $*" >>"${FAKE_UPDATE_LOG:-/dev/null}"
id=""
for a in "$@"; do
  case $a in --yes | -y) ;; *) id=$a ;; esac
done
dir="${OMARCHY_PLUGINS_DIR:?}/$id"
git -C "$dir" fetch --quiet origin HEAD || exit 1
git -C "$dir" merge --ff-only FETCH_HEAD >/dev/null 2>&1 || exit 1
exit 0
STUB
chmod +x "$WORK/stubs"/*
export PATH="$WORK/stubs:$PATH"
export FAKE_GH_DIR="$WORK/gh"
export FAKE_UPDATE_LOG="$WORK/update-stub.log"
export FAKE_SHELL_LOG="$WORK/shell-stub.log"
export FAKE_AGENT_LOG="$WORK/agent-stub.log"
export FAKE_GUM_CONFIRM_LOG="$WORK/confirm-stub.log"

DIVERGED="$ROOT/bin/omarchy-plugin-diverged"
GRAFT="$ROOT/bin/omarchy-plugin-graft"
FORK="$ROOT/bin/omarchy-plugin-fork"

# ---- fixture helpers ------------------------------------------------------

make_plugin_origin() { # $1 origin basename, $2 manifest id
  git init -q --bare -b main "$WORK/$1.git"
  git init -q -b main "$WORK/seed-$1"
  (
    cd "$WORK/seed-$1" || exit 1
    git config user.email t@t
    git config user.name T
    mkdir -p sub
    cat >manifest.json <<EOF
{"schemaVersion":1,"id":"$2","name":"T","version":"1.0.0","author":"a","license":"MIT","description":"d","kinds":["service"],"entryPoints":{"service":"sub/Service.qml"}}
EOF
    echo base >sub/Service.qml
    git add .
    git commit -qm base
    git push -q "$WORK/$1.git" main
  )
  rm -rf "$WORK/seed-$1"
}

clone_plugin() { # $1 origin basename, $2 plugin id
  git clone -q "$WORK/$1.git" "$OMARCHY_PLUGINS_DIR/$2"
  git -C "$OMARCHY_PLUGINS_DIR/$2" config user.email t@t
  git -C "$OMARCHY_PLUGINS_DIR/$2" config user.name T
}

ahead_commits() { # $1 plugin dir, $2 count, $3 message prefix
  local d="$1" n="$2" p="$3" i
  for ((i = 1; i <= n; i++)); do
    echo "$p-$i" >>"$d/sub/extra.txt"
    git -C "$d" add .
    git -C "$d" commit -qm "$p $i"
  done
}

make_fork_clone() { # $1 creator basename, $2 plugin id
  # Model a real fork setup: origin = the user's fork (a bare copy of the
  # creator at clone time), upstream = the creator repo. clone_plugin gives
  # origin = creator; rename it to upstream and add a fork as origin.
  make_plugin_origin "$1" "$2"
  clone_plugin "$1" "$2"
  git -C "$OMARCHY_PLUGINS_DIR/$2" remote rename origin upstream
  git clone -q --bare "$WORK/$1.git" "$WORK/fork-$1.git"
  git -C "$OMARCHY_PLUGINS_DIR/$2" remote add origin "$WORK/fork-$1.git"
  git -C "$OMARCHY_PLUGINS_DIR/$2" fetch -q origin
}

upstream_commit() { # $1 origin basename, $2 message, $3 Service.qml content
  # Guard hard: a failed clone must never let the commit land in whatever
  # directory the suite happens to run from.
  [[ -d $WORK/$1.git ]] || { echo "fixture: $WORK/$1.git does not exist" >&2; exit 1; }
  rm -rf "$WORK/tmpclone"
  git clone -q "$WORK/$1.git" "$WORK/tmpclone" || { echo "fixture: clone of $1.git failed" >&2; exit 1; }
  (
    cd "$WORK/tmpclone" || exit 1
    git config user.email t@t
    git config user.name T
    echo "$3" >sub/Service.qml
    git add .
    git commit -qm "$2"
    git push -q origin main
  ) || { echo "fixture: upstream commit into $1.git failed" >&2; exit 1; }
  rm -rf "$WORK/tmpclone"
}

# ---- Omarchy 4.6 plugin manifest validation -------------------------------

echo "== plugin: Omarchy 4.6 manifest validation =="
if command -v omarchy-plugin-validate >/dev/null 2>&1; then
  omarchy-plugin-validate "$ROOT"
  check_eq "repo root passes omarchy-plugin-validate" 0 "$?"
else
  echo "  skip - omarchy-plugin-validate unavailable"
fi
jq -e '.["tooltip.needsSync"].one and .["tooltip.needsSync"].other' "$ROOT/i18n/en.json" >/dev/null
check_eq "i18n/en.json defines plural tooltip strings" 0 "$?"

# ---- diverged --------------------------------------------------------------

echo "== diverged: empty and symlink handling =="
empty_dir="$WORK/empty-plugins"
mkdir -p "$empty_dir"
out=$(OMARCHY_PLUGINS_DIR="$empty_dir" "$DIVERGED" --json)
rc=$?
check_eq "empty plugins dir --json emits []" "[]" "$out"
check_eq "empty plugins dir --json exits 1" 1 "$rc"

out=$(OMARCHY_PLUGINS_DIR="$WORK/nonexistent-plugins" "$DIVERGED" --json)
rc=$?
check_eq "missing plugins dir --json emits []" "[]" "$out"
check_eq "missing plugins dir --json exits 1" 1 "$rc"

# Symlinked dev plugin folders must be skipped even when they have a .git dir
# and uncommitted changes.
make_plugin_origin psym test.symlink
git clone -q "$WORK/psym.git" "$WORK/dev-symlink-target"
touch "$WORK/dev-symlink-target/dirty-dev-file"
ln -s "$WORK/dev-symlink-target" "$empty_dir/test.symlink"
out=$(OMARCHY_PLUGINS_DIR="$empty_dir" "$DIVERGED" --json)
rc=$?
check_eq "symlinked dev plugin folder skipped" "[]" "$out"
check_eq "symlinked dev plugin folder exit 1" 1 "$rc"

echo "== diverged: survey =="
make_plugin_origin p1 test.one
clone_plugin p1 test.one
ahead_commits "$OMARCHY_PLUGINS_DIR/test.one" 2 local

# A clean carrier of local commits (nothing waiting from upstream) is NOT
# attention, so it is not reported.
out=$("$DIVERGED" --json test.one)
check_eq "synced carrier not reported" "[]" "$out"
"$DIVERGED" test.one >/dev/null
check_eq "synced carrier exit 1" 1 "$?"

touch "$OMARCHY_PLUGINS_DIR/test.one/stray"
out=$("$DIVERGED" --json test.one)
check_eq "dirty flag on untracked file" true "$(jq -r '.[0].dirty' <<<"$out")"
check_eq "json ahead count" 2 "$(jq -r '.[0].ahead' <<<"$out")"
check_eq "json upstream ref" refs/remotes/origin/HEAD "$(jq -r '.[0].upstream' <<<"$out")"
"$DIVERGED" test.one >/dev/null
check_eq "text exit 0 when diverged" 0 "$?"
rm "$OMARCHY_PLUGINS_DIR/test.one/stray"

make_plugin_origin p2 test.two
clone_plugin p2 test.two
out=$("$DIVERGED" --json test.two)
check_eq "clean plugin json is empty" "[]" "$out"
"$DIVERGED" test.two >/dev/null
check_eq "clean plugin exit 1" 1 "$?"

mkdir -p "$OMARCHY_PLUGINS_DIR/test.one/.git/rebase-merge"
out=$("$DIVERGED" --json test.one)
check_eq "mid-rebase detected" true "$(jq -r '.[0].rebaseInProgress' <<<"$out")"
rmdir "$OMARCHY_PLUGINS_DIR/test.one/.git/rebase-merge"

make_plugin_origin p3 test.three
clone_plugin p3 test.three
ahead_commits "$OMARCHY_PLUGINS_DIR/test.three" 1 local
git -C "$OMARCHY_PLUGINS_DIR/test.three" remote remove origin
touch "$OMARCHY_PLUGINS_DIR/test.three/stray"
out=$("$DIVERGED" --json test.three)
check_eq "unknown upstream reported" unknown "$(jq -r '.[0].upstream' <<<"$out")"
rm "$OMARCHY_PLUGINS_DIR/test.three/stray"

"$DIVERGED" nope.plugin >/dev/null 2>&1
check_eq "unknown plugin id exit 2" 2 "$?"

echo "== diverged: --fetch mode =="
# --fetch is the bar-widget view: refreshes tips, then reports only
# actionable plugins. A carrier stays invisible until upstream moves.
make_plugin_origin pd test.fourteen
clone_plugin pd test.fourteen
ahead_commits "$OMARCHY_PLUGINS_DIR/test.fourteen" 2 local
out=$("$DIVERGED" --fetch --json test.fourteen)
check_eq "fetched carrier with nothing waiting not reported" "[]" "$out"
upstream_commit pd "upstream moves" moved-line
out=$("$DIVERGED" --fetch --json test.fourteen)
check_eq "fetched incoming flagged" 1 "$(jq -r '.[0].incoming' <<<"$out")"
check_eq "fetched ahead is local count" 2 "$(jq -r '.[0].ahead' <<<"$out")"
"$DIVERGED" --fetch test.fourteen >/dev/null
check_eq "fetched attention exit 0" 0 "$?"

echo "== diverged: plain plugins are the native updater's job =="
# A clean plain plugin (origin = creator, no local work) with incoming
# commits must NOT light the badge — 'omarchy plugin update' owns it.
# Graft-relevant states (dirty, local commits) still count.
make_plugin_origin p18 test.eighteen
clone_plugin p18 test.eighteen
upstream_commit p18 "upstream plain tick" plain-line
out=$("$DIVERGED" --json test.eighteen)
check_eq "plain plugin with incoming not flagged" "[]" "$out"
"$DIVERGED" test.eighteen >/dev/null
check_eq "plain plugin with incoming exit 1" 1 "$?"
touch "$OMARCHY_PLUGINS_DIR/test.eighteen/stray"
out=$("$DIVERGED" --json test.eighteen)
check_eq "dirty plain plugin still flagged" true "$(jq -r '.[0].dirty' <<<"$out")"
rm "$OMARCHY_PLUGINS_DIR/test.eighteen/stray"
# --fetch must not spend network on plain plugins either.
out=$("$DIVERGED" --fetch --json test.eighteen)
check_eq "plain plugin skipped by fetch survey too" "[]" "$out"

# ---- graft -----------------------------------------------------------------

echo "== graft: fast-forward =="
make_fork_clone p4 test.four
upstream_commit p4 "upstream adds file" upstream-change
: >"$FAKE_SHELL_LOG"
"$GRAFT" test.four --yes >/dev/null
check_eq "ff graft exit 0" 0 "$?"
check_eq "ff graft moved to upstream tip" "upstream adds file" "$(git -C "$OMARCHY_PLUGINS_DIR/test.four" log -1 --format=%s)"
check_eq "graft reloads plugins via reloadPlugins (not rescanPlugins)" yes \
  "$(grep -q 'shell -q shell reloadPlugins' "$FAKE_SHELL_LOG" && ! grep -q 'rescanPlugins' "$FAKE_SHELL_LOG" && echo yes)"
check_eq "graft refreshes widget over ShellIpc" yes \
  "$(grep -q 'shell -q io.github.tmartinppc.plugin-graft refresh' "$FAKE_SHELL_LOG" && echo yes)"
"$DIVERGED" test.four >/dev/null
check_eq "clean after ff (tracking ref recorded)" 1 "$?"

echo "== graft: plain plugins route to the native updater =="
"$GRAFT" test.two --yes >/dev/null
check_eq "plain explicit id routed to update" yes \
  "$(grep -q '^update test.two --yes$' "$FAKE_UPDATE_LOG" && echo yes)"
"$GRAFT" --all --yes >/dev/null
check_eq "plain --all routed to update" yes \
  "$(grep -q '^update test.two --yes$' "$FAKE_UPDATE_LOG" && echo yes)"

echo "== graft: self-pointing upstream remote is ignored =="
make_plugin_origin p15 test.fifteen
clone_plugin p15 test.fifteen
git -C "$OMARCHY_PLUGINS_DIR/test.fifteen" remote add upstream "file://$WORK/p15.git"
upstream_commit p15 "upstream self tick" self-line
out=$("$DIVERGED" --fetch --json)
check_eq "self-upstream plugin not flagged" "[]" \
  "$(jq -c '[.[] | select(.id == "test.fifteen")]' <<<"$out")"
"$GRAFT" test.fifteen --yes >/dev/null
check_eq "self-upstream routed to native update" yes \
  "$(grep -q '^update test.fifteen --yes$' "$FAKE_UPDATE_LOG" && echo yes)"
check_eq "native update fast-forwarded past self-upstream" "upstream self tick" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.fifteen" log -1 --format=%s)"

echo "== graft: explicit publication consent & push destination verification =="
make_fork_clone p17 test.seventeen
ahead_commits "$OMARCHY_PLUGINS_DIR/test.seventeen" 1 fork-local
# Simulate the fork having moved on GitHub without a local 'git fetch origin'
# (e.g., pushed from another machine or synced on GitHub) so refs/remotes/origin/main
# is stale. push_to_fork must fetch origin first so --force-with-lease succeeds.
rm -rf "$WORK/tmpfork"
git clone -q "$WORK/fork-p17.git" "$WORK/tmpfork"
(
  cd "$WORK/tmpfork"
  git config user.email t@t
  git config user.name T
  echo stale-other-machine >sub/other.txt
  git add .
  git commit -qm "stale fork tip"
  git push -q origin main
)
rm -rf "$WORK/tmpfork"
upstream_commit p17 "upstream push tick" push-line

# 1) Global --yes MUST NOT auto-publish to any remote without explicit --push-to!
out=$("$GRAFT" test.seventeen --yes 2>&1)
check_eq "graft --yes exit 0 without auto-publishing" 0 "$?"
check_eq "graft --yes did NOT auto-push to fork" "stale fork tip" \
  "$(git -C "$WORK/fork-p17.git" log -1 --format=%s)"
check_eq "graft --yes noted --yes does not auto-publish" yes \
  "$(grep -q 'does not auto-publish' <<<"$out" && echo yes)"

# 2) Mismatched --push-to URL MUST be refused!
upstream_commit p17 "upstream push tick 2" push-line-2
out=$("$GRAFT" test.seventeen --yes --push-to "https://example.invalid/wrong.git" 2>&1)
check_eq "mismatched --push-to exits 1" 1 "$?"
check_eq "mismatched --push-to did not push to fork" "stale fork tip" \
  "$(git -C "$WORK/fork-p17.git" log -1 --format=%s)"

# 3) Hidden remote.origin.pushurl override differing from fetch URL MUST be refused!
upstream_commit p17 "upstream push tick 3" push-line-3
git -C "$OMARCHY_PLUGINS_DIR/test.seventeen" remote set-url --push origin "$WORK/hijack.git"
out=$("$GRAFT" test.seventeen --yes --push-to "$WORK/hijack.git" 2>&1)
check_eq "mismatched pushurl exits 1" 1 "$?"
check_eq "mismatched pushurl refused with clear message" yes \
  "$(grep -q 'differs from fetch URL' <<<"$out" && echo yes)"
git -C "$OMARCHY_PLUGINS_DIR/test.seventeen" remote set-url --push origin "$WORK/fork-p17.git"

# 4) Multiple push URLs on origin MUST be refused!
upstream_commit p17 "upstream push tick 4" push-line-4
git -C "$OMARCHY_PLUGINS_DIR/test.seventeen" remote set-url --add --push origin "$WORK/extra-push.git"
out=$("$GRAFT" test.seventeen --yes --push-to "$WORK/fork-p17.git" 2>&1)
check_eq "multiple push URLs refused" 1 "$?"
git -C "$OMARCHY_PLUGINS_DIR/test.seventeen" remote set-url --delete --push origin "$WORK/extra-push.git"

# 5) Exact verified --push-to succeeds (even with stale origin ref) and reports the exact destination URL!
upstream_commit p17 "upstream push tick 5" push-line-5
out=$("$GRAFT" test.seventeen --yes --push-to "$WORK/fork-p17.git" 2>&1)
check_eq "explicit --push-to graft exit 0" 0 "$?"
check_eq "fork received the rebased commit despite stale origin ref" "fork-local 1" \
  "$(git -C "$WORK/fork-p17.git" log -1 --format=%s)"
check_eq "push summary reported" yes \
  "$(grep -q 'graft done for test.seventeen' <<<"$out" && echo yes)"
check_eq "push confirmation printed exact destination URL" yes \
  "$(grep -qF "to $WORK/fork-p17.git (branch main)." <<<"$out" && echo yes)"

echo "== graft: rebase replay =="
make_plugin_origin p5 test.five
clone_plugin p5 test.five
ahead_commits "$OMARCHY_PLUGINS_DIR/test.five" 2 local
upstream_commit p5 "upstream adds file" upstream-line
gout=$("$GRAFT" test.five --yes 2>&1)
check_eq "rebase graft exit 0" 0 "$?"
head_short=$(git -C "$OMARCHY_PLUGINS_DIR/test.five" rev-parse --short HEAD)
check_eq "done summary counts upstream + kept and real HEAD hash" yes \
  "$(grep -qF "graft done for test.five: 1 upstream commit integrated; 2 local commits kept on top (HEAD is now $head_short)." <<<"$gout" && echo yes)"
check_eq "history order: upstream below local" \
  "local 2
local 1
upstream adds file" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.five" log --format=%s -3)"
check_eq "local file content kept" "local-1
local-2" "$(tail -n2 "$OMARCHY_PLUGINS_DIR/test.five/sub/extra.txt")"
check_eq "upstream file content merged" "upstream-line" "$(cat "$OMARCHY_PLUGINS_DIR/test.five/sub/Service.qml")"

# Running graft again on an already-synced carrier must report up-to-date
# without re-running rebase or reloading plugins.
: >"$FAKE_SHELL_LOG"
gout2=$("$GRAFT" test.five --yes 2>&1)
check_eq "repeat graft on synced carrier exit 0" 0 "$?"
check_eq "repeat graft reports up to date with ahead count" "test.five is up to date (2 local commits ahead)." "$gout2"
check_eq "repeat graft does not reload plugins" no \
  "$(grep -q 'reloadPlugins' "$FAKE_SHELL_LOG" && echo yes || echo no)"

out=$("$DIVERGED" --json test.five)
check_eq "synced carrier no longer reported" "[]" "$out"
"$DIVERGED" test.five >/dev/null
check_eq "synced carrier exit 1" 1 "$?"

upstream_commit p5 "upstream adds polish" polish-line
out=$("$DIVERGED" --fetch --json test.five)
check_eq "new upstream commit flagged" 1 "$(jq -r '.[0].incoming' <<<"$out")"
check_eq "local count preserved" 2 "$(jq -r '.[0].ahead' <<<"$out")"

echo "== graft: conflict pause and resume (with GIT_EDITOR=false) =="
make_fork_clone p6 test.six
# Local commit touches the same file AND content as upstream to conflict.
echo local-way >"$OMARCHY_PLUGINS_DIR/test.six/sub/Service.qml"
git -C "$OMARCHY_PLUGINS_DIR/test.six" add sub/Service.qml
git -C "$OMARCHY_PLUGINS_DIR/test.six" commit -qm "local edits service"
upstream_commit p6 "upstream edits service" rewritten
fork_head_before=$(git -C "$WORK/fork-p6.git" rev-parse HEAD)
GIT_EDITOR=false "$GRAFT" test.six --yes >/dev/null 2>&1
check_eq "conflict graft exits 1" 1 "$?"
check_eq "conflict did not push to fork" "$fork_head_before" "$(git -C "$WORK/fork-p6.git" rev-parse HEAD)"
out=$("$DIVERGED" --json test.six)
check_eq "paused rebase flagged in survey" true "$(jq -r '.[0].rebaseInProgress' <<<"$out")"
echo both >"$OMARCHY_PLUGINS_DIR/test.six/sub/Service.qml"
git -C "$OMARCHY_PLUGINS_DIR/test.six" add sub/Service.qml
GIT_EDITOR=false "$GRAFT" test.six --yes --push-to "$WORK/fork-p6.git" >/dev/null
check_eq "resume exits 0 under GIT_EDITOR=false" 0 "$?"
check_eq "conflict resolution kept" "both" "$(cat "$OMARCHY_PLUGINS_DIR/test.six/sub/Service.qml")"
check_eq "post-resume rebase cleared" false "$([[ -d $OMARCHY_PLUGINS_DIR/test.six/.git/rebase-merge ]] && echo true || echo false)"
check_eq "post-resume pushed resolved commit to explicit --push-to fork" "local edits service" "$(git -C "$WORK/fork-p6.git" log -1 --format=%s)"
out=$("$DIVERGED" --json test.six)
check_eq "post-resume survey empty" "[]" "$out"

echo "== graft: dirty tree refusal =="
make_plugin_origin p7 test.seven
clone_plugin p7 test.seven
ahead_commits "$OMARCHY_PLUGINS_DIR/test.seven" 1 local
touch "$OMARCHY_PLUGINS_DIR/test.seven/stray"
"$GRAFT" test.seven --yes >/dev/null 2>&1
check_eq "dirty tree refused" 1 "$?"
check_eq "HEAD untouched by refusal" "local 1" "$(git -C "$OMARCHY_PLUGINS_DIR/test.seven" log -1 --format=%s)"
rm "$OMARCHY_PLUGINS_DIR/test.seven/stray"

echo "== graft: rollback when result fails validation =="
make_fork_clone p8 test.eight
rm -rf "$WORK/tmpclone"
git clone -q "$WORK/p8.git" "$WORK/tmpclone"
(
  cd "$WORK/tmpclone"
  git config user.email t@t
  git config user.name T
  git rm -q manifest.json
  git commit -qm "upstream breaks the plugin"
  git push -q origin main
)
rm -rf "$WORK/tmpclone"
fork8_before=$(git -C "$WORK/fork-p8.git" rev-parse HEAD)
"$GRAFT" test.eight --yes >/dev/null 2>&1
check_eq "failed validation exits 1" 1 "$?"
check_eq "rolled back to pre-graft commit" "base" "$(git -C "$OMARCHY_PLUGINS_DIR/test.eight" log -1 --format=%s)"
check_eq "manifest restored by rollback" yes "$([[ -f $OMARCHY_PLUGINS_DIR/test.eight/manifest.json ]] && echo yes)"
check_eq "failed validation did not push to fork" "$fork8_before" "$(git -C "$WORK/fork-p8.git" rev-parse HEAD)"

echo "== graft: reroute through upstream remote =="
make_plugin_origin p11 reroute-plugin
clone_plugin p11 reroute-plugin
ahead_commits "$OMARCHY_PLUGINS_DIR/reroute-plugin" 1 local
git -C "$OMARCHY_PLUGINS_DIR/reroute-plugin" remote set-url origin /nonexistent-repo
git -C "$OMARCHY_PLUGINS_DIR/reroute-plugin" remote add upstream "$WORK/p11.git"
upstream_commit p11 "creator update" creator-line
"$GRAFT" reroute-plugin --yes >/dev/null
check_eq "reroute graft exit 0" 0 "$?"
check_eq "reroute kept local commit on top" "local 1" "$(git -C "$OMARCHY_PLUGINS_DIR/reroute-plugin" log -1 --format=%s)"
check_eq "reroute integrated creator commit" "creator-line" "$(cat "$OMARCHY_PLUGINS_DIR/reroute-plugin/sub/Service.qml")"

echo "== graft: --all over several plugins =="
make_plugin_origin p9 test.nine
make_plugin_origin pa test.ten
W3="$WORK/plugins-w3"
mkdir -p "$W3"
export OMARCHY_PLUGINS_DIR="$W3"
git clone -q "$WORK/p9.git" "$W3/test.nine"
git -C "$W3/test.nine" config user.email t@t
git -C "$W3/test.nine" config user.name T
git clone -q "$WORK/pa.git" "$W3/test.ten"
git -C "$W3/test.ten" config user.email t@t
git -C "$W3/test.ten" config user.name T
ahead_commits "$W3/test.nine" 1 local
ahead_commits "$W3/test.ten" 1 local
upstream_commit p9 "upstream 9" upstream-9
upstream_commit pa "upstream 10" upstream-10
: >"$FAKE_SHELL_LOG"
"$GRAFT" --all --yes >/dev/null
check_eq "graft --all exit 0" 0 "$?"
check_eq "graft --all reloads plugins once" 1 "$(grep -c 'reloadPlugins' "$FAKE_SHELL_LOG")"
check_eq "plugin 9 grafted" "local 1" "$(git -C "$W3/test.nine" log -1 --format=%s)"
check_eq "plugin 10 grafted" "local 1" "$(git -C "$W3/test.ten" log -1 --format=%s)"
check_eq "plugin 9 has upstream too" "upstream 9" "$(git -C "$W3/test.nine" log --format=%s -2 | tail -1)"

echo "== graft: reset back to original plugin (--reset --commit) =="
export OMARCHY_PLUGINS_DIR="$WORK/plugins"
# Non-interactive --reset --yes MUST refuse without an explicit 40-char --commit SHA,
# so restore can never blindly activate an unreviewed moving remote HEAD.
make_fork_clone pr1 test.reset-fork
base_pr1_sha=$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" rev-parse HEAD)
ahead_commits "$OMARCHY_PLUGINS_DIR/test.reset-fork" 2 custom
git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" push -q --force origin main
upstream_commit pr1 "creator pinned target" creator-v2
pinned_pr1_sha=$(git -C "$WORK/pr1.git" rev-parse HEAD)
# Advance creator repo one commit FURTHER past pinned_pr1_sha to prove --commit
# binds strictly to the requested exact SHA rather than moving HEAD.
upstream_commit pr1 "creator newer unreviewed" creator-v3
touch "$OMARCHY_PLUGINS_DIR/test.reset-fork/stray-file"
fork_sha_before=$(git -C "$WORK/fork-pr1.git" rev-parse HEAD)

"$GRAFT" test.reset-fork --reset --yes >/dev/null 2>&1
check_eq "unpinned --reset --yes refused" 1 "$?"
check_eq "unpinned --reset --yes left HEAD untouched" "custom 2" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" log -1 --format=%s)"

"$GRAFT" test.reset-fork --reset --commit not-a-sha --yes >/dev/null 2>&1
check_eq "invalid --commit SHA refused" 1 "$?"

: >"$FAKE_SHELL_LOG"
"$GRAFT" test.reset-fork --reset --commit "$pinned_pr1_sha" --yes >/dev/null
check_eq "fork --reset --commit exit 0" 0 "$?"
check_eq "fork --reset --commit pinned to exact SHA (not newer moving HEAD)" "$pinned_pr1_sha" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" rev-parse HEAD)"
check_eq "fork --reset cleaned untracked files" no \
  "$([[ -e $OMARCHY_PLUGINS_DIR/test.reset-fork/stray-file ]] && echo yes || echo no)"
check_eq "fork --reset rewired origin to creator" "$WORK/pr1.git" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" remote get-url origin)"
check_eq "fork --reset removed upstream remote" no \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-fork" remote get-url upstream >/dev/null 2>&1 && echo yes || echo no)"
check_eq "fork --reset did not touch user's fork repo" "$fork_sha_before" \
  "$(git -C "$WORK/fork-pr1.git" rev-parse HEAD)"
check_eq "fork --reset reloaded plugins" yes \
  "$(grep -q 'shell -q shell reloadPlugins' "$FAKE_SHELL_LOG" && echo yes)"
out=$("$DIVERGED" --json test.reset-fork)
check_eq "fork --reset leaves plugin completely in sync" "[]" "$out"

# Local-commits-only clone: --reset --commit drops local commits and tracks origin cleanly.
make_plugin_origin pr2 test.reset-local
clone_plugin pr2 test.reset-local
ahead_commits "$OMARCHY_PLUGINS_DIR/test.reset-local" 1 custom
upstream_commit pr2 "creator fresh" fresh-v2
pinned_pr2_sha=$(git -C "$WORK/pr2.git" rev-parse HEAD)
"$GRAFT" test.reset-local --reset --commit "$pinned_pr2_sha" --yes >/dev/null
check_eq "local --reset --commit exit 0" 0 "$?"
check_eq "local --reset --commit moved HEAD to exact SHA" "$pinned_pr2_sha" \
  "$(git -C "$OMARCHY_PLUGINS_DIR/test.reset-local" rev-parse HEAD)"
out=$("$DIVERGED" --json test.reset-local)
check_eq "local --reset leaves plugin in sync" "[]" "$out"

echo "== graft: interactive chooser (pseudo-tty) =="
upstream_commit p9 "upstream chooser tick" chooser-line
upstream_commit pa "upstream plain tick" plain-line
make_plugin_origin pf test.sixteen
git clone -q "$WORK/pf.git" "$W3/test.sixteen"
git -C "$W3/test.sixteen" config user.email t@t
git -C "$W3/test.sixteen" config user.name T
upstream_commit pf "upstream plain tick" plain-line
# Use a real fork setup on test.nine (origin = fork, upstream = creator with
# only upstream/main fetched, no upstream/HEAD) to also verify count_ref.
git clone -q --bare "$WORK/p9.git" "$WORK/fork-p9.git"
git -C "$W3/test.nine" remote set-url origin "$WORK/fork-p9.git"
git -C "$W3/test.nine" push -q --force origin main
git -C "$W3/test.nine" remote add upstream "$WORK/p9.git"
git -C "$W3/test.nine" fetch -q upstream main
export OMARCHY_PLUGINS_DIR="$W3"
if command -v script >/dev/null 2>&1; then
  export FAKE_GUM_QUEUE="$WORK/chooser-queue"
  export FAKE_GUM_MENU="$WORK/chooser-menu"
  # Menu with 2 customized plugins + 1 unmodified plugin:
  #   0: T (test.nine) — 1 creator update · 1 custom change
  #   1: T (test.ten) — 1 creator update · 1 custom change
  #   2: Update all 2 customized plugins
  #   3: Update 1 unmodified plugin
  #   4: Manage forks & custom plugins…
  #   5: Done
  printf '3\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript" </dev/null >/dev/null
  menu_out="$(cat "$WORK/chooser-menu")"
  check_eq "chooser listed the carrier graft entry with upstream/main local count" yes \
    "$(grep -q 'T (test.nine) — 1 creator update · 1 custom change' <<<"$menu_out" && echo yes)"
  check_eq "chooser grouped batch update right below customized plugins" yes \
    "$(grep -q '^Update all 2 customized plugins$' <<<"$menu_out" && echo yes)"
  check_eq "chooser keeps unmodified plugins out of the customized list" no \
    "$(grep -q 'test\.sixteen —' <<<"$menu_out" && echo yes || echo no)"
  check_eq "chooser offered the separated unmodified-plugin update entry" yes \
    "$(grep -q '^Update 1 unmodified plugin$' <<<"$menu_out" && echo yes)"
  check_eq "chooser offered the fork manager" yes \
    "$(grep -q 'Manage forks & custom plugins' <<<"$menu_out" && echo yes)"
  check_eq "chooser routed unmodified plugins to native update" yes \
    "$(grep -q '^update test.sixteen$' "$FAKE_UPDATE_LOG" && echo yes)"
  check_eq "native update fast-forwarded the unmodified plugin" "upstream plain tick" \
    "$(git -C "$W3/test.sixteen" log -1 --format=%s)"

  # Run 2: pick test.nine (index 0), then pick action 0 ("Keep my changes & apply 1 creator update").
  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript2" </dev/null >/dev/null
  sub_menu="$(cat "$WORK/chooser-menu")"
  tty_out="$(cat "$WORK/chooser-typescript2")"
  check_eq "plugin submenu offers switch back to original plugin" yes \
    "$(grep -q 'Switch back to original plugin' <<<"$sub_menu" && echo yes)"
  check_eq "chooser ran the graft" yes "$(grep -q 'graft done for test.nine' <<<"$tty_out" && echo yes)"
  check_eq "chooser integrated the incoming commit" "upstream chooser tick" \
    "$(git -C "$W3/test.nine" log --format=%s -3 | grep 'upstream chooser tick')"

  # Run 3: only 1 customized plugin remains (test.ten). "Update all" must NOT appear!
  # Pick 0 (test.ten) -> 2 (← Back) -> 0 (test.ten) -> 0 (Keep my changes & apply).
  printf '0\n2\n0\n0\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript3" </dev/null >/dev/null
  # Also verify single-item main menu omits "Update all" by checking typescript output or a Done run.
  check_eq "chooser grafted remaining carrier after Back round-trip" "upstream plain tick" \
    "$(git -C "$W3/test.ten" log --format=%s -3 | grep 'upstream plain tick')"

  # Single customized plugin must NOT show "Update all ..." in the main menu.
  upstream_commit pa "upstream single tick" single-line
  printf '*\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript-single" </dev/null >/dev/null
  menu_single="$(cat "$WORK/chooser-menu")"
  check_eq "single customized plugin omits Update all entry" no \
    "$(grep -q '^Update all ' <<<"$menu_single" && echo yes || echo no)"

  # Switch back to original plugin via interactive submenu:
  #   main menu 0 (test.ten) -> submenu 1 (Switch back to original plugin) ->
  #   restore menu 0 (Remove my changes & update to creator's latest version)
  printf '0\n1\n0\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript-reset" </dev/null >/dev/null
  check_eq "submenu switch-back reset test.ten to reviewed creator commit" "upstream single tick" \
    "$(git -C "$W3/test.ten" log -1 --format=%s)"

  # Paused rebase must appear in chooser even when incoming == 0!
  mkdir -p "$W3/test.ten/.git/rebase-merge"
  printf '*\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/chooser-typescript4" </dev/null >/dev/null
  menu_out="$(cat "$WORK/chooser-menu")"
  check_eq "chooser surfaces paused rebase" yes \
    "$(grep -q 'paused mid-update' <<<"$menu_out" && echo yes)"
  rmdir "$W3/test.ten/.git/rebase-merge"

  echo "== graft: interactive conflict resolution (pseudo-tty) =="
  # Helper to set up a conflicting fork plugin in an isolated directory.
  W4="$WORK/plugins-w4"
  mkdir -p "$W4"
  export OMARCHY_PLUGINS_DIR="$W4"
  setup_conflict_plugin() { # $1 origin basename, $2 plugin id
    make_plugin_origin "$1" "$2"
    git clone -q "$WORK/$1.git" "$W4/$2"
    git -C "$W4/$2" config user.email t@t
    git -C "$W4/$2" config user.name T
    git -C "$W4/$2" remote rename origin upstream
    git clone -q --bare "$WORK/$1.git" "$WORK/fork-$1.git"
    git -C "$W4/$2" remote add origin "$WORK/fork-$1.git"
    git -C "$W4/$2" fetch -q origin
    echo "my-custom-version" >"$W4/$2/sub/Service.qml"
    git -C "$W4/$2" add sub/Service.qml
    git -C "$W4/$2" commit -qm "my custom change"
    upstream_commit "$1" "creator rewrite" "creator-new-version"
  }

  # Conflict menu layout (with omarchy-agent stub present):
  #   0: Ask OpenCode to review & resolve this conflict
  #   1: Open sub/Service.qml in editor (then continue)
  #   2: Keep my version of sub/Service.qml
  #   3: Use creator's version of sub/Service.qml
  #   4: Open a shell in this folder (resolve manually, then type 'exit')
  #   5: Cancel update & restore previous state
  #   6: Switch back to original plugin (discard all my changes)
  #   7: Leave paused for later

  # 0) Ask default agent to review & resolve (index 0) — stub agent resolves & finishes rebase.
  # Also verify repository-controlled metadata (manifest name, commit subject,
  # filenames) is NEVER interpolated into the agent prompt.
  setup_conflict_plugin pc0 test.c0
  # Put prompt-injection-shaped strings into manifest.json .name, commit subject, and conflicted filename.
  git -C "$W4/test.c0" reset --hard HEAD~1 >/dev/null
  jq '.name = "INJECT_MANIFEST_NAME"' "$W4/test.c0/manifest.json" >"$W4/test.c0/manifest.json.tmp"
  mv "$W4/test.c0/manifest.json.tmp" "$W4/test.c0/manifest.json"
  echo "my-custom-version" >"$W4/test.c0/sub/Service.qml"
  git -C "$W4/test.c0" add manifest.json sub/Service.qml
  git -C "$W4/test.c0" commit -qm "INJECT_COMMIT_SUBJECT"
  cat >"$WORK/stubs/fake-agent-resolve" <<'AG'
#!/bin/bash
dir="$1"
echo "agent-merged-version" >"$dir/sub/Service.qml"
git -C "$dir" add sub/Service.qml
GIT_EDITOR=/bin/true git -C "$dir" rebase --continue >/dev/null 2>&1
AG
  chmod +x "$WORK/stubs/fake-agent-resolve"
  : >"$FAKE_AGENT_LOG"
  printf '0\n' >"$FAKE_GUM_QUEUE"
  FAKE_AGENT_SCRIPT="$WORK/stubs/fake-agent-resolve" script -qec "$GRAFT test.c0" "$WORK/conflict-agent.ts" </dev/null >/dev/null
  agent_menu="$(cat "$WORK/chooser-menu")"
  agent_log="$(cat "$FAKE_AGENT_LOG")"
  check_eq "interactive conflict: menu offers default agent option" yes \
    "$(grep -q '^Ask OpenCode to review & resolve this conflict$' <<<"$agent_menu" && echo yes)"
  check_eq "interactive conflict: agent launched inline in plugin dir with prompt" yes \
    "$(grep -qF "pwd=$W4/test.c0 args=--inline --pick --prompt" <<<"$agent_log" && echo yes)"
  check_eq "interactive conflict: agent prompt excludes manifest name" no \
    "$(grep -qF 'INJECT_MANIFEST_NAME' <<<"$agent_log" && echo yes || echo no)"
  check_eq "interactive conflict: agent prompt excludes commit subject" no \
    "$(grep -qF 'INJECT_COMMIT_SUBJECT' <<<"$agent_log" && echo yes || echo no)"
  check_eq "interactive conflict: agent prompt excludes conflicted filenames" no \
    "$(grep -qF 'sub/Service.qml' <<<"$agent_log" && echo yes || echo no)"
  check_eq "interactive conflict: agent prompt excludes plugin id" no \
    "$(grep -qF 'test.c0' <<<"${agent_log#*--prompt }" && echo yes || echo no)"
  check_eq "interactive conflict: agent resolution kept" "agent-merged-version" \
    "$(cat "$W4/test.c0/sub/Service.qml")"
  check_eq "interactive conflict: agent resolution cleared rebase" false \
    "$([[ -d $W4/test.c0/.git/rebase-merge ]] && echo true || echo false)"
  check_eq "interactive conflict: agent resolution pushed to fork" "INJECT_COMMIT_SUBJECT" \
    "$(git -C "$WORK/fork-pc0.git" log -1 --format=%s)"

  # 1) Keep my version (conflict menu index 2)
  setup_conflict_plugin pc1 test.c1
  printf '2\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT test.c1" "$WORK/conflict-mine.ts" </dev/null >/dev/null
  check_eq "interactive conflict: keep my version kept user content" "my-custom-version" \
    "$(cat "$W4/test.c1/sub/Service.qml")"
  check_eq "interactive conflict: keep my version cleared rebase" false \
    "$([[ -d $W4/test.c1/.git/rebase-merge ]] && echo true || echo false)"
  check_eq "interactive conflict: keep my version pushed to fork" "my custom change" \
    "$(git -C "$WORK/fork-pc1.git" log -1 --format=%s)"

  # 2) Use creator's version (conflict menu index 3) — exercises empty-commit --skip!
  setup_conflict_plugin pc2 test.c2
  printf '3\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT test.c2" "$WORK/conflict-creator.ts" </dev/null >/dev/null
  check_eq "interactive conflict: use creator version adopted creator content" "creator-new-version" \
    "$(cat "$W4/test.c2/sub/Service.qml")"
  check_eq "interactive conflict: use creator version cleared rebase" false \
    "$([[ -d $W4/test.c2/.git/rebase-merge ]] && echo true || echo false)"
  check_eq "interactive conflict: use creator version clean in survey" "[]" \
    "$("$DIVERGED" --json test.c2)"

  # 3) Open in editor (conflict menu index 1) — stub editor resolves cleanly, auto-stages & continues!
  setup_conflict_plugin pc3 test.c3
  cat >"$WORK/stubs/fake-editor" <<'ED'
#!/bin/bash
echo "merged-in-editor" >"$1"
ED
  chmod +x "$WORK/stubs/fake-editor"
  printf '1\n' >"$FAKE_GUM_QUEUE"
  VISUAL="" EDITOR="$WORK/stubs/fake-editor" script -qec "$GRAFT test.c3" "$WORK/conflict-ed.ts" </dev/null >/dev/null
  check_eq "interactive conflict: editor resolution kept" "merged-in-editor" \
    "$(cat "$W4/test.c3/sub/Service.qml")"
  check_eq "interactive conflict: editor resolution cleared rebase" false \
    "$([[ -d $W4/test.c3/.git/rebase-merge ]] && echo true || echo false)"

  # 4) Cancel update & restore previous state (conflict menu index 5)
  setup_conflict_plugin pc4 test.c4
  printf '5\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT test.c4" "$WORK/conflict-abort.ts" </dev/null >/dev/null
  check_eq "interactive conflict: cancel restored pre-graft HEAD" "my custom change" \
    "$(git -C "$W4/test.c4" log -1 --format=%s)"
  check_eq "interactive conflict: cancel cleared rebase" false \
    "$([[ -d $W4/test.c4/.git/rebase-merge ]] && echo true || echo false)"

  # 5) Switch back to original plugin right from conflict menu:
  #   conflict menu 6 (Switch back) -> restore menu 1 (Remove my changes — restore creator's version before my edits)
  setup_conflict_plugin pc5 test.c5
  base_pc5_sha=$(git -C "$W4/test.c5" rev-parse HEAD~1)
  printf '6\n1\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT test.c5" "$WORK/conflict-reset.ts" </dev/null >/dev/null
  check_eq "interactive conflict: switch back restored already-installed base snapshot" "$base_pc5_sha" \
    "$(git -C "$W4/test.c5" rev-parse HEAD)"
  check_eq "interactive conflict: switch back removed upstream remote" no \
    "$(git -C "$W4/test.c5" remote get-url upstream >/dev/null 2>&1 && echo yes || echo no)"

  # 6) Leave paused for later (conflict menu index 7) — exits cleanly while staying paused
  setup_conflict_plugin pc6 test.c6
  printf '7\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT test.c6" "$WORK/conflict-pause.ts" </dev/null >/dev/null
  check_eq "interactive conflict: leave paused exits 0" 0 "$?"
  check_eq "interactive conflict: leave paused stays in rebase" true \
    "$([[ -d $W4/test.c6/.git/rebase-merge ]] && echo true || echo false)"

  echo "== graft: interactive save (commit) local changes (pseudo-tty) =="
  W5="$WORK/plugins-w5"
  mkdir -p "$W5"
  export OMARCHY_PLUGINS_DIR="$W5"

  # 1) Unforked plugin with uncommitted edits only: empty description cancels safely,
  #    non-empty description stages & commits everything cleanly.
  make_plugin_origin pd1 test.dirty1
  git clone -q "$WORK/pd1.git" "$W5/test.dirty1"
  git -C "$W5/test.dirty1" config user.email t@t
  git -C "$W5/test.dirty1" config user.name T
  echo "my-note" >"$W5/test.dirty1/sub/note.txt"
  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  FAKE_GUM_INPUT="" script -qec "$GRAFT" "$WORK/dirty-cancel.ts" </dev/null >/dev/null
  check_eq "save local changes: empty message leaves HEAD untouched" "base" \
    "$(git -C "$W5/test.dirty1" log -1 --format=%s)"
  check_eq "save local changes: empty message leaves file uncommitted" yes \
    "$([[ -n $(git -C "$W5/test.dirty1" status --porcelain) ]] && echo yes || echo no)"

  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  FAKE_GUM_INPUT="my local tweak" script -qec "$GRAFT" "$WORK/dirty-save.ts" </dev/null >/dev/null
  dirty_sub_menu="$(cat "$WORK/chooser-menu")"
  check_eq "save local changes: submenu offers Save (commit) my local changes" yes \
    "$(grep -q '^Save (commit) my local changes$' <<<"$dirty_sub_menu" && echo yes)"
  check_eq "save local changes: committed with entered message" "my local tweak" \
    "$(git -C "$W5/test.dirty1" log -1 --format=%s)"
  check_eq "save local changes: working tree is clean" "" \
    "$(git -C "$W5/test.dirty1" status --porcelain)"
  check_eq "save local changes: plugin is clean in diverged survey" "[]" \
    "$("$DIVERGED" --json test.dirty1)"

  # 2) Unforked plugin with BOTH uncommitted local edits AND waiting creator updates:
  #    chooser surfaces both; saving local edits stays strictly local (no auto-merge/push),
  #    and a subsequent graft merges cleanly.
  make_plugin_origin pd2 test.dirty2
  git clone -q "$WORK/pd2.git" "$W5/test.dirty2"
  git -C "$W5/test.dirty2" config user.email t@t
  git -C "$W5/test.dirty2" config user.name T
  echo "my-extra" >"$W5/test.dirty2/sub/custom.txt"
  upstream_commit pd2 "creator update while dirty" "creator-v2"
  # Capture main menu first by picking Done (*)
  printf '*\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/dirty-both-menu.ts" </dev/null >/dev/null
  dirty_main_menu="$(cat "$WORK/chooser-menu")"
  check_eq "dirty unforked plugin with creator updates surfaces both in main menu" yes \
    "$(grep -q '1 creator update · uncommitted edits' <<<"$dirty_main_menu" && echo yes)"

  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  FAKE_GUM_INPUT="my custom note" script -qec "$GRAFT" "$WORK/dirty-save-only.ts" </dev/null >/dev/null
  check_eq "save local changes (dirty+incoming): committed locally" "my custom note" \
    "$(git -C "$W5/test.dirty2" log -1 --format=%s)"
  check_eq "save local changes (dirty+incoming): did not auto-merge upstream yet" "base" \
    "$(cat "$W5/test.dirty2/sub/Service.qml")"
  # Subsequent graft merges the waiting creator update cleanly on top.
  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  script -qec "$GRAFT" "$WORK/dirty-then-graft.ts" </dev/null >/dev/null
  check_eq "subsequent graft: local commit replayed on top" "my custom note" \
    "$(git -C "$W5/test.dirty2" log -1 --format=%s)"
  check_eq "subsequent graft: creator update integrated underneath" "creator update while dirty" \
    "$(git -C "$W5/test.dirty2" log --format=%s -2 | tail -1)"
  check_eq "subsequent graft: creator file updated" "creator-v2" \
    "$(cat "$W5/test.dirty2/sub/Service.qml")"
  check_eq "subsequent graft: local file preserved" "my-extra" \
    "$(cat "$W5/test.dirty2/sub/custom.txt")"
  check_eq "subsequent graft: plugin is clean in diverged survey" "[]" \
    "$("$DIVERGED" --json test.dirty2)"

  # 3) Forked plugin with uncommitted edits: saving MUST stay strictly local and NEVER publish!
  make_plugin_origin pd3 test.dirty3
  git clone -q "$WORK/pd3.git" "$W5/test.dirty3"
  git -C "$W5/test.dirty3" config user.email t@t
  git -C "$W5/test.dirty3" config user.name T
  git -C "$W5/test.dirty3" remote rename origin upstream
  git clone -q --bare "$WORK/pd3.git" "$WORK/fork-pd3.git"
  git -C "$W5/test.dirty3" remote add origin "$WORK/fork-pd3.git"
  git -C "$W5/test.dirty3" fetch -q origin
  echo "fork-edit" >"$W5/test.dirty3/sub/fork-only.txt"
  : >"$FAKE_GUM_CONFIRM_LOG"
  printf '0\n0\n' >"$FAKE_GUM_QUEUE"
  FAKE_GUM_INPUT="fork local edit" script -qec "$GRAFT" "$WORK/dirty-fork-save.ts" </dev/null >/dev/null
  check_eq "save local changes (fork): committed locally" "fork local edit" \
    "$(git -C "$W5/test.dirty3" log -1 --format=%s)"
  check_eq "save local changes (fork): NEVER pushed to fork" "base" \
    "$(git -C "$WORK/fork-pd3.git" log -1 --format=%s)"
  check_eq "save local changes (fork): did not prompt to push" no \
    "$(grep -q 'Push ' "$FAKE_GUM_CONFIRM_LOG" && echo yes || echo no)"

  # 4) Interactive graft with --yes STILL prompts explicitly with the verified push destination!
  upstream_commit pd3 "creator update for explicit publish check" "creator-v3"
  : >"$FAKE_GUM_CONFIRM_LOG"
  FAKE_GUM_CONFIRM=no script -qec "$GRAFT test.dirty3 --yes" "$WORK/publish-decline.ts" </dev/null >/dev/null
  check_eq "interactive --yes still prompted explicitly with exact verified push URL" yes \
    "$(grep -qF "to $WORK/fork-pd3.git (branch main)?" "$FAKE_GUM_CONFIRM_LOG" && echo yes)"
  check_eq "declining interactive publish consent left fork untouched" "base" \
    "$(git -C "$WORK/fork-pd3.git" log -1 --format=%s)"

  export OMARCHY_PLUGINS_DIR="$W3"
  unset FAKE_GUM_QUEUE FAKE_GUM_MENU
else
  echo "  skip - script(1) unavailable"
fi

echo "== graft: chooser empty & dirty states =="
touch "$W3/test.ten/dirty-note"
out=$("$GRAFT" 2>&1)
check_eq "dirty-only state exits 0" 0 "$?"
check_eq "dirty-only state surfaces uncommitted changes" yes "$(grep -q 'Uncommitted changes.*test.ten' <<<"$out" && echo yes)"
rm "$W3/test.ten/dirty-note"

out=$("$GRAFT" 2>&1)
check_eq "empty state exits 0" 0 "$?"
check_eq "empty state reports nothing waiting" yes "$(grep -q 'All plugins are up to date' <<<"$out" && echo yes)"
check_eq "empty state suggests the fork wizard" yes "$(grep -q 'omarchy-plugin-fork' <<<"$out" && echo yes)"

# ---- fork ------------------------------------------------------------------

echo "== fork: refusals =="
"$FORK" nope.plugin >/dev/null 2>&1
check_eq "unknown plugin refused" 1 "$?"
"$FORK" test.nine >/dev/null 2>&1
check_eq "already-forked plugin refused" 1 "$?"
export OMARCHY_PLUGINS_DIR="$WORK/plugins"

echo "== fork: URL parser & push destination verification =="
# shellcheck source=../lib/omarchy-plugin-graft-common.sh
source "$ROOT/lib/omarchy-plugin-graft-common.sh"
check_eq "https url" "TMartinPPC/plugin" "$(github_repo_of_url "https://github.com/TMartinPPC/plugin.git")"
check_eq "https url no suffix" "bjarneo/plugin" "$(github_repo_of_url "https://github.com/bjarneo/plugin")"
check_eq "ssh url" "bjarneo/plugin" "$(github_repo_of_url "git@github.com:bjarneo/plugin.git")"
check_eq "ssh:// url" "Somnius/Plugin" "$(github_repo_of_url "ssh://git@github.com/Somnius/Plugin")"
check_eq "non-github rejected" "" "$(github_repo_of_url "https://gitlab.com/foo/bar.git" 2>/dev/null || echo "")"

# Verify GitHub push destination checks (fork parent match, push permission).
make_plugin_origin pgh test.ghverify
WGH="$WORK/plugins-gh"
mkdir -p "$WGH"
git clone -q "$WORK/pgh.git" "$WGH/test.ghverify"
git -C "$WGH/test.ghverify" remote set-url origin "https://github.com/FakeUser/my-fork.git"
git -C "$WGH/test.ghverify" remote add upstream "https://github.com/RealCreator/my-fork.git"

printf 'true\tRealCreator/my-fork\ttrue\n' >"$WORK/gh/FakeUser_my-fork"
verify_push_destination "$WGH/test.ghverify"
check_eq "verify_push_destination accepts verified GitHub fork" 0 "$?"
check_eq "verify_push_destination labels verified GitHub fork" \
  "https://github.com/FakeUser/my-fork.git (verified GitHub fork)" "$VERIFIED_PUSH_DESC"

printf 'true\tOtherOwner/other-repo\ttrue\n' >"$WORK/gh/FakeUser_my-fork"
verify_push_destination "$WGH/test.ghverify"
check_eq "verify_push_destination rejects GitHub fork with wrong parent" 1 "$?"

printf 'true\tRealCreator/my-fork\tfalse\n' >"$WORK/gh/FakeUser_my-fork"
verify_push_destination "$WGH/test.ghverify"
check_eq "verify_push_destination rejects GitHub repo without push access" 1 "$?"

echo "== fork wizard: auto-detected GitHub fork =="
make_plugin_origin pb test.eleven
W1="$WORK/plugins-w1"
mkdir -p "$W1"
git clone -q "$WORK/pb.git" "$W1/test.eleven"
git -C "$W1/test.eleven" config user.email t@t
git -C "$W1/test.eleven" config user.name T
git -C "$W1/test.eleven" remote set-url origin "https://github.com/FakeUser/some-fork.git"
printf '1\trealcreator/real-plugin\n' >"$WORK/gh/FakeUser_some-fork"
export FAKE_GUM_QUEUE="$WORK/wizard-queue"
export OMARCHY_PLUGINS_DIR="$W1"
printf '0\n*\n' >"$FAKE_GUM_QUEUE"
"$FORK" --yes >/dev/null 2>&1
check_eq "wizard added auto-detected upstream" "https://github.com/realcreator/real-plugin.git" \
  "$(git -C "$W1/test.eleven" remote get-url upstream)"
git -C "$W1/test.eleven" remote set-url upstream "$WORK/pb.git"
git -C "$W1/test.eleven" fetch -q upstream
git -C "$W1/test.eleven" remote set-head upstream -a
ahead_commits "$W1/test.eleven" 1 local
upstream_commit pb "upstream badge" badge-line
out=$("$DIVERGED" --fetch --json test.eleven)
check_eq "upstream now resolves for graft" refs/remotes/upstream/HEAD "$(jq -r '.[0].upstream' <<<"$out")"
export OMARCHY_PLUGINS_DIR="$WORK/plugins"

echo "== fork wizard: manual URL entry & safety checks =="
make_plugin_origin pc test.twelve
W2="$WORK/plugins-w2"
mkdir -p "$W2"
git clone -q "$WORK/pc.git" "$W2/test.twelve"
git -C "$W2/test.twelve" config user.email t@t
git -C "$W2/test.twelve" config user.name T
git -C "$W2/test.twelve" remote set-url origin "https://gitlab.com/creator/plugin.git"
export OMARCHY_PLUGINS_DIR="$W2"

# Unsafe transport helper URL must be rejected.
printf '0\n*\n' >"$FAKE_GUM_QUEUE"
export FAKE_GUM_INPUT="ext::sh -c true"
"$FORK" --yes >/dev/null 2>&1
check_eq "wizard rejected ext:: transport URL" no \
  "$(git -C "$W2/test.twelve" remote get-url upstream >/dev/null 2>&1 && echo yes || echo no)"

# Self-pointing URL (same as origin) must be rejected.
printf '0\n*\n' >"$FAKE_GUM_QUEUE"
export FAKE_GUM_INPUT="https://gitlab.com/creator/plugin"
"$FORK" --yes >/dev/null 2>&1
check_eq "wizard rejected self-pointing upstream URL" no \
  "$(git -C "$W2/test.twelve" remote get-url upstream >/dev/null 2>&1 && echo yes || echo no)"

# Valid manual URL succeeds.
printf '0\n*\n' >"$FAKE_GUM_QUEUE"
export FAKE_GUM_INPUT="https://github.com/manualcreator/manual-plugin"
"$FORK" --yes >/dev/null 2>&1
check_eq "wizard added manual upstream" "https://github.com/manualcreator/manual-plugin" \
  "$(git -C "$W2/test.twelve" remote get-url upstream)"

# Self-pointing upstream already present on disk is surfaced for removal.
git -C "$W2/test.twelve" remote set-url upstream "https://gitlab.com/creator/plugin.git"
export FAKE_GUM_MENU="$WORK/wizard-self-menu"
printf '*\n' >"$FAKE_GUM_QUEUE"
"$FORK" --yes >/dev/null 2>&1
check_eq "wizard flags existing self-pointing upstream" yes \
  "$(grep -q 'upstream points to origin' "$WORK/wizard-self-menu" && echo yes)"

unset FAKE_GUM_INPUT FAKE_GUM_QUEUE FAKE_GUM_MENU OMARCHY_PLUGINS_DIR

# ---- summary ----------------------------------------------------------------

echo
echo "passed: $pass  failed: $failed"
[[ $failed == 0 ]]
