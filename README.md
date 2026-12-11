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

![Graft review](docs/graft-review.png)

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
  - `omarchy-plugin-graft [id | --all] [--yes]` — fetch the creator's
    default-branch tip, review what's incoming, then:
    - no local commits? behaves exactly like `omarchy plugin update`
      (review + confirm + `--ff-only`)
    - local commits? rebases them onto the upstream tip; a conflict pauses
      the rebase — resolve, `git add`, and re-run the same command to continue
    - fork setups (`upstream` remote, see below): offers to force-with-lease
      push replayed commits back to your fork after grafting
    - reloads plugins in the running Omarchy shell (`omarchy-shell -q shell reloadPlugins`)
      once any graft lands and refreshes the bar badge via `ShellIpc`
    - run with no id for an interactive picker that lists paused rebases and
      graft candidates (plugins with local commits and incoming upstream work)
      plus two separated actions: one entry that runs the native
      `omarchy plugin update` for every plain plugin with pending updates,
      and a shortcut into the fork setup wizard
  - `omarchy-plugin-fork [id] [--yes]` — setup wizard (no id) or one-shot
    GitHub fork (`<id>`): `gh repo fork --remote` forks the origin, renames
    `origin` → `upstream`, points `origin` at your fork, and offers to push
    your local commits. Then vanilla `omarchy plugin update` works again
    (against your fork) and graft keeps tracking the creator.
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

Requires: Omarchy 4.6+, git, jq, gum (all ship with Omarchy), and `gh` for
GitHub fork auto-detection and `omarchy-plugin-fork <id>`.

## The rebase pause-on-conflict loop

Graft never force-resets anything. When a rebase hits a conflict it stops
and tells you which files are unresolved; you finish it in the plugin
directory (`git -C ~/.config/omarchy/plugins/<id> status`) and re-run:

```sh
omarchy-plugin-graft bjarneo.workspace-layout   # resumes the paused rebase
```

`git rebase --abort` at any point drops back to your pre-graft state. If an
upstream tip somehow validates as broken, graft rolls back to where you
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
