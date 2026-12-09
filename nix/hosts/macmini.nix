{
  config,
  lib,
  pkgs,
  user,
  claudeAcp,
  mapsMcp,
  nixpkgsUnstable,
  sopsNix,
  ...
}:
let
  bunRun = import ../lib/bun-run.nix { inherit pkgs; };
  fastPkgs = import ../lib/unstable-pkgs.nix {
    inherit nixpkgsUnstable;
    inherit (pkgs.stdenv.hostPlatform) system;
  };
  fabricServer = pkgs.callPackage ../pkgs/fabric-server.nix { };
  geyser = pkgs.callPackage ../pkgs/geyser.nix { };
  fabricMods = import ../pkgs/fabric-mods.nix { inherit (pkgs) fetchurl; };
  aivisSpeechEngine = pkgs.callPackage ../pkgs/aivisspeech-engine.nix { };

  # Both Minecraft servers run the same Fabric build with the same server-side mods, so a plain
  # launcher joins either one. Fabric replaced Paper on 2026-09-26: the game version can move the
  # day Mojang ships (Paper's stable builds trail by weeks), the optimisation mods match Paper's
  # performance, and nothing here depends on a Bukkit plugin any more. Anything that would need a
  # client mod does not go on these servers; a modpack world is a separate, temporary instance.
  #
  # version/protocol are what lazymc reports while the server sleeps. The protocol number is not
  # in Fabric's API, so scripts/update-custom-packages.ts looks it up and rewrites both here.
  inherit (fabricServer) mcVersion;
  mcProtocol = 777;
  fabricInstance =
    extra:
    {
      java = pkgs.temurin-bin-25;
      memory = "2G";
      version = mcVersion;
      protocol = mcProtocol;
      runner = ../../configs/macmini/minecraft/run.sh;
      env = {
        SERVER_JAR = "${fabricServer}";
        MODS = lib.concatStringsSep " " (map toString fabricMods);
      }
      // (extra.env or { });
    }
    // builtins.removeAttrs extra [ "env" ];

  minecraftServers = {
    # The main world, for playing with friends.
    vanilla = fabricInstance {
      dir = "/Users/mcsrv/vanilla";
      port = 25565;
    };
    # Just for me. Same as the main world; only who can join and the time until it sleeps differ.
    solo = fabricInstance {
      dir = "/Users/mcsrv/solo";
      port = 25566;
      sleepAfter = 3600;
      env.WHITELIST_SRC = "/etc/minecraft/whitelist-solo.json";
    };
  };

  # A front end that keeps the server stopped while nobody is on. lazymc owns the public port and the
  # server itself runs on a separate loopback port. With nobody on, the server process is gone entirely,
  # so zero CPU and memory; when a connection comes it wakes the server and connects (meanwhile the
  # client sees "starting"). playit also forwards to lazymc.
  #
  # ENABLE_AUTOPAUSE, tried in the container days, did not work because knockd could not attach to the
  # guest's eth0. lazymc just holds the port on the host side, so it doesn't have that problem.
  lazymcConfig =
    name: inst:
    pkgs.writeText "lazymc-${name}.toml" ''
      [public]
      address = "0.0.0.0:${toString inst.port}"
      # 寝ている間の status 応答に使う版。実際の互換性とは関係が無いが、ずれていると
      # サーバー一覧に赤い×が出る。本体を上げたら表の version/protocol も合わせる。
      version = "${inst.version}"
      protocol = ${toString inst.protocol}

      [server]
      # +100 なのは、+10 だと本館の 25575 が rcon の既定ポートと重なるため。rcon を有効に
      # した日に「bind できない」で悩むことになる。
      address = "127.0.0.1:${toString (inst.port + 100)}"
      directory = "${inst.dir}"
      command = "${inst.runner}"
      # server.properties の server-port を lazymc が書き換える。手で合わせると必ずずれる。
      wake_on_start = false
      wake_on_crash = false
      # 既定は「止める」ではなく「凍らせる」(SIGSTOP)。復帰は速いが 1.2GB を握ったままなので、
      # 2本立てると待機だけで 2.4GB 持っていかれる——24GB を AI スタックと分け合う機械では損。
      # 起動は実測 4〜5 秒なので、素直に落とす。凍ったまま lazymc が死ぬと世界のロックを
      # 掴んだまま残る、という厄介な壊れ方も無くなる。
      freeze_process = false

      [time]
      # 10分無人で停止。起動は4秒弱なので、待たされる感覚はほぼ無い。
      sleep_after = ${toString (inst.sleepAfter or 600)}
      minimum_online_time = 60

      [motd]
      sleeping = "§7ねむっています §8(入れば起きます)"
      starting = "§e起動中… §8数秒お待ちください"
      stopping = "§c停止中…"

      [advanced]
      rewrite_server_properties = true
    '';
  # manabi is a service, so the real thing lives in gapul/manabi (private) and this machine has a clone
  # of it. All this file holds is the declaration "this machine runs manabi"; the contents follow
  # updates over there (no dotfiles rebuild needed). It is private, so it cannot be a flake input
  # — CI couldn't fetch it — and is referenced by path instead.
  manabi = "/Users/Shared/manabi";

  # hsoudan's login shell. Hermes's ssh backend runs everything through it, so this is where the
  # limits go: a process cap (fork bombs), CPU seconds and file size per process. PATH puts GNU tar
  # first because Hermes's file sync uses GNU-only flags, and rg for search.
  hsoudanTools = pkgs.buildEnv {
    name = "hsoudan-tools";
    paths =
      (with pkgs; [
        bashInteractive
        curl
        git
        gnutar
        jq
        python3
        ripgrep
        # The bot is there for the CPU experiment: simulate SystemVerilog, assemble and disassemble
        # RV32IMF (clang/llvm know RISC-V, so no cross gcc to build), run minrt.ml. spike is Linux-only.
        clang
        gnumake
        iverilog
        llvmPackages.llvm
        ocaml
        perl
      ])
      # verilator in this nixpkgs fails to build on darwin (lexer mismatch); the agents channel
      # has a cached one that works.
      ++ [ fastPkgs.verilator ];
  };
  hsoudanShell = pkgs.writeShellApplication {
    name = "hsoudan-shell";
    bashOptions = [ ];
    text = ''
      ulimit -u 256
      ulimit -t 1200
      ulimit -f 4194304
      export PATH=${hsoudanTools}/bin:/usr/bin:/bin:/usr/sbin:/sbin
      exec ${pkgs.bashInteractive}/bin/bash "$@"
    '';
  };
  hsoudanPf = pkgs.writeShellApplication {
    name = "hsoudan-pf";
    bashOptions = [ ];
    text = ''
      /sbin/pfctl -E >/dev/null 2>&1
      exec /sbin/pfctl -q -a com.apple/hsoudan -f ${../../configs/macmini/hermes/hsoudan.pf}
    '';
  };
in
{
  # Headless AI/render worker (M4 Mac mini / 24GB). GUI casks are limited to software that
  # provides a server-side capability: browser automation and Blender rendering.
  # Adobe applications and everyday interactive apps stay on the MacBook.

  # sops at the system level, decrypting with this machine's own SSH host key.
  #
  # This host used to carry no sops at all, on the deliberate policy of not copying the human age
  # master key here — that one key opens every secret in the repo, and a headless box that nobody
  # watches is the worst place to leave it. The cost was that restic's password and the ntfy
  # credentials lived as hand-placed files outside the declaration.
  #
  # Host-key decryption removes the tradeoff: /etc/ssh/ssh_host_ed25519_key already exists here,
  # never leaves the machine, and its age recipient is in .sops.yaml for secrets/common.yaml only.
  # So activation can open what it needs without depending on any user-held key.
  # This runs as root during activation, which is why it works here and not in home-manager
  # (that key is 0600 root:wheel).
  #
  # Since 2026-10-02 the human age key is also hand-placed at ~/.config/sops/age/keys.txt
  # (outside the declaration, by explicit choice) so sops can be used interactively on the mini.
  # Declared secrets still decrypt through the host key above, not through that file.
  sops = {
    defaultSopsFile = ../../secrets/common.yaml;
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

    secrets =
      let
        # The backup runs as the login user, not root, so hand ownership over explicitly.
        forUser = path: {
          inherit path;
          owner = user.username;
          mode = "0400";
        };
      in
      {
        # Was ~/.config/restic/password, placed by hand. restic-common.nix's default path is the
        # same location, so the module below keeps reading it without knowing it moved.
        "restic_password" = forUser "/Users/${user.username}/.config/restic/password";
        # Same rclone.conf as the main Mac (home/secrets.nix): the personal and school Drive remotes behind the
        # ~/mnt mounts (home/rclone-mount.nix) and the restic backend. Was a hand-placed file
        # holding google-drive only.
        "rclone_conf" = forUser "/Users/${user.username}/.config/rclone/rclone.conf";
        # For headless Claude Code. There is no interactive login on this machine and
        # the keychain cannot be opened over SSH, so the OAuth token minted by
        # `claude setup-token` is handed over as a file. claude-agent
        # (nix/home/macmini-claude-agent.nix) reads it as CLAUDE_CODE_OAUTH_TOKEN.
        "claude_code_oauth_token" = forUser "/Users/${user.username}/.config/claude/oauth-token";
        # Minecraft player list. The names and UUIDs belong to the players and are not something to keep in
        # plaintext in a public repo, so they stay encrypted. They live in one place and run.sh distributes
        # them to each instance at startup (the server rewrites this file itself, so the declaration wins every time).
        "minecraft/whitelist" = {
          path = "/etc/minecraft/whitelist.json";
          owner = "mcsrv";
          mode = "0444";
        };
        # Only the solo world gets a separate list. No need to let friends into a single-player world.
        "minecraft/whitelist_solo" = {
          path = "/etc/minecraft/whitelist-solo.json";
          owner = "mcsrv";
          mode = "0444";
        };
        # Floodgate key (a 16-byte AES key, base64). Bedrock players skip Java authentication; only
        # connections from a Geyser signed with this key get through. If it leaks, anyone can join under any name.
        # Both the server side (run.sh) and the Geyser side (the daemon below) re-place it from here at startup.
        "minecraft/floodgate_key" = {
          path = "/etc/minecraft/floodgate-key.b64";
          owner = "mcsrv";
          mode = "0400";
        };
        "minecraft/ops" = {
          path = "/etc/minecraft/ops.json";
          owner = "mcsrv";
          mode = "0444";
        };
        # Keys for maps-mcp (github.com/gapul/maps-mcp). The Apple Maps Server API key is a .p8 the
        # portal lets you download exactly once (also kept in Bitwarden); its non-secret ids sit
        # in the daemon's environment below.
        "apple_maps/private_key" = forUser "/Users/${user.username}/.config/apple-maps/AuthKey.p8";
        "hotpepper/api_key" = forUser "/Users/${user.username}/.config/hotpepper/key";
        # The home Radicale login, for map-chat's calendar (reading events, adding the ones the user taps).
        "radicale/username" = forUser "/Users/${user.username}/.config/radicale/username";
        "radicale/password" = forUser "/Users/${user.username}/.config/radicale/password";
        "unified_calendar/ntfy_url" = forUser "/Users/${user.username}/.config/ntfy/url";
        "unified_calendar/ntfy_token" = forUser "/Users/${user.username}/.config/ntfy/token";
        # appservice token for the iMessage bridge. Same value the homeserver's Synapse holds in the
        # registration file (nix/homelab/matrix-imessage.nix). The home-manager side
        # (nix/home/macmini-imessage.nix) injects it into config.yaml during activation.
        "matrix_imessage/as_token" =
          forUser "/Users/${user.username}/.config/mautrix-imessage/as_token"
          // {
            sopsFile = ../../secrets/matrix-imessage.yaml;
          };
        "matrix_imessage/hs_token" =
          forUser "/Users/${user.username}/.config/mautrix-imessage/hs_token"
          // {
            sopsFile = ../../secrets/matrix-imessage.yaml;
          };
      }
      # Revolut's web session asks for the 6-digit passcode again about an hour after login, so the
      # daily fetch (home/macmini-revolut.nix) cannot run unattended without it. personal-tools/revolut
      # types it on the passcode page, once per run; a wrong code locks the account, so it never retries.
      # Declared only once the key exists in common.yaml (sops-nix fails activation on a missing key),
      # so the rest of this file can ship before the passcode is put in.
      //
        lib.optionalAttrs
          (
            builtins.match ".*\nrevolut:\n[ ]+passcode:.*" (builtins.readFile ../../secrets/common.yaml) != null
          )
          {
            "revolut/passcode" = forUser "/Users/${user.username}/.config/revolut/passcode";
          }
      # Bitwarden master password, so `aac listen` comes up unlocked without a human
      # (launchd.agents.aac-listen in home/macmini.nix). Chosen knowingly on 2026-10-15: whoever can
      # read this file (the login user, so the agents too, and root) can open the whole vault
      # without the Matrix approval. Own file, macmini host key only. Declared once the key exists.
      //
        lib.optionalAttrs
          (
            builtins.pathExists ../../secrets/macmini.yaml
            &&
              builtins.match "(.*\n)?bitwarden:\n[ ]+master_password:.*" (
                builtins.readFile ../../secrets/macmini.yaml
              ) != null
          )
          {
            "bitwarden/master_password" = forUser "/Users/${user.username}/.config/aac/bw-master-password" // {
              sopsFile = ../../secrets/macmini.yaml;
            };
          };
  };
  imports = [
    ./macmini-syncclipboard.nix
    ./darwin-common.nix
    ../modules/authorized-keys.nix
    ./macmini-ci-runner.nix
    ./macmini-dns.nix
    ./macmini-homeserver-monitor.nix
    ./macmini-inbound-watchdog.nix # clears /nix/store/.links, and restarts the firewall or reboots when the network cannot reach the mini (2026-11-15/16)
    ./macmini-anthropic-route.nix # Anthropic skips the Mullvad exit node (Cloudflare challenges it)
    ./macmini-imessage.nix # iMessage bridge daemon and config (split with the home side; reason at the top of the file)
    ./macmini-mail.nix # aerc accounts, rendered by the system sops (host key)
    ./macmini-mullvad.nix # all outbound through Mullvad, with a few exceptions
    ./macmini-presenta.nix
    ./macmini-linux-builder.nix # Linux builds for the hourly laptop prebuild
    sopsNix.darwinModules.sops
    # Minecraft servers are generated from the table above. This is a separate module because nix cannot
    # mix `launchd.daemons = {...}` and `launchd.daemons.foo = ...` in the same attrset.
    # Adding a server only touches minecraftServers; this part needs no changes.
    {
      launchd.daemons = lib.mapAttrs' (
        name: inst:
        lib.nameValuePair "minecraft-${name}" {
          # `command` (not ProgramArguments) makes nix-darwin prepend `wait4path /nix/store`. Since
          # macOS 27 /nix mounts after launchd starts daemons; a missing store binary exits 78
          # (EX_CONFIG) and never retries on its own — only bootout/bootstrap brought it back.
          # lazymc is the resident process. lazymc wakes the server itself when a connection comes.
          # Before waking it, lazymc reads <dir>/whitelist.json itself and rejects (wake_whitelist).
          # run.sh syncs that file to the source of truth (/etc/minecraft), but run.sh only runs when the server
          # starts. So after fixing the list, if the server never wakes, players keep getting rejected by the
          # stale list (2026-09-23: fixed a spelling, still couldn't join the next day). Sync it here too before lazymc reads it.
          command = lib.escapeShellArgs [
            (lib.getExe (
              pkgs.writeShellApplication {
                name = "lazymc-${name}";
                bashOptions = [ ];
                text = ''
                  wl="''${WHITELIST_SRC:-/etc/minecraft/whitelist.json}"
                  [ -f "$wl" ] && /bin/cp -f "$wl" "${inst.dir}/whitelist.json"
                  exec ${pkgs.lazymc}/bin/lazymc -c ${lazymcConfig name inst} start
                '';
              }
            ))
          ];
          serviceConfig = {
            EnvironmentVariables = {
              SERVER_DIR = inst.dir;
              SERVER_MEM = inst.memory;
              JAVA_BIN = "${inst.java}/bin/java";
            }
            // inst.env;
            UserName = "mcsrv";
            WorkingDirectory = inst.dir;
            # Tier 1: tick latency is the thing players feel.
            ProcessType = "Interactive";
            RunAtLoad = true;
            KeepAlive = true;
            StandardOutPath = "${inst.dir}/logs/launchd.log";
            StandardErrorPath = "${inst.dir}/logs/launchd.log";
          };
        }
      ) minecraftServers;
    }
  ];

  networking = {
    hostName = "macmini";
    computerName = "macmini";
    localHostName = "macmini";
  };

  # Headless operation, so brew stays limited to daemons and server-side GUI runtimes.
  homebrew = {
    enable = true;
    onActivation = {
      autoUpdate = false;
      cleanup = "uninstall"; # undeclared brews are auto-uninstalled
      upgrade = false;
    };
    # Same priority rule as hosts/darwin.nix: nix > homebrew > everything else, and each formula
    # states why brew owns it. (uv was dropped here — modules/home/packages.nix already installs it,
    # and brew winning the PATH meant the duplicate was invisible. ffmpeg and aria2 followed on
    # 2026-08-13, which also sweeps the twenty dependency formulae they had dragged in.)
    brews = [
      # The tailnet daemon. Stays on brew: the running daemon holds this node's identity, and
      # swapping the implementation under it buys nothing. Auth happened once via `sudo tailscale up`.
      "tailscale"
    ];
    casks = [
      # Remote desktop for clipboard transfer within the active session.
      "rustdesk"
      # Helium for agent-driven browsing, replacing google-chrome (2026-09-11). Both reasons
      # the Chrome line used to give had expired: the resident Playwright MCP was deleted in
      # #561, and login fills moved to the Safari native helper.
      #
      # Helium is the ungoogled-chromium build the workstation already treats as its Chromium
      # of record, so both hosts drive the same browser. It is notarized (Developer ID: imput
      # LLC), spctl accepts it, and it launched headlessly on this host with the quarantine
      # attribute still attached. The cask is auto_updates, so the app owns its own updates.
      "helium-browser"
      # Blender. brew rather than nix because nix would build it from source.
      # Its dependency manifold crashes with SIGTRAP during tests on macmini (macOS 26.5.2)
      # (GetNormalLegacyContract, exit 133), and there is no aarch64-darwin cache either, so
      # blender doesn't install at all. Building with tests disabled was also tried; it didn't finish in 10 minutes.
      #
      # A case of [[nix-vs-brew-signing-rule]]: brew is fine for things that just ship a signed binary.
      # The CLI is inside the .app and can render headless:
      #   /Applications/Blender.app/Contents/MacOS/Blender -b scene.blend -a
      "blender"
      # KiCad CLI provides PCB validation, STEP export and headless 3D rendering.
      # Use the signed macOS bundle, matching the workstation cask.
      "kicad"
      # No "altserver" cask on purpose. The official AltServer (1.8.5) cannot sign in:
      # its anisette client info claims a 2016 MacBook Pro on macOS 10.12, so Apple
      # skips trusted-device 2FA and refuses the SMS fallback with HTTP 403
      # (altstoreio/AltStore#1889). ~/Applications/AltServer-patched.app is a local
      # build of `classic` + PR #1864 (AltServer) + PR #1894 (the bundled AltStore),
      # built on macbook-mini (~/Developer/github.com/altstoreio/AltStore, branch
      # `patched`; notes in ~/altbuild), ad-hoc signed, Sparkle off, launched at login
      # from its own menu. A cask here would put the broken build back. Drop the
      # patched app for the cask once both PRs ship in an official release. 2026-12-10.
    ];
  };

  # cachix: for the CI runner. GitHub's hosted runners have no choice but to reinstall every time, but
  # this machine is permanent, so declare it. Reinstalling took over 30 seconds, which made setup-nix
  # longer than the actual build (56s of setup vs 18s of build, measured 2026-09-10).
  #
  # nodejs: runtime for the mac-control MCP (a plain `node index.js` checkout). dsh below brings its own.
  # playwright-mcp: the Playwright MCP for Claude on this machine (`claude mcp` points at
  # /run/current-system/sw/bin/playwright-mcp). It used to be `npx @playwright/mcp@latest`, which
  # resolved and ran whatever npm served at every session start; unstable tracks npm closely
  # (0.0.83 on both, 2026-10-23), so declaring it costs no freshness.
  # bitwarden-cli: after approval the broker pulls credentials via bw get. BW_SESSION is unlocked manually.
  # cloudflared: publishes the study agent's OpenAI-compatible API (127.0.0.1:8791) so the
  # dashboard on Cloudflare Pages can reach it. Only the tunnel egresses; nothing is exposed
  # on the LAN. The tunnel credentials can't be declared, so create them once with
  # `cloudflared tunnel login && cloudflared tunnel create manabi` (see launchd.daemons below).
  # ffmpeg / aria2 moved off homebrew (2026-08-13). They were kept there because nobody could
  # verify the AI stack still came up on this headless machine after a swap; that check has now
  # been done. systemPackages rather than home.packages on purpose: ai-stack.sh builds its own
  # PATH from /opt/homebrew and /run/current-system/sw, and the per-user profile is not on it.
  environment.systemPackages = [
    (pkgs.callPackage ../pkgs/syncclipboard.nix { })
    pkgs.cachix
    pkgs.nodejs_22
    fastPkgs.playwright-mcp
    fastPkgs.bitwarden-cli
    pkgs.cloudflared
    pkgs.ffmpeg
    pkgs.aria2
    # marp: popo's setup wizard shells out to `npm install -g @marp-team/marp-cli` when it cannot
    # find marp on PATH. Declaring it here means that step never runs — and npm stays what it is
    # on this machine, a thing that comes along with node rather than a package manager anyone uses.
    pkgs.marp-cli
    # hermes-acp: the Hermes agent as a T3 Code provider. The T3 server runs here, so it is
    # registered as ACP Registry → Local command with /run/current-system/sw/bin/hermes-acp.
    # Hermes lives under the hermes user, so this only hops users; gapul's sudo to hermes is
    # passwordless, which -n relies on because T3 spawns it with no terminal.
    (pkgs.writeShellApplication {
      name = "hermes-acp";
      bashOptions = [ ];
      text = ''
        exec /usr/bin/sudo -n -u hermes -H /Users/hermes/.local/bin/hermes acp --accept-hooks
      '';
    })
    # dsh: DeepSeek Harness CLI (headless/tui/web profiles). Not in nixpkgs, and upstream ships
    # it as an npm package that moves weekly, so this resolves @latest through npx on each run
    # rather than pinning a version that would go stale. The desktop app is the workstation's.
    # --before holds it to the same 14-day release age as pnpm (home/common.nix): npm resolves
    # dsh and its whole ~90-package tree as of two weeks ago, so a hijacked publish has to
    # survive that long before it runs here. Scripts stay on: node-pty and koffi build at install.
    # Node is nodejs.org's own darwin-arm64 build, not nixpkgs': dsh's node-addon-require-builtin
    # pattern-matches machine code inside the node binary and boots only on the official build.
    # nixpkgs' nodejs_22 and nodejs_24 both die at boot with "Unsupported/no-getter (arm64 getter is
    # not optional-bti-ldr-x0-this-imm-ret)" (2026-12-05, dsh 0.2.2-rc.5). dsh also wants node >=24.9.
    # Fixup is off so the binary keeps the exact bytes the addon matches against.
    (
      let
        node = pkgs.stdenvNoCC.mkDerivation rec {
          pname = "nodejs-official-bin";
          version = "24.22.3";
          src = pkgs.fetchurl {
            url = "https://nodejs.org/dist/v${version}/node-v${version}-darwin-arm64.tar.gz";
            sha256 = "ff6e17d4874b76d272212b908cc020d6e815fba5a6c7eaaa06add725840307fd";
          };
          dontConfigure = true;
          dontBuild = true;
          dontFixup = true;
          installPhase = "cp -R . $out";
        };
      in
      pkgs.writeShellApplication {
        name = "dsh";
        bashOptions = [ ];
        text = ''
          before="$(/bin/date -u -v-14d +%Y-%m-%dT%H:%M:%SZ)"
          export PATH="${node}/bin:$PATH"
          exec ${node}/bin/npx -y --before="$before" @deepseek-ai/dsh@latest "$@"
        '';
      }
    )
  ];

  # (An ollama serve LaunchAgent was here, holding ~47G of GGUF weights in ollama's own blob
  #  store. Dropped 2026-08-28: this machine's inference is MLX (faster than llama.cpp for the
  #  same model on Apple Silicon) plus claude-bridge for the agent work, so ollama was carrying
  #  a duplicate copy of the model library for a path nothing routed through any more.)

  # (The auto-fix pipeline's monitor lived here. System-level launchd.agents start in a
  #  root context on a machine with no GUI login, and claude refuses
  #  --dangerously-skip-permissions under root, so it woke up every hour and achieved
  #  nothing. Its successor, claude-agent, is a home-manager agent instead — see
  #  nix/home/macmini-claude-agent.nix.)

  # Minecraft, run straight on macOS as its own user rather than in a container.
  #
  # It used to be an Apple container, which bought the itzg image's conveniences and cost far more:
  # published ports never actually forwarded (the host side accepts then resets, TCP included, so
  # nobody could ever join), ENABLE_AUTOPAUSE could not start knockd on the guest interface, and the
  # guest kernel meant ~3.2G resident no matter how small the JVM heap was. Native, the same world
  # sits at ~1.2G and binds the port itself. With this the mini has no containers left at all.
  #
  # The server jar and mods come from nix by content hash (pkgs/fabric-server.nix,
  # pkgs/fabric-mods.nix), and the hourly update-custom-packages job moves those pins to the newest
  # game version every mod supports. The client here is Prism, which starts the newest release, so
  # the server follows it — but through a reviewed, revertible commit rather than by re-downloading
  # LATEST behind our backs at some restart.
  #
  # Following costs one thing: a world conversion can arrive on its own schedule, and conversion is
  # one-way. run.sh snapshots the world first whenever the jar's version differs from the last run.
  #
  # History: 26.1.2 -> 26.2 on 2026-08-15 before opening to friends (launchers start the newest
  # release, so lagging would have made every guest hunt for an old profile); Paper -> Fabric on
  # 2026-09-26 (see the minecraftServers comment).

  # --- Hermes, brought under nix -------------------------------------------------------------
  #
  # These six were hand-written plists in /Library/LaunchDaemons, i.e. daemons nothing declared.
  # Migrating them is also the chance to give this machine a scheduling policy, because until now
  # everything ran at the same priority: a long agent turn competed with Minecraft ticks and with
  # inference somebody was waiting on.
  #
  # The tiers are: Interactive for what a human is waiting on (the game server, sunshine),
  # Standard for the cheap supervisors, Background for the agents and every batch job. Background
  # on Apple Silicon means the E cores, which is right for these: they spend their time waiting on
  # the network, not on the CPU.
  #
  # The labels change (net.gapul.* -> org.nixos.*), so the old plists are booted out below.
  #
  # The runner scripts come from the store too (configs/macmini/hermes/). They used to sit loose in
  # /Users/hermes/.hermes/bin and /usr/local/libexec, which is how the watchdog ended up still
  # polling claude-bridge on :9180 four hours after that daemon was deleted — its state file said
  # `down: bridge` and it had paged once. Reading it to move it is what found that.

  # Hermes proper — the Discord side. Talks to Claude through the claude-acp adapter.
  launchd.daemons.hermes-gateway = {
    command = "${../../configs/macmini/hermes/hermes-gateway-run.sh}";
    serviceConfig = {
      UserName = "hermes";
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/hermes/.hermes/logs/gateway.log";
      StandardErrorPath = "/Users/hermes/.hermes/logs/gateway.log";
    };
  };

  # The second instance ("manabi"), which runs out of its own HOME so it can hold its own
  # api_server port. Same binary, different profile.
  #
  # It used to be called imouto everywhere on this side while the outside world — the Telegram
  # bot, the dashboard, the other daemons — called it manabi. One name now, and the outward one
  # won. Session keys are unaffected: this instance has its own HOME, so its keys are
  # `agent:main:discord:...` and never carried the old name.
  launchd.daemons.hermes-gateway-manabi = {
    serviceConfig = {
      ProgramArguments = [ "${manabi}/bin/manabi-gateway-run.sh" ];
      UserName = "hermes";
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/hermes/manabi-home/gateway.log";
      StandardErrorPath = "/Users/hermes/manabi-home/gateway.log";
    };
  };

  # The third instance ("soudan"): a consulting bot that anyone in one Discord server may talk
  # to. Same binary again, its own HOME (/Users/hermes/soudan-home). Because strangers write its
  # prompts, its tools run as hsoudan, a sandbox user that is not hsandbox: sharing would hand
  # them the sister's ~/study. config.yaml there keeps the toolsets to terminal/code_execution/
  # web — the file tools open some documents on the host side, so they are off.
  launchd.daemons.hermes-gateway-soudan = {
    command = "${../../configs/macmini/hermes/soudan-gateway-run.sh}";
    serviceConfig = {
      UserName = "hermes";
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/hermes/soudan-home/gateway.log";
      StandardErrorPath = "/Users/hermes/soudan-home/gateway.log";
    };
  };

  # hsoudan: uid below 500 on purpose. macOS counts every local account from 500 up as a member of
  # staff, and staff can read /Users/gapul (750) — ~/.config, ~/.claude and the rest. Under 500 it
  # is in no group but its own.
  users.knownUsers = [ "hsoudan" ];
  users.knownGroups = [ "hsoudan" ];
  users.groups.hsoudan = {
    gid = 450;
    description = "Hermes soudan sandbox";
  };
  users.users.hsoudan = {
    uid = 450;
    gid = 450;
    home = "/Users/hsoudan";
    createHome = true;
    isHidden = true;
    description = "Hermes soudan sandbox";
    shell = "${hsoudanShell}/bin/hsoudan-shell";
    # The shell's PATH does not survive: bash -l and nix-darwin's environment rebuild it. The
    # per-user profile is on that rebuilt PATH ahead of /usr/bin, so the tools go there as well.
    packages = [ hsoudanTools ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOipX/vfkDx974jCOFgOrruVC7bWQ3P1gjpgtMOtJp+0 hermes-to-hsoudan"
    ];
  };

  # Its network rules, as a sub-anchor of com.apple (which /etc/pf.conf already evaluates). pf
  # forgets anchors at boot, so a daemon reloads them; activation does it too, for the first time.
  launchd.daemons.hsoudan-pf = {
    command = lib.getExe hsoudanPf;
    serviceConfig = {
      RunAtLoad = true;
      StandardOutPath = "/var/log/hsoudan-pf.log";
      StandardErrorPath = "/var/log/hsoudan-pf.log";
    };
  };

  launchd.daemons.hermes-watchdog = {
    command = "${../../configs/macmini/hermes/hermes-watchdog.sh}";
    serviceConfig = {
      StartInterval = 300;
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "/var/log/hermes-watchdog.log";
      StandardErrorPath = "/var/log/hermes-watchdog.log";
    };
  };

  launchd.daemons.hermes-logrotate = {
    command = "${../../configs/macmini/hermes/hermes-logrotate.sh}";
    serviceConfig = {
      StartCalendarInterval = [
        {
          Hour = 4;
          Minute = 15;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/var/log/hermes-logrotate.log";
      StandardErrorPath = "/var/log/hermes-logrotate.log";
    };
  };

  launchd.daemons.hermes-brain-backup = {
    command = "${../../configs/macmini/hermes/hermes-brain-backup.sh}";
    serviceConfig = {
      UserName = "hermes";
      StartCalendarInterval = [
        {
          Hour = 3;
          Minute = 30;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/Users/hermes/.hermes/logs/brain-backup.log";
      StandardErrorPath = "/Users/hermes/.hermes/logs/brain-backup.log";
    };
  };

  # The nightly study review. Its old plist still pointed at ~/ai/manabi-dashboard, which the
  # 2026-08-12 cleanup moved to Developer/projects — so it had been failing at 22:30 with nothing
  # to say so. Declaring it is what surfaced that.
  launchd.daemons.manabi-daily-review = {
    serviceConfig = {
      ProgramArguments = [ "${manabi}/dashboard/daily_review.sh" ];
      UserName = user.username;
      StartCalendarInterval = [
        {
          Hour = 22;
          Minute = 30;
        }
      ];
      ProcessType = "Background";
      Nice = 10;
      # launchd creates the parent of these paths at every start, whether or not the program runs.
      # That is what kept resurrecting ~/ai/manabi-dashboard (the old hand-written plist pointed
      # there long after ~/ai was retired) and then ~/Developer/projects/manabi-dashboard, which
      # this unit recreated the same night the service moved to /Users/Shared/manabi. Logs live in
      # XDG state now, next to the dashboard refresh log, so nothing is resurrected anywhere.
      StandardOutPath = "/Users/${user.username}/.local/state/manabi/daily_review.log";
      StandardErrorPath = "/Users/${user.username}/.local/state/manabi/daily_review.log";
    };
  };

  # Entry point for Bedrock (phone / Switch / Win10 editions). Geyser translates BE traffic to Java and
  # Floodgate (a server-side mod) lets people without a Java account in via their Xbox account. It is
  # standalone because of lazymc: running as a mod inside the server, Geyser is gone too while the server
  # sleeps, so BE could not wake it. It stays resident in front and hits lazymc as a Java client.
  # Idle cost is one JVM (300-500MB), the only resident addition to a setup that was zero when idle.
  # Main world only. If the day comes to join solo from BE, change the port and add another one.
  launchd.daemons.geyser = {
    command = lib.getExe (
      pkgs.writeShellApplication {
        name = "geyser";
        bashOptions = [ "nounset" ];
        # No errexit: a failed cd carries on from the current directory, as before.
        excludeShellChecks = [ "SC2164" ];
        text = ''
          dir=/Users/mcsrv/geyser
          /bin/mkdir -p "$dir/logs"
          cd "$dir"
          # 設定は宣言が正。Geyser は起動時に config.yml を書き換える (欠けたキーを補う) ので、
          # 毎回 store から置き直す。
          /bin/cp -f ${../../configs/macmini/minecraft/geyser-config.yml} config.yml
          /bin/chmod 644 config.yml
          /usr/bin/base64 -d < /etc/minecraft/floodgate-key.b64 > key.pem
          /bin/chmod 600 key.pem
          exec ${pkgs.temurin-bin-25}/bin/java -Xms128M -Xmx512M -jar ${geyser} --nogui
        '';
      }
    );
    serviceConfig = {
      UserName = "mcsrv";
      WorkingDirectory = "/Users/mcsrv";
      ProcessType = "Interactive";
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "/Users/mcsrv/geyser/logs/launchd.log";
      StandardErrorPath = "/Users/mcsrv/geyser/logs/launchd.log";
    };
  };

  # Reverse geocoder for Dawarich on the homeserver, reached through photon-proxy below.
  # It lives here because the homeserver has ~4GB free and photon's embedded OpenSearch wants a
  # few. Japan extract only (~2GB compressed). The dump's "1.0" format covers every photon 1.x.
  # First start downloads it; to refresh, delete photon_data and restart (nothing auto-updates —
  # place names barely move, and an in-place unpack corrupts the index).
  launchd.daemons.photon = {
    command = lib.getExe (
      pkgs.writeShellApplication {
        name = "photon";
        bashOptions = [
          "errexit"
          "nounset"
        ];
        text = ''
          dir=/Users/${user.username}/.local/share/photon
          /bin/mkdir -p "$dir"
          cd "$dir"
          if [ ! -d photon_data ]; then
            /bin/rm -rf download && /bin/mkdir download
            /usr/bin/curl -fsSL https://download1.graphhopper.com/public/asia/japan/photon-db-japan-1.0-latest.tar.bz2 \
              | ${pkgs.lbzip2}/bin/lbzip2 -dc | /usr/bin/tar -x -C download
            /bin/mv download/photon_data photon_data
            /bin/rm -rf download
          fi
          exec ${pkgs.temurin-bin-25}/bin/java -Xmx4G -jar ${
            pkgs.fetchurl {
              url = "https://github.com/komoot/photon/releases/download/1.3.0/photon-1.3.0.jar";
              sha256 = "19biyn0y59lq9g4vcj4zf2cdj271d0p163hql6r0fj2y0k00g5x8";
            }
          } serve -listen-ip 127.0.0.1
        '';
      }
    );
    serviceConfig = {
      UserName = user.username;
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/${user.username}/.local/share/photon.log";
      StandardErrorPath = "/Users/${user.username}/.local/share/photon.log";
    };
  };

  # What Dawarich actually talks to: photon itself only listens on loopback. The proxy asks for
  # Japanese and moves ward / chome / block into the fields Dawarich reads — see proxy.ts.
  launchd.daemons.photon-proxy = {
    command = "${bunRun.cmd} ${../../configs/macmini/photon/proxy.ts}";
    serviceConfig = {
      UserName = user.username;
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/${user.username}/.local/share/photon-proxy.log";
      StandardErrorPath = "/Users/${user.username}/.local/share/photon-proxy.log";
    };
  };

  # Read-only maps MCP for every Claude on the tailnet (POST http://macmini:2324/mcp): geocoding
  # through photon-proxy above, Overture places, Apple Maps search/routes, Japanese transit
  # (Transitous, transit.ls8h, the JR East app's search), anonymous Google through SearXNG,
  # weather. The source lives in its own private repo (the maps-mcp flake input); bump it with
  # `nix flake update maps-mcp` in nix/. Same bun as photon-proxy, so the firewall entry below
  # already covers it. Its two keys come from sops (see sops.secrets above); without them only
  # the apple_* / hotpepper tools fail.
  launchd.daemons.maps-mcp = {
    command = "${bunRun.cmd} ${mapsMcp}/server.ts";
    serviceConfig = {
      UserName = user.username;
      EnvironmentVariables = {
        APPLE_MAPS_TEAM_ID = "S3H296G6Q5";
        APPLE_MAPS_KEY_ID = "545ZH5BY4Z"; # Maps ID maps.net.gapul.claude
        APPLE_MAPS_KEY_PATH = config.sops.secrets."apple_maps/private_key".path;
        HOTPEPPER_KEY_PATH = config.sops.secrets."hotpepper/api_key".path;
      };
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/${user.username}/.local/share/maps-mcp.log";
      StandardErrorPath = "/Users/${user.username}/.local/share/maps-mcp.log";
    };
  };

  # Japan slice of the newest Overture Maps release (places + addresses) for maps-mcp. Overture
  # ships about monthly; the script is a no-op when the newest release is already built.
  launchd.daemons.overture-japan = {
    command = "${../../configs/macmini/overture/build.sh}";
    path = [
      pkgs.duckdb
      pkgs.sqlite
      pkgs.coreutils
      pkgs.findutils
    ];
    serviceConfig = {
      UserName = user.username;
      StartCalendarInterval = [
        {
          Day = 2;
          Hour = 3;
          Minute = 30;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/Users/${user.username}/.local/share/overture/build.log";
      StandardErrorPath = "/Users/${user.username}/.local/share/overture/build.log";
    };
  };

  # Daily world backup. Having moved off Realms, "can restore if it breaks" is required.
  # Targets are built from the table above, so adding a server adds its backup automatically.
  # Runs before restic (5:00) so it reaches Google Drive the same night.
  launchd.daemons.minecraft-backup = {
    command = "${../../configs/macmini/minecraft/backup.sh}";
    serviceConfig = {
      EnvironmentVariables = {
        BACKUP_TARGETS = lib.concatStringsSep " " (
          lib.mapAttrsToList (name: inst: "${name}:${inst.dir}") minecraftServers
        );
      };
      StartCalendarInterval = [
        {
          Hour = 4;
          Minute = 40;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/Users/Shared/minecraft-backups/backup.log";
      StandardErrorPath = "/Users/Shared/minecraft-backups/backup.log";
    };
  };

  # Bundles Hermes's state where restic can read it. The dedicated user's home is not readable by gapul,
  # so like Minecraft it is tarred here for restic to pick up. Runs before restic (5:00).
  launchd.daemons.hermes-backup = {
    command = "${../../configs/macmini/hermes/backup.sh}";
    serviceConfig = {
      StartCalendarInterval = [
        {
          Hour = 4;
          Minute = 50;
        }
      ];
      ProcessType = "Background";
      LowPriorityIO = true;
      Nice = 10;
      StandardOutPath = "/Users/Shared/hermes-backups/backup.log";
      StandardErrorPath = "/Users/Shared/hermes-backups/backup.log";
    };
  };

  # popo — the Slack agent for a Slack workspace, run as its own user.
  #
  # It reaches the control plane at api.popo.sh with a bootstrap key (config/.env, outside nix) and
  # takes its Slack traffic from there, so no Slack token lives on this machine. The runtime is
  # installed imperatively (`uv tool install` from a build of the repo's main branch, because the
  # published release is months behind); what is declared here is only that this machine runs it.
  #
  # Tier: Background. Like hermes, it spends its time waiting on the network, and it must not
  # compete with the game server's ticks or with inference somebody is watching.
  launchd.daemons.popo = {
    serviceConfig = {
      ProgramArguments = [
        "/Users/popo/.local/bin/popo"
        "run"
        "--home"
        "/Users/popo/popo-home"
      ];
      UserName = "popo";
      WorkingDirectory = "/Users/popo/popo-home";
      EnvironmentVariables = {
        POPO_HOME = "/Users/popo/popo-home";
        PATH = "/Users/popo/.local/bin:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        HOME = "/Users/popo";
      };
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = "/Users/popo/popo-home/logs/popo.stdout.log";
      StandardErrorPath = "/Users/popo/popo-home/logs/popo.stderr.log";
    };
  };

  # Restart popo once a night while it is idle. Its local embedder (sentence-transformers on
  # torch MPS) gets a fresh SentenceTransformer for every index generation, and the daily
  # 05:18 rebuild leaves the previous model's Metal buffers behind: after 11 days the
  # orchestrator held 3.1 GB of IOAccelerator memory and 1.7 GB of malloc, mostly in swap.
  # launchd cannot cap memory on macOS (HardResourceLimits is not enforced for RSS), so a
  # restart is the lever. "Idle" means no child `claude` process: each Slack turn runs as one
  # (the other children, cloudflared and multiprocessing's resource_tracker, are always there).
  # Busy at 04:30 → retried every 10 minutes until 05:00, then left for the next night.
  launchd.daemons.popo-nightly-restart = {
    script = ''
      stamp=/var/run/popo-nightly-restart.$(/bin/date +%F)
      [ -e "$stamp" ] && exit 0
      pid=$(/bin/launchctl print system/org.nixos.popo | /usr/bin/awk '$1 == "pid" { print $3 }')
      [ -n "$pid" ] || exit 0
      busy=$(/bin/ps -A -o ppid=,command= | /usr/bin/awk -v p="$pid" '$1 == p && $2 ~ /claude$/' | /usr/bin/wc -l)
      if [ "$busy" -gt 0 ]; then
        echo "$(/bin/date) popo busy ($busy children), skipping"
        exit 0
      fi
      echo "$(/bin/date) restarting popo (pid $pid)"
      /bin/launchctl kickstart -k system/org.nixos.popo && /usr/bin/touch "$stamp"
    '';
    serviceConfig = {
      StartCalendarInterval =
        map
          (m: {
            Hour = 4;
            Minute = m;
          })
          [
            30
            40
            50
          ]
        ++ [
          {
            Hour = 5;
            Minute = 0;
          }
        ];
      ProcessType = "Background";
      StandardOutPath = "/var/log/popo-nightly-restart.log";
      StandardErrorPath = "/var/log/popo-nightly-restart.log";
    };
  };

  # Keep the tunnel up as a daemon (root) so it survives logout. Reads /usr/local/etc/manabi-tunnel.env for TUNNEL_TOKEN, which
  # is issued per-tunnel in the Cloudflare dashboard and can't live in the nix store.
  launchd.daemons.manabi-tunnel = {
    serviceConfig = {
      ProgramArguments = [
        "/bin/sh"
        "-c"
        ''
          . /usr/local/etc/manabi-tunnel.env 2>/dev/null || exit 0
          exec ${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run --token "$TUNNEL_TOKEN"
        ''
      ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "/var/log/manabi-tunnel.log";
      StandardErrorPath = "/var/log/manabi-tunnel.log";
    };
  };

  # Do not reopen the apps that were running at shutdown when the auto-login session comes back.
  # loginwindow's "reopen windows" feature relaunched Adobe Illustrator 54 seconds after the
  # 2026-10-09 reboot (the one that had just been done to get out of a 11GB-swap / jetsam loop),
  # which put the memory pressure straight back. A headless box has no human to decide what to
  # reopen; the daemons and agents that matter are declared and start on their own.
  system.defaults.CustomUserPreferences."com.apple.loginwindow".TALLogoutSavesState = false;

  # Never sleep, so it can serve inference unattended. The display stays awake too: that is not
  # about power but about remote operation. A sleeping display falls through the screensaver
  # to the lock screen, and past that it takes a human who can type the password (and the HDMI
  # capture the desk watches goes dark). nix-darwin applies both with `systemsetup
  # -setComputerSleep/-setDisplaySleep never`, the same settings as `pmset -a sleep 0 /
  # displaysleep 0`.
  power.sleep = {
    computer = "never";
    display = "never";
  };

  # Remote Login (SSH); this machine is administered over it. nix-darwin only bootstraps Apple's
  # com.openssh.sshd when `systemsetup -getremotelogin` reports Off, so an sshd that is already
  # running is never restarted. Its sshd_config.d files (099-host-keys, 100-nix-darwin) are
  # written whether or not this is set, so the effective sshd config is unchanged.
  services.openssh.enable = true;

  # Prep for headless operation (the parts nix-darwin has no typed option for, so an idempotent script).
  # postActivation is used by darwin-common, so put this in preActivation to avoid a collision.
  system.activationScripts.preActivation.text = ''
    # On top of power.sleep.computer (idle sleep): refuse sleep outright.
    /usr/bin/pmset -a disablesleep 1   >/dev/null 2>&1 || true
    # Power Nap wakes the machine for background work it does not need to do; this one never
    # sleeps in the first place.
    /usr/bin/pmset -a powernap 0 >/dev/null 2>&1 || true
    # 画面を消させない (power.sleep.display = "never" と同じ理由)。スクリーンセーバも止める。
    /usr/bin/sudo -u ${user.username} /usr/bin/defaults -currentHost write com.apple.screensaver idleTime -int 0 >/dev/null 2>&1 || true
    # ロックそのものの有効/無効は sysadminctl -screenLock にあり、変更にアカウントの
    # パスワードが要るので宣言できない。無効にしてあるが、OS の更新で戻ったら手で戻す:
    #   ssh -t macmini 'sysadminctl -screenLock off -password -'
    # 同じ理由で TCC の許可 (sshd-keygen-wrapper のアクセシビリティと画面収録) も
    # ここには書けない。docs/macmini-remote.md を参照。
    # Wi-Fi off. The mini is wired (en0 is the default route) and was sitting on both networks at
    # once, which buys nothing and keeps the radio, its driver extension and wifianalyticsd busy.
    # If the cable ever dies this machine needs hands anyway — it is three metres away.
    /usr/sbin/networksetup -setairportpower en1 off >/dev/null 2>&1 || true
    # Application Firewall は許可をバイナリごとに覚えるので、store path が変わる更新のたびに
    # 新しい lazymc は「未知のアプリ」になり、外からの接続が黙って落ちる (loopback は通るので
    # 気付きにくい)。java は前から登録済みだったが、公開ポートを持つのは lazymc に変わった。
    /usr/libexec/ApplicationFirewall/socketfilterfw --add ${pkgs.lazymc}/bin/lazymc >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp ${pkgs.lazymc}/bin/lazymc >/dev/null 2>&1 || true
    # Geyser は java そのものが UDP 19132 を持つ (lazymc を介さない)。宣言した JDK の java を許可する。
    /usr/libexec/ApplicationFirewall/socketfilterfw --add ${pkgs.temurin-bin-25}/bin/java >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp ${pkgs.temurin-bin-25}/bin/java >/dev/null 2>&1 || true
    # photon-proxy (TCP 2323, called by Dawarich on the homeserver), maps-mcp (TCP 2324) and the
    # t3-pair-page and map-chat agents (TCP 3774 / 2325, home/macmini.nix) run the same bun, so this
    # one pair covers all four. Re-registered whenever bun's store path changes.
    /usr/libexec/ApplicationFirewall/socketfilterfw --add ${pkgs.bun}/bin/bun >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp ${pkgs.bun}/bin/bun >/dev/null 2>&1 || true
    # AivisSpeech is served to workstation clients over Tailscale.  Like lazymc,
    # every Nix update can give its executable a new store path, so keep the
    # incoming-connection permission tied to the declared package.
    /usr/libexec/ApplicationFirewall/socketfilterfw --add ${aivisSpeechEngine}/libexec/aivisspeech-engine/run >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp ${aivisSpeechEngine}/libexec/aivisspeech-engine/run >/dev/null 2>&1 || true
    # Sunshine listens for Moonlight on 47984/47989/47990/48010. Unlike the packages above it is
    # launched from the signed copy at ~/.local/libexec/tcc/sunshine (TCC ties screen recording and
    # accessibility to that path), so the grant is tied to that stable path rather than a store one.
    # Without it the TCP handshake still completes — launchd accepts the socket — and the service
    # simply never answers, which reads as a network fault rather than a firewall one (2026-09-26).
    /usr/libexec/ApplicationFirewall/socketfilterfw --add /Users/${user.username}/.local/libexec/tcc/sunshine >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp /Users/${user.username}/.local/libexec/tcc/sunshine >/dev/null 2>&1 || true
    # mautrix-imessage listens on 29332 for the homeserver's Synapse (appservice push over the
    # tailnet). Same story as sunshine: it runs from the signed copy under ~/.local/libexec/tcc
    # because full disk access is tied to that path, so the firewall grant follows it too.
    /usr/libexec/ApplicationFirewall/socketfilterfw --add /Users/${user.username}/.local/libexec/tcc/mautrix-imessage >/dev/null 2>&1 || true
    /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp /Users/${user.username}/.local/libexec/tcc/mautrix-imessage >/dev/null 2>&1 || true
    # The hand-written plists the daemons above replace. nix-darwin names its units org.nixos.*,
    # so without this both copies would be loaded and Hermes would come up twice.
    for label in net.gapul.hermes-gateway net.gapul.hermes-gateway-imouto net.gapul.hermes-watchdog \
                 net.gapul.hermes-logrotate net.gapul.hermes-brain-backup net.gapul.manabi-daily-review \
                 org.nixos.hermes-gateway-imouto; do
      if [ -f "/Library/LaunchDaemons/$label.plist" ]; then
        /bin/launchctl bootout "system/$label" >/dev/null 2>&1 || true
        /bin/rm -f "/Library/LaunchDaemons/$label.plist" || true
      fi
    done
    # /opt/ai/bin, the pre-XDG copies of the AI wrappers. Root-owned, dated 2026-07-16, and put on
    # the system PATH by /etc/paths.d/ai — so they shadowed the declared ~/.local/bin ones in every
    # interactive shell. They still pointed at ~/models and ~/sbv2-venv, paths the XDG move retired,
    # which is why `transcribe` answered "モデル未導入" while the AI panel (which builds its own PATH)
    # worked fine. The declaration was right; something older was winning.
    /bin/rm -f /etc/paths.d/ai || true
    /bin/rm -rf /opt/ai || true
    # Google's updater, removed. Chrome here is an automation target that gets upgraded by hand
    # with the rest of the declaration, so a resident agent waking up to check for versions is
    # noise. Chrome re-installs Keystone whenever it is launched, so this runs every activation
    # rather than once; checkInterval 0 (system.defaults.CustomUserPreferences in
    # darwin-common.nix) keeps it quiet in between.
    guiuid=$(/usr/bin/id -u ${user.username})
    for label in com.google.GoogleUpdater.wake com.google.keystone.agent com.google.keystone.xpcservice; do
      /bin/launchctl bootout "gui/$guiuid/$label" >/dev/null 2>&1 || true
      /bin/rm -f "/Users/${user.username}/Library/LaunchAgents/$label.plist" || true
    done
    /bin/rm -rf "/Users/${user.username}/Library/Google" \
      "/Users/${user.username}/Library/Application Support/Google/GoogleUpdater" || true
    # No Spotlight on a machine nobody searches from. mds_stores alone held ~100M and the indexer
    # keeps walking the disk; the agents here search with grep/ripgrep, not mdfind.
    /usr/bin/mdutil -a -i off >/dev/null 2>&1 || true
    # The desktop still needs a login session (Metal wants one), but not a moving picture in it:
    # the default aerial wallpaper burned ~17% CPU between the extension, its video decoder and
    # WindowServer, on a screen no one looks at. Nothing declarative sets this — it is done once
    # with NSWorkspace.setDesktopImageURL as the logged-in user and persists.
    # The Hermes agent's inference adapter (see configs/macmini/hermes/README.md). It lives in
    # another user's home, which home-manager can't reach, and hermes never rewrites it — so the
    # declaration is the source of truth and gets laid down on every activation.
    ${lib.getExe hsoudanPf} || true
    if [ -d /Users/hsoudan ]; then
      /bin/chmod 700 /Users/hsoudan
      /usr/bin/install -d -o hsoudan -g hsoudan -m 700 /Users/hsoudan/workspace
      # The soudan gateway runs as hermes on this host and looks for project context files
      # (.git, HERMES.md, AGENTS.md) in the terminal cwd before every turn; an EACCES there
      # aborts the turn. hermes gets traverse only, so it can stat named paths but not list.
      /bin/chmod +a "user:hermes allow search" /Users/hsoudan /Users/hsoudan/workspace 2>/dev/null || true
    fi
    if [ -d /Users/hermes ]; then
      /usr/bin/install -d -o hermes -g staff -m 755 /Users/hermes/.local/bin
      /usr/bin/install -o hermes -g staff -m 755 \
        ${claudeAcp}/bin/claude-acp /Users/hermes/.local/bin/claude-acp
    fi
  '';
}
