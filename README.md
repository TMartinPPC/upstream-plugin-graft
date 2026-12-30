# upstream-plugin-graft

Keep locally-modified Omarchy plugin clones in sync with their original
creators. `omarchy plugin update` fast-forwards, which stops working the
moment you commit your own changes; graft rebases your commits on top of
upstream instead, so both sides land.

```
your clone:  A---B (upstream 1.3)
                  \
                   C---D  (your changes)
after graft: A---B---E---F (upstream 1.4)
                          \
                           C'--D'  (your changes, replayed)
```

![Plugin Graft preview](preview.png)

## What's here

- `bin/` & `lib/` — the CLI (bundled with the plugin and optionally installed
  into `~/.local/bin`):
  - `omarchy-plugin-diverged [--fetch] [--json] [id...]` — survey of
    installed git-cloned plugins that need *grafting*: upstream commits
    waiting on a fork setup, uncommitted changes, local commits with
    incoming upstream work, or a paused graft rebase. Plugins that merely
    carry local commits (already grafted, nothing waiting) are not reported,
    and neither are plain plugins (origin is the creator, no local work)
    that only need a normal update — that is `omarchy plugin update`
    territory and does not light the badge. Exit 0 when at least one needs
    attention, 1 when none do (like `omarchy-update-available`). Without
    `--fetch` it is purely local and sees upstream tips only as of the last
    graft; `--fetch` refreshes each graft-relevant plugin's tip first (what
    the bar widget uses, so "nothing waiting" is trustworthy).
  - `omarchy-plugin-graft [id | --all] [--yes] [--push-to <url>] [--reset [--commit <40-char-sha>]]` — fetch the creator's
    default-branch tip, review what's incoming, then:
    - no local commits? behaves exactly like `omarchy plugin update`
      (review + confirm + `--ff-only`)
    - local commits? rebases them onto the upstream tip; a conflict pauses
      the rebase — resolve, `git add`, and re-run to continue (or cancel /
      switch back to the original plugin from the menu)
    - fork setups (`upstream` remote, see below): after grafting, verifies
      the exact push destination URL (single push URL matching fetch URL,
      safe scheme, distinct from upstream, and GitHub fork/access check when
      `gh` is signed in), displays it, and asks for separate explicit
      confirmation before force-with-lease pushing. Global `--yes` never
      auto-publishes; non-interactive publication requires `--push-to <verified-url>`.
    - `--reset`: discards local custom changes and switches the plugin back
      to an exact, verified creator commit (your GitHub fork is not deleted).
      Interactively you review and choose between the already-installed local
      base snapshot (zero new upstream code) or a reviewed exact creator SHA
      before confirming; non-interactive `--reset --yes` requires `--commit <40-char-sha>`.
    - reloads plugins in the running Omarchy shell (`omarchy-shell -q shell reloadPlugins`)
      once any update lands and refreshes the bar badge via `ShellIpc`
    - run with no id for a plain-English interactive menu grouped by
      customized plugins (with per-plugin actions to save/commit uncommitted
      local edits locally without publishing, merge creator updates onto saved
      changes, resume/cancel a paused conflict, view uncommitted edits, or
      switch back to the original plugin), unmodified plugin updates, and fork
      management
  - `omarchy-plugin-fork [id] [--yes]` — setup wizard (no id) or one-shot
    GitHub fork (`<id>`): `gh repo fork --remote` forks the origin, renames
    `origin` → `upstream`, points `origin` at your fork, verifies the push
    destination URL, and asks for separate explicit confirmation before
    pushing your local commits (never auto-published by `--yes`). Then vanilla
    `omarchy plugin update` works again (against your fork) and graft keeps
    tracking the creator.
- Root plugin files (`manifest.json`, `BarWidget.qml`, `i18n/`) — the Omarchy
  4.6 bar widget (`io.github.tmartinppc.plugin-graft`): a badge showing how
  many plugins need upstream sync, hidden when everything is in sync. Left
  click opens `omarchy-plugin-graft` in a presentation terminal; right or
  middle click rescans.

## First launch: tell graft which plugins are forks

Run the setup wizard once after installing:

```sh
omarchy-plugin-fork
```

It surveys every git-managed plugin and classifies each one:

- **already has a real `upstream` remote** → shown as done
- **broken self-pointing `upstream` remote** (same repo as `origin`) → offers
  to remove or replace it
- **origin is a GitHub fork** → detected automatically via the GitHub API
  (`gh api repos/OWNER/REPO` reports the fork parent); confirming adds the
  `upstream` remote for you, no typing
- **plain GitHub plugin** → offers to fork it onto your GitHub account with
  `gh repo fork`, or enter an upstream URL manually
- **anything else** → you enter the creator's URL manually

Why this matters: cloning your own fork from GitHub creates only an
`origin` remote — git on your machine knows nothing about GitHub's
fork relationship, so without an `upstream` remote graft would treat your
fork as the creator repo and never see the original's changes.

![Setup wizard](docs/setup-wizard.png)

The bar badge is driven by the survey, which reports each plugin's state
in one line (`omarchy-plugin-diverged`):

![Diverged survey](docs/diverged.png)

## Install (Omarchy 4.6+)

### Direct via Omarchy

```sh
omarchy plugin add https://github.com/TMartinPPC/upstream-plugin-graft.git --enable
```

The bar widget invokes the `bin/` scripts bundled inside the plugin folder
automatically, so no separate install step is required unless you also want
`omarchy-plugin-graft`, `omarchy-plugin-diverged`, and `omarchy-plugin-fork`
on your `$PATH`.

### From a local checkout (development or CLI on `$PATH`)

```sh
./install.sh          # symlinks CLI to ~/.local/bin and plugin for live editing
./install.sh --copy   # installs standalone copies instead
```

Then enable "Plugin Graft" from the Omarchy bar settings, or:

```sh
omarchy plugin enable io.github.tmartinppc.plugin-graft --section right
# or, idempotently:
omarchy bar put io.github.tmartinppc.plugin-graft --section right
```

## Dependencies

- **Required (ship with Omarchy 4.6+):** `git`, `jq`, `gum`, `omarchy-shell`, `omarchy-plugin-validate`, `omarchy-plugin-update`
- **Optional:**
  - `gh` (GitHub CLI) — for GitHub fork auto-detection and one-click forking in `omarchy-plugin-fork`
  - `delta` — for syntax-highlighted diff stats during update review
  - An Omarchy default coding agent (`omarchy default agent`) — for the optional in-terminal AI conflict review

## Remove

If installed with `omarchy plugin add`:

```sh
omarchy plugin remove io.github.tmartinppc.plugin-graft
```

If you also ran `./install.sh`, remove the optional `~/.local/bin` CLI links/copies (and standalone lib if `--copy` was used):

```sh
rm -f ~/.local/bin/omarchy-plugin-graft \
      ~/.local/bin/omarchy-plugin-diverged \
      ~/.local/bin/omarchy-plugin-fork
rm -rf ~/.local/lib/omarchy-plugin-graft
```

## License

[MIT](LICENSE) © Tyler Martin

## Handling update conflicts

Graft never force-resets anything without asking. When an update conflicts
with your custom changes in an interactive session, it pauses right in the
same window and lets you choose how to resolve it:

- **Ask default coding agent to review & resolve** — launches your configured
  Omarchy default agent (`omarchy-agent --inline --pick --prompt ...`) right
  inside the plugin folder with a fixed review prompt (no repository-controlled
  metadata or filenames interpolated) so it can inspect the conflict directly
  via git, explain what changed on both sides, recommend the best path forward,
  and resolve on your go-ahead
- **Open in editor** — opens the conflicted file(s) in `$EDITOR`, verifies
  conflict markers are gone, auto-stages, and continues automatically
- **Keep my version** or **Use creator's version** — resolves without needing
  to remember git rebase's flipped `--ours`/`--theirs` flags (and skips
  commits fully superseded by upstream)
- **Open a shell in the plugin folder** — drop straight into the folder to
  resolve manually (or with an AI coding agent), then type `exit` to return
- **Cancel update & restore previous state** (`git rebase --abort`)
- **Switch back to original plugin** (discards local changes and tracks the
  creator directly; your GitHub fork is not deleted)
- **Leave paused for later** — click the bar badge or run `omarchy-plugin-graft`
  whenever you're ready to resume

In non-interactive / `--yes` runs, a conflict pauses and exits `1` with the
plugin folder path and conflicted file list so scripts can handle it cleanly.
If an upstream tip somehow validates as broken, graft rolls back to where you
started (same rule as `omarchy plugin update`).

## Notes

- Scope: third-party plugin clones with a `.git` in
  `~/.config/omarchy/plugins`. First-party clones (`omarchy plugin clone`,
  no git history) and symlinked dev plugin folders are skipped.
- Upstream means the remote's default branch tip (`HEAD`), the same
  granularity `omarchy plugin update` uses.
- The badge refreshes at shell start, when full network connectivity comes
  up, on right/middle click, and over `ShellIpc` after CLI runs; it does not
  poll on a timer.
