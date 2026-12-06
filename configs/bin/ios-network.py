#!/usr/bin/env python3
"""Explicit-IP iOS development connection; never fall back to USB for network commands."""

import argparse
import asyncio
import json
import os
import plistlib
from pathlib import Path
from typing import Any

from pymobiledevice3.lockdown import create_using_tcp, create_using_usbmux
from pymobiledevice3.remote.tunnel_service import CoreDeviceTunnelProxy
from pymobiledevice3.services.installation_proxy import InstallationProxyService


def main():
    parser = argparse.ArgumentParser(prog="ios-network", description=__doc__)
    parser.add_argument(
        "--record", type=Path, default=Path.home() / ".local/state/ios-network/pairing.plist"
    )
    commands = parser.add_subparsers(dest="command", required=True)
    prepare = commands.add_parser(
        "prepare-usb", help="Save the existing trusted USB pairing privately"
    )
    prepare.add_argument("--udid", required=True)
    for name in ("status", "install", "tunnel"):
        command = commands.add_parser(name)
        command.add_argument("--host", required=True, help="iPhone LAN or reachable VPN address")
        if name == "install":
            command.add_argument("ipa", type=Path)
    args = parser.parse_args()
    if args.command == "prepare-usb":
        if args.record.exists():
            parser.error("Pair record already exists; keep it unless intentionally re-pairing")
        with create_using_usbmux(serial=args.udid) as device:
            if not device.paired:
                parser.error("USB pairing is not trusted")
            device.enable_wifi_connections = True
            args.record.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            fd = os.open(args.record, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as out:
                plistlib.dump({"udid": device.udid, "pair_record": device.pair_record}, out)
        print("Saved existing pairing (private file); wireless connections enabled")
        return
    if args.command == "tunnel" and os.geteuid() != 0:
        parser.error(
            "Tunnel creation needs root to create a TUN interface; pass the user pairing file with --record"
        )
    if args.command == "install" and not args.ipa.is_file():
        parser.error("IPA does not exist")
    with args.record.open("rb") as source:
        saved = plistlib.load(source)
    with create_using_tcp(
        args.host, identifier=saved["udid"], pair_record=saved["pair_record"], autopair=False
    ) as device:
        if not device.paired:
            parser.error("Network pairing was not accepted")
        if args.command == "status":
            print(
                json.dumps(
                    {"host": args.host, "paired": device.paired, "ios": device.product_version}
                )
            )
        elif args.command == "install":
            with InstallationProxyService(device) as installer:
                installer.install_from_local(args.ipa.resolve())
            print("Installation completed over TCP")
        else:
            asyncio.run(tunnel(device))


async def tunnel(device: Any) -> None:
    proxy = await CoreDeviceTunnelProxy.create(device)
    try:
        async with proxy.start_tcp_tunnel() as result:
            print(json.dumps({"rsd_address": result.address, "rsd_port": result.port}), flush=True)
            await result.client.wait_closed()
    finally:
        await proxy.close()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
