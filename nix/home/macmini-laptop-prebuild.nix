# Prebuild nixos-laptop's system closure on the macmini and push it to cachix, so that
# `nh os switch` on the laptop only downloads.
#
# CI is meant to do this (ci.yml, x86_64-linux on main), but that job builds every Linux
# output in one run and goes red whenever any of them breaks; on 2026-11-17 it had failed on
# main for days (wsl / nixos-smoke) and the laptop's toplevel was not in gapul-dotfiles at all.
# This job builds only the laptop, on the always-on machine, through its own Linux builder
# (hosts/macmini-linux-builder.nix). It does not depend on GitHub Actions, and falls back to
# the Forgejo mirror when GitHub itself is unreachable (docs/GITHUB_OUTAGE.md).
#
# Shape follows configs/homelab/self-deploy.sh: no clone, just `git ls-remote` for main's rev
# and a `git+URL?rev=` flake reference, so whichever source answered, the build is of exactly
# that revision.
#
# Nothing is rooted here. The closure is ~70 GiB unpacked; once it is in cachix the macmini
# has no reason to keep it, and the daily GC (darwin-common.nix) takes it back. Paths shared
# with the macmini's own builds stay anyway.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  home = config.home.homeDirectory;
  state = "${home}/.local/state/laptop-prebuild";
  log = "${home}/Library/Logs/laptop-prebuild.log";
  ntfyUrlFile = "${home}/.config/ntfy/url";
  ntfyTokenFile = "${home}/.config/ntfy/token";
  attr = "nixosConfigurations.nixos-laptop.config.system.build.toplevel";

  script = pkgs.writeShellApplication {
    name = "laptop-prebuild";
    runtimeInputs = [
      pkgs.git
      pkgs.cachix
    ];
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text = ''
      # Determinate's nix, not a store copy: it is the one talking to the daemon that owns
      # the external Linux builder.
      export PATH=/nix/var/nix/profiles/default/bin:$PATH

      /bin/mkdir -p "${state}" "${home}/Library/Logs"
      lock="${state}/lock"
      if ! /bin/mkdir "$lock" 2>/dev/null; then
        exit 0 # the previous run is still building
      fi
      trap '/bin/rmdir "$lock" 2>/dev/null || true' EXIT
      exec >>"${log}" 2>&1

      notify() {
        if [ -r "${ntfyUrlFile}" ] && [ -r "${ntfyTokenFile}" ]; then
          /usr/bin/curl -fsS --max-time 15 \
            -H "Authorization: Bearer $(cat "${ntfyTokenFile}")" \
            -H "Title: laptop prebuild (macmini)" \
            -H "Tags: warning" \
            -d "$1" \
            "$(cat "${ntfyUrlFile}")" >/dev/null 2>&1 || true
        fi
      }

      # GitHub first: the mirror trails it by up to 15 minutes.
      rev="" src=""
      for src in https://github.com/gapul/dotfiles https://git.gapul.net/gapul/dotfiles; do
        rev=$(git ls-remote "$src" refs/heads/main 2>/dev/null | /usr/bin/awk '{print $1}')
        [ -n "$rev" ] && break
      done
      # Unreachable is nearly always transient; the next run picks it up.
      [ -n "$rev" ] || exit 0

      # Built (and pushed) already, or already failed: a broken rev is not retried every hour.
      # The next commit on main gets a fresh attempt.
      [ "$rev" = "$(cat "${state}/built-rev" 2>/dev/null)" ] && exit 0
      [ "$rev" = "$(cat "${state}/failed-rev" 2>/dev/null)" ] && exit 0

      echo "==================== $(/bin/date '+%F %T') $rev ($src) ===================="
      if ! drv=$(nix path-info --derivation --accept-flake-config "git+$src?rev=$rev&dir=nix#${attr}"); then
        printf '%s' "$rev" >"${state}/failed-rev"
        notify "nixos-laptop の評価に失敗 (''${rev:0:8})。~/Library/Logs/laptop-prebuild.log"
        exit 1
      fi
      # --keep-going: a derivation this machine cannot build must not stop the rest. Some never
      # will build here: x86_64-linux goes through Rosetta, and Zig 0.17 binaries die under it
      # ("rosetta error: bss_size overflow"), so the patched Ghostty has to be built natively.
      # Everything else still lands in cachix, which leaves the laptop only that much to build.
      complete=1
      start=$(/usr/bin/wc -l <"${log}")
      nix build --keep-going --no-link "$drv^*" || complete=0

      # What got realised: outputs (runtime and build-time) of the derivation closure that now
      # exist. Pushing build-time outputs too matches what CI's cachix-action does.
      realised=$(nix-store --query --requisites --include-outputs "$drv" |
        /usr/bin/grep -v '\.drv$' |
        while read -r p; do [ -e "$p" ] && printf '%s\n' "$p"; done |
        /usr/bin/sort -u)

      # gapul-dotfiles is a public cache, so the proprietary Windows installers that
      # pkgs/creative-wine-apps.nix fetches must not go up: that would be redistributing
      # them. cachix pushes each path's whole closure, so drop the installers and everything
      # that refers to them (the launchers, home-manager-path, the system toplevel). The laptop
      # rebuilds only those thin wrappers, fetching the installers itself from upstream.
      skip_re='-(Affinity-20x64\.exe|affinity-[0-9.]+\.msi|MicrosoftEdgeWebView2RuntimeInstallerX64\.exe|Cavalry\.msi)$'
      # `-e`: the pattern starts with "-", and without it grep takes it for an option, errors
      # out, and an `|| true` turns that into "nothing to skip". That is exactly how the
      # installers reached the public cache on 2026-11-17. Fail closed on anything but
      # match (0) / no match (1).
      skip=$(printf '%s\n' "$realised" | /usr/bin/grep -E -e "$skip_re")
      case $? in
        0 | 1) ;;
        *)
          notify "laptop-prebuild: installer filter failed, nothing pushed"
          exit 1
          ;;
      esac
      push=$realised
      if [ -n "$skip" ]; then
        # shellcheck disable=SC2086 # one store path per word
        tainted=$(nix-store --query --referrers-closure $skip | /usr/bin/sort -u) || exit 1
        push=$(/usr/bin/comm -23 <(printf '%s\n' "$realised") <(printf '%s\n' "$tainted"))
      fi
      # Belt and braces: never hand cachix a list that still names an installer.
      # Only "no match" (1) lets the push through; a match (0) or a grep error (2) stops it.
      printf '%s\n' "$push" | /usr/bin/grep -qE -e "$skip_re"
      if [ $? -ne 1 ]; then
        notify "laptop-prebuild: installer still in push list (or filter error), nothing pushed"
        exit 1
      fi
      echo "realised $(printf '%s\n' "$realised" | /usr/bin/wc -l) paths, pushing $(printf '%s\n' "$push" | /usr/bin/wc -l)"

      # cachix skips what gapul-dotfiles or cache.nixos.org already has.
      if ! printf '%s\n' "$push" | /usr/bin/xargs cachix push gapul-dotfiles; then
        notify "nixos-laptop の cachix push に失敗 (''${rev:0:8})"
        exit 1 # not marked as built, so the next run pushes again
      fi

      if [ "$complete" = 0 ]; then
        # Pushed what built; do not retry this rev every hour.
        printf '%s' "$rev" >"${state}/failed-rev"
        failed=$(/usr/bin/tail -n "+$start" "${log}" | /usr/bin/grep -oE "Cannot build '[^']+'" |
          /usr/bin/sed -E "s|.*/[a-z0-9]{32}-||; s|\.drv'||" | /usr/bin/sort -u |
          /usr/bin/grep -vE '^(etc|system-path|home-manager-(path|generation)|user-environment|nixos-system-.*)$' |
          /usr/bin/head -5 | /usr/bin/paste -sd ' ' -)
        notify "nixos-laptop は一部 build できず (''${rev:0:8}): $failed。残りは cachix に push 済み"
        exit 1
      fi
      printf '%s' "$rev" >"${state}/built-rev"
      echo "pushed (minus proprietary installers and what refers to them)"
    '';
  };
in
{
  launchd.agents.laptop-prebuild = import ../lib/launchd-agent.nix {
    program = lib.getExe script;
    # Hourly, off the :00 of update-flake-lock.yml so a fresh flake.lock merge is usually
    # already on main. The lock makes a run that outlasts the hour skip the next one.
    schedule = [ { Minute = 25; } ];
    longRunning = true;
  };
}
