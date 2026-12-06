# Host roles and data ownership

Each durable dataset has one primary host. Synchronization is for delivery, not a second source
of truth. Generated files may be copied back to the workstation, but source data and bulk assets
stay with the machine that owns the workload.

| Host | Owns | Does not own |
|---|---|---|
| MacBook | GUI editing, Simulator/device testing, interactive debugging, current small working files, Adobe authoring and rendering, Linux Nix distributed builds (`nix-linux-builder` on `MacBook-Mini` / SSH `macbook-mini`, Apple Silicon 16 GiB: `aarch64-linux` native VM and `x86_64-linux` via Rosetta, 1 job at a time in a 4 GiB / 4 vCPU guest) | Long-running services, bulk asset libraries, unattended non-Adobe batch jobs |
| Mac mini | Personal native macOS builds, Blender/ffmpeg batch jobs, AI inference and audio processing | Primary documents, general storage, Adobe installations or After Effects rendering, Linux builder VM |
| homeserver | Stateful services, databases, backups, CI orchestration, persistent Linux/container services and long-term storage | Interactive desktop work, macOS-only builds |

## Routing rules

- Build on the target platform: native macOS release work goes to the Mac mini; Linux Nix
  derivations from the NixOS laptop and Mac mini dispatch to the MacBook (`macbook-mini`,
  `MacBook-Mini`) via `nix-linux-builder` (`aarch64-linux` native VM and `x86_64-linux` via
  Rosetta, one build at a time in a 4 GiB guest with four vCPUs), while runtime closures still
  download directly on the target hosts; persistent Linux/container services and data stay on the
  homeserver.
- The MacBook must be awake and reachable for Linux Nix builds; `nixos-laptop` sets `max-jobs = 0`
  and has no local compile fallback.
- Keep Simulator, GUI authoring, and all Adobe authoring and rendering on the MacBook. Signing
  prompts for Mac mini iOS builds use the development identity on the Mac mini.
- Use Git for source code. Clone on the execution host instead of synchronizing a working tree.
- Use `~/Sync/macmini` only as an ephemeral job inbox/outbox. It must never become the primary
  copy of a project.
- Use Syncthing for intentionally multi-device personal data and rclone mounts for remote-primary
  Drive data.

## Remote build and render

- `macmini-build -- COMMAND ...` builds the current clean, pushed Git commit in a disposable
  Mac mini checkout. A repository flake is used automatically; Ladybird and Servo use the
  dedicated toolchain shells. `--get RELATIVE_PATH` copies a selected artifact back.
- Native Rust/CMake, Node, Flutter/Dart, Android API 36, full Xcode (via xcodes), CocoaPods and
  WebAssembly toolchains live on the Mac mini. Android emulators and Apple export remain on the
  MacBook. iOS apps can be built, signed with the development identity on this machine and
  installed over USB to an iPhone attached to it.
- `macmini-render ffmpeg INPUT OUTPUT -- OPTIONS...` transcodes on the Mac mini and returns the
  output file. `macmini-render blender PACKED_SCENE.blend OUTPUT_DIR [FRAME]` renders a packed
  Blender scene and returns the rendered files.
- Build checkouts and render uploads are execution caches, not primary data. Render uploads are
  deleted after each job; inactive build checkouts are deleted by the weekly storage cleanup
  after 30 days.
- Simulator tests, GUI editing, and Adobe authoring and rendering remain on the MacBook.

## VRM assets

The retained asset snapshot is on the Mac mini under `~/Documents/Archives/`.
Its `source-manifest.json` records file hashes and `verification.json` records the completed
SHA-256 comparison. Keep these records with the snapshot. The Mac mini's scheduled backup
does not currently include this directory; saving the snapshot there is not an off-site backup.

Repositories may contain small committed fixtures required by tests. Bulk models, converted
variants, previews and render output do not belong in a workstation clone.
