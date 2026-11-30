// Regression tests for the maps MCP server (Streamable HTTP, POST /mcp).
//
// server.ts hardcodes its port (2324) and several upstream hosts, so it runs with a --preload
// shim that moves Bun.serve to an ephemeral loopback port and rejects every fetch except the
// localhost fake below (photon and SearXNG via PHOTON_URL / SEARXNG_URL, GSI via a URL rewrite).
// HOME is a temp dir; the Overture SQLite database is created there mid-run.
import { Database } from "bun:sqlite";
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const SCRIPT = join(import.meta.dir, "server.ts");

const SHIM = `
const map = JSON.parse(process.env.TEST_FETCH_MAP ?? "{}");
const realFetch = globalThis.fetch;
globalThis.fetch = (input, init) => {
  const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  for (const [from, to] of Object.entries(map)) {
    if (url.startsWith(from)) return realFetch(to + url.slice(from.length), init);
  }
  return Promise.reject(new TypeError("blocked by test shim: " + url));
};
const realServe = Bun.serve;
Bun.serve = (options) => {
  const s = realServe({ ...options, hostname: "127.0.0.1", port: 0 });
  require("node:fs").writeFileSync(process.env.TEST_PORT_FILE, String(s.port));
  return s;
};
`;

const INSTRUCTIONS =
  "Read-only map tools: geocoding, nearby places (Overture), Apple Maps search and " +
  "driving/walking/cycling routes, Japanese transit (Transitous; transit_route_jp adds JR), anonymous web " +
  "search, restaurant opening hours (Hot Pepper), weather. The user's own location history is in the separate dawarich MCP.";

type Json = any;

let root: string;
let home: string;
let fake: ReturnType<typeof Bun.serve>;
let server: ReturnType<typeof Bun.spawn>;
let base: string;
let upstream: string[] = [];
let stderrText: Promise<string>;

beforeAll(async () => {
  root = mkdtempSync(join(tmpdir(), "maps-mcp-test-"));
  home = join(root, "home");
  mkdirSync(home);
  fake = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(req) {
      const url = new URL(req.url);
      upstream.push(url.pathname + url.search);
      const q = url.searchParams;
      if (url.pathname === "/api") {
        if (q.get("q") === "down") return new Response("photon down", { status: 503 });
        return new Response(
          '{"features":[{"geometry":{"coordinates":[139.77,35.0]},"properties":{"name":"日比谷公園",' +
            '"osm_key":"leisure","osm_value":"park","state":"東京都","city":"千代田区","street":""}}]}',
        );
      }
      if (url.pathname === "/reverse") {
        return Response.json({
          features: [
            {
              geometry: { coordinates: [139.77, 35.68] },
              properties: { name: "日比谷公園", state: "東京都", city: "千代田区", street: "有楽町一丁目", country: "日本", extra: 1 },
            },
          ],
        });
      }
      if (url.pathname === "/address-search/AddressSearch") {
        if (q.get("q") === "nogsi") return new Response("gsi down", { status: 500 });
        return Response.json(
          Array.from({ length: 4 }, (_, i) => ({
            geometry: { coordinates: [139.77, 35.68 + i / 100] },
            properties: { title: `東京都千代田区有楽町${i + 1}丁目` },
          })),
        );
      }
      if (url.pathname === "/api/v1/plan") {
        if (q.get("time") === "04:00") return Response.json({ error: "bad" }, { status: 400 });
        return Response.json({
          date: "20261130",
          type: q.get("type"),
          timezone: "Asia/Tokyo",
          journeys: [
            {
              departureSecs: 75674,
              arrivalSecs: 87000,
              durationSecs: 11326,
              transferCount: 0,
              fare: { currency: "JPY", ticket: 500, ic: 495 },
              legs: [
                {
                  kind: "walk",
                  from: { id: "a:1", name: "本郷三丁目" },
                  to: { id: "b:2", name: "東京" },
                  departureSecs: 75674,
                  arrivalSecs: 75794,
                },
                {
                  kind: "transit",
                  routeName: "東海道線",
                  trainType: "普通",
                  mode: "rail",
                  headsign: "小田原",
                  tripId: "t",
                  from: { id: "b:2", name: "東京", platformCode: "9" },
                  to: { id: "c:3", name: "横浜" },
                  departureSecs: 76200,
                  arrivalSecs: 87000,
                  headwayBased: true,
                },
              ],
            },
            { departureSecs: 0, arrivalSecs: 60, durationSecs: 60, transferCount: 0, legs: [] },
          ],
        });
      }
      if (url.pathname === "/search") {
        return Response.json({
          results: [
            { title: "T1", url: "https://a.example/", content: "x".repeat(305), engine: "google cse" },
            { title: "T2", url: "https://b.example/", content: "", engine: "google" },
          ],
          unresponsive_engines: [["google", "CAPTCHA"]],
        });
      }
      return new Response("not found", { status: 404 });
    },
  });

  const fakeOrigin = `http://127.0.0.1:${fake.port}`;
  const bunfig = join(root, "bunfig.toml");
  writeFileSync(bunfig, "");
  const shim = join(root, "shim.js");
  writeFileSync(shim, SHIM);
  const portFile = join(root, "port");
  server = Bun.spawn(
    [process.execPath, "--no-env-file", `--config=${bunfig}`, "--no-install", "--preload", shim, SCRIPT],
    {
      cwd: root,
      env: {
        HOME: home,
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        PHOTON_URL: fakeOrigin,
        SEARXNG_URL: fakeOrigin,
        HOTPEPPER_KEY_PATH: join(root, "missing-hotpepper-key"),
        TEST_PORT_FILE: portFile,
        TEST_FETCH_MAP: JSON.stringify({
          [fakeOrigin]: fakeOrigin,
          "https://msearch.gsi.go.jp": fakeOrigin,
          "https://api.transit.ls8h.com": fakeOrigin,
        }),
      },
      stdout: "pipe",
      stderr: "pipe",
    },
  );
  stderrText = new Response(server.stderr as ReadableStream).text();
  for (let i = 0; i < 100 && !existsSync(portFile); i++) await Bun.sleep(50);
  base = `http://127.0.0.1:${readFileSync(portFile, "utf8")}`;
});

afterAll(async () => {
  server?.kill();
  await server?.exited;
  fake?.stop(true);
  rmSync(root, { recursive: true, force: true });
});

beforeEach(() => {
  upstream = [];
});

async function post(body: unknown, path = "/mcp"): Promise<Response> {
  return fetch(`${base}${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

async function rpc(method: string, params?: Json, id: Json = 1): Promise<Json> {
  const res = await post({ jsonrpc: "2.0", id, method, ...(params === undefined ? {} : { params }) });
  expect(res.status).toBe(200);
  expect(res.headers.get("content-type")).toBe("application/json");
  return res.json();
}

async function call(name: string, args?: Json): Promise<{ text: string; isError: boolean }> {
  const reply = await rpc("tools/call", { name, ...(args === undefined ? {} : { arguments: args }) });
  const result = reply.result;
  expect(result.content).toHaveLength(1);
  expect(result.content[0].type).toBe("text");
  return { text: result.content[0].text, isError: result.isError === true };
}

test("initialize echoes the protocol version and is serialised json.dumps-style", async () => {
  const res = await post({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } });
  expect(res.status).toBe(200);
  expect(await res.text()).toBe(
    '{"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}, ' +
      `"serverInfo": {"name": "maps", "version": "1.0"}, "instructions": "${INSTRUCTIONS}"}}`,
  );
});

test("initialize without params defaults to 2025-06-18; string ids are echoed", async () => {
  const reply = await rpc("initialize", undefined, "init-1");
  expect(reply.id).toBe("init-1");
  expect(reply.result.protocolVersion).toBe("2025-06-18");
});

test("ping returns an empty result", async () => {
  expect(await rpc("ping", undefined, 7)).toEqual({ jsonrpc: "2.0", id: 7, result: {} });
});

test("a notification gets 202 with no body", async () => {
  const res = await post({ jsonrpc: "2.0", method: "notifications/initialized" });
  expect(res.status).toBe(202);
  expect(await res.text()).toBe("");
});

test("tools/list: names, order, annotations and input schemas", async () => {
  const tools: Json[] = (await rpc("tools/list")).result.tools;
  expect(tools.map((t) => t.name)).toEqual([
    "geocode",
    "reverse_geocode",
    "nearby_places",
    "apple_search",
    "apple_route",
    "transit_route",
    "transit_route_jp",
    "web_search",
    "hotpepper",
    "weather",
  ]);
  const N = { type: "number" };
  const S = { type: "string" };
  const I = { type: "integer" };
  const schemas = Object.fromEntries(tools.map((t) => [t.name, t.inputSchema]));
  expect(schemas).toEqual({
    geocode: { type: "object", properties: { query: S, near_lat: N, near_lon: N, limit: I }, required: ["query"] },
    reverse_geocode: { type: "object", properties: { lat: N, lon: N }, required: ["lat", "lon"] },
    nearby_places: {
      type: "object",
      properties: { lat: N, lon: N, radius_m: N, keyword: S, category: S, min_confidence: N, limit: I },
      required: ["lat", "lon"],
    },
    apple_search: { type: "object", properties: { query: S, near_lat: N, near_lon: N, limit: I }, required: ["query"] },
    apple_route: {
      type: "object",
      properties: {
        from_lat: N,
        from_lon: N,
        to_lat: N,
        to_lon: N,
        mode: { type: "string", enum: ["Automobile", "Walking", "Cycling"] },
        depart_at: S,
      },
      required: ["from_lat", "from_lon", "to_lat", "to_lon"],
    },
    transit_route: {
      type: "object",
      properties: {
        from_lat: N,
        from_lon: N,
        to_lat: N,
        to_lon: N,
        time_iso: S,
        arrive_by: { type: "boolean" },
        limit: I,
      },
      required: ["from_lat", "from_lon", "to_lat", "to_lon"],
    },
    transit_route_jp: {
      type: "object",
      properties: {
        from_lat: N,
        from_lon: N,
        to_lat: N,
        to_lon: N,
        time_iso: S,
        search: { type: "string", enum: ["departure", "arrival", "first", "last"] },
        limit: I,
      },
      required: ["from_lat", "from_lon", "to_lat", "to_lon"],
    },
    web_search: { type: "object", properties: { query: S, engines: S, limit: I }, required: ["query"] },
    hotpepper: {
      type: "object",
      properties: { lat: N, lon: N, radius_m: N, keyword: S, limit: I },
      required: ["lat", "lon"],
    },
    weather: { type: "object", properties: { lat: N, lon: N, days: I }, required: ["lat", "lon"] },
  });
  for (const t of tools) {
    expect(t.annotations).toEqual({ readOnlyHint: true });
    expect(typeof t.description).toBe("string");
    expect(t.description.length).toBeGreaterThan(20);
  }
});

test("unknown method is a JSON-RPC -32601 error", async () => {
  expect(await rpc("resources/list", undefined, 3)).toEqual({
    jsonrpc: "2.0",
    id: 3,
    error: { code: -32601, message: "unknown method resources/list" },
  });
});

test("batch: replies in order, notifications dropped; all-notification batch is 202", async () => {
  const res = await post([
    { jsonrpc: "2.0", id: 1, method: "ping" },
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { jsonrpc: "2.0", id: 2, method: "nope" },
  ]);
  expect(await res.text()).toBe(
    '[{"jsonrpc": "2.0", "id": 1, "result": {}}, ' +
      '{"jsonrpc": "2.0", "id": 2, "error": {"code": -32601, "message": "unknown method nope"}}]',
  );
  const empty = await post([{ jsonrpc: "2.0", method: "notifications/initialized" }]);
  expect(empty.status).toBe(202);
});

test("unknown tool and bad arguments answer 'bad request' with Python's wording", async () => {
  expect(await call("nope", {})).toEqual({ text: "bad request: KeyError('nope')", isError: true });
  expect(await call("reverse_geocode")).toEqual({
    text: "bad request: TypeError(\"reverse_geocode() missing 2 required positional arguments: 'lat' and 'lon'\")",
    isError: true,
  });
  expect(await call("transit_route", { from_lat: 1 })).toEqual({
    text:
      "bad request: TypeError(\"transit_route() missing 3 required positional arguments: " +
      "'from_lon', 'to_lat', and 'to_lon'\")",
    isError: true,
  });
  expect(await call("weather", { lat: 1 })).toEqual({
    text: "bad request: TypeError(\"weather() missing 1 required positional argument: 'lon'\")",
    isError: true,
  });
  expect(await call("geocode", { query: "x", foo: 1 })).toEqual({
    text: "bad request: TypeError(\"geocode() got an unexpected keyword argument 'foo'\")",
    isError: true,
  });
  expect(await call("geocode", [1])).toEqual({
    text: "bad request: TypeError('__main__.geocode() argument after ** must be a mapping, not list')",
    isError: true,
  });
  expect(await call("geocode", { query: "x", limit: "2" })).toEqual({
    text: "bad request: TypeError('slice indices must be integers or None or have an __index__ method')",
    isError: true,
  });
  expect(upstream).toEqual(["/api?q=x&limit=2", "/address-search/AddressSearch?q=x"]);
});

test("tools/call without params or name is a JSON-RPC invalid-params error", async () => {
  for (const msg of [
    { jsonrpc: "2.0", id: 1, method: "tools/call" },
    { jsonrpc: "2.0", id: 1, method: "tools/call", params: {} },
  ]) {
    const res = await post(msg);
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      jsonrpc: "2.0",
      id: 1,
      error: { code: -32602, message: "params.name is required" },
    });
  }
});

test("HTTP framing: GET 405, other methods 501, wrong path 404, bad JSON 400, trailing slash ok", async () => {
  expect((await fetch(`${base}/mcp`)).status).toBe(405);
  const put = await fetch(`${base}/mcp`, { method: "PUT", body: "{}" });
  expect(put.status).toBe(501);
  expect(put.headers.get("content-type")).toBe("text/html;charset=utf-8");
  expect(await put.text()).toContain("<p>Message: Unsupported method ('PUT').</p>");
  const wrong = await post({ jsonrpc: "2.0", id: 1, method: "ping" }, "/other");
  expect(wrong.status).toBe(404);
  expect(await wrong.text()).toContain("<p>Error code explanation: 404 - Nothing matches the given URI.</p>");
  const bad = await post("{not json");
  expect(bad.status).toBe(400);
  expect(await bad.text()).toContain("<p>Message: Bad Request.</p>");
  const slash = await post({ jsonrpc: "2.0", id: 9, method: "ping" }, "/mcp/");
  expect(await slash.json()).toEqual({ jsonrpc: "2.0", id: 9, result: {} });
});

test("geocode: photon + GSI requests and the merged, json.dumps-shaped answer", async () => {
  const r = await call("geocode", { query: "Hibiya Park", near_lat: 35.68, near_lon: 139.77, limit: 2 });
  expect(r.isError).toBe(false);
  expect(upstream).toEqual([
    "/api?q=Hibiya+Park&limit=2&lat=35.68&lon=139.77",
    "/address-search/AddressSearch?q=Hibiya+Park",
  ]);
  expect(r.text).toBe(
    '{"photon": [{"name": "日比谷公園", "kind": "leisure=park", "address": "東京都 千代田区", "lat": 35.0, "lon": 139.77}], ' +
      '"gsi": [{"title": "東京都千代田区有楽町1丁目", "lat": 35.68, "lon": 139.77}, ' +
      '{"title": "東京都千代田区有楽町2丁目", "lat": 35.69, "lon": 139.77}]}',
  );
});

test("geocode: a GSI failure is ignored, a photon failure is a tool error", async () => {
  const ok = await call("geocode", { query: "nogsi" });
  expect(ok.isError).toBe(false);
  expect(JSON.parse(ok.text).gsi).toEqual([]);
  const down = await call("geocode", { query: "down" });
  expect(down).toEqual({ text: "geocode failed: <HTTPError 503: 'Service Unavailable'> photon down", isError: true });
});

test("hosts other than the fakes are never reached (the shim's refusal surfaces as a tool error)", async () => {
  const r = await call("transit_route", { from_lat: 35.68, from_lon: 139.77, to_lat: 35.69, to_lon: 139.7 });
  expect(r.isError).toBe(true);
  expect(r.text).toStartWith("transit_route failed: URLError('blocked by test shim: https://api.transitous.org/api/v5/plan?");
  expect(r.text).toContain("fromPlace=35.68%2C139.77&toPlace=35.69%2C139.7");
});

test("transit_route_jp: geo query, JST time conversion and trimmed itineraries", async () => {
  const r = await call("transit_route_jp", {
    from_lat: 35.7126,
    from_lon: 139.762,
    to_lat: 35.4658,
    to_lon: 139.6223,
    time_iso: "2026-11-30T12:05:00Z",
    search: "last",
    limit: 1,
  });
  expect(upstream).toEqual([
    "/api/v1/plan?from=geo%3A35.7126%2C139.762&to=geo%3A35.4658%2C139.6223&type=last&date=20261130&time=21%3A05",
  ]);
  expect(r.isError).toBe(false);
  expect(JSON.parse(r.text)).toEqual({
    itineraries: [
      {
        minutes: 189,
        depart: "2026-11-30T21:01:14+09:00",
        arrive: "2026-12-01T00:10:00+09:00",
        transfers: 0,
        fare: { currency: "JPY", ticket: 500, ic: 495 },
        legs: [
          {
            mode: "WALK",
            from: "本郷三丁目",
            to: "東京",
            depart: "2026-11-30T21:01:14+09:00",
            arrive: "2026-11-30T21:03:14+09:00",
            minutes: 2,
          },
          {
            mode: "rail",
            from: "東京",
            to: "横浜",
            depart: "2026-11-30T21:10:00+09:00",
            arrive: "2026-12-01T00:10:00+09:00",
            minutes: 180,
            line: "東海道線",
            train_type: "普通",
            headsign: "小田原",
            platform: "9",
            approximate: true,
          },
        ],
      },
    ],
    attribution: "https://api.transit.ls8h.com/api/v1/feeds",
  });
});

test("transit_route_jp: a bad time_iso is a bad request, an upstream error a tool error", async () => {
  const bad = await call("transit_route_jp", { from_lat: 1, from_lon: 2, to_lat: 3, to_lon: 4, time_iso: "nope" });
  expect(bad).toEqual({ text: "bad request: ValueError('Invalid isoformat string: nope')", isError: true });
  const down = await call("transit_route_jp", {
    from_lat: 1,
    from_lon: 2,
    to_lat: 3,
    to_lon: 4,
    time_iso: "2026-11-30T04:00:00+09:00",
  });
  expect(down.isError).toBe(true);
  expect(down.text).toStartWith("transit_route_jp failed: <HTTPError 400");
});

test("web_search: SearXNG query and trimmed results", async () => {
  const r = await call("web_search", { query: "有楽町 カフェ", limit: 1 });
  expect(upstream).toEqual([
    "/search?q=%E6%9C%89%E6%A5%BD%E7%94%BA+%E3%82%AB%E3%83%95%E3%82%A7&format=json&engines=google%2Cgoogle+cse",
  ]);
  expect(JSON.parse(r.text)).toEqual({
    results: [{ title: "T1", url: "https://a.example/", snippet: "x".repeat(300), engine: "google cse" }],
    unresponsive: [["google", "CAPTCHA"]],
  });
});

test("hotpepper without a key file fails before any request", async () => {
  expect(await call("hotpepper", { lat: 35.68, lon: 139.77 })).toEqual({
    text: "hotpepper failed: FileNotFoundError(2, 'No such file or directory') ",
    isError: true,
  });
  expect(upstream).toEqual([]);
});

test("nearby_places without the Overture database", async () => {
  expect(await call("nearby_places", { lat: 35.68, lon: 139.77 })).toEqual({
    text: "nearby_places failed: RuntimeError('Overture database not built yet (~/.local/share/overture/build.sh)') ",
    isError: true,
  });
});

test("nearby_places and reverse_geocode read the Overture database", async () => {
  const dir = join(home, ".local/share/overture");
  mkdirSync(dir, { recursive: true });
  const db = new Database(join(dir, "japan.sqlite"));
  db.run(
    "CREATE TABLE places (name TEXT, category TEXT, taxonomy TEXT, confidence REAL, phone TEXT, " +
      "website TEXT, address TEXT, brand TEXT, lat REAL, lon REAL)",
  );
  db.run("CREATE TABLE addresses (pref TEXT, city TEXT, street TEXT, number TEXT, lat REAL, lon REAL)");
  const place = db.prepare("INSERT INTO places VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)");
  place.run("Cafe A", "coffee_shop", "food.cafe", 0.9, "03-0000-0000", null, "千代田区1", "A", 35.681, 139.77);
  place.run("Cafe B", "coffee_shop", "food.cafe", 1, null, null, "千代田区2", null, 35.6801, 139.77);
  place.run("Low", "coffee_shop", "food.cafe", 0.5, null, null, null, null, 35.6802, 139.77);
  place.run("Bar", "bar", "drink.bar", 0.95, null, null, null, null, 35.6803, 139.77);
  place.run("Far", "coffee_shop", "food.cafe", 0.99, null, null, null, null, 35.684, 139.77);
  db.run("INSERT INTO addresses VALUES ('東京都', '千代田区', '有楽町一丁目', '3', 35.6801, 139.77)");
  db.run("INSERT INTO addresses VALUES ('東京都', '千代田区', '有楽町一丁目', '9', 35.6804, 139.77)");
  db.close();

  const near = await call("nearby_places", { lat: 35.68, lon: 139.77, radius_m: 300, category: "coffee" });
  expect(near.isError).toBe(false);
  expect(near.text).toBe(
    '[{"name": "Cafe B", "category": "coffee_shop", "confidence": 1.0, "phone": null, "website": null, ' +
      '"address": "千代田区2", "brand": null, "lat": 35.6801, "lon": 139.77, "distance_m": 11}, ' +
      '{"name": "Cafe A", "category": "coffee_shop", "confidence": 0.9, "phone": "03-0000-0000", "website": null, ' +
      '"address": "千代田区1", "brand": "A", "lat": 35.681, "lon": 139.77, "distance_m": 111}]',
  );
  const limited = await call("nearby_places", { lat: 35.68, lon: 139.77, keyword: "Cafe", limit: 1 });
  expect(JSON.parse(limited.text).map((p: Json) => p.name)).toEqual(["Cafe B"]);

  const rev = await call("reverse_geocode", { lat: 35.68, lon: 139.77 });
  expect(upstream).toEqual(["/reverse?lat=35.68&lon=139.77"]);
  expect(rev.text).toBe(
    '{"photon": {"name": "日比谷公園", "state": "東京都", "city": "千代田区", "street": "有楽町一丁目", ' +
      '"housenumber": null, "postcode": null, "country": "日本"}, ' +
      '"nearest_address": {"address": "東京都千代田区有楽町一丁目3", "distance_m": 11}}',
  );
});

test("access log lines go to stderr", async () => {
  server.kill();
  await server.exited;
  const err = await stderrText;
  expect(err).toContain('127.0.0.1 "POST /mcp HTTP/1.1" 200 -');
  expect(err).toContain('127.0.0.1 "GET /mcp HTTP/1.1" 405 -');
  expect(err).toContain("127.0.0.1 code 404, message Not Found");
});
