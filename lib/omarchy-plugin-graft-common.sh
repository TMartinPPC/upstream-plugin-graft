#!/bin/bash
# Shared helpers for omarchy-plugin-diverged, omarchy-plugin-graft, and
# omarchy-plugin-fork. Sourced by each script; not intended to run directly.

valid_plugin_id() {
  [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $1 != *..* ]]
}

# True when $1 is a real (non-symlinked) git-managed third-party plugin folder.
# Symlinked dev plugin folders and git-less built-in clones are out of scope.
is_managed_plugin_dir() {
  local dir="${1%/}"
  [[ ! -L $dir && -d $dir/.git ]]
}

# Normalize a repo URL so the same repo compares equal across schemes:
# git@host:path, ssh://, https://, .git suffix, case.
norm_repo_url() {
  local url="$1"
  url=${url#ssh://}
  url=${url#file://}
  url=${url#https://}
  url=${url#http://}
  url=${url#git@}
  url=${url#*@}
  url=${url%.git}
  url=${url//://}
  url=${url%/}
  printf '%s' "${url,,}"
}

# Validate a user-supplied git URL against option injection and transport
# helpers (e.g. ext::), using Omarchy 4.6's omarchy-git-url-check when present.
check_git_url() {
  local url="${1-}"
  if command -v omarchy-git-url-check >/dev/null 2>&1; then
    omarchy-git-url-check "$url"
    return $?
  fi
  [[ -n $url ]] || { echo "a git URL is required" >&2; return 1; }
  if [[ $url == -* || $url =~ ^[A-Za-z0-9][A-Za-z0-9+.-]*:: ]]; then
    echo "'$url' names a git option or transport helper, not a repository." >&2
    return 1
  fi
  if [[ $url =~ ^([A-Za-z0-9][A-Za-z0-9+.-]*):// ]]; then
    case "${BASH_REMATCH[1]}" in
    ssh | git | git+ssh | ssh+git | http | https | ftp | ftps | file) return 0 ;;
    *)
      echo "'$url' names unsupported transport '${BASH_REMATCH[1]}'." >&2
      return 1
      ;;
    esac
  fi
  return 0
}

# True when a remote named upstream exists and is NOT just another spelling
# of origin — a mis-set upstream pointing at the same repo as origin would
# make graft/survey compare the clone against itself.
has_real_upstream() {
  local dir="$1" up origin
  git -C "$dir" remote get-url upstream >/dev/null 2>&1 || return 1
  up=$(norm_repo_url "$(git -C "$dir" remote get-url upstream 2>/dev/null)") || return 1
  origin=$(git -C "$dir" remote get-url origin 2>/dev/null) || return 0
  [[ $up != "$(norm_repo_url "$origin")" ]]
}

# The remote ref standing for "the original creator's default branch tip".
# A remote literally named upstream IS the fork declaration; its tracking
# refs may not exist yet (added by the wizard, fetch failed), in which case
# the placeholder ref is reported and the survey flags the plugin as
# unresolved until a graft/fetch records the tip.
upstream_ref() {
  local dir="$1" ref=""
  if has_real_upstream "$dir"; then
    for ref in refs/remotes/upstream/HEAD refs/remotes/upstream/main refs/remotes/upstream/master; do
      if [[ -n $(git -C "$dir" rev-parse --verify --quiet "$ref" 2>/dev/null) ]]; then
        echo "$ref"
        return 0
      fi
    done
    # Fall back to any fetched remote-tracking branch under upstream/ before
    # returning the placeholder HEAD ref (handles non-main/master default branches).
    ref=$(git -C "$dir" for-each-ref --count=1 --format='%(refname)' refs/remotes/upstream/ 2>/dev/null || true)
    if [[ -n $ref ]]; then
      echo "$ref"
      return 0
    fi
    echo "refs/remotes/upstream/HEAD"
    return 0
  fi
  for ref in refs/remotes/origin/HEAD refs/remotes/origin/main refs/remotes/origin/master; do
    if [[ -n $(git -C "$dir" rev-parse --verify --quiet "$ref" 2>/dev/null) ]]; then
      echo "$ref"
      return 0
    fi
  done
  ref=$(git -C "$dir" for-each-ref --count=1 --format='%(refname)' refs/remotes/origin/ 2>/dev/null || true)
  if [[ -n $ref ]]; then
    echo "$ref"
    return 0
  fi
  return 1
}

remote_of_ref() {
  local r="${1#refs/remotes/}"
  echo "${r%%/*}"
}

in_rebase() {
  local dir="$1"
  [[ -d $dir/.git/rebase-merge || -d $dir/.git/rebase-apply ]]
}

# Friendly display name from manifest.json (.name), falling back to plugin id.
plugin_display_name() {
  local dir="$1" id="$2" name=""
  if [[ -r $dir/manifest.json ]]; then
    name=$(jq -r '.name // empty' "$dir/manifest.json" 2>/dev/null || true)
  fi
  if [[ -n $name ]]; then
    printf '%s' "$name"
  else
    printf '%s' "$id"
  fi
}

# Best-effort refresh of the bar badge across all monitors via ShellIpc.
refresh_graft_widget() {
  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell -q io.github.tmartinppc.plugin-graft refresh >/dev/null 2>&1 || true
  fi
}
