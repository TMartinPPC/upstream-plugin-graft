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

# "https://github.com/OWNER/REPO.git" | "git@github.com:OWNER/REPO.git" |
# "ssh://git@github.com/OWNER/REPO" -> "OWNER/REPO" (empty on no match).
github_repo_of_url() {
  local url="${1%.git}"
  if [[ $url =~ github\.com[:/]+([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]]; then
    echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

# Verify that origin's resolved push destination is unambiguous, safe, distinct
# from upstream, and (when GitHub + gh are available) matches a repo the user
# can push to and is not a fork of a different upstream.
# Sets VERIFIED_PUSH_URL, VERIFIED_PUSH_DESC, and VERIFIED_PUSH_ERR.
VERIFIED_PUSH_URL=""
VERIFIED_PUSH_DESC=""
VERIFIED_PUSH_ERR=""
verify_push_destination() {
  local dir="$1" fetch_url push_url upstream_url gh_origin gh_up gh_info is_fork parent_full can_push
  local -a push_urls=()
  VERIFIED_PUSH_URL=""
  VERIFIED_PUSH_DESC=""
  VERIFIED_PUSH_ERR=""

  if ! has_real_upstream "$dir"; then
    VERIFIED_PUSH_ERR="no separate upstream remote is configured"
    return 1
  fi

  fetch_url=$(git -C "$dir" remote get-url origin 2>/dev/null || true)
  if [[ -z $fetch_url ]]; then
    VERIFIED_PUSH_ERR="origin remote has no URL configured"
    return 1
  fi

  mapfile -t push_urls < <(git -C "$dir" remote get-url --push --all origin 2>/dev/null || true)
  if (( ${#push_urls[@]} != 1 )); then
    VERIFIED_PUSH_ERR="origin has ${#push_urls[@]} push URLs configured; push manually after checking 'git remote -v'"
    return 1
  fi
  push_url=${push_urls[0]}

  if [[ $push_url != "$fetch_url" ]]; then
    VERIFIED_PUSH_ERR="origin push destination ($push_url) differs from fetch URL ($fetch_url); refusing to push automatically"
    return 1
  fi

  if ! check_git_url "$push_url" >/dev/null 2>&1; then
    VERIFIED_PUSH_ERR="origin push destination ($push_url) failed git URL safety validation"
    return 1
  fi

  upstream_url=$(git -C "$dir" remote get-url upstream 2>/dev/null || true)
  if [[ -z $upstream_url || $(norm_repo_url "$push_url") == "$(norm_repo_url "$upstream_url")" ]]; then
    VERIFIED_PUSH_ERR="origin push destination matches upstream ($upstream_url); refusing to push to creator repo"
    return 1
  fi

  local desc="$push_url"
  gh_origin=$(github_repo_of_url "$push_url" 2>/dev/null || true)
  if [[ -n $gh_origin ]] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh_info=$(gh api "repos/$gh_origin" \
      --jq '[(.fork // false), (.parent.full_name // ""), (if (.permissions | type) == "object" and (.permissions | has("push")) then .permissions.push else "unknown" end)] | @tsv' \
      2>/dev/null || true)
    if [[ -n $gh_info ]]; then
      IFS=$'\t' read -r is_fork parent_full can_push <<<"$gh_info"
      if [[ $can_push == false ]]; then
        VERIFIED_PUSH_ERR="GitHub reports you do not have push access to $push_url"
        return 1
      fi
      if [[ $is_fork == true ]]; then
        gh_up=$(github_repo_of_url "$upstream_url" 2>/dev/null || true)
        if [[ -n $gh_up && -n $parent_full && ${parent_full,,} != "${gh_up,,}" ]]; then
          VERIFIED_PUSH_ERR="GitHub reports $push_url is a fork of $parent_full, not $gh_up; refusing to push automatically"
          return 1
        fi
        desc="$push_url (verified GitHub fork)"
      elif [[ $is_fork == false ]]; then
        desc="$push_url (GitHub repository)"
      fi
    fi
  fi

  VERIFIED_PUSH_URL="$push_url"
  VERIFIED_PUSH_DESC="$desc"
  return 0
}

# Best-effort refresh of the bar badge across all monitors via ShellIpc.
refresh_graft_widget() {
  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell -q io.github.tmartinppc.plugin-graft refresh >/dev/null 2>&1 || true
  fi
}
