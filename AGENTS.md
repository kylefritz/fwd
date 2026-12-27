# Working on fwd

How changes to fwd are made. The README covers using it; `make test` and
`make app` build and test it.

## Every new feature logs what it does

fwd runs on someone's laptop and talks to hosts we can't see, so the log is
how a problem gets diagnosed after the fact. Each new feature writes to it
with `log.write(_:host:)`:

- each step it takes, and which way it went (fwd's connection or a one-off
  ssh, a setting that turned it off);
- what came back, summarized: counts, names, how long it took;
- every failure, with the message the user didn't see in full.

Log enough to answer "why did it show that?" from the log alone. Never log
secrets. The log is `~/Library/Logs/fwd/fwd.log` (`$FWD_HOME/logs/fwd.log`
when `FWD_HOME` is set), and it's what the Report a Bug window attaches.

## Releases and version numbers

Every green push to `main` publishes a beta, `v<next patch>-beta.<run>`,
counting up from the last release tag. A release is a tag `vX.Y.Z` pushed on
a commit whose CI passed; `release.yml` publishes it and updates the Homebrew
tap.

Pick the number by what changed since the last release (`git log
<last tag>..main`). While fwd is below 1.0:

- a new feature or a change in behavior bumps the minor: 0.2.1 → 0.3.0;
- only fixes bump the patch: 0.3.0 → 0.3.1.

The beta number is just a guess at the next patch, so don't copy it. Minor
and patch releases ship without asking: push the tag, then say which number
you used and why. Ask first for a major bump, including 1.0.0. Check the
number before you push. Once the release run starts, cancelling it may not
stop it publishing, so a wrong number usually means releasing again rather
than taking it back.

## Check pull requests for bot reviews

Codex (the `chatgpt-codex-connector` app) reviews pull requests here and
leaves inline comments with a priority badge like P2. After each push to a
pull request, and again before merging, read what it left:

```sh
gh pr view 42 --json reviews,comments    # reviews and top-level comments
gh api repos/kylefritz/fwd/pulls/42/comments --jq '.[] | "\(.user.login) \(.path):\(.line) \(.body)"'
```

The second command lists the inline comments on lines of code, where most
findings land; `gh pr view` doesn't show those. Codex can take a few
minutes after a push, so check again once CI is done. Fix each finding that
holds up, or say in the pull request why it doesn't, before merging.

## Pull requests need screenshots

A pull request that changes anything you can see includes screenshots in its
description, under a `## Screenshots` heading, so it can be reviewed without
building the app. Show the state the change is about (an open menu, an error,
a toggle switched on), and before and after for a visual fix. Look at each
image yourself before posting it.

The app can draw itself with no one at the screen. After `swift build`:

| Flag | Draws |
|------|-------|
| `.build/debug/fwd --snapshot-panel out.png` | the menu bar panel |
| `--snapshot-hero out.png` | the README picture (run it against a demo ssh config) |
| `--snapshot-report out.png` | the Report a Bug window |
| `--snapshot-commands out.png` | the Command Line Activity window, with made-up rows |
| `--snapshot-herdr out.png` | the VS Code button's menu in each state, and a list long enough to scroll |
| `--snapshot-names out.png` | the Open Forwards by Name window in each state |
| `--snapshot-guard out.png` | a host card warning about another program's ssh, unguarded and guarded |
| `--light` | any of these in light mode |
| `--show-hidden` | the panel with its Hidden hosts list open |

Run snapshots with `FWD_HOME` pointed at a scratch folder and
`FWD_STATS_SERVER=` (empty), so they don't touch your own fwd or send pings.

### Attaching the images

Upload them with GitHub's own attachments (gh 2.102 or later):

```sh
gh pr edit 42 --attach './panel-error.png#The panel with a host that needs attention'
```

`--attach` uploads each file to `github.com/user-attachments/assets/<id>`
and appends it to the description; the text after `#` is the alt text, and
without it the file name is used, so name files for what they show. Put the
images under the `## Screenshots` heading. `pr-screenshots <files…>` does
both for the current branch's pull request. `gh pr comment` and the
`gh issue` commands take `--attach` too.

Older pull requests hold their images in commits under `refs/uploads/`
(clones don't fetch that namespace). Never delete those refs: the old
descriptions still load their images from them.
