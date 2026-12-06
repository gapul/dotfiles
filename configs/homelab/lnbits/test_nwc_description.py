"""Run inside the pinned LNbits image, with nwc-description-hash.patch applied."""

import asyncio
import hashlib
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from lnbits.wallets.nwc import NWCWallet


async def check():
    raw = b'{"kind":9734,"content":"Zap verification"}'
    digest = hashlib.sha256(raw).digest()
    cases = [
        ({"unhashed_description": raw}, "", digest.hex()),
        ({"description_hash": digest, "unhashed_description": raw}, "", digest.hex()),
        ({"memo": "ordinary invoice"}, "ordinary invoice", None),
    ]
    for kwargs, expected_description, expected_hash in cases:
        wallet = object.__new__(NWCWallet)
        wallet.conn = SimpleNamespace(
            get_info=AsyncMock(return_value={}),
            supports_method=Mock(side_effect=lambda method: method == "make_invoice"),
            supports_notification_type=Mock(return_value=False),
            call=AsyncMock(return_value={"payment_hash": "ab" * 32, "invoice": "test"}),
        )
        result = await wallet.create_invoice(10000, **kwargs)
        assert result.ok
        method, params = wallet.conn.call.call_args.args
        assert method == "make_invoice"
        assert params["amount"] == 10000000
        assert params["description"] == expected_description
        assert params["description_hash"] == expected_hash
    print("3 description/hash compatibility checks passed")


asyncio.run(check())
