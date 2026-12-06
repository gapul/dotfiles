# iOS development on nixos-laptop

The Linux GUI Home Manager profile installs:

- `xtool` (`nix/pkgs/xtool.nix`): Swift 6.3.3 in an FHS environment, used with the locally installed Darwin SDK.
- `ios-probe-tools` (`nix/pkgs/ios-probe-tools.nix`): Python, OpenSSL, zip/unzip, ideviceinstaller, and the patched zsign 1.1.3.

The SDK and Apple Developer credentials stay in the user's existing xtool/SwiftPM directories, outside the Nix store. The profile keeps the xtool credential directory private. Do not use an application's self-updater for these Nix-managed tools.

`zsign-probe.nix` pins the source hash and adds per-profile expansion of the `PROBE_APPLICATION_IDENTIFIER` entitlement template marker. This is needed because xtool 1.24.0's signer gives nested extensions the root app's entitlement mapping. Its App Store Connect API key authentication also does not assign App Groups. The clipboard diagnostic app therefore uses a shared Keychain access group, checked against each provisioning profile.

The prototype lives at `~/Developer/github.com/mugen404/syncclipboard-ios-probe`. Its `Linux/tools.nix` references this dotfiles package definition, rather than carrying a second copy. Run its `scripts/linux-build.sh setup`, `sign`, and `install` commands. Only `ClipboardProbe-signed.ipa` is the final artifact: plain `ClipboardProbe.ipa` is the intermediate xtool output. Installing via `xtool install` would re-sign it; the install script instead uses ideviceinstaller.

Build, separate app/extension signing, strict macOS signature verification, and installation on an iOS 27.2 device succeeded on 2026-12-01 JST. Clipboard behavior is a separate real-device test. `xtool launch` returned `DebugserverClient.Error.unknown`; use the device's Home Screen to launch.

Apply profile changes through the normal `just rebuild` workflow. The project's small tool-only setup uses local Nix builds (`--builders '' --max-jobs 1`) to avoid remote-builder overhead; this does not change the system's builder configuration.

## Current activation status

On 2026-12-01 the full `just rebuild` was stopped before activation because it also required an unrelated Firefox ESR/Zotero build. The dotfiles-defined `ios-probe-tools` was built and added to the user's Nix profile as an interim installation. The declaration in `home/linux-gui.nix` remains the long-term source. After a successful full rebuild, verify `/etc/profiles/per-user/gapul/bin/zsign` exists, then remove only the interim entry with `nix profile remove ios-probe-tools`.

## IP を直接指定する開発接続（検証中）

`ios-network` は dotfiles の `configs/bin/ios-network.py` と `nix/pkgs/ios-network.nix` で管理する。USB で信頼済みのペアリングを `~/.local/state/ios-network/pairing.plist` に保存（ディレクトリ700、ファイル600）。秘密情報なのでリポジトリへ追加しない。

```sh
ios-network prepare-usb --udid 00008140-00154CE21468401C  # 初回だけ
ios-network status --host IP_ADDRESS
ios-network install --host IP_ADDRESS /path/to/ClipboardProbe-signed.ipa
sudo ios-network --record /home/gapul/.local/state/ios-network/pairing.plist tunnel --host IP_ADDRESS
# tunnel の出力したアドレスとポートを pymobiledevice3 の --rsd に渡す
```

network コマンドは USB にフォールバックしない。2026-12-01、USB テザリングの 172.20.10.1 で認証・状態取得成功。これは USB 不要の証明ではない。インストール・トンネルは未検証。

iPhone の Tailscale IP 100.107.156.128 では、起動中の WDA (8100) に接続成功。一方 lockdownd (62078) は接続拒否。無線接続設定 EnableWifiConnections / EnableWifiDebugging は既に true。このスクリプト単体では Tailscale の開発サービス制限は解消しない。USB なしの WDA 再起動・インストールはまだ未達。

パッケージは nixos-laptop のユーザープロファイルに暫定導入済み。Home Manager の home.packages にも追加したが、全体の switch は未実施。Home Manager 適用後に per-user profile に ios-network が存在することを確認してから、暫定ユーザープロファイル分を削除する。
