{
  config,
  lib,
  nixpkgsUnstable,
  pkgs,
  ...
}:
let
  bunRun = import ../lib/bun-run.nix { inherit pkgs; };
  agentPkgs = nixpkgsUnstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  dotfiles = "${config.home.homeDirectory}/.dotfiles";
  agentState =
    path:
    config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/Developer/github.com/gapul/ai-agent-state/${path}";
  # Place the AI stack's runtime assets via out-of-store symlinks with dotfiles as the single source.
  # Editing directly on the mini is reflected straight into the repo (same mechanism as nvim).
  aiService = name: {
    ".local/share/ai-stack/${name}".source =
      config.lib.file.mkOutOfStoreSymlink "${dotfiles}/configs/macmini/services/${name}";
  };
  aiWrapper = name: {
    ".local/bin/${name}".source =
      config.lib.file.mkOutOfStoreSymlink "${dotfiles}/configs/macmini/bin/${name}";
  };

  # Wrapper that turns plain `claude` into a Remote Control session. A session started in a herdr
  # pane can then be reached from claude.ai/code and the phone as well. Unlike ccm, this is the only
  # thing it adds: no --continue, no --add-dir, no permission bypass.
  #
  # Only an interactive launch with no arguments is rewritten. --remote-control takes an optional
  # name, so inserting it before other arguments makes it swallow the next token as the name
  # (`claude mcp list` becomes a session named "mcp"). Arguments mean the caller has an intent, so
  # they pass through untouched.
  #
  # DO_NOT_TRACK is unset for the same reason as in launchd.agents.claude-remote-control: Remote
  # Control requires feature-flag evaluation and refuses to start while it is set. common.nix sets
  # DO_NOT_TRACK=1 in every shell, so without unsetting it the launch fails before anything else.
  #
  # Escape hatch: CLAUDE_NO_REMOTE_CONTROL=1. The launchd job calls $HOME/.local/bin/claude by
  # absolute path, which is the binary this wrapper wraps, so it is unaffected.
  claudeRemoteControlDefault = pkgs.writeShellApplication {
    name = "claude";
    bashOptions = [ ];
    text = ''
      if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ] && [ "''${CLAUDE_NO_REMOTE_CONTROL:-}" != 1 ]; then
        unset DO_NOT_TRACK DISABLE_TELEMETRY CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_GROWTHBOOK
        set -- --remote-control
      fi
      exec "$HOME/.local/bin/claude" "$@"
    '';
  };
in
{
  imports = [
    ./macmini-mining.nix
    ./macmini-device-mcp.nix
    ../modules/home/darwin-agent-state-sync.nix
    ./macmini-claude-agent.nix
    ../modules/home/agy.nix
  ];

  # macmini-specific layer. The base CLI/zsh/XDG set inherits home/common.nix
  # composed on the flake side (the age key in ~/.config/sops/age is hand-placed, see hosts/macmini.nix).
  # Layout follows XDG/ghq (the dedicated ~/ai was retired 2026-07-19):
  #   service bodies -> ~/.local/share/ai-stack/ (HM symlink)
  #   venvs -> ~/.local/share/venvs/, models -> ~/.local/share/models/
  #   (no app data here anymore: the web frontends moved to homeserver, minecraft to its own user)
  #   GPT-SoVITS -> ~/Developer/github.com/<owner>/<repo> (ghq style)
  #   own projects with no upstream -> ~/Developer/projects/<name>
  #     (~/ai grew two of these back after the retirement; moved out 2026-08-12)
  # venvs/models/data are non-reproducible assets, so they're managed imperatively
  # (rebuild steps in configs/macmini/bootstrap.sh and README).

  # Read by the patched `aac listen` (nix/pkgs/agent-access.nix): approval goes through Matrix.
  home.sessionVariables.AAC_APPROVAL_COMMAND = "aac-matrix-approve";

  # Tools xdg-ninja found in ~ on the mini (2026-10-18). rustup and cocoapods serve the build
  # worker (home/macmini-render.nix), whose ssh-run commands read .zshenv and so get these.
  home.sessionVariables.RUSTUP_HOME = "${config.xdg.dataHome}/rustup";
  home.sessionVariables.KERAS_HOME = "${config.xdg.stateHome}/keras";
  home.sessionVariables.GOPATH = "${config.xdg.dataHome}/go";
  home.sessionVariables.CP_HOME_DIR = "${config.xdg.dataHome}/cocoapods";
  home.sessionVariables.NODE_REPL_HISTORY = "${config.xdg.stateHome}/node_repl_history";
  # Move what already exists in the same switch that sets the variables, so the two never disagree.
  # Only when the old path is real data and the new one does not exist yet; a rename on one volume.
  home.activation.xdgMigrateLegacyDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    xdgMigrate() {
      if [ -e "$HOME/$1" ] && [ ! -L "$HOME/$1" ] && [ ! -e "$2" ]; then
        run /bin/mkdir -p "$(/usr/bin/dirname "$2")"
        run /bin/mv "$HOME/$1" "$2"
      fi
    }
    xdgMigrate .rustup "${config.xdg.dataHome}/rustup"
    xdgMigrate .keras "${config.xdg.stateHome}/keras"
    xdgMigrate go "${config.xdg.dataHome}/go"
    xdgMigrate .cocoapods "${config.xdg.dataHome}/cocoapods"
    xdgMigrate .node_repl_history "${config.xdg.stateHome}/node_repl_history"
  '';

  home.packages = [
    # T3 Code starts agent CLIs from its Aqua LaunchAgent instead of an interactive shell.
    # Keep Codex declarative on the remote host so it is both discoverable and available
    # after unattended rebuilds.
    agentPkgs.codex

    # The study tutor renders plans and handouts with typst (show.py in the sandbox looks it
    # up under /nix/store). Declared here so a garbage collection can't take it away.
    pkgs.typst

    # Full Xcode for iOS app builds, so the build -> sign -> USB install to the iPhone wired to
    # this machine works without the MacBook. Same xcodes flow as the workstation
    # (`just upgrade`); aria2 for the parallel download is in hosts/macmini.nix systemPackages.
    pkgs.xcodes

    # Hermes's sandbox file-sync needs GNU tar (--no-overwrite-dir), and search
    # needs ripgrep. The sandbox symlinks ~/.local/bin/{tar,rg} at the stable
    # /etc/profiles path; without a declaration a GC severs them and the tutor
    # silently stops reading files (happened three times in one week).
    pkgs.gnutar
    pkgs.ripgrep

    # imozuru Claude Code plugin: its scripts need Python >= 3.10 (macOS /usr/bin/python3 is 3.9),
    # pdftotext/pdftoppm read PDFs, tesseract OCRs ones without a text layer, yt-dlp pulls
    # YouTube subtitles. workstation.nix (not imported here) declares the same tools.
    pkgs.python3
    pkgs.poppler-utils
    pkgs.tesseract
    pkgs.yt-dlp

    # Sunshine — the host side of Moonlight. Lets an iPhone / iPad drive this machine's screen.
    #
    # macOS hosts are officially experimental and **gamepads do not work**
    # (the docs say "Gamepads do not work" outright). It is fine for keyboard-and-mouse
    # games, emulators, or just remote screen access.
    # For a gamepad, waking the Windows side is quicker.
    #
    # Screen recording and accessibility cannot be granted from launchd, so both are a one-time
    # manual step (see the note on launchd.agents.sunshine below). The firewall exception is not
    # manual any more: hosts/macmini.nix registers the signed copy with socketfilterfw.
    pkgs.sunshine

    # ccm: default Claude Code launch form on the mac mini. This deliberately bypasses
    # permission prompts, so only use it when the active session is trusted.
    #
    # DO_NOT_TRACK is unset here for the same reason launchd.agents.claude-remote-control
    # does it: Remote Control needs feature-flag evaluation and refuses to start while any
    # of these are set ("Remote Control requires feature-flag evaluation, which is disabled
    # because DO_NOT_TRACK is set"). common.nix exports DO_NOT_TRACK=1 for every shell, so
    # without this line the --remote-control here never worked (found 2026-09-13).
    (pkgs.writeShellApplication {
      name = "ccm";
      bashOptions = [ ];
      text = ''
        unset DO_NOT_TRACK DISABLE_TELEMETRY CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_GROWTHBOOK
        exec "$HOME/.local/bin/claude" \
          --dangerously-skip-permissions \
          --remote-control dotfiles \
          --continue \
          --add-dir "$HOME/.dotfiles" \
          "$@"
      '';
    })

    # t3-pair: one-time pairing link for a new phone or browser, from an ssh shell. The usual way is
    # the t3pair.gapul.net page (launchd.agents.t3-pair-page), which also shows the QR.
    (pkgs.writeShellApplication {
      name = "t3-pair";
      bashOptions = [ ];
      text = ''
        exec "$HOME/.local/bin/t3" auth pairing create --ttl 5m --base-url https://t3.gapul.net "$@"
      '';
    })
    # aac-matrix-approve: `aac listen` runs this for each credential request (AAC_APPROVAL_COMMAND,
    # set above) and sends the credential only on the approver's ✅ in the ask approvals room.
    (import ../lib/bun-script.nix { inherit pkgs; } {
      name = "aac-matrix-approve";
      src = ../../configs/aac;
      main = "aac-matrix-approve.ts";
    })
    # The default for bare `claude` lives in claudeRemoteControlDefault in the let block. Putting it in
    # home.packages loses on PATH — on this machine ~/.local/bin (3rd) comes before
    # /etc/profiles/per-user/gapul/bin (7th), so the real ~/.local/bin/claude shadows the wrapper and it
    # never runs. It is prepended via home.sessionPath instead.
  ];

  # Prepend the claude wrapper to PATH. mkBefore because common.nix already adds ~/.local/bin, where
  # Claude Code's native installer placed the real claude itself. This puts the whole store bin in
  # front, but the only thing in it is claude.
  home.sessionPath = lib.mkBefore [ "${claudeRemoteControlDefault}/bin" ];

  # Claude Code on the mini gets the workstation's managed keys (bypassPermissions as the default
  # mode, theme, effort, ...) from settings.remote.json, the same merge remote-bootstrap applies over
  # nssh. Merged rather than linked: hooks and plugins stay host-owned, and T3 Code and the TUI rewrite
  # this file in place (configs/cli/claude/README.md). An unparsable file is reported and left alone
  # rather than failing an unattended switch.
  home.activation.claudeManagedSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-claude-settings.py} \
      "${config.xdg.configHome}/claude/settings.json" \
      --managed ${../../configs/cli/claude/settings.remote.json} \
      || echo "warning: Claude settings merge failed; left untouched" >&2
  '';

  # (~/.local/state/manabi and ~/.local/state/t3code, the agents' log directories, are created by
  #  home.activation.launchdLogDirs in home/common.nix like every other agent's log parent.
  #  hosts/macmini.nix's manabi-daily-review daemon logs into the same manabi directory.)

  # glances, the box's own metrics endpoint (the homelab dashboard scrapes it). Was a hand-written
  # plist; same spec, just declared. Bound to 0.0.0.0 because the scrape comes from the homeserver,
  # and the machine is only reachable over the tailnet anyway.
  launchd.agents.glances = {
    enable = true;
    config = {
      ProgramArguments = [
        "${config.home.homeDirectory}/.local/bin/glances"
        "-w"
        "--bind"
        "0.0.0.0"
        "--port"
        "61208"
        "-t"
        "5"
        "--disable-webui"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      # Tier: a metrics collector should never win against the things it measures.
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/tmp/glances.log";
      StandardErrorPath = "/tmp/glances.log";
    };
  };

  # Local forward to the private SGLang on the room-136 DGX Spark (a Slurm job, only up while
  # it runs), so T3 Code's dsh can use it as http://127.0.0.1:30000/v1. The DGX rejects
  # loopback :30000 from every uid but gapul; the forward lands as gapul, so it passes.
  # -F /dev/null: the ~/.ssh/config block for this host forces the Enclave key (Touch ID).
  # No agent: a hung ssh-agent freezes every ssh. KeepAlive restarts it after a drop.
  launchd.agents.dgx-llm-tunnel = {
    enable = true;
    config = {
      ProgramArguments = [
        "/usr/bin/ssh"
        "-F"
        "/dev/null"
        "-N"
        "-o"
        "BatchMode=yes"
        "-o"
        "IdentityAgent=none"
        "-o"
        "IdentitiesOnly=yes"
        "-i"
        "${config.home.homeDirectory}/.ssh/id_ed25519"
        "-o"
        "StrictHostKeyChecking=yes"
        "-o"
        "ExitOnForwardFailure=yes"
        "-o"
        "ServerAliveInterval=30"
        "-o"
        "ServerAliveCountMax=3"
        "-o"
        "ConnectTimeout=15"
        "-L"
        "127.0.0.1:30000:127.0.0.1:30000"
        "gapul@100.96.222.49"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      ProcessType = "Background";
      StandardOutPath = "/tmp/dgx-llm-tunnel.log";
      StandardErrorPath = "/tmp/dgx-llm-tunnel.log";
    };
  };

  # Keep a Claude Code Remote Control server registered for the Claude mobile/web apps.
  # It only opens outbound HTTPS connections to Anthropic; no inbound port is exposed.
  # DO_NOT_TRACK remains the global default, but Remote Control requires feature-flag
  # evaluation, so remove it only from this process. Start from the user's home so the
  # remote session can operate across the macmini instead of being tied to one checkout.
  # The remote-control subcommand expresses --dangerously-skip-permissions as the
  # equivalent bypassPermissions mode for every spawned session.
  launchd.agents.claude-remote-control = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe (
          pkgs.writeShellApplication {
            name = "claude-remote-control";
            bashOptions = [ ];
            # No errexit: a failed cd carries on from the current directory, as before.
            excludeShellChecks = [ "SC2164" ];
            text = ''
              unset DO_NOT_TRACK DISABLE_TELEMETRY CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC DISABLE_GROWTHBOOK
              # Remote Control needs the claude.ai (subscription) login, not the setup-token: with
              # CLAUDE_CODE_OAUTH_TOKEN set it refuses ("only available with claude.ai subscriptions").
              # That login lives in the Keychain item keyed by CLAUDE_CONFIG_DIR
              # ("Claude Code-credentials-<hash of the dir>"). Without the variable claude reads the
              # default-dir item instead, which has been dead since 2026-10-17, and the job crash-looped.
              unset CLAUDE_CODE_OAUTH_TOKEN
              export CLAUDE_CONFIG_DIR="${config.xdg.configHome}/claude"
              export PATH="$HOME/.local/bin:${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
              cd "$HOME"
              exec "$HOME/.local/bin/claude" remote-control \
                --name "macmini" \
                --spawn same-dir \
                --capacity 4 \
                --permission-mode bypassPermissions
            '';
          }
        ))
      ];
      RunAtLoad = true;
      KeepAlive = true;
      # A login failure exits at once; retrying every 30 s only fills the log (94k lines by 10/28).
      ThrottleInterval = 300;
      ProcessType = "Standard";
      LowPriorityIO = true;
      Nice = 5;
      StandardOutPath = "/tmp/claude-remote-control.log";
      StandardErrorPath = "/tmp/claude-remote-control.log";
    };
  };

  # Start the herdr server inside the GUI session. When the workstation registers this machine with
  # `herdr machine add`, the server starts on the far side of ssh and does not belong to the gui/501
  # security session. The macOS login keychain can only be opened from the GUI session, so running
  # claude in a pane owned by that server stops with "You must be logged in to use Remote Control"
  # (confirmed 2026-09-13 with `launchctl procinfo`: the working claude-remote-control had
  # domain = gui/501, and the herdr server started from ssh did not).
  #
  # Starting it here first means that when the workstation's client connects, a GUI-session server
  # already exists and is reused. Panes can then read the keychain, and claude works normally on
  # the macmini.
  #
  # The socket stays at the default ~/.config/herdr/herdr.sock, which the machine profile also uses.
  launchd.agents.herdr-server = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe (
          pkgs.writeShellApplication {
            name = "herdr-server";
            bashOptions = [ ];
            # No errexit: a failed cd carries on from the current directory, as before.
            excludeShellChecks = [ "SC2164" ];
            text = ''
              export PATH="${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin"
              cd "$HOME"
              exec herdr server
            '';
          }
        ))
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      ProcessType = "Standard";
      StandardOutPath = "/tmp/herdr-server.log";
      StandardErrorPath = "/tmp/herdr-server.log";
    };
  };

  # T3 Code (nightly) as the phone-facing agent host. The phone needs the TestFlight beta app; the store
  # app cannot connect to nightly servers. The binary is not declared: nightly moves daily, so
  # t3code-update below follows it with the official installer/updater (~/.t3, ~/.local/bin/t3).
  # Runs in the Aqua session so macOS Keychain and LaunchServices are available.
  # Clients reach it as https://t3.gapul.net (homeserver Caddy → :3773), not tailscale serve: MagicDNS
  # does not resolve on the phone or the workstation. t3 is Developer ID signed, so the firewall
  # admits it without a socketfilterfw entry.
  launchd.agents.t3code = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        # The Keychain login belongs to the default ~/.claude, not CLAUDE_CONFIG_DIR, so Claude reports
        # "Not logged in" without the long-lived token that .zshenv exports for shells.
        #
        # The server runs from a copy at a stable path. TCC charges every file access of the agents'
        # commands to this binary and identifies it by location, and ~/.local/bin/t3 points into a
        # new versions/<ver> directory every morning. Each update therefore made t3 a new app that
        # had to ask for Documents/Downloads/Desktop again, and with nobody at the screen the ask
        # never got an answer, so a plain `ls ~/Documents` hung the turn for good. The copy keeps
        # the vendor's Developer ID signature (its designated requirement is the team ID, the same
        # for every version), so one Full Disk Access grant to ~/.local/libexec/tcc/t3code/t3 holds
        # across updates. The whole version directory is cloned because t3 loads client/ and
        # node_modules/ from beside itself; cp -c makes APFS clones, so it takes no space.
        ''
          [ -x "$HOME/.local/bin/t3" ] || exit 0
          [ -r "$HOME/.config/claude/oauth-token" ] && export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$HOME/.config/claude/oauth-token")"
          src="$(/usr/bin/dirname "$(/usr/bin/readlink -f "$HOME/.local/bin/t3")")"
          tcc="$HOME/.local/libexec/tcc"
          if [ "$(cat "$tcc/.t3code.src" 2>/dev/null)" != "$src" ] || [ ! -x "$tcc/t3code/t3" ]; then
            /bin/rm -rf "$tcc/t3code.new"
            /bin/mkdir -p "$tcc"
            /bin/cp -cR "$src" "$tcc/t3code.new" || exit 1
            /bin/rm -rf "$tcc/t3code"
            /bin/mv "$tcc/t3code.new" "$tcc/t3code"
            echo "$src" >"$tcc/.t3code.src"
          fi
          exec "$tcc/t3code/t3" serve --host 0.0.0.0 --port 3773
        ''
      ];
      WorkingDirectory = "${config.home.homeDirectory}/Developer/github.com";
      EnvironmentVariables = {
        PATH = "/Users/gapul/.local/bin:${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        CLAUDE_CONFIG_DIR = "${config.xdg.configHome}/claude";
        CODEX_HOME = "${config.xdg.dataHome}/codex";
        CODEX_SQLITE_HOME = "${config.xdg.stateHome}/codex/sqlite";
        XDG_CONFIG_HOME = "${config.xdg.configHome}";
        # launchd agents do not see home.sessionVariables, so repeat the opt-out from
        # configs/shell/env-vars.json: no product events to ingest.t3.codes, no relay traces to Axiom.
        T3CODE_TELEMETRY_ENABLED = "false";
        T3CODE_OTEL_SDK_DISABLED = "true";
      };
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      ProcessType = "Standard";
      LowPriorityIO = true;
      Nice = 5;
      LimitLoadToSessionType = "Aqua";
      # The startup banner prints a pairing token, so keep the log out of world-readable /tmp.
      StandardOutPath = "${config.xdg.stateHome}/t3code/server.log";
      StandardErrorPath = "${config.xdg.stateHome}/t3code/server.log";
    };
  };

  # map.gapul.net: a map and a chat on one page (configs/macmini/map-chat). Each message runs
  # `claude -p` or `codex exec` with the maps / Dawarich MCPs plus the page's own "mapui" MCP, so
  # the agent can draw markers and routes on the map the user is looking at. Like t3pair it only
  # answers the homeserver's Caddy (Authelia in front) and loopback, and runs the bun that
  # hosts/macmini.nix already admits through the firewall. The env mirrors launchd.agents.t3code so
  # both agents find the same logins; the Apple Maps key (road geometry for routes) is the sops
  # secret maps-mcp uses, placed at ~/.config/apple-maps/AuthKey.p8; the calendar login (Radicale) is
  # the sops pair under ~/.config/radicale.
  launchd.agents.map-chat = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        ''
          [ -r "$HOME/.config/claude/oauth-token" ] && export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$HOME/.config/claude/oauth-token")"
          exec ${bunRun.cmd} ${../../configs/macmini/map-chat}/server.ts
        ''
      ];
      EnvironmentVariables = {
        PATH = "${config.home.homeDirectory}/.local/bin:${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        CLAUDE_CONFIG_DIR = "${config.xdg.configHome}/claude";
        CODEX_HOME = "${config.xdg.dataHome}/codex";
        CODEX_SQLITE_HOME = "${config.xdg.stateHome}/codex/sqlite";
        XDG_CONFIG_HOME = "${config.xdg.configHome}";
        APPLE_MAPS_TEAM_ID = "S3H296G6Q5";
        APPLE_MAPS_KEY_ID = "545ZH5BY4Z";
        # Voice input: the speech recognizer from the store, run in the asr venv (bootstrap.sh).
        MAP_CHAT_ASR = "${../../configs/macmini/services/asr.py}";
        MAP_CHAT_ASR_PY = "${config.xdg.dataHome}/venvs/asr-venv/bin/python";
      };
      WorkingDirectory = "${config.xdg.stateHome}";
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      ProcessType = "Background";
      StandardOutPath = "${config.xdg.stateHome}/map-chat.log";
      StandardErrorPath = "${config.xdg.stateHome}/map-chat.log";
    };
  };

  # t3pair.gapul.net: mints a one-time pairing link and its QR on demand. The script only answers the
  # homeserver's Caddy (Authelia in front). Runs the same bun as photon-proxy, which
  # hosts/macmini.nix already admits through the firewall.
  launchd.agents.t3-pair-page = {
    enable = true;
    config = {
      ProgramArguments = bunRun.argv ++ [
        "${../../configs/macmini/t3-pair-page.ts}"
      ];
      EnvironmentVariables.T3_PAIR_QRENCODE = lib.getExe pkgs.qrencode;
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "${config.xdg.stateHome}/t3code/pair-page.log";
      StandardErrorPath = "${config.xdg.stateHome}/t3code/pair-page.log";
    };
  };

  # Installs t3 on first run, then follows the nightly train every morning. `t3 update` leaves a
  # hand-started server running, so restart the agent only when the version actually changed
  # (that interrupts running turns; 05:00 is when nothing should be running).
  launchd.agents.t3code-update = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe (
          pkgs.writeShellApplication {
            name = "t3code-update";
            bashOptions = [
              "errexit"
              "nounset"
            ];
            text = ''
              export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
              t3="$HOME/.local/bin/t3"
              before="$(/usr/bin/readlink "$t3" 2>/dev/null || true)"
              if [ -x "$t3" ]; then
                "$t3" update --channel nightly --yes
              else
                /usr/bin/curl -fsSL https://t3.codes/install.sh | T3CODE_CHANNEL=nightly /bin/sh
              fi
              if [ "$(/usr/bin/readlink "$t3")" != "$before" ]; then
                /bin/launchctl kickstart -k "gui/$(/usr/bin/id -u)/org.nix-community.home.t3code"
              fi
            '';
          }
        ))
      ];
      RunAtLoad = true;
      StartCalendarInterval = [
        {
          Hour = 5;
          Minute = 0;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "${config.xdg.stateHome}/t3code/update.log";
      StandardErrorPath = "${config.xdg.stateHome}/t3code/update.log";
    };
  };

  # geekfeed: every morning, collects geek news and free student campaigns into RSS/ICS; pushing it
  # publishes to Cloudflare Pages (geekfeed.pages.dev). The collector itself lives in a repo under
  # ~/Developer; only the schedule is declared here. --research has claude -p do web research, so it
  # is kept to once a day. git and gh live in the nix profile, so publish.sh builds its own PATH.
  launchd.agents.geekfeed = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe (
          pkgs.writeShellApplication {
            name = "geekfeed";
            bashOptions = [ ];
            text = ''
              repo="$HOME/Developer/github.com/gapul/geekfeed"
              [ -x "$repo/publish.sh" ] || exit 0
              exec "$repo/publish.sh" --research
            '';
          }
        ))
      ];
      StartCalendarInterval = [
        {
          Hour = 7;
          Minute = 30;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/tmp/geekfeed.log";
      StandardErrorPath = "/tmp/geekfeed.log";
    };
  };

  # Hand-written agents the declarations above replace, plus one leftover that was already
  # disabled. Same shape as the workstation's retiredLaunchAgents list.
  home.activation.retiredMacminiAgents = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for f in net.gapul.glances.plist com.gapul.mopidy-auto.plist.disabled; do
      legacy="$HOME/Library/LaunchAgents/$f"
      if [ -e "$legacy" ]; then
        run /bin/launchctl bootout "gui/$(id -u)/''${f%.plist}" 2>/dev/null || true
        run rm -f "$legacy"
      fi
    done
  '';

  # OCR for Paperless (homeserver) done by Apple Vision here instead of tesseract there.
  # personal-tools/vision-ocr is a small Azure AI Document Intelligence look-alike, which is the
  # only remote OCR engine Paperless 3 speaks. Vision reads Japanese receipts that tesseract
  # garbles (compared on the same scan 2026-09-15). The CLI links Vision/PDFKit, so it is built
  # with Command Line Tools' swiftc, not nix; the wrapper rebuilds it whenever the source is newer. Exposed
  # tailnet-only on :8930 through tailscale serve, like Fava.
  launchd.agents.vision-ocr = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe (
          pkgs.writeShellApplication {
            name = "vision-ocr";
            bashOptions = [ ];
            text = ''
              src="$HOME/Developer/github.com/gapul/personal-tools/vision-ocr"
              bin="$HOME/.local/share/vision-ocr/vision-ocr"
              if [ ! -f "$src/server.py" ]; then
                sleep 600
                exit 0
              fi
              if [ ! -x "$bin" ] || [ "$src/vision-ocr.swift" -nt "$bin" ]; then
                mkdir -p "$(dirname "$bin")"
                /usr/bin/xcrun swiftc -O "$src/vision-ocr.swift" -o "$bin" || {
                  sleep 60
                  exit 1
                }
              fi
              [ -x /opt/homebrew/bin/tailscale ] &&
                /opt/homebrew/bin/tailscale serve --bg --https=8930 http://127.0.0.1:8930 >/dev/null 2>&1
              export VISION_OCR_BIN="$bin"
              export VISION_OCR_PUBLIC_URL=https://macmini.tail079f44.ts.net:8930
              exec ${pkgs.python3}/bin/python3 "$src/server.py" --port 8930
            '';
          }
        ))
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/tmp/vision-ocr.log";
      StandardErrorPath = "/tmp/vision-ocr.log";
    };
  };

  # Nightly `git pull` on the checkout. The post-merge hook is what actually rebuilds; this only
  # exists because nothing was ever pulling here, so a merged flake.lock sat in GitHub while the
  # machine kept running last month's generation.
  #
  # It refuses to touch a dirty tree (this is the main tree, and work happens in worktrees) and
  # notifies through the same ntfy files restic uses — there is no screen to put a dialog on.
  # `aac listen` without a human: unlock bw with the sops-held master password
  # (hosts/macmini.nix, bitwarden/master_password) and start the listener in the tmux session
  # `aac` on its own tmux socket, where `tmux -L aac attach -t aac` shows it. Every 5 minutes it checks again, so a
  # listener that exited (crash, /exit, reboot) comes back. Approval stays in Matrix
  # (AAC_APPROVAL_COMMAND); the pairing is on disk, so nothing needs typing.
  #
  # The unlock happens inside the pane (aac-listen-run), not here: a session key passed on the
  # tmux command line stays in the tmux server's argv for anyone to read with ps (it did, the first
  # time). The socket is separate and reads no config because continuum-restore otherwise
  # replaces the new `aac` session with the saved one, which is only a shell.
  launchd.agents.aac-listen =
    let
      path = "${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin:/usr/sbin:/sbin";
      run = pkgs.writeShellApplication {
        name = "aac-listen-run";
        bashOptions = [ ];
        text = ''
          export PATH="${path}"
          pw="$HOME/.config/aac/bw-master-password"
          if ! session=$(bw unlock --raw --passwordfile "$pw" 2>/dev/null) || [ -z "$session" ]; then
            url="$HOME/.config/ntfy/url"
            tok="$HOME/.config/ntfy/token"
            if [ -r "$url" ] && [ -r "$tok" ]; then
              /usr/bin/curl -fsS --max-time 15 \
                -H "Authorization: Bearer $(cat "$tok")" \
                -H "Title: aac listen (macmini)" \
                -H "Tags: warning" \
                -d "bw unlock に失敗したので aac listen を起動できない" "$(cat "$url")" >/dev/null 2>&1 || true
            fi
            echo "bw unlock failed"
            sleep 60
            exit 1
          fi
          export BW_SESSION="$session"
          bw sync >/dev/null 2>&1 || true
          # aac listen reads bw's local cache and never syncs, so an item added or renamed after
          # start is "No credential found" until the next restart. Keep the cache fresh from the
          # pane; the loop dies with the tmux session (SIGHUP) when the listener is replaced.
          (while sleep 120; do bw sync >/dev/null 2>&1; done) &
          export AAC_APPROVAL_COMMAND=aac-matrix-approve
          exec aac listen
        '';
      };
    in
    {
      enable = true;
      config = {
        ProgramArguments = [
          (lib.getExe (
            pkgs.writeShellApplication {
              name = "aac-listen-start";
              bashOptions = [ ];
              text = ''
                export PATH="${path}"
                [ -r "$HOME/.config/aac/bw-master-password" ] || exit 0
                # Running, or still unlocking: leave it.
                pgrep -qf '^aac listen' && exit 0
                pgrep -qf 'bash .*aac-listen-run' && exit 0
                tmux -L aac kill-server 2>/dev/null
                tmux -L aac -f /dev/null new-session -d -s aac -x 200 -y 50 ${lib.getExe run}
              '';
            }
          ))
        ];
        RunAtLoad = true;
        StartInterval = 300;
        ProcessType = "Background";
        StandardOutPath = "${config.home.homeDirectory}/Library/Logs/aac-listen.log";
        StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/aac-listen.log";
      };
    };

  launchd.agents.dotfiles-pull = import ../lib/launchd-agent.nix {
    program = lib.getExe (
      pkgs.writeShellApplication {
        name = "dotfiles-pull";
        bashOptions = [ ];
        text = ''
          export PATH="${config.home.profileDirectory}/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
          repo="$HOME/.dotfiles"
          notify() {
            url="$HOME/.config/ntfy/url"
            tok="$HOME/.config/ntfy/token"
            [ -r "$url" ] && [ -r "$tok" ] || return 0
            /usr/bin/curl -fsS --max-time 15 \
              -H "Authorization: Bearer $(cat "$tok")" \
              -H "Title: dotfiles (macmini)" \
              -H "Priority: high" \
              -H "Tags: warning" \
              -d "$1" "$(cat "$url")" >/dev/null 2>&1 || true
          }
          cd "$repo" || exit 0
          # lazy.nvim はこの機械でも lazy-lock.json を書き換える (2026-09-26 に rebuild のたびに
          # 再現)。母艦側の更新と重なると autostash が衝突して作業ツリーが壊れたまま残り、以後の
          # pull が全部見送りになる。lock の正は母艦なので、ここでは黙って捨てる。
          git checkout --quiet -- configs/editors/nvim/lazy-lock.json 2>/dev/null || true
          if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
            notify "作業ツリーが汚れているので pull を見送った"
            exit 0
          fi
          git fetch --quiet origin main || { notify "fetch に失敗"; exit 1; }
          if git merge-base --is-ancestor origin/main HEAD; then
            exit 0
          fi
          # pull の中で post-merge フックが just rebuild まで走る。
          if ! git pull --ff-only --quiet; then
            notify "pull / rebuild に失敗"
            exit 1
          fi
        '';
      }
    );
    schedule = [
      {
        Hour = 5;
        Minute = 30;
      }
    ];
  };

  # The maps-mcp flake input is a private repo with its own deploy key; route its URL through the
  # `github-maps-mcp` ssh alias (.ssh/config below), since `github.com` here is mocopi-mac's key.
  programs.git.settings.url."ssh://git@github-maps-mcp/gapul/maps-mcp".insteadOf =
    "ssh://git@github.com/gapul/maps-mcp";

  # brew shellenv (here because the headless mini doesn't load home/darwin.nix) +
  # machine-local secrets (HF_TOKEN etc.) are read from local.zsh outside nix management.
  programs.zsh.initContent = lib.mkAfter ''
    if [ -x /opt/homebrew/bin/brew ]; then
      eval "$(/opt/homebrew/bin/brew shellenv)"
    fi
    [ -f "$HOME/.config/zsh/local.zsh" ] && source "$HOME/.config/zsh/local.zsh"
  '';

  # Which flake attribute this machine is. `just rebuild` otherwise falls back to the
  # username, which names the workstation config — and both Macs report the same
  # LocalHostName, so there is nothing else to tell them apart.
  xdg.configFile."dotfiles/host".text = "macmini\n";

  # OpenCode (installed by modules/home/packages.nix) defaults to the llama-server on this machine.
  programs.opencode.settings = {
    provider."llama.cpp" = {
      npm = "@ai-sdk/openai-compatible";
      name = "llama-server (local macmini)";
      options.baseURL = "http://127.0.0.1:8080/v1";
      models."ornith-1.5-35b-a3b-abliterated" = {
        name = "Ornith-1.5 35B-A3B abliterated (IQ3_M)";
        limit = {
          context = 65536;
          output = 16384;
        };
      };
    };
    model = "llama.cpp/ornith-1.5-35b-a3b-abliterated";
  };

  # Same as home/darwin.nix on the MacBook: apps come from environment.systemPackages into
  # /Applications/Nix Apps, so the linker would only leave an empty ~/Applications/Home Manager Apps.
  targets.darwin.linkApps.enable = false;

  # The hand-written Claude Code pieces that home/workstation.nix links on the laptop, minus
  # settings.json (merged by claudeManagedSettings below) and hooks (desktop notifications).
  # Same out-of-store links into ai-agent-state, which darwin-agent-state-sync keeps current here
  # too, so sessions on this machine get the notion-private MCP script and the same skills.
  xdg.configFile."claude/bin".source = agentState "claude/bin";
  xdg.configFile."claude/skills/aac".source = agentState "claude/skills/aac";
  xdg.configFile."claude/skills/anki-add".source = agentState "claude/skills/anki-add";
  xdg.configFile."claude/skills/gapul-writing-voice".source =
    agentState "claude/skills/gapul-writing-voice";
  xdg.configFile."claude/skills/step-by-step-tutor".source =
    agentState "claude/skills/step-by-step-tutor";

  # AI stack runtime assets (bodies in configs/macmini/{services,bin})
  home.file = lib.mkMerge (
    map aiService [
      "ai-stack.sh"
      "ai_panel.py"
      "asr.py"
      "diarize_cluster.py"
      "fish_voicevox_shim.py"
      "rag_server.py"
      "sbv2_tts.py"
    ]
    ++ map aiWrapper [
      "agy"
      "describe"
      "fish-tts"
      "fish-voicevox"
      "ocr"
      "separate"
      "transcribe"
      "transcribe-diarize"
      "tts"
      "voice-clone"
    ]
    ++ [
      # The same convergence links the workstations get (home/workstation.nix, not imported here): a
      # launch path that ignores CLAUDE_CONFIG_DIR / CODEX_HOME lands in the XDG dirs anyway. Until
      # 2026-10-18 these were the dangling leftovers of the 2026-08-09 workstation generation.
      {
        ".codex".source = config.lib.file.mkOutOfStoreSymlink "${config.xdg.dataHome}/codex";
        ".claude".source = config.lib.file.mkOutOfStoreSymlink "${config.xdg.configHome}/claude";
      }
    ]
    ++ [
      # The workstation's broker sends approved native credentials to this fixed remote helper.
      { ".local/bin/ask-native-fill".source = ../../configs/ask/native_fill.py; }
    ]
    ++ [
      # macmini's ssh client config. The workstation gets its own through sops
      # (home/secrets.nix), but macmini holds no age key, so this half is declared in
      # plain nix. Nothing here is a secret — hostnames, a user name, and paths to keys
      # that live outside the store.
      #
      # Owning the file is the point. Until 2026-09-13 this was a hand-written file and
      # Claude Code sessions running on macmini kept appending the same `Host github.com`
      # block on every run; it had accumulated 84 copies. A store symlink cannot be
      # appended to, so the next attempt fails loudly instead of growing the file.
      #
      # macbook-mini is the workstation. macmini reaches it over the tailnet with its own
      # `macmini-outbound` key, verified without a forwarded agent, so this works from
      # launchd jobs and from sessions nobody is attached to.
      {
        ".local/bin/x" = {
          source = ../../configs/bin/x;
          executable = true;
        };
      }
      {
        ".ssh/config".text = ''
          Host macbook-mini mac
            HostName 100.67.200.89
            User gapul
            IdentityFile ~/.ssh/id_ed25519
            IdentitiesOnly yes

          Host ispc
            HostName 100.73.228.38
            User ispc_5CG54406V7
            IdentityFile ~/.ssh/id_ed25519
            IdentitiesOnly yes

          # The phone's and the tablet's Termux sshd (mobile/android/README.md). It listens only
          # on the tailnet address and ignores the user name. On the tablet, `su -c` gives root.
          Host pixel
            HostName 100.76.47.30
            Port 8022
            IdentityFile ~/.ssh/id_ed25519
            IdentitiesOnly yes

          Host nabu
            HostName 100.103.244.30
            Port 8022
            IdentityFile ~/.ssh/id_ed25519
            IdentitiesOnly yes

          Host github.com
            IdentityFile ~/.ssh/mocopi_ci
            IdentitiesOnly yes

          # gapul/maps-mcp has its own deploy key (flake.nix, the maps-mcp input). git rewrites
          # that repo's URL to this alias (programs.git below), so both private inputs fetch.
          Host github-maps-mcp
            HostName github.com
            User git
            IdentityFile ~/.ssh/maps_mcp_ci
            IdentitiesOnly yes
        '';
      }
    ]
  );

  # A VOICEVOX-compatible front for Fish S2 Pro (mlx-speech), so anything that already speaks the
  # VOICEVOX API can use it by pointing at this port. presenta's video worker used it until
  # 2026-09-27 and is back on AivisSpeech for the licence below. Speech falls back to the
  # AivisSpeech engine above when Fish fails
  # or would take longer than the caller waits, so a slow model never costs us a video.
  #
  # Fish S2 Pro's weights are under the Fish Audio Research License: research, personal and
  # evaluation use only. A public service such as presenta.mugen404.com is commercial use in that
  # licence's terms and needs a separate agreement with Fish Audio.
  #
  # The model (6.3GB) and the venv are imperative assets like the rest of the AI stack, see
  # configs/macmini/README.md.
  launchd.agents.fish-voicevox = {
    enable = true;
    config = {
      ProgramArguments = [
        "${config.home.homeDirectory}/.local/bin/fish-voicevox"
        "--port"
        "10202"
        # The caller (workers/video/voicevox.ts) gives up after 120s per chunk. Stay under it.
        "--budget-seconds"
        "90"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/tmp/fish-voicevox.log";
      StandardErrorPath = "/tmp/fish-voicevox.log";
    };
  };

  # AI stack resident (replaces the old hand-written net.gapul.* plists. 2026-07-19)
  launchd.agents.ai-stack = {
    enable = true;
    config = {
      ProgramArguments = [
        "/bin/bash"
        "${config.home.homeDirectory}/.local/share/ai-stack/ai-stack.sh"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "/tmp/ai-stack.log";
      StandardErrorPath = "/tmp/ai-stack.log";
    };
  };
  # Rebuilds the study dashboard and deploys it to Cloudflare Pages every 15 minutes.
  # Replaces the last hand-written net.gapul.* plist (2026-08-12). The script stays out
  # of the store on purpose: its own directory is the wrangler deploy root, so it writes
  # the generated index.html and media/ next to its source.
  launchd.agents.manabi-dashboard-refresh = {
    enable = true;
    config = {
      ProgramArguments = [
        "/Users/Shared/manabi/dashboard/update-dashboard.sh"
      ];
      StartInterval = 900;
      # The deploy pulls from a sandbox user over ssh; letting it fire during login while
      # the rest of the stack is still coming up just logs a failure.
      RunAtLoad = false;
      # Batch: nobody is waiting on it, and it runs every 15 minutes.
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "${config.home.homeDirectory}/.local/state/manabi/refresh.log";
      StandardErrorPath = "${config.home.homeDirectory}/.local/state/manabi/refresh.log";
    };
  };
  # Keep Sunshine running. Moonlight (a free iOS app) discovers this machine and
  # connects to it.
  #
  # The first run needs manual steps. Both are TCC grants that cannot be declared:
  #   1. System Settings > Privacy & Security > Screen Recording: add sunshine
  #   2. Same > Accessibility: add it too (needed to inject keyboard/mouse input)
  # After granting, run `launchctl kickstart -k gui/$UID/org.nix-community.home.sunshine`.
  #
  # Pair from the Web UI at https://localhost:47990. The port is open only inside the tailnet,
  # not to the outside.
  # Keep the screen recording grant from being lost when sunshine updates.
  #
  # TCC identifies a grant by the binary's location and signature. Pointing straight at the nix
  # store makes every update a different binary and drops the grant. Screen recording also cannot
  # be granted silently even via MDM, so each loss means logging in over screen sharing to re-grant.
  #
  # Signing with a self-signed identity drops the cdhash from the requirement, leaving only the
  # identifier and certificate. The binary is then treated as the same even when its contents
  # change (verified in practice).
  #
  # Create the identity once per machine by running `tcc-signing-identity` (it needs sudo, so
  # activation does not call it). Until it exists, this does nothing.
  home.activation.tccStableSunshine = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    $DRY_RUN_CMD ${../../configs/bin/tcc-stable-binary} \
      ${pkgs.sunshine}/bin/sunshine sunshine || true
  '';

  # sunshine.conf out of the store, because Sunshine rewrites it from its own Web UI (same
  # reasoning as omniwm's settings.toml). A read-only store symlink would make those saves fail.
  #
  # What the committed values are for, all found the hard way on 2026-09-26:
  #   system_tray = disabled   Sunshine crashed on every start building its menu bar item
  #                            (SIGTRAP in -[NSStatusBarButton setStatusMenu:]), which killed the
  #                            process mid-pairing and surfaced on the client as
  #                            RemoteHostClosedError. This is the one that made pairing impossible.
  #   csrf_allowed_origins     the Web UI refuses its own setup POST from any non-default origin,
  #                            so reaching it over the tailnet needs that origin listed.
  #   origin_pin_allowed       pairing defaults to localhost only.
  #   origin_web_ui_allowed    same, for the Web UI.
  xdg.configFile."sunshine/sunshine.conf".source =
    config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/configs/macmini/sunshine/sunshine.conf";

  launchd.agents.sunshine = {
    enable = true;
    config = {
      # Point at a signed, stable location rather than the store path. TCC identifies grants by
      # location and signature, so pointing at the store directly drops the screen recording grant
      # every time sunshine updates. See the activation below for details.
      ProgramArguments = [ "${config.home.homeDirectory}/.local/libexec/tcc/sunshine" ];
      RunAtLoad = true;
      KeepAlive = true;
      # Interactive, because losing out to other background work while streaming makes the video stutter.
      ProcessType = "Interactive";
      StandardOutPath = "/tmp/sunshine.log";
      StandardErrorPath = "/tmp/sunshine.log";
    };
  };
}
