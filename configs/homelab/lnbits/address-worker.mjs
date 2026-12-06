// Exact route: gapul.net/.well-known/lnurlp/zap. No admin API forwarding.
export default {
  async fetch(request) {
    const url = new URL(request.url);
    if (request.method !== "GET" || url.hostname !== "gapul.net" ||
        url.pathname !== "/.well-known/lnurlp/zap") {
      return new Response("Not found", { status: 404 });
    }
    try {
      const upstream = await fetch("https://zap.gapul.net/.well-known/lnurlp/zap", {
        redirect: "error",
        headers: { Accept: "application/json" },
        signal: AbortSignal.timeout(15000),
      });
      if (!upstream.ok) throw new Error("Gateway unavailable");
      return new Response(upstream.body, {
        headers: {
          "Content-Type": "application/json",
          "Access-Control-Allow-Origin": "*",
          "Cache-Control": "no-store",
          "X-Content-Type-Options": "nosniff",
        },
      });
    } catch {
      return Response.json({ status: "ERROR", reason: "Receiving service unavailable" }, {
        status: 503,
        headers: { "Access-Control-Allow-Origin": "*", "Cache-Control": "no-store" },
      });
    }
  },
};
