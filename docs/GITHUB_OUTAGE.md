# GitHub outage

GitHub is the source of truth for this repository. The second copy is the
Forgejo pull mirror on homeserver:

- `https://git.gapul.net/gapul/dotfiles.git` (public read, through the
  cloudflared tunnel, so it does not depend on GitHub)
- Mirrors `https://github.com/gapul/dotfiles.git` every 15 minutes, all branches
- homeserver's nightly `system.autoUpgrade` and hourly `self-deploy.sh` already
  read from it (`http://127.0.0.1:3003/...`) before falling back to GitHub

Own repositories that dotfiles depends on are mirrored the same way (15 minutes,
all branches), so a copy of each survives GitHub:

| Repository | Used by |
| --- | --- |
| `gapul/claude-acp` | flake input |
| `gapul/agent-skills-nix` | flake input (fork, `fix/rsync-writable-dirs`) |
| `gapul/mopidy-rmpc-patches` | flake input |

The flake still fetches these from GitHub; the mirrors are a recovery copy, not
the build source. If GitHub is gone, point the input at
`git+https://git.gapul.net/gapul/<repo>` and relock.

`homelab/ledger.nix` keeps running its existing `personal-tools` checkout when
the fetch from GitHub fails, so the hourly sync continues on the last code it
had. `homelab/vault-git.nix` already commits locally before pushing, so an
outage only delays the push.

Forgejo rejects pushes to a pull mirror. That is intentional: Renovate-style
bots, the flake.lock auto-merge and claude-agent all commit on GitHub, and a
second writable copy would diverge from them.

## Clone setup

Add the mirror as a fetch-only remote on every clone:

```console
git remote add forgejo https://git.gapul.net/gapul/dotfiles.git
git remote set-url --push forgejo DISABLED-pull-mirror-see-docs-GITHUB_OUTAGE.md
git fetch forgejo
```

When GitHub cannot be reached, clone from the mirror instead:

```console
git clone https://git.gapul.net/gapul/dotfiles.git ~/.dotfiles
```

## Short outage (hours)

Do nothing to the mirror. Commit locally and push to GitHub once it is back.
Converting the mirror for a short outage costs more than it saves (see
"Going back" below).

## Long outage or lost GitHub account

1. Check what the mirror has. It can be up to 15 minutes behind GitHub, so
   anything pushed just before the outage may be missing. Compare with every
   clone you have (`git log forgejo/main..main`, and on other machines).
2. Log in to `https://git.gapul.net` as `gapul`.
3. Repository → Settings → Danger Zone → **Convert to regular repository**.
   The repository keeps its history and branches; it just stops pulling.
4. Create a token: User settings → Applications → Access tokens, scope
   `write:repository`. Forgejo SSH is disabled (`DISABLE_SSH`), so pushes go
   over HTTPS with this token.
5. Point the clones at Forgejo:

   ```console
   git remote set-url --push forgejo https://git.gapul.net/gapul/dotfiles.git
   git push forgejo main
   ```

   Push any commits the mirror was missing (step 1) first.

The homeserver needs no change: it already reads `127.0.0.1:3003` first.

## What stops regardless

The mirror only keeps the code reachable. During an outage these still fail:

- `nix flake update` and building anything not already in the store or in
  `gapul-dotfiles.cachix.org`: almost every flake input is `github:`
- `fetchFromGitHub` / `raw.githubusercontent.com` sources in `nix/pkgs`
- GitHub Actions: CI, `update-flake-lock`, cold builds, cachix fills,
  the claude-agent reusable workflow, and both self-hosted runners
- `scripts/bootstrap.sh` steps that use `gh` (auth, SSH and signing keys)
- homelab containers whose `ghcr.io` image is not already pulled
- `homelab/ledger.nix` (clones `gapul/personal-tools` from GitHub)
- tools built on `gh`: `git-wtpr`, `askapprove`, Mac mini claude-agent

Already-built machines keep running.

## Going back

Forgejo cannot turn a regular repository back into a pull mirror. Once GitHub
is usable again:

1. Push Forgejo's `main` (and any branches created meanwhile) to GitHub.
2. In Forgejo, delete `gapul/dotfiles` and recreate it with New migration →
   GitHub, URL `https://github.com/gapul/dotfiles.git`, "This repository will
   be a mirror", interval `15m`.
3. Reset the clones' Forgejo push URL to the `DISABLED-...` value above.
